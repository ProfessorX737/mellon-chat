# Mellon Chat v2 operations runbook

This runbook describes the isolated MVP. It does not authorize production
traffic, a legacy cutover, or a store upload.

## Service inventory

| Component | Runtime | Network posture | Durable state |
| --- | --- | --- | --- |
| Flutter client | Flutter 3.41.1 / Dart 3.11 | HTTPS client only | device secure storage and replay cursor |
| Control plane | Node 22+ | loopback for E2E; TLS edge in production | SQLite WAL, encrypted media, event/command outboxes |
| Host agent | Rust 1.93 | outbound HTTPS only | owner-only mapping/idempotency store |
| Codex app-server | pinned 0.144.6 | local stdio only | Codex-owned thread state on the host |

Use unique v2 ports, names, directories, browser profiles, application IDs, and
report run IDs. Never invoke the legacy `deploy/redeploy-web.sh` for a v2 test.

## Configuration

Secrets are injected by the service manager or an approved secret store. Do not
commit `.env` files. At minimum, production needs a 32-byte master key, a
separate token pepper, external OIDC endpoints/client/redirect allowlist, TLS
edge configuration, durable database/media paths, and host identity material.

`MELLON_V2_TEST_MODE=1` is permitted only on loopback with synthetic data. The
service must fail to start when production OIDC configuration, encryption keys,
or redirect allowlists are incomplete. Log effective non-secret settings at
startup: build, protocol/Codex version, bind class, database mode, media limits,
and test-mode boolean.

## Start and health sequence

1. Verify exact source commit, protocol schema checksums, pinned Codex binary
   checksum, lockfiles, architecture gate, and SBOM.
2. Verify owner-only permissions for data, mapping, media, and log directories.
3. Start the control plane and require database migration/WAL checks before it
   becomes ready. Startup media reconciliation runs under the SQLite write lock:
   abandoned staging/unreferenced objects are removed, and a missing or
   non-regular committed object fails startup rather than serving a broken
   manifest.
4. Start the outbound host agent. It verifies the pinned Codex executable,
   starts app-server over local JSONL stdio, initializes once, and heartbeats.
5. Verify an authorized client can read a snapshot and replay from a stored
   cursor. Do not use a turn as a liveness probe.

Readiness means storage is writable, encryption self-check passes, migrations
are complete, and the event/command queues can transact. Liveness means the
event loop is responsive. Host availability is separate and must be displayed
as offline rather than hiding control-plane readiness.

## Observability and privacy

Allowlisted structured fields are build/protocol/Codex versions, request and
resource correlation IDs, hashed user/device identifiers, event sequence,
queue latency, terminal status, retry count, and error category. Never log
prompts, model output, bearer values, OAuth codes/verifiers, cookies, raw paths,
filenames, environment values, approval arguments, diffs, media, or upstream
error bodies.

Alert on authentication/authorization denials above baseline, refresh replay,
pairing failures, approval digest mismatches, event gaps, host heartbeat age,
commands exceeding retry/age bounds, turns without a terminal event, storage
growth, encryption/decryption errors, and provider/push failures. Logs are
local/private by default; only synthetic, independently scanned evidence may be
published.

## Backup and restore

For the MVP, quiesce writes or use SQLite's online backup API so the database,
WAL, encrypted media manifests, and encryption-key version inventory are one
consistent recovery point. Backups are encrypted independently and access is
audited. Host mappings are backed up separately on the host; Codex thread state
remains host-local.

A production release requires a restore drill into an isolated account. Verify
schema integrity, media hashes/ranges, event cursor continuity, revoked
credentials, pending approval expiry, host-command deduplication, and terminal
turn reconciliation. Never restore active refresh or pairing secrets into a
shared test environment.

## Incident actions

- **Suspected device theft:** revoke the device and refresh family, remove push
  tokens, resolve its pending approvals as invalid, and audit recent actions.
- **Host compromise:** revoke host credentials, stop dispatch, expire pending
  approvals, quarantine the workspace, rotate local Codex/upstream credentials,
  and enroll a clean host. Do not migrate mappings blindly.
- **Control-plane compromise:** remove traffic, revoke device/host credentials,
  rotate master/token/TLS/OIDC secrets, preserve forensic copies, and assume
  active plaintext was exposed because the relay is in the content trust base.
- **Event or command backlog:** stop accepting new turns before dropping data;
  drain/reconcile from durable cursors and idempotency records.
- **Pending artifact backlog:** stop accepting new turns when the bounded host
  queue fills; preserve `<state>/pending-artifacts`, restore control-plane
  connectivity, and let the stable-key replay drain it. Never delete queue
  files without matching completion tombstones and database receipts.
- **Stuck turn:** query the local mapping/app-server state, emit one explicit
  `failed` or `interrupted` terminal event when execution cannot continue, and
  retain correlation data for audit. Never clear the spinner only in UI state.
- **Database corruption/full disk:** fail readiness and writes, retain the
  current files, restore into a new directory, verify hashes/integrity, then
  change over explicitly.
- **Artifact commit uncertainty:** retain media unless an authoritative database
  read proves its storage key is unreferenced. On restart, let locked media
  reconciliation resolve abandoned objects; never delete a blob merely because
  the client or database driver reported a timeout after `COMMIT`.

## Routine maintenance

Rotate signing/encryption/host credentials on a documented cadence; prune only
past the advertised event retention floor; vacuum only after a verified backup;
exercise device/host revocation and restore quarterly; track upstream Codex and
Flutter security releases; regenerate schemas and run compatibility tests for
every Codex upgrade. An app-server upgrade is a reviewed release, not a moving
binary download at startup.
