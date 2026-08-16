---
{
  "schema_version": 1,
  "id": "build.flutter-toolchain",
  "title": "Repository Flutter toolchain",
  "kind": "build-contract",
  "summary": "Owns the repository-local FVM Flutter selection and platform build prerequisites.",
  "match": {
    "phrases": [
      "build Mellon Chat",
      "Flutter SDK is missing",
      "run flutter analyze",
      "use FVM Flutter"
    ],
    "paths": [
      ".fvmrc",
      ".github/workflows/versions.env",
      "pubspec.yaml"
    ],
    "symbols": [
      "FLUTTER_VERSION"
    ]
  },
  "edges": {
    "related": [
      "development.flutter-conventions",
      "release.android-play",
      "release.ios-testflight",
      "release.macos-app-store",
      "release.web-deployment"
    ]
  },
  "evidence": {
    "code": [
      ".fvmrc",
      "pubspec.yaml"
    ],
    "tests": [],
    "docs": [
      ".github/workflows/versions.env"
    ]
  },
  "audience": "repository-default",
  "volatility": "operational"
}
---

# Repository Flutter toolchain

## Applicability

Use this contract before Flutter builds, analysis, tests, or releases.

## Local invariant

Prefer the repository-local SDK:

```sh
export PATH="$PWD/.fvm/flutter_sdk/bin:$PATH"
flutter --version
```

`.fvm/flutter_sdk` resolves to `/Users/xavier/fvm/versions/3.41.1`.
`/Users/xavier/fvm` is a symlink to the external SSD at
`/Volumes/MacMiniSSD - Data/OffloadedFromInternal/xavier/home/fvm`; the SSD must
be mounted for local builds.

## CI scope

`.fvmrc` and the Mellon-specific Cloudflare workflow use Flutter 3.41.1, while
the inherited `.github/workflows/versions.env` currently pins a different
Flutter version for several upstream workflows. This is a known scoped
difference, not permission to silently align CI during unrelated work.

## Safe change path

Check the active SDK before diagnosing package, analyzer, platform, or generated
code failures. Keep build coordination serialized when commands share
`.dart_tool` or generated platform outputs.

## Verification

Report the exact Flutter/Dart versions used and run the focused build, analysis,
or tests required by the selected surface.
