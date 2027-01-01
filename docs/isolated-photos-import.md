# Verify a local Photos import

Run this once in an operator-authorized standard macOS test account. The probe
accepts only the checked-in synthetic PNG and asks PhotoKit for add-only access
after explicit operator confirmation. A successful probe and manual export from
Photos verify a local import. iCloud Photos is disabled throughout this check.

The signed macOS probe declares the [Photos Library entitlement][entitlement]
for system resource access. The probe requests `.addOnly` at runtime and stops if
Photos read/write access is already authorized for the app.

## Prepare the test account

1. In System Settings under Users & Groups, create a standard local user, such
   as `photovault-test`. Set its password locally. Sign into that macOS user and
   skip Apple Account sign-in. [Apple's account setup guide][accounts]
2. In the test account only, open Photos and create an empty library if needed.
   Under Photos Settings > General, verify that this empty library is the System
   Photo Library. Use the **Use as System Photo Library** button if it is
   available. Leave iCloud Photos off. Other apps use the System Photo Library
   designated for that macOS user. [Apple's library guide][library]

## Recover the synthetic original and build the probe

1. Follow the [local receiver instructions](../README.md#local-pwa-and-mac-receiver)
   with a fresh local data directory and an isolated browser profile. Upload
   [the synthetic PNG](../test/fixtures/photo-import-probe.png) and copy the upload
   ID shown on its verified entry. Stop the receiver. Export that upload to a new
   path while using the same vault root and mock configuration.

   ```bash
   read -r upload_id
   probe_output_dir="$(mktemp -d)"
   "$VAULT_RECEIVER_BIN" export "$upload_id" "$probe_output_dir/recovered-probe.png" --json \
     > "$probe_output_dir/export.json"
   cmp test/fixtures/photo-import-probe.png "$probe_output_dir/recovered-probe.png"
   shasum -a 256 "$probe_output_dir/recovered-probe.png"
   ```

   The file is exactly 475 bytes and has SHA-256
   `d5a71e8d89040b8861be4ccb7e224beaafbc691a8b0920176a39018dd471d70f`.
   For the Access pilot, use `export-access` with that receiver's existing
   environment instead of `export`. The local JSON manifest is emitted only
   after the receiver verifies and publishes the export without replacement.
   The manifest records `uploadId`, `objectId`, `sha256`, and `size`.

2. Generate the project and build the standalone probe from the repository root.
   The command uses a local ad hoc signature.

   ```bash
   xcodegen generate --spec apple/project.yml
   probe_build_dir="$(mktemp -d)"
   xcodebuild -project apple/iCloudPhotosBackup.xcodeproj -scheme PhotoImportProbe \
     -destination 'platform=macOS' -derivedDataPath "$probe_build_dir" \
     DEVELOPMENT_TEAM= CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES \
     CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS='--options runtime' build
   codesign --verify --strict "$probe_build_dir/Build/Products/Debug/PhotoImportProbe.app"
   codesign -d --entitlements - "$probe_build_dir/Build/Products/Debug/PhotoImportProbe.app"
   ```

3. Make only the verified `recovered-probe.png` and the built
   `PhotoImportProbe.app` available to the test account. A temporary shared folder
   can carry these two test artifacts. Keep the receiver's data directory and
   mock credential in the account that ran the receiver.

## Verify the import

1. In the test account, confirm the designated library is still empty. Open
   `PhotoImportProbe.app`, confirm the isolated environment, select
   `recovered-probe.png`, and start the import. Grant add-only access when macOS
   asks. If macOS rejects add-only authorization or creation, stop and record
   the result as a blocker. [Apple's PhotoKit privacy guide][privacy]
2. Confirm the probe reports `IMPORTED`. Open Photos and confirm that exactly one
   photo appeared. Select that photo and choose **File > Export > Export
   Unmodified Original**. Export into a new folder.
3. Compare the exported original to `recovered-probe.png` with `cmp` and record
   the exported SHA-256. Record the tested commit, macOS version, add-only
   result, one visible photo, and exact byte comparison. Record `PASS` only when
   all of these checks succeed.
4. If the probe indicates a pending import, use the isolated Photos app to
   reconcile whether the photo appeared and record the result. A pending
   journal blocks repeats across probe launches. Preserve the journal and test
   evidence while the outcome is unresolved.

## Run the signed probe from a terminal

Use the same signed app bundle and recovered fixture prepared above. The
executable inside the bundle reads the fixture from standard input and emits
one JSON result per invocation. The verify command can run in the build
account and exercises byte validation without accessing Photos.

```bash
probe="$probe_bundle/Contents/MacOS/PhotoImportProbe"
"$probe" --verify-fixture < "$recovered_png"
```

For a real import, sign in to the explicitly authorized `photovault-test`
account. Use its dedicated System Photo Library, empty before the first test,
with iCloud Photos off. From the test account's local or remotely viewed
macOS graphical session, explicitly authorize the signed app for add-only
access. The authorizer checks the owner of its window-server session, so a
separate test desktop can present consent while the physical console is in
use by another account. A CLI import requires that grant and uses the
test account's library. Rebuilding with a different signing identity may
require a new grant. [Apple's signing guide][signing]

```bash
authorize_log="$(mktemp)"
open -n -W --stdout "$authorize_log" "$probe_bundle" --args --authorize-photos
cat "$authorize_log"
```

Continue when the JSON result reports `AUTHORIZED`.

Use the `objectId` in the verified export manifest as the run UUID in automated
tests. Unchanged bytes can produce another upload ID while retaining the same
object ID, so this preserves a single import intent for that object. Record the
run UUID with the evidence. Invoke the import from the test account's terminal.

```bash
read -r run_id
"$probe" --import-fixture "$run_id" < "$recovered_png"
```

Reuse that UUID to query the outcome through an idempotent retry. A completed
UUID reports `IMPORTED` without inserting another asset. An unresolved import
blocks further submissions and needs reconciliation in the isolated Photos
app. For a previous manual trial, keep using the UUID recorded for that trial.
Assign a fresh UUID only for a deliberate new physical import test. Export the
new asset's unmodified original from Photos and compare bytes as above.

The CLI exits with 0 for a successful result, 64 for invalid arguments, 65
for a fixture mismatch, 74 for an input or output error, 75 for an unresolved
or unavailable import, and 77 for an account or permission gate.

For a recurring job, invoke this same command from the test account's
user-level launchd session and capture its JSON result before marking the
job complete. Confirm this path while the test account remains logged in and
the administrator's session owns the physical desktop. A shell user switch
changes the Unix identity. The graphical login and the app's Photos grant
are separate prerequisites. [Apple's LaunchAgent documentation][launch-agent]

An administrator can also test a direct launch as the test user with its
existing login session and grant. If configuring passwordless sudo for
repeated launches, pin the absolute executable path, digest and arguments
in `visudo`, with the test account as the only run-as user. Recheck the
digest after every replacement. [sudoers command matching][sudoers]

```bash
shasum -a 256 "$probe"
sudo -n -H -u photovault-test -- "$probe" --verify-fixture < "$recovered_png"
```

## Import a verified Vault export

Take the upload ID from a PWA task with a verified durable receipt. Export
that upload from the LAN vault into a fresh local directory. The receiver
verifies the complete original again, publishes it without replacement, and
prints a manifest. Use a manifest produced by this export command.

```sh
handoff="$(mktemp -d /private/tmp/pv-photos.XXXXXXXX)"
services/mac/.build/debug/VaultReceiver export-lan \
  --owner-id "$owner" --data-root "$vault_root" \
  "$upload_id" "$handoff/original" --json > "$handoff/export.json"
```

Run the signed `PhotoImportProbe` executable with the manifest as one
argument and the original on standard input. Both commands stream the
original and check the full SHA-256 and exact length. The importer keeps the
verified file in private staging until PhotoKit completes. Run
`--verify-export` from the build account. For `--import-export`, make just
the verified original and manifest available to the authorized test account and
run the command from that account's existing login session.

```sh
export_manifest="$(cat "$handoff/export.json")"
"$probe" --verify-export "$export_manifest" < "$handoff/original"
"$probe" --import-export "$export_manifest" < "$handoff/original"
```

The importer identifies photos and supported video files before adding them
to the isolated System Photo Library. The Photos change request uses the
verified staged file directly. Import requires the existing add-only grant.
If a rebuild changes the application's signing requirement, authorize that
build once in the test account. Keep the authorized bundle in place between
runs.

The `objectId` in the export identifies the import job. The journal records
the digest and length that belong to it. An unchanged selection can produce
a different `uploadId` for the same object. If that object was
already imported, the CLI reports `IMPORTED` again without creating another
asset. An unresolved attempt blocks further submissions until the operator
reconciles the isolated library.

For acceptance, import a generated photo, run the same import again, and
confirm one matching asset in the isolated library. Export its unmodified
original and compare it byte for byte with `$handoff/original`. Record the
local Photos result separately from iCloud.com read-back.

## Test the probe's file and journal checks

The hostless tests verify the pinned input and journal without launching Photos
or the probe app. Run them from the repository root after generating the Xcode
project.

```bash
xcodebuild test -project apple/iCloudPhotosBackup.xcodeproj \
  -scheme PhotoImportProbeSupportTests -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO
```

From the build account, run the signed command-line smoke tests with
`probe` pointing to the built app's executable.

```bash
PHOTO_IMPORT_PROBE_BIN="$probe" node --test test/photo-import-probe.node-test.mjs
```

To test the handoff without opening Photos, build the PWA and set
`VAULT_RECEIVER_BIN` as in the receiver setup. The test sends the local
receiver's verified export to the signed probe's verifier.

```bash
PHOTO_IMPORT_PROBE_BIN="$probe" \
  node --test --test-name-pattern='signed Photos probe' test/local-upload.node-test.mjs
```

[accounts]: https://support.apple.com/en-gb/guide/mac-help/mchl3e281fc9/mac
[entitlement]: https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.personal-information.photos-library
[library]: https://support.apple.com/en-gb/104946
[launch-agent]: https://developer.apple.com/documentation/xpc
[privacy]: https://developer.apple.com/documentation/photokit/delivering-an-enhanced-privacy-experience-in-your-photos-app
[signing]: https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements
[sudoers]: https://manpages.debian.org/testing/sudo/sudoers.5.en.html
