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
   "$VAULT_RECEIVER_BIN" export "$upload_id" "$probe_output_dir/recovered-probe.png"
   cmp test/fixtures/photo-import-probe.png "$probe_output_dir/recovered-probe.png"
   shasum -a 256 "$probe_output_dir/recovered-probe.png"
   ```

   The file is exactly 475 bytes and has SHA-256
   `d5a71e8d89040b8861be4ccb7e224beaafbc691a8b0920176a39018dd471d70f`.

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

## Test the probe's file and journal checks

The hostless tests verify the pinned input and journal without launching Photos
or the probe app. Run them from the repository root after generating the Xcode
project.

```bash
xcodebuild test -project apple/iCloudPhotosBackup.xcodeproj \
  -scheme PhotoImportProbeSupportTests -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO
```

[accounts]: https://support.apple.com/en-gb/guide/mac-help/mchl3e281fc9/mac
[entitlement]: https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.personal-information.photos-library
[library]: https://support.apple.com/en-gb/104946
[privacy]: https://developer.apple.com/documentation/photokit/delivering-an-enhanced-privacy-experience-in-your-photos-app
