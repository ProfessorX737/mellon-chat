---
name: mellon-release
description: Build, package, upload, and verify Mellon Chat web, iOS, Android, or macOS releases. Use for release artifacts, TestFlight, Play internal testing, Transporter, or the real web deployment.
---

# Mellon release

Build the requested platform with the repository-local toolchain, verify the
artifact before upload, respect approval boundaries, and independently confirm
the final deployment/store state.

## Prepare

1. Run `git status --short`; preserve unrelated work.
2. Retrieve path-aware release context and read all selected nodes:

   ```sh
   node scripts/agent_context.mjs pack \
     --query "<platform build release operation>" \
     --path <likely/release/file>
   ```

3. Use the repo-local Flutter:

   ```sh
   export PATH="$PWD/.fvm/flutter_sdk/bin:$PATH"
   flutter --version
   ```

4. Confirm the external SSD-backed SDK is available, free space is sufficient,
   and no sibling build is using shared `.dart_tool` or output directories.
5. Query App Store Connect or Play Console before assigning a store build
   number. Never reuse one. Builds through `3554` were already consumed by both
   stores as of July 2026.

## Web

For isolated browser iteration, use the `flutter-web-e2e-report` skill. Do not
replace the human-facing target during the inner loop.

After the isolated gate passes and the user wants the real target updated:

```sh
./deploy/redeploy-web.sh
curl -fsSI http://127.0.0.1:8081/
curl -fsS http://127.0.0.1:8081/config.json
```

Then inspect `https://chat.mellon.chat/mellon-build.json`, render the public URL
in a browser, and match its `build_id` and `git_sha` to
`mellon.startup.app_build`. The manifest `app_version` comes from
`pubspec.yaml`, not a store build number.

## iOS and TestFlight

The legacy `scripts/build-ios.sh` ends with
`flutter build ipa --release`. `scripts/release-ios-testflight.sh` mutates
dependencies/pods and invokes Fastlane; prefer Transporter unless Fastlane
authentication was explicitly requested.

Known-good manual build:

```sh
export PATH="$PWD/.fvm/flutter_sdk/bin:$PATH"
flutter clean
flutter pub get
flutter build ipa --release --build-name=0.1.0 --build-number=<next_build_number>
```

Expected output:

```text
build/ios/ipa/Mellon Chat.ipa
```

Before Transporter, inspect the IPA `Info.plist` and require the intended
`CFBundleShortVersionString` and `CFBundleVersion`. If Flutter does not embed
the requested version, use a corrected Xcode archive/export with
`CURRENT_PROJECT_VERSION=<next_build_number>` and
`MARKETING_VERSION=0.1.0`; never upload a mismatched artifact.

Opening the IPA in Transporter is allowed when requested. Delivering it is an
upload boundary and requires the user's confirmation.

After processing:

1. Open App Store Connect > TestFlight > iOS.
2. Confirm the intended version/build.
3. For external testing, add the External group, provide **What to Test**, keep
   automatic notification enabled unless asked otherwise, and submit only
   within the user's release request/approval.
4. Reopen the builds list and require `Testing` plus both Company and External
   groups. `Ready to Submit` is not external testing.

In the final **What to Test** dialog, target the dialog's visible
`[contenteditable=true]`; the apparent background textarea does not enable
submission.

## Android and Play internal testing

Configure the local Android SDK and Java 17:

```sh
export PATH="$PWD/.fvm/flutter_sdk/bin:$HOME/Library/Android/sdk/cmdline-tools/latest/bin:$PATH"
export ANDROID_HOME="$HOME/Library/Android/sdk"
export ANDROID_SDK_ROOT="$HOME/Library/Android/sdk"
export JAVA_HOME="/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home"
flutter doctor -v
```

The last healthy setup used Android SDK 36, Java 17, accepted licenses,
platform/build-tools 36, platforms 35/34/33/31, build-tools 35, NDK
28.2.13676358 and 27.0.12077973, and CMake 3.22.1. If a required package is
missing, install exactly that package with:

```sh
sdkmanager --sdk_root="$HOME/Library/Android/sdk" <package>
flutter doctor -v
```

Build the signed bundle without mutating `pubspec.yaml`:

```sh
flutter build appbundle --release --target-platform android-arm,android-arm64 \
  --build-name=2.4.0 --build-number=<next_build_number>
```

Expected output:

```text
build/app/outputs/bundle/release/app-release.aab
```

Keep `android/key.properties` untracked and do not print it or the keystore.
The keystore path is `android/app/mellon-release.keystore`. Do not use
`scripts/prepare-android-release.sh` by default: it installs/runs Fastlane,
mutates `pubspec.yaml`, and depends on local Play credentials.

Use the Chrome profile with existing Play Console access and open:

```text
https://play.google.com/console/u/0/developers/8695014147651820678/app/4974249455423960822/app-dashboard
```

Go to Test and release > Testing > Internal testing, create a release, upload
the AAB, continue to Preview and confirm. `Save and publish` is a publication
boundary: click it only after user confirmation.

After publishing:

1. Require `Available to internal testers`.
2. In Testers, verify the Android device's selected Google account is eligible.
3. Open the exact opt-in page:

   ```text
   https://play.google.com/apps/internaltest/4699562639328216790
   ```

4. Opt in, open the Play Store listing, and tap Update or Install.

If Xavier is remote and asks for the link, send that exact opt-in URL to his own
inbox using Gmail self-delivery (`to: me`).

## macOS and Transporter

For a local release app:

```sh
export PATH="$PWD/.fvm/flutter_sdk/bin:$PATH"
flutter build macos --release --build-name=0.1.0 --build-number=<next_build_number>
```

Output:

```text
build/macos/Build/Products/Release/Mellon Chat.app
```

For an App Store Connect package, use automatic signing. Do not force
`CODE_SIGN_IDENTITY=Apple Distribution`.

```sh
export PATH="$PWD/.fvm/flutter_sdk/bin:$PATH"
rm -rf build/macos/archive build/macos/export

xcodebuild \
  -workspace macos/Runner.xcworkspace \
  -scheme Runner \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$PWD/build/macos/archive/Runner.xcarchive" \
  archive \
  -allowProvisioningUpdates \
  DEVELOPMENT_TEAM=2C95M5M4MV \
  FLUTTER_BUILD_NAME=0.1.0 \
  FLUTTER_BUILD_NUMBER=<next_build_number>
```

Create `/tmp/mellon-macos-export.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>app-store-connect</string>
  <key>destination</key>
  <string>export</string>
  <key>teamID</key>
  <string>2C95M5M4MV</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>stripSwiftSymbols</key>
  <true/>
  <key>uploadSymbols</key>
  <true/>
</dict>
</plist>
```

Export:

```sh
xcodebuild \
  -exportArchive \
  -archivePath "$PWD/build/macos/archive/Runner.xcarchive" \
  -exportPath "$PWD/build/macos/export" \
  -exportOptionsPlist /tmp/mellon-macos-export.plist \
  -allowProvisioningUpdates
```

Expected package:

```text
build/macos/export/Mellon Chat.pkg
```

Open it in Transporter:

```sh
open -a Transporter "build/macos/export/Mellon Chat.pkg"
```

Do not click Deliver until the user confirms the upload.

## Generated cleanup

Inspect sizes first. After a release, these generated paths can be removed when
they are not needed by another build:

```sh
rm -rf .dart_tool build/macos/archive build/web build/native_assets
```

Keep `build/macos/export/Mellon Chat.pkg` while it still needs upload. Simulator
caches can refill during Apple builds; ask before deleting or moving anything
non-generated.

## Finish

Verify artifact identity, final deployment/store state, tester/device path when
applicable, and proportionate E2E evidence. Run explicit-path context impact for
changed release scripts or guidance and report every approval boundary,
validation result, and remaining uncertainty.
