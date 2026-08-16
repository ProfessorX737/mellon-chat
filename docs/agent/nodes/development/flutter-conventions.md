---
{
  "schema_version": 1,
  "id": "development.flutter-conventions",
  "title": "Flutter code conventions",
  "kind": "development-contract",
  "summary": "Routes Flutter structure, controller/view separation, formatting, and analysis work to the repository's contribution rules.",
  "match": {
    "phrases": [
      "add a Flutter page",
      "change Flutter UI",
      "format Dart code",
      "refactor controller and view"
    ],
    "paths": [
      "CONTRIBUTING.md",
      "analysis_options.yaml"
    ],
    "symbols": [
      "StatefulWidget",
      "StatelessWidget"
    ]
  },
  "edges": {
    "related": [
      "build.flutter-toolchain",
      "policy.context-graph"
    ]
  },
  "evidence": {
    "code": [
      "lib/main.dart",
      "lib/pages/**",
      "lib/widgets/**"
    ],
    "tests": [
      "test/**"
    ],
    "docs": [
      "CONTRIBUTING.md",
      "analysis_options.yaml"
    ]
  },
  "audience": "repository-default",
  "volatility": "durable"
}
---

# Flutter code conventions

## Applicability

Use this contract for Dart/Flutter implementation, especially pages, views,
controllers, widgets, helpers, formatting, imports, and static analysis.

## Canonical source

[`CONTRIBUTING.md`](../../../../CONTRIBUTING.md) remains the authoritative
code-style document; do not copy its full directory map or examples into the
agent graph. Preserve its controller/view separation, lower-snake-case file
names, `View`/`Controller` suffixes, simple maintainable changes, and the
requirement that nontrivial view logic live outside stateless views.

## Safe change path

Follow the patterns already used by the nearest feature before applying the
older fork-wide examples literally. Keep actions on controller types, document
public/non-obvious actions where established, and place broadly reusable logic
under the existing utility/domain surface rather than growing view builds.

## Pitfalls

The contribution guide still carries upstream FluffyChat naming and some older
command wording. Current repository code and `analysis_options.yaml` win when
they demonstrate a newer enforced convention; preserve and report a real
contradiction instead of silently rewriting the guide.

## Verification

Run targeted Dart formatting, focused tests, import sorting when imports
changed, and proportionate `flutter analyze` using the repository-local Flutter
toolchain.
