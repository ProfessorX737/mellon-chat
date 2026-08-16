---
{
  "schema_version": 1,
  "id": "architecture.matrix-free-v2",
  "title": "Matrix-free Mellon v2 boundary",
  "kind": "architecture-contract",
  "summary": "Owns the isolation, identity, transport, and execution-host constraints for the Matrix-free Mellon v2 implementation.",
  "match": {
    "phrases": [
      "build Matrix-free Mellon",
      "Codex app server relay",
      "future Mellon v2",
      "Gmail guest v2",
      "remove Matrix from Mellon",
      "secure v2.mellon.chat",
      "Cloudflare Access Mellon v2",
      "pair the v2 Codex host",
      "real AI instead of fixture response",
      "v2 project folders and chats",
      "v2 execution host project folder",
      "v2 optimistic chat message",
      "v2 composer model selector",
      "v2 attachment icon alignment",
      "v2 rename conversation",
      "v2 permanently delete conversation",
      "v2 Cupertino menu",
      "v2 add project folder",
      "hide v2 reasoning summary",
      "v2 page transition"
    ],
    "paths": [
      "apps/mellon_v2_flutter/integration_test/**",
      "apps/mellon_v2_flutter/lib/**",
      "apps/mellon_v2_flutter/test/**",
      "apps/mellon_v2_flutter/web/**",
      "apps/mellon_v2_flutter/analysis_options.yaml",
      "apps/mellon_v2_flutter/pubspec.yaml",
      "crates/mellon_host_agent/**",
      "crates/mellon_protocol/**",
      "deploy/mellon_v2/**",
      "docs/mellon_v2/**",
      "packages/mellon_protocol/schema/**",
      "packages/mellon_protocol/README.md",
      "packages/mellon_protocol_dart/**",
      "scripts/mellon_v2/**",
      "services/mellon_control_plane/**"
    ],
    "symbols": [
      "Codex app-server",
      "MELLON_V2_CLOUDFLARE_ACCESS_AUD"
    ]
  },
  "edges": {
    "requires": [
      "verification.web-e2e"
    ],
    "related": [
      "architecture.agent-projects",
      "operations.case-agent-models",
      "release.web-deployment"
    ]
  },
  "evidence": {
    "code": [
      "apps/mellon_v2_flutter/lib/**",
      "crates/mellon_host_agent/src/**",
      "services/mellon_control_plane/src/**"
    ],
    "tests": [
      "apps/mellon_v2_flutter/test/**",
      "crates/mellon_host_agent/tests/**",
      "services/mellon_control_plane/test/**"
    ],
    "docs": [
      "docs/mellon_v2/ARCHITECTURE.md",
      "docs/mellon_v2/THREAT_MODEL.md"
    ]
  },
  "audience": "repository-default",
  "volatility": "durable"
}
---

# Matrix-free Mellon v2 boundary

## Applicability

This contract applies to the isolated Matrix-free Mellon v2 implementation. It
does not authorize incremental rewrites of the current Matrix application or
reuse of its human-facing web target.

## Invariants

- Implement v2 as an isolated clean system with no Matrix dependencies or
  Matrix-shaped domain types.
- Leave the current application untouched until one fully verified cutover.
- Reuse a version-pinned open-source Codex app-server plus generated schema for
  the agent runtime.
- Keep the app-server host-local over stdio or a Unix socket behind an
  authenticated outbound Mellon host/relay.
- Do not expose its public WebSocket transport as the mobile protocol or to the
  internet.
- Protect the served test app with Cloudflare Access and validate the signed,
  audience-bound Access assertion again at the control plane. Exact-email
  allowlists and roles are server-owned; clients cannot select a synthetic
  identity or elevate themselves with query parameters.
- Gmail-only guests use Cloudflare One-time PIN without needing a Cloudflare
  account. Add each guest's exact address at both the Access edge and control
  plane; do not allow an entire consumer email domain.
- Execution hosts are account-bound through short-lived, single-use pairing
  codes. Persist only the resulting owner-only host credential, and keep Codex
  plus approved local paths on the host rather than in the browser.
- Served v2 bundles must not compile synthetic authentication. Retire legacy
  Flutter service workers and serve entry assets with `no-store`, because stale
  authentication UI is a security failure rather than a cosmetic cache issue.
- A v2 project is the folder and execution-context boundary. Each child chat is
  independently addressable at `/projects/:projectId/chats/:threadId`, keeps
  its own history, and can be created from its project in the sidebar.
- Project creation presents a compact chooser containing only project folders
  already approved by an execution host. It shows the number available and can
  refresh after host-side approval. The browser never browses or receives raw
  host paths. Each approved folder owns its execution host, so the client
  derives the host instead of asking the user to choose the same boundary
  twice; the control plane still validates and persists both opaque IDs.
- Conversation actions expose rename, archive, and an explicitly confirmed
  permanent delete from a compact Cupertino-style menu. Rename is a durable
  thread update. Permanent delete refuses an active turn, then cascades the
  authoritative history and encrypted media, emits a durable cross-device
  deletion event without retaining the thread foreign key, and queues typed
  host cleanup that survives the database cascade. The host removes the mapped
  Codex thread and its durable local mapping when it processes that command.
- Popup selection surfaces for conversation actions, model selection, and
  approved project folders use the shared compact Cupertino-style menu rather
  than Material popup or dropdown widgets.
- Chat routes change without page-slide animation. Plain Enter submits the
  composer, and a submitted user message appears optimistically before network
  acknowledgement. Reconcile it with the authoritative user item without a
  duplicate; retain and mark it when delivery fails.
- Model selection belongs in the composer toolbar rather than the conversation
  header. Attachment, model, interrupt, and send controls share a vertically
  centered toolbar so their icons do not sit against the bottom edge.
- Internal reasoning timeline items remain available to state reconciliation
  but are not rendered as user-facing messages or expandable summaries.
- Proprietary OpenAI clients and the secure relay are not reusable source.

## Safe change path

Keep v2 in its isolated app, control-plane, host-agent, deployment, state, port,
container, tunnel, and hostname boundary. Pin upstream Codex and schemas,
threat-model the relay, preserve rollback credentials/configuration outside the
served app, and leave `chat.mellon.chat` unchanged until a deliberate cutover.

## Verification

Prove the domain and dependency graph are Matrix-free, anonymous app requests
stop at Access, the control plane rejects missing/forged assertions, synthetic
sessions are revoked, host ownership is account-bound, and a pinned real Codex
response survives a host restart. Match the exact served build, browser state,
sanitized host logs, and privacy-safe evidence report, while independently
confirming the current app is unchanged.
