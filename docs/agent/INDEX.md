<!-- GENERATED FILE: DO NOT EDIT. Run `node scripts/agent_context.mjs index`. -->

# Agent context index

Retrieve the minimum task context with:

```sh
node scripts/agent_context.mjs pack --query "<surface>" --query "<operation or domain>" --path <likely/file>
```

Audience policy: `docs/agent/audience-policy.json`. Generated metadata audience: `repository-default`.

## Nodes

| ID | Kind | Audience | Summary | Source |
| --- | --- | --- | --- | --- |
| `ai.model-switching` | surface-contract | `repository-default` | Owns model catalogue/current-model state, acknowledgement-gated switching, and per-conversation cache boundaries. | [source](../../docs/agent/nodes/ai/model-switching.md) |
| `architecture.agent-projects` | architecture-contract | `repository-default` | Owns the current Matrix space plus independent encrypted room model for new agent chats. | [source](../../docs/agent/nodes/architecture/agent-projects.md) |
| `architecture.ai-streaming` | protocol-contract | `repository-default` | Owns AI stream metadata, visible response snapshot selection, tool lifecycle, and independent-room compatibility. | [source](../../docs/agent/nodes/architecture/ai-streaming.md) |
| `architecture.legacy-subchats` | compatibility-contract | `repository-default` | Owns read-compatible legacy agent subchats, their local index, archive state, and explicit loading boundary. | [source](../../docs/agent/nodes/architecture/legacy-subchats.md) |
| `architecture.matrix-free-v2` | architecture-contract | `repository-default` | Owns the isolation, identity, transport, and execution-host constraints for the Matrix-free Mellon v2 implementation. | [source](../../docs/agent/nodes/architecture/matrix-free-v2.md) |
| `build.flutter-toolchain` | build-contract | `repository-default` | Owns the repository-local FVM Flutter selection and platform build prerequisites. | [source](../../docs/agent/nodes/build/flutter-toolchain.md) |
| `development.flutter-conventions` | development-contract | `repository-default` | Routes Flutter structure, controller/view separation, formatting, and analysis work to the repository's contribution rules. | [source](../../docs/agent/nodes/development/flutter-conventions.md) |
| `observability.debug-logs` | observability-contract | `repository-default` | Owns Mellon Chat's non-blocking, privacy-safe browser diagnostics and local-only log-reading boundary. | [source](../../docs/agent/nodes/observability/debug-logs.md) |
| `operations.case-agent-models` | operations-contract | `repository-default` | Owns safe, complete configuration upgrades and non-mutating verification for the OpenClaw CASE runtime. | [source](../../docs/agent/nodes/operations/case-agent-models.md) |
| `performance.timeline-pagination` | performance-contract | `repository-default` | Owns bounded encrypted-history loading, single-flight requests, and trustworthy Android hang diagnostics. | [source](../../docs/agent/nodes/performance/timeline-pagination.md) |
| `policy.context-graph` | policy-contract | `repository-default` | Owns how durable agent guidance is retrieved, changed, indexed, and impact-reviewed. | [source](../../docs/agent/nodes/policy/context-graph.md) |
| `policy.git-workflow` | policy-contract | `repository-default` | Owns the default requirement to perform Mellon Chat work directly in the primary checkout on main. | [source](../../docs/agent/nodes/policy/git-workflow.md) |
| `release.android-play` | release-contract | `repository-default` | Owns Android SDK prerequisites, signed app-bundle identity, Play internal testing, and device opt-in verification. | [source](../../docs/agent/nodes/release/android-play.md) |
| `release.ios-testflight` | release-contract | `repository-default` | Owns iOS build-number safety, IPA identity, Transporter delivery, and TestFlight group verification. | [source](../../docs/agent/nodes/release/ios-testflight.md) |
| `release.macos-app-store` | release-contract | `repository-default` | Owns local macOS app builds and the signed archive/export path used for Transporter packages. | [source](../../docs/agent/nodes/release/macos-app-store.md) |
| `release.web-deployment` | release-contract | `repository-default` | Owns the release-style Mellon Chat web target, deployment boundary, and served-build identity checks. | [source](../../docs/agent/nodes/release/web-deployment.md) |
| `verification.matrix-device-safety` | verification-contract | `repository-default` | Owns safe handling of Matrix device verification warnings, local login, and Keychain-backed test credentials. | [source](../../docs/agent/nodes/verification/matrix-device-safety.md) |
| `verification.mobile-e2e` | verification-contract | `repository-default` | Owns authenticated iOS/Android probes, reliable send assertions, and privacy-safe mobile evidence. | [source](../../docs/agent/nodes/verification/mobile-e2e.md) |
| `verification.web-e2e` | verification-contract | `repository-default` | Owns the autonomous real-browser verification gate and privacy-safe evidence handoff for Mellon Chat web changes. | [source](../../docs/agent/nodes/verification/web-e2e.md) |

## Project skills

| ID | Audience | Description | Source |
| --- | --- | --- | --- |
| `skill:context-maintenance` | `repository-default` | Retrieve, add, update, validate, or consolidate this repository's context graph. | [source](../../.agents/skills/context-maintenance/SKILL.md) |
| `skill:flutter-web-e2e-report` | `repository-default` | Build, serve, exercise, and verify Mellon Chat's Flutter web application in a real browser, then publish one privacy-safe evidence report with exact build identifiers, assertions, logs, screenshots, and an H.264 video when safe. Use when asked to implement or verify a Flutter web change, diagnose a Mellon Chat browser issue, test the running app, prove a fix, record a working demo, or publish an E2E verification report. | [source](../../.agents/skills/flutter-web-e2e-report/SKILL.md) |
| `skill:mellon-release` | `repository-default` | Build, package, upload, and verify Mellon Chat web, iOS, Android, or macOS releases. Use for release artifacts, TestFlight, Play internal testing, Transporter, or the real web deployment. | [source](../../.agents/skills/mellon-release/SKILL.md) |
