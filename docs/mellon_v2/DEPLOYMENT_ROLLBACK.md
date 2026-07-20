# Mellon Chat v2 deployment and rollback

## Isolation contract

V2 is additive. It uses its own branch/worktree, bundle IDs, web origin, port,
container/service names, database, media directory, host mapping store, browser
profile, push environment, and verification artifacts. The legacy Matrix app
and its `mellon-chat-web` container remain unchanged and are the fallback.

This MVP may be served on a unique loopback port for verification. It must not
replace `chat.mellon.chat`, publish store binaries, import live Matrix history,
or receive real conversations without a later explicit cutover approval.

## Release inputs

A candidate is immutable and records:

- Git commit and clean tree;
- Flutter/Dart, Node, Rust, Xcode, Android, and browser versions;
- Mellon protocol schema/checksum and Codex version/source/binary/schema hashes;
- lockfiles, license inventory, and SBOM;
- control-plane database schema version;
- web asset digest and native build identifiers;
- passing unit, architecture, protocol, adversarial, restart/replay, browser,
  iOS, and Android results.

Builds use pinned toolchains and dependencies. The host is configured with an
explicit path and expected SHA-256 for Codex; it never downloads a moving
binary at runtime.

## Staged deployment

1. Build and test in an isolated directory with synthetic accounts and repos.
2. Start a fresh control plane on a unique loopback port and data root.
3. Pair a fixture host outbound; prove startup, resume, replay, approvals,
   interruption, restart recovery, media ranges, and terminal states.
4. Exercise the release web build in a real browser, then iOS Simulator and
   Android Emulator. Capture sanitized authoritative logs and screenshots.
5. Publish only the synthetic verification report and verify its HTTP headers,
   byte ranges, media, and mobile layout.
6. For a future production candidate, deploy dark with no users, validate
   external OIDC/TLS/mTLS/KMS/backup/push, then enroll internal canary devices
   and hosts. A separate human decision is required before traffic migration.

Database migrations are forward-only, transactional, restartable, and tested
against a restored copy. Destructive migrations require an export/restore path
and a separate approval. Protocol rollout preserves one compatible client
version or rejects incompatible majors before any write.

## Stop and rollback triggers

Stop or roll back on authentication bypass, cross-account read/control,
credential or private-content logging, approval-binding failure, duplicate host
effect, event loss/gap, a non-terminal stuck turn, corrupted media/hash/range,
unbounded memory/frame/queue behavior, migration failure, checksum mismatch,
or unexplained regression in the existing legacy target.

## Rollback procedure

1. Stop accepting new v2 turns and record the durable high-water event cursor.
2. Allow bounded in-flight work to reach a terminal event; interrupt and mark
   explicit failures when safe completion is impossible.
3. Disable v2 routing. Do not redirect v2 identifiers into the Matrix app or
   copy encrypted history between systems.
4. Stop v2 host dispatch and revoke/quarantine credentials issued by the bad
   release if compromise is suspected.
5. Preserve database, WAL, encrypted media, host mapping store, sanitized logs,
   and build metadata as read-only incident evidence.
6. Restore the last verified binary and a schema-compatible database snapshot
   into a new directory. Never down-migrate the only copy.
7. Reconcile commands, approvals, Codex thread mappings, and terminal turns
   before reopening canary access. Confirm the legacy app remained healthy.

Because the MVP has no production cutover, its immediate rollback is simply to
stop the unique v2 processes and return to the untouched legacy target. Removal
of generated test data is a separate, explicit cleanup action.

## Data migration policy

No history migration is implemented. Projects and independent v2 chats start
empty. A future migration requires a threat model, consent, authorization and
key handling design, deterministic transforms, provenance, integrity checks,
dry runs, and a reversible import ledger. Legacy Matrix room/thread semantics
must not leak into the Mellon protocol or Codex thread mapping.
