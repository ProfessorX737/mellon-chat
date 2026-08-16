---
{
  "schema_version": 1,
  "id": "release.macos-app-store",
  "title": "macOS App Store release",
  "kind": "release-contract",
  "summary": "Owns local macOS app builds and the signed archive/export path used for Transporter packages.",
  "match": {
    "phrases": [
      "build Mellon Chat for Mac",
      "create macOS pkg",
      "release macOS app",
      "upload Mac app with Transporter"
    ],
    "paths": [
      "macos/**",
      "scripts/build-macos.sh"
    ],
    "symbols": [
      "DEVELOPMENT_TEAM",
      "Mellon Chat.pkg"
    ]
  },
  "edges": {
    "requires": [
      "build.flutter-toolchain",
      "skill:mellon-release"
    ],
    "related": [
      "release.ios-testflight"
    ]
  },
  "evidence": {
    "code": [
      "macos/Runner.xcodeproj/project.pbxproj",
      "scripts/build-macos.sh"
    ],
    "tests": [],
    "docs": []
  },
  "audience": "repository-default",
  "volatility": "operational"
}
---

# macOS App Store release

## Applicability

Use this contract for the local macOS `.app`, an Xcode archive/export, a signed
`.pkg`, or Transporter delivery.

## Invariants

- `scripts/build-macos.sh` is a legacy helper and still prints the old
  `FluffyChat.app` name.
- A local release app and an App Store Connect package are different outputs.
- The App Store package uses an Xcode archive/export with automatic signing.
  Forcing `CODE_SIGN_IDENTITY=Apple Distribution` previously caused CocoaPods
  signing conflicts.
- Opening Transporter is not authority to click Deliver; delivery requires user
  confirmation.

## Safe change path and verification

Use the `mellon-release` skill for the exact Flutter build, Xcode archive,
export-plist, package path, Transporter, and generated-cleanup procedures.
Inspect the archive/package identity before delivery.
