---
{
  "schema_version": 1,
  "id": "release.ios-testflight",
  "title": "iOS TestFlight release",
  "kind": "release-contract",
  "summary": "Owns iOS build-number safety, IPA identity, Transporter delivery, and TestFlight group verification.",
  "match": {
    "phrases": [
      "build iOS IPA",
      "publish TestFlight",
      "release Mellon Chat for iPhone",
      "upload to App Store Connect"
    ],
    "paths": [
      "ios/**",
      "scripts/build-ios.sh",
      "scripts/release-ios-testflight.sh"
    ],
    "symbols": [
      "CFBundleShortVersionString",
      "CFBundleVersion"
    ]
  },
  "edges": {
    "requires": [
      "build.flutter-toolchain",
      "skill:mellon-release"
    ],
    "related": [
      "release.macos-app-store"
    ]
  },
  "evidence": {
    "code": [
      "ios/Runner.xcodeproj/project.pbxproj",
      "scripts/build-ios.sh",
      "scripts/release-ios-testflight.sh"
    ],
    "tests": [],
    "docs": [
      "ios/fastlane/README.md"
    ]
  },
  "audience": "repository-default",
  "volatility": "operational"
}
---

# iOS TestFlight release

## Applicability

Use this contract for an iOS archive, IPA, Transporter upload, TestFlight group
assignment, or external-testing submission.

## Invariants

- Never reuse an App Store Connect build number. Build `0.1.0 (3554)` was
  assigned to Company and External groups on July 14, 2026; confirm current App
  Store Connect state and use a higher value.
- Verify the exported IPA's `CFBundleShortVersionString` and `CFBundleVersion`.
  A prior Flutter IPA build accepted a requested number but exported
  `CFBundleVersion=1`, so command success is not proof of artifact identity.
- Prefer Transporter to the mutating Fastlane helper unless the user explicitly
  requests Fastlane authentication.
- Upload/delivery and external TestFlight submission cross approval boundaries.
- `Ready to Submit` is not external testing. Completion requires the intended
  build to say `Testing` and show both Company and External groups when an
  external release was requested.

## Safe change path and verification

Use the `mellon-release` skill for exact build/export/upload procedures and the
known `contenteditable` App Store Connect dialog behavior. Reopen the builds
list after submission and independently verify the final state.
