---
{
  "schema_version": 1,
  "id": "release.android-play",
  "title": "Android Play release",
  "kind": "release-contract",
  "summary": "Owns Android SDK prerequisites, signed app-bundle identity, Play internal testing, and device opt-in verification.",
  "match": {
    "phrases": [
      "build Android app bundle",
      "publish Play internal testing",
      "release Mellon Chat for Android",
      "upload AAB"
    ],
    "paths": [
      "android/**",
      "scripts/prepare-android-release.sh"
    ],
    "symbols": [
      "ANDROID_SDK_ROOT",
      "JAVA_HOME"
    ]
  },
  "edges": {
    "requires": [
      "build.flutter-toolchain",
      "skill:mellon-release"
    ],
    "related": [
      "verification.mobile-e2e"
    ]
  },
  "evidence": {
    "code": [
      "android/app/build.gradle.kts",
      "scripts/prepare-android-release.sh"
    ],
    "tests": [
      "integration_test/openclaw_mobile_smoke_test.dart"
    ],
    "docs": [
      "android/fastlane/README.md"
    ]
  },
  "audience": "repository-default",
  "volatility": "operational"
}
---

# Android Play release

## Applicability

Use this contract for Android toolchain setup, signed AAB builds, Play Console
internal testing, or installing the internal build on a device.

## Invariants

- Use Java 17 and the local Android SDK with the repository-local Flutter.
- Pass `--build-name` and `--build-number` explicitly; do not mutate
  `pubspec.yaml` merely to release.
- Google Play consumed/published version codes through `3554` by July 14, 2026.
  Confirm Play Console state and use a higher code.
- `android/key.properties` stays untracked and the release keystore remains at
  `android/app/mellon-release.keystore`. Never expose their contents.
- The mutating Fastlane preparation path is not the default local release path.
- `Save and publish` requires user confirmation.
- A Play Console release alone is insufficient. Verify `Available to internal
  testers`, tester-account eligibility, opt-in, and the Play Store
  Update/Install path.

## Safe change path and verification

Use the `mellon-release` skill for exact SDK, build, Console, opt-in, and remote
self-delivery procedures. Verify the signed artifact and final track/device
state independently.
