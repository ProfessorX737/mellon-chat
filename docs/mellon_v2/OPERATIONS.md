# Mellon Chat v2 operations runbook

This runbook describes the isolated MVP. It does not authorize production
traffic, a legacy cutover, or a store upload.

## Service inventory

| Component | Runtime | Network posture | Durable state |
| --- | --- | --- | --- |
| Flutter client | Flutter 3.41.1 / Dart 3.11 | HTTPS client only | device secure storage and replay cursor |
| Control plane | Node 22.16+ | loopback for E2E; TLS edge in production | SQLite WAL, encrypted media, event/command outboxes |
| Host agent | Rust 1.93 | outbound HTTPS only | owner-only mapping/idempotency store |
| Codex app-server | pinned 0.144.6 | local stdio only | Codex-owned thread state on the host |

Use unique v2 ports, names, directories, browser profiles, application IDs, and
report run IDs. Never invoke the legacy `deploy/redeploy-web.sh` for a v2 test.

## Configuration

Secrets are injected by the service manager or an approved secret store. Do not
commit `.env` files. At minimum, production needs a 32-byte master key, a
separate token pepper, external OIDC issuer/authorization/token/user-info/JWKS
URLs, client credentials, callback and application redirect allowlists, an
exact verified-email allowlist, TLS edge configuration, durable database/media
paths, and host identity material. The corresponding identity variables are
`MELLON_V2_OIDC_ISSUER`, `MELLON_V2_OIDC_AUTHORIZATION_ENDPOINT`,
`MELLON_V2_OIDC_TOKEN_ENDPOINT`, `MELLON_V2_OIDC_USERINFO_ENDPOINT`,
`MELLON_V2_OIDC_JWKS_URI`, `MELLON_V2_OIDC_CLIENT_ID`, optional
`MELLON_V2_OIDC_CLIENT_SECRET`, `MELLON_V2_OIDC_CALLBACK_URI`, and
`MELLON_V2_OIDC_ALLOWED_EMAILS`.

`MELLON_V2_TEST_MODE=1` is permitted only on loopback with synthetic data. The
service must fail to start when production OIDC configuration, encryption keys,
or redirect allowlists are incomplete. Log effective non-secret settings at
startup: build, protocol/Codex version, bind class, database mode, media limits,
and test-mode boolean.

## Start and health sequence

1. Verify exact source commit, protocol schema checksums, pinned Codex binary
   checksum, lockfiles, architecture gate, and SBOM.
2. Verify owner-only permissions for data, mapping, media, and log directories.
3. Start the control plane and require database migration/WAL checks plus the
   persisted master-key/token-pepper sentinel before it becomes ready. Startup
   media reconciliation runs under the SQLite write lock:
   abandoned staging/unreferenced objects are removed, and a missing or
   non-regular committed object fails startup rather than serving a broken
   manifest.
4. Start the outbound host agent. It verifies the pinned Codex executable,
   starts app-server over local JSONL stdio, initializes once, and heartbeats.
5. Verify an authorized client can read a snapshot and replay from a stored
   cursor. Do not use a turn as a liveness probe.

Readiness means the process can acquire a database write transaction, the
encrypted key sentinel validates both configured secrets, and migrations are
complete. Liveness means the event loop is responsive. Host availability is
separate and must be displayed as offline rather than hiding control-plane
readiness. A sentinel mismatch fails startup; a later corruption makes
`/healthz` return `503` without exposing key identifiers.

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

The control plane includes an online SQLite backup, verification, and isolated
restore tool. It snapshots the live database through Node 22.16+'s SQLite
online-backup API, then copies only immutable encrypted media objects referenced
by that snapshot. Pin and qualification-test the exact Node runtime because its
built-in SQLite API is still experimental.

The owner-only bundle contains database and a constant-size media-index digest
authenticated by an HMAC-SHA256 key that is never stored in the bundle. The
authentication key, Mellon master key, and token pepper must be pairwise
independent. A random, encrypted singleton in the database proves that the
supplied master key and token pepper are the ones bound to the stored state.
Verification checks the manifest HMAC before trusting its fields, compares
applied migrations with the checked-in source, streams and authenticates every
encrypted database column, decrypts and hashes every referenced media object,
rejects extra media, and verifies database integrity, foreign keys, row counts,
event high-water, revocation count, terminal/active turn counts, and idempotency
receipts as of the snapshot.

Use absolute, explicit paths. The destination parent must already exist and the
bundle/restore target must not exist. The tool rejects overlaps, broad targets,
symlinked bundle entries, unsafe bundle permissions, overwrite attempts, and a
restore without the literal isolated-environment confirmation:

```sh
cd services/mellon_control_plane

# The containing directory is current-user-owned mode 0700. Each file contains
# exactly one independently generated 32-byte key in base64, is mode 0600, is
# outside the bundle, and is injected by the secret manager.
export MELLON_V2_BACKUP_AUTH_KEY_FILE=/absolute/private-secrets/backup-auth-key.b64
export MELLON_V2_MASTER_KEY_FILE=/absolute/private-secrets/mellon-master-key.b64
export MELLON_V2_TOKEN_PEPPER_FILE=/absolute/private-secrets/mellon-token-pepper.b64

npm run --silent backup -- create \
  --database /absolute/control-plane.sqlite3 \
  --media /absolute/control-plane-objects \
  --bundle /absolute/private-backups/mellon-v2-YYYYMMDDTHHMMSSZ

npm run --silent backup -- verify \
  --bundle /absolute/private-backups/mellon-v2-YYYYMMDDTHHMMSSZ

npm run --silent backup -- restore \
  --bundle /absolute/private-backups/mellon-v2-YYYYMMDDTHHMMSSZ \
  --target /absolute/isolated-restore/mellon-v2-YYYYMMDDTHHMMSSZ \
  --confirm-isolated
```

The documented `--silent` invocation is required because normal npm command
echoing includes path arguments. The CLI's own stdout/stderr contains aggregate
counts, digests, and error categories, not private paths or IDs. Supply the
matching master key and token pepper independently when starting a restored
control plane; the bundle deliberately excludes all key material. Losing the
pepper requires credential invalidation and re-enrollment rather than blessing
a replacement. Sensitive payload columns and media remain
application-encrypted, but the SQLite file also contains plaintext operational
metadata such as names, roles, timestamps, statuses, and credential hashes.
HMAC authenticates the bundle but does not provide confidentiality. Every
retained/off-host production backup therefore still requires an independently
encrypted volume or object-store envelope, retention policy, access audit, and
managed key-version inventory. Host mappings are backed up separately on the
host; Codex thread state remains host-local.

The automated synthetic drill restores into a fresh directory and proves
schema/foreign-key integrity, encrypted artifact recovery, media identity,
post-snapshot event sequencing, pre-snapshot device revocation, pre-snapshot
turn/artifact idempotency, one terminal event per exercised turn, approval
expiry, range reads, and no duplicate media. These are snapshot properties,
not rollback safety.

This command restores only into an isolated directory; it is not a production
activation procedure. A valid older snapshot predates later revocations,
idempotency receipts, approvals, and cursor high-waters. Activating it directly
could resurrect credentials, reuse event sequence numbers below a client's
stored cursor, or replay a request whose receipt was created after the backup.
Production recovery therefore requires an external, non-rollback recovery
epoch/revocation watermark and this sequence: stop traffic, verify freshness,
rotate or revoke all device and host credentials, invalidate automatic retries,
force every client to discard its cursor and hydrate an authoritative snapshot,
then canary before reopening writes. Never restore active refresh or pairing
secrets into a shared test environment.

Migration `005_key_sentinel.sql` deliberately does not auto-bind a nonempty
pre-sentinel database: existing hashes cannot generally prove the old pepper.
Because this branch has no production v2 state, the supported MVP upgrade is a
clean v2 data root. Any future nonempty upgrade needs a separate reviewed
offline enrollment/credential-rotation procedure; do not delete the sentinel
row or auto-accept the currently configured keys.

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
  current files, restore into a new isolated directory, verify hashes/integrity,
  then apply the recovery-epoch, credential-revocation, cursor-reset, and canary
  sequence above before any explicit changeover.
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
