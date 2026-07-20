# Mellon Chat v2 implementation baseline

Captured before v2 implementation on 2026-07-20 (Australia/Sydney).

## Repository

- Source checkout: `/Users/xavier/mellon-chat`
- Starting branch: `codex/chatgpt-codex-parity`
- Starting commit: `06097562de6058456995859d57d51253eb1d9dba`
- Commit time/subject: `2026-07-19T01:11:59+10:00` — `Expose project chat menu semantics`
- Starting tree: clean
- Isolated branch: `codex/mellon-v2-mvp`
- Isolated worktree: `/private/tmp/mellon-chat-v2-mvp`
- Git: 2.50.1; Git LFS: 3.7.1

The original checkout and its running Matrix deployment were not changed.

## Build runtimes

- macOS 26.2 (25C56), Darwin 25.2.0, arm64
- Flutter 3.41.1, framework `582a0e7c5581dc0ca5f7bfd8662bb8db6f59d536`
- Flutter engine `3452d735bd38224ef2db85ca763d862d6326b17f`
- Dart 3.11.0; DevTools 2.54.1
- Rust/Cargo 1.93.0
- Node 22.22.0 / npm 10.9.4 (service target); Node 25.5.0 also installed
- Xcode 26.5 (17F42); iOS SDK/simulator 26.5; CocoaPods 1.16.2
- Android SDK 36; ADB 37.0.0; emulator 36.6.11; Java 17.0.18
- Docker 29.4.0; OrbStack 2.1.1
- Chrome 150.0.7871.125; Playwright Chromium 149.0.7827.55
- FFmpeg/ffprobe 8.0.1

The repo-local Flutter launcher rewrites an engine stamp on the external SSD;
sandboxed Flutter invocations require explicit permission. Internal storage had
only about 9.1 GiB free, so multi-platform build output must be kept on the
external SSD or tightly cleaned after each generated build.

## Codex pins

The machine initially exposed an app-bundled `codex-cli 0.144.0-alpha.4`:

- Source commit `049586f41571e74b44c841868bca3a2233214a71`
- Local executable SHA-256 `69c5b16c3e2b0373ed97f3142bfc78c7d27b7b4e0209c2d1c1f528b03181c326`

The v2 host pins the current stable official release instead:

- Codex `0.144.6` / tag `rust-v0.144.6`
- Source commit `5d1fbf26c43abc65a203928b2e31561cb039e06d`
- Official aarch64 macOS archive SHA-256
  `023590f828bc9507ac61132ee35e74d3c5d33fb5ba3e1ca4fc2e013a2f71a3d7`
- Verified extracted executable SHA-256
  `80a3933d11a9d13ef806aa24f7bb8afc9169cfe4e9b09d6da6a92922cbde9cff`

The exact stable and experimental app-server JSON Schemas and TypeScript
bindings are committed under
`packages/mellon_protocol/generated/codex/0.144.6/` with checksums in
`metadata.json`. The installed alpha schema snapshot is retained only as a
development comparison and is not the active host contract.

## Services observed before isolation

- Legacy Mellon/Matrix web: `127.0.0.1:8081`, nginx 1.31.0
- Legacy debug receiver: `127.0.0.1:8092`
- Local Matrix fixture: `*:6167`
- Verification report server: `127.0.0.1:8766`
- Existing unrelated isolated web run: `127.0.0.1:64990`
- OpenClaw gateway: `127.0.0.1:18789` / `18792`, version 2026.2.3
- Cloudflared 2026.7.1

V2 uses distinct ports, data roots, container names, browser profiles, bundle
identifiers, and application identifiers. None of the above is a v2 dependency.

