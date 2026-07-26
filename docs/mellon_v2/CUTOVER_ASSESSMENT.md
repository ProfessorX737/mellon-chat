# Mellon Chat v2 cutover assessment

Decision as of 2026-07-20: **NO-GO for production cutover; GO for isolated MVP
verification with synthetic data.**

This decision is deliberately separate from implementation completeness. A
working fixture-backed client/control-plane/host/Codex path can prove the
product and failure semantics without claiming that local test identity,
loopback HTTP, an environment-held encryption key, or a bearer-paired host is a
production security control.

## Evidence required to update the decision

| Gate | MVP target | Production acceptance |
| --- | --- | --- |
| Matrix independence | static source/resolved-dependency gate passes | same gate on signed release inputs |
| Identity/devices | OAuth/PKCE and role/revocation adversarial fixtures | audited external OIDC on native/web; refresh, logout, downgrade, recovery drills |
| Transport/host | unique loopback endpoints; outbound-only host | TLS 1.3 edge, mTLS-equivalent host identity, rotation and revocation |
| Content protection | AES-GCM at rest and private authorization | KMS/HSM key lifecycle, encrypted backup restore, decided/reviewed relay trust model |
| Codex integration | exact pinned local app-server and schema hashes | signed/provenanced binary policy, compatibility/recovery soak, upstream security review |
| Conversation correctness | independent thread mapping, idempotency, replay, terminal states, authenticated snapshot drill | multi-device/host concurrency, non-rollback recovery epoch, retention, production restore, capacity and chaos soak |
| Approvals | canonical digest, expiry, role, replay tests | high-impact policy/re-auth, audit export, incident drill |
| Media/push | bounded private media/ranges; generic push outbox | malware/content pipeline, provider credentials, token rotation, privacy review |
| Clients | real release web + iOS Simulator + Android Emulator | signed physical-device accessibility/performance/security testing |
| Operations | restart/fault tests, rollback rehearsal, isolated backup/restore drill | monitored canary, encrypted-backup RTO/RPO, on-call and incident runbooks |

## Explicit blockers

1. The MVP control plane is in the live content trust base. If the product
   requires a content-blind relay, adopt and independently review a maintained
   interoperable device-to-host encryption protocol; do not design ad hoc
   cryptography.
2. The control plane now verifies signed nonce-bound OIDC identities and exact
   verified-email admission, but external identity and browser cookie/CSRF
   integration are not accepted until tested against the chosen provider.
3. Host bearer enrollment is an MVP mechanism, not the required
   certificate-/OS-bound production identity.
4. Environment-held envelope keys are not a KMS rotation and recovery system.
5. APNs/FCM delivery, store signing, physical-device testing, production
   observability, capacity, independently encrypted backup retention/RTO/RPO,
   and security review remain outside the isolated build.
6. There is intentionally no legacy history migration or production routing
   plan in this branch.
7. The isolated restore is authenticated but not fresh: production needs an
   external recovery epoch/revocation watermark, forced cursor reset, and
   credential rotation so post-backup state cannot be silently resurrected or
   skipped.

The legacy application remains unchanged and available. Any later cutover
requires an updated signed assessment tied to exact build identifiers and a
separate authorization from the service owner.
