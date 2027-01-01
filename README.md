# iCloud Photos Backup

Development workspace for backing up original media to a Mac and eventually
importing it into iCloud Photos. The first upload checkpoint runs a local
receiver with mock identity and supports PWA selection, resumable uploads, and
verified original recovery.

The [phase-one upload contract](docs/upload-contract.md) describes the approved
local PWA-to-Mac checkpoint. The [original design](docs/design/DESIGN.md) records
the broader roadmap, and [AGENTS.md](AGENTS.md) contains the code review rules.

## Develop locally

Run these commands from the repository root. Each client has its own toolchain.

### Local PWA and Mac receiver

Use Node.js, npm, and Swift 6.2 or later on macOS. Build the PWA and local receiver
from the root of the checkout.

```bash
npm --prefix web ci
npm --prefix web run build
swift build --package-path services/mac
export VAULT_RECEIVER_BIN="$(swift build --package-path services/mac --show-bin-path)/VaultReceiver"
```

Start a loopback-only receiver using a temporary directory and an ephemeral
mock credential. Keep the same data directory to test restart and recovery.

```bash
export VAULT_ROOT="$(mktemp -d)"
export VAULT_MOCK_TOKEN="$(openssl rand -hex 32)"
export VAULT_WEB_ROOT="$PWD/web/dist"
unset VAULT_PORT
"$VAULT_RECEIVER_BIN" serve
```

The receiver prints a `LISTENING=` URL with a new loopback port. Use that URL in a
fresh, isolated browser profile before entering the mock credential. A profile
can retain a service worker that controls a previously used origin.

In a second terminal, paste the printed URL without the `LISTENING=` prefix.

```bash
read -r vault_url
vault_profile="$(mktemp -d)"
open -na "Google Chrome" --args "--user-data-dir=$vault_profile" --no-first-run "$vault_url"
```

Enter the mock credential and the public key fingerprint printed at startup.
Select synthetic files, or reselect a folder if the browser supports directory
input. A verified entry means that the Mac receipt matched both the selected
bytes and the pinned signing key. For a receiver restart within the same isolated
test, set `VAULT_PORT` to its first assigned port to keep that profile's queue
reachable at the same origin.

For an offline read-back, copy a verified entry's upload ID and stop the receiver.
Set `upload_id` to that UUID and choose a new output path. The CLI verifies the
stored bytes before exporting.

```bash
"$VAULT_RECEIVER_BIN" export "$upload_id" "$PWD/recovered-original"
```

Run the automated acceptance tests with a built receiver and PWA. The optional
Chrome executable enables a real-browser test with a temporary profile.

```bash
CHROME_BINARY="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
  node --test test/local-upload.node-test.mjs
```

The PWA caches its app shell. Uploads require the receiver to be online and the
selected source bytes to be available. Local mock authentication and the
unencrypted application payload are for synthetic loopback testing. See the
[verification record](docs/poc-results.md) for tested and pending checks.

Follow the [isolated Photos import procedure](docs/isolated-photos-import.md)
to validate a recovered synthetic original in a dedicated macOS test account.

The [Cloudflare Access pilot](docs/cloudflare-access-pilot.md) describes the
separate synthetic upload deployment and how to move its receiver or Tunnel.

The [LAN-first backup design](docs/lan-signaling.md) explains how the paired
PWA sends originals directly to the Mac over WebRTC. Follow the
[paired upload trial](docs/lan-upload-trial.md) for Android Chrome setup and
original recovery on the Mac.

### Android

Use JDK 17 and install Android SDK Platform 37 with Android Studio's SDK Manager.
Open [`android/`](android/) as a Gradle project and run the `app` configuration
on an emulator or connected device. The project uses Kotlin support built into
the Android Gradle Plugin and pins Gradle with the included wrapper. With
`ANDROID_HOME` set or `sdk.dir` set in `android/local.properties`, build a debug
APK from the command line.

```bash
cd android
./gradlew :app:assembleDebug
```

### iOS and macOS

Install Xcode with the iOS Simulator SDK and install XcodeGen. Generate the Xcode
project from the checked-in spec, then select a scheme and destination. The two
targets share the SwiftUI source in [`apple/Sources/`](apple/Sources/) and support
iOS 17 or later and macOS 14 or later.

```bash
xcodegen generate --spec apple/project.yml
open apple/iCloudPhotosBackup.xcodeproj
```

Build both targets without signing for a local compile check.

```bash
xcodebuild -project apple/iCloudPhotosBackup.xcodeproj -scheme ICloudPhotosBackupIOS \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project apple/iCloudPhotosBackup.xcodeproj -scheme ICloudPhotosBackupMac \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
```

## Git checkout and mirror

Use a normal checkout for development and a bare mirror to keep a copy of the
remote refs and history. From the directory that contains the checkout, create
the mirror once.

```bash
git clone --mirror git@github.com:Joey-Project/backup-to-iCloud-photos-via-mac.git \
  backup-to-iCloud-photos-via-mac.git
```

Refresh the mirror from the same directory.

```bash
git -C backup-to-iCloud-photos-via-mac.git remote update --prune
```

The mirror follows the refs advertised by GitHub, including ref deletions.
Keep development branches in the normal checkout.

## Repository template

This template starts a repository with the Codex review gate v2 workflows on
the default branch. It also includes a modular CI generator for adding
project-specific formatter, linter, test, and benchmark entrypoints after a
repository is created from the template.

### Included

- `.github/workflows/codex-review-gate.yml` (read-only pull-request verifier)
- `.github/workflows/codex-review-gate-controller.yml` (review-event and manual controller)
- `.github/CODEOWNERS` (control-plane ownership)
- `rulesets/codex-review-gate.json` (Disabled v2 ruleset import template)
- `.gitignore`
- `scripts/setup-ci.mjs`
- this README

The verifier uses `JoeyTeng/codex-review-gate-action@v2` and produces the native
`codex/github-review-gate` check for each ready pull request head. The separate
controller handles official Codex comments and exact-head manual reconciliation;
it has no scheduled job. The floating major-version reference is intentional:
compatible v2 releases can reach consumers without changing each repository.
The included ruleset file is only an import template; copying it does not
activate repository protection.

### Generate Project CI

Run the setup script from a new repository created from this template:

```bash
node scripts/setup-ci.mjs
```

With no arguments, the script opens an interactive selector. For repeatable setup,
pass modules explicitly:

```bash
node scripts/setup-ci.mjs --tool js-ts --tool python --tool docker --tool markdown
node scripts/setup-ci.mjs --all --benchmark --dry-run
```

The script writes `.github/workflows/ci.yml` plus the selected tool configs. It is
idempotent when generated files have not changed. If a target file already exists
with different content, the script refuses to overwrite it unless `--force` is
provided. Use `--dry-run` to inspect planned writes first.

Supported modules:

- `js-ts`: pnpm, ESLint, Prettier, Vite, and Vitest.
- `python`: uv, Ruff, Pyright, and pytest.
- `swift`: swift-format, SwiftLint, and `swift test`.
- `go`: `gofmt`, `go vet`, and `go test`.
- `rust`: `cargo fmt`, `cargo clippy`, and `cargo test`.
- `github-actions`: actionlint.
- `bash`: shfmt, shellcheck, and `bash -n`.
- `markdown`: Prettier and markdownlint-cli2.
- `docker`: hadolint and `docker buildx build --check`.

`--benchmark` creates `scripts/benchmark.sh` only. It does not create or enable a
benchmark workflow, and benchmark commands are not part of the default PR gate.
The script includes benchmark entries for JavaScript/TypeScript, Python, Go, and
Rust when those modules are selected.

### After Creating a Repository

1. Add the project source, tests, and license.
2. Run `node scripts/setup-ci.mjs` and commit the generated CI/tooling files.
3. Install or lock generated dependencies where applicable, such as `pnpm install`
   for JavaScript/TypeScript or Markdown modules.
4. Confirm both gate workflows and `.github/CODEOWNERS` are on the default
   branch. Set the control-plane owner in CODEOWNERS to an eligible maintainer.
5. Follow the [canonical v2 installation guide](https://github.com/Joey-Tools/codex-review-gate/blob/master/docs/install/human.md):
   import or stage `rulesets/codex-review-gate.json` as Disabled, verify
   `codex/github-review-gate` with a
   separate harmless canary PR, then activate and read back the ruleset. Do not
   require the v2 check while its workflow exists only on a feature branch.
   If migrating an existing v1 repository, keep the old requirement active
   until the v2 ruleset is verified Active, then remove only the legacy gate.

### Optional GitHub Actions Variables

- `CODEX_REVIEW_GATE_AUTO_REQUEST=true`: opt in to automatic Codex review
  requests after a ready PR's verifier fails. It is disabled by default. The
  action refetches the PR and rejects drafts before posting a request.
- `CODEX_REVIEW_GATE_USE_UBUNTU_LATEST=true`: use `ubuntu-latest` when the
  default `ubuntu-slim` runner is unsuitable.
- `CODEX_REVIEW_GATE_LIMITS_PROFILE=expanded`: raise the bounded scan profile
  for repositories with exceptionally large pull requests (default: `default`).

Set these as organization or repository Actions variables; a repository value
overrides an organization value with the same name.

### Template Maintenance

Run the generator tests with Node's built-in test runner:

```bash
node --test test/setup-ci.node-test.mjs
```
