# Mellon Chat v2 licensing and dependency provenance

This file is an engineering inventory, not legal advice. A release owner must
review the generated SBOM and all distributed notices for each candidate.

## First-party code

Mellon Chat's repository license continues to govern first-party v2 code. The
v2 packages are intentionally located in this repository and do not copy
legacy Matrix SDK implementation code.

## OpenAI Codex

The host integrates the official OpenAI Codex CLI app-server as an external,
locally executed program over its documented stdio protocol. The active pin is
`rust-v0.144.6`, source commit
`5d1fbf26c43abc65a203928b2e31561cb039e06d`, with exact archive, binary, and
generated-schema hashes recorded in `BASELINE.md` and machine-readable
metadata. The downloaded runtime is not committed.

Codex is Apache-2.0 licensed. The exact upstream `LICENSE` and `NOTICE` for the
pinned source are retained at `third_party/openai-codex/`. Generated JSON
Schema and TypeScript bindings are retained as compatibility inputs; the
Mellon host adapter is independently written. Distribution must include the
required Apache license/notice and an attribution/source record.

The proprietary ChatGPT remote-control service is not reused or represented as
self-hostable. Mellon does not copy its backend, relay, or cryptographic
protocol. `codex-universal` and the skills repository were research inputs only
and are not distributed unless a later dependency/SBOM proves otherwise.

## Package ecosystems

- Rust dependencies are exact-version pinned in `Cargo.toml`/`Cargo.lock` and
  must pass `cargo metadata`, audit/license review, and source checksum checks.
- Node's control plane deliberately uses only Node built-ins for the MVP; the
  exact Node runtime license and bundled components still belong in a binary
  distribution inventory.
- Flutter/Dart dependencies are locked in each `pubspec.lock`. Native plugin
  transitive licenses and platform notices must be collected from the resolved
  release build, not inferred from `pubspec.yaml` alone.
- Web release builds self-host the Apache-2.0 Roboto Regular font copied from
  the pinned Flutter 3.41.1 SDK artifact. Its exact license is distributed at
  `apps/mellon_v2_flutter/assets/fonts/Roboto_LICENSE.txt`; the font SHA-256 is
  `79e851404657dac2106b3d22ad256d47824a9a5765458edb72c9102a45816d95`.
- Apple/Android platform SDK artifacts, fonts, icons, and generated launch
  assets require their normal platform-distribution review.

## Release gate

For every candidate, generate a CycloneDX-compatible SBOM or equivalent from
resolved Cargo, Dart/Flutter, Node/runtime, native CocoaPods/Gradle, and shipped
binary inputs. Fail release on an unknown direct dependency, missing license,
checksum drift, disallowed license, unexpected Matrix package, or unreviewed
binary download. Store the SBOM, notices, source offers where required, and
tool output with the immutable build record.
