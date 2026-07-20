# Mellon Chat v2 verification plan

The final gate uses only synthetic accounts, repositories, prompts, files, and
artifacts. It runs on isolated ports/data/browser profiles and never replaces
the legacy target.

## Layered gate

1. Static: Matrix-free source/resolved dependencies, protocol/schema pins,
   formatting/analyzer, secret patterns, lockfiles, Codex hashes, licenses, and
   deterministic SBOM.
2. Unit/adversarial: OAuth/PKCE and refresh replay, roles and cross-account
   access, device/host revocation, idempotency conflicts, event ordering and
   cursor expiry, approval digest layers, attachment binding/MIME/hash/ranges,
   encrypted storage, bounded frames/queues, and privacy-safe diagnostics.
3. Host fixture: actual control-plane process, outbound host CLI, local stdio
   fixture app-server, durable mapping/outbox, duplicate delivery, disconnect,
   restart, steer, interrupt, approval, artifact publication, and terminal
   reconciliation.
4. Real Codex: exact verified 0.144.6 executable, real initialize/thread/turn
   JSONL stdio path, incremental assistant item, durable terminal state, and
   reopen/resume mapping. No remote app-server listener is opened.
5. Client: release web in a run-specific nginx container, iOS Simulator, and
   Android Emulator against the same isolated control plane/host. Actions use
   visible pointer, keyboard, touch, file chooser, approval, reconnect, and
   revocation surfaces.
6. Evidence: sanitized state assertions/logs, exact build manifest, screenshots,
   fast-start H.264/yuv420p video, media `200`/`206`, and a mobile-width public
   report whose assets and range behavior are checked independently.

## Product journey assertions

| Step | User-visible assertion | Authoritative assertion |
| --- | --- | --- |
| Sign in | selected synthetic TEST identity is shown | S256 code is one-time; independent device/token hashes exist |
| Pair | one short-lived code is shown; host becomes online | code consumed once; outbound host credential scoped to account |
| Project | project appears with safe workspace label | opaque workspace ref maps only on host to an approved canonical root |
| Two chats | two sibling conversations appear | distinct Mellon IDs and Codex thread IDs; no parent transcript/query route |
| Stream | incremental response and progress cards appear | ordered item deltas and exactly one terminal event persist |
| Interrupt | active work stops and reads Interrupted | Codex interrupt and durable `interrupted` terminal state agree |
| Approval | exact action/digest surface can accept or deny | CP digest and host digest both match pending target; replay fails |
| Upload | chosen synthetic image appears as an attachment | bound hash/MIME/size verified; host stages by ID, never remote path |
| Artifact | authenticated generated image preview opens | independent immutable manifest; full/ranged bytes hash correctly |
| Reconnect | offline/reconnecting clears without duplicates | cursor/snapshot and host command/event journals reconcile idempotently |
| Reopen | both chats recover independently | snapshots/items/mappings survive process/client restart |
| Revoke | revoked device shows terminal access loss | access/refresh/push fail and another device receives revocation event |

## Failure injection matrix

- Disconnect before command delivery, after delivery before acknowledgement,
  during stream, while waiting for approval, and after terminal event commit.
- Redeliver one host command and one host event; reorder a host sequence; reuse
  one client idempotency key with identical and changed payloads.
- Expire access/refresh/pairing/approval credentials and replay each.
- Stop fixture app-server and host; restart control plane with SQLite WAL;
  prune events past a client cursor and reconcile from snapshot.
- Submit malformed/oversized app-server frames, host batches, HTTP bodies,
  attachment hashes/MIME, ranges, action digests, workspace refs, and
  cross-account/project IDs.
- Stall event consumption and app-server stdout to prove bounded backpressure.

Every injected active-turn failure must result in `completed`, `failed`, or
`interrupted`, or a visible explicit offline state while reconciliation is
still possible. A missing assertion is a failure; no E2E step silently skips.
