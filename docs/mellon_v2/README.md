# Mellon Chat v2

This directory is the design and evidence index for the isolated Matrix-free
MVP.

- `THREAT_MODEL.md` — trust boundaries, adversaries, controls, and security
  blockers.
- `ARCHITECTURE.md` — components, domain model, transport, Codex boundary, and
  persistence.
- `PROTOCOL.md` — version 1.0 HTTP/event/host/approval/media semantics.
- `AUTH_AND_DEVICES.md` — OAuth/OIDC, device, role, revocation, host enrollment,
  and approval identity.
- `CODEX_REUSE.md` — official research, exact pins, reused components, and
  rejected remote-control assumptions.
- `BASELINE.md` — immutable toolchain, source, service, and checksum record.
- `OPERATIONS.md` — configuration, health, privacy, backup, and incidents.
- `DEPLOYMENT_ROLLBACK.md` — isolated rollout, stop conditions, rollback, and
  no-migration policy.
- `LICENSING.md` — attribution, provenance, and SBOM requirements.
- `CUTOVER_ASSESSMENT.md` — current go/no-go decision and remaining gates.
- `VERIFICATION_PLAN.md` — layered gates, product-journey assertions, and fault
  injection matrix.

Machine-readable contracts live under `packages/mellon_protocol`; runtime code
is isolated under `apps/mellon_v2_flutter`, `services/mellon_control_plane`, and
`crates/mellon_host_agent`.
