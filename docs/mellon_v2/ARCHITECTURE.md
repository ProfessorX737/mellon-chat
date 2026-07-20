# Mellon Chat v2 architecture

## Decision

Matrix is neither a transport nor a domain model in v2. The existing root
Flutter application remains the operational legacy fallback. V2 is a separate
client, service, protocol, host process, database, and deployment target.

```text
apps/mellon_v2_flutter
    iOS / Android / web
             |
             | Mellon protocol 1.0 over authenticated HTTPS
             | idempotent commands + cursor-replay event feed
             v
services/mellon_control_plane
    OAuth/OIDC, devices, authorization, routing, SQLite persistence,
    encrypted payloads, private media, push outbox, audit
             ^
             | outbound host polling over authenticated HTTPS
             |
crates/mellon_host_agent
             |
             | local newline-delimited app-server JSON-RPC over stdio
             v
pinned Codex app-server 0.144.6
    sandboxed host workspace, tools, credentials, skills, and plugins
```

The host agent does not accept inbound network connections. Codex app-server is
never exposed to the internet. The control plane cannot send arbitrary shell or
filesystem RPCs; its finite host-command union is `startTurn`, `steerTurn`,
`interruptTurn`, `resolveApproval`, and `reconcileThread`.

## Repository boundary

- `apps/mellon_v2_flutter`: standalone Flutter package and platform projects.
- `services/mellon_control_plane`: Node 22.16+ HTTP service using built-in SQLite
  and crypto for a dependency-light single-node MVP.
- `crates/mellon_host_agent`: Rust outbound host and local Codex bridge.
- `crates/mellon_protocol`: stable Rust Mellon types.
- `packages/mellon_protocol`: public JSON Schema plus exact Codex schema pins.
- `packages/mellon_protocol_dart`: strong Dart Mellon types.
- `docs/mellon_v2`: threat model, design, operations, and cutover evidence.

No v2 package depends on the root `fluffychat` package. An architecture gate
checks source plus resolved Flutter dependencies for Matrix, Vodozemac, MXC,
Matrix domains/types, legacy parent timelines, and `thread` query routes.

## Domain model

### Project

A project is a folder, authorization boundary, approved workspace reference,
and host selection. It has no transcript. The control plane stores an encrypted
opaque host-scoped reference plus a human-safe label, never a filesystem path.
The host alone maps that exact reference to an approved canonical path and
validates containment before passing the path locally to Codex.

### Thread

A thread is one independent conversation and maps one-to-one to a Codex thread
on its selected host. The control plane persists its title, archive state,
model, host, Codex identifier, and last activity. Opening a thread reads only
that thread's items. There is no parent/main timeline and no query parameter
that can turn one conversation into another.

### Turn

A turn is one user request and the work it causes. A client-generated
idempotency key identifies the logical send. Lifecycle:

```text
queued -> running -> waitingForApproval -> running -> completed
                   |                         |       -> failed
                   |                         +------> interrupted
                   +-------------------------------> failed/interrupted
```

`completed`, `failed`, and `interrupted` are the only terminal states. Host
loss, authentication failure, timeout, app-server failure, and reconnect
reconciliation must resolve the UI to a terminal or explicit offline state;
none may leave a permanent thinking indicator.

### Item

Items retain the Codex shape rather than flattening everything into text:

- user and assistant messages;
- reasoning summaries and plans;
- commands and tool calls;
- file changes and diffs;
- approvals;
- images and artifact manifests;
- typed errors.

Safe Codex identifiers are preserved as correlation fields. Raw environment
values, unrestricted command interfaces, credentials, and private host paths
are not protocol fields.

## Transport semantics

Every top-level object has `protocolVersion: "1.0"`. Mutating client commands
carry a device-scoped idempotency key. The control plane commits the domain
change and its durable event in one SQLite transaction, then returns the
original result to duplicate attempts.

Durable events receive an autoincrement sequence. Clients request
`/v1/events?cursor=N&limit=L`, apply only sequences greater than their cursor,
persist the cursor after state application, and request an authoritative
snapshot when the retention floor has passed. The MVP uses bounded long polling
rather than treating a transient socket as persistence. This cursor is valid
only within one database history. Production restore activation needs a
non-rollback recovery epoch that invalidates every pre-restore client cursor.

Host delivery is at-least-once. Host commands retain their ID and idempotency
key until acknowledged. The host stores Mellon-to-Codex thread mappings and
handled command IDs so a reconnect cannot start duplicate Codex turns.

## Codex boundary

The host supervises the exact pinned binary and performs:

1. `initialize` and `initialized` once per process connection.
2. `thread/start` for a new Mellon thread or `thread/resume` for a persisted
   mapping.
3. `turn/start`, including `localImage` paths only after an authorized
   attachment is downloaded and verified on the host.
4. `turn/steer` only when the current turn permits it.
5. `turn/interrupt` for cancellation.
6. Translation of `item/*`, deltas, approval server requests, errors, and the
   authoritative `turn/completed` notification.

Mellon never exposes Codex `thread/shellCommand`, `process/spawn`, generic
filesystem mutation RPCs, app-server WebSocket transport, or app-server auth
credentials to a remote client.

## Authentication and devices

Production identity is an external OpenID Connect provider using OAuth 2.1
authorization code with S256 PKCE. The service fails closed if production OIDC
configuration is absent. `MELLON_V2_TEST_MODE=1` enables a local synthetic
issuer with admin, controller, and Anita-like viewer identities for deterministic
E2E; it cannot be enabled with production settings.

After OIDC exchange, each installation registers as a device. Access tokens are
short lived and device scoped. Refresh tokens rotate; only hashes are stored.
Native clients use secure storage. The production web contract uses an
HttpOnly/Secure/SameSite cookie, while the synthetic test build keeps its
credential in process memory.

Roles are cumulative but checked per operation:

| Operation | Viewer | Controller | Approver | Admin |
| --- | --- | --- | --- | --- |
| Read granted project/thread/artifact | yes | yes | yes | yes |
| Create thread/send/steer/interrupt | no | yes | no | yes |
| Accept/deny privileged action | no | no | yes | yes |
| Revoke hosts/devices/manage grants | no | no | no | yes |

## Host pairing

An authenticated controller/admin requests a random short-lived code. The
record is account-bound, purpose-bound, attempt-limited, and stored as a hash.
The host submits the code over its outbound connection with a generated device
identity. One transaction consumes the code and creates a host credential.
Codes cannot be reused or moved between accounts.

Production replaces the bearer bootstrap with a certificate enrollment flow
and uses mTLS (or a reviewed equivalent) for the continuing host identity.

## Approvals

Codex approval callbacks are necessary but insufficient for remote approval.
The control plane wraps each callback in a pending Mellon approval whose
canonical document binds:

`protocol, project, thread, turn, item, host, action type, normalized action,
permission delta, creation time, expiry, nonce`.

The SHA-256 canonical action digest is displayed and echoed by the client.
Decision authorization, digest comparison, expiry, revocation, and the atomic
pending-to-terminal transition happen in one transaction. Only then is the
result queued to the still-pending host/app-server request. Every device sees a
durable `approvalResolved` event.

## Persistence

SQLite in WAL mode is suitable for the single-node MVP and restart tests. The
schema stores users, devices, refresh families, hosts, memberships, projects,
threads, turns, items, approvals, idempotency records, durable events,
attachments/artifacts, push registrations/outbox, and host commands.

Sensitive JSON and private blobs use AES-256-GCM envelope encryption with
record identifiers and resource ownership in associated data. The master key
comes only from the process secret environment in the MVP; production requires
a KMS/HSM-backed key-encryption key, key rotation, encrypted backups, and restore
drills. Tokens/pairing codes are stored only as keyed hashes. A persisted
AES-GCM sentinel with a random challenge and token-pepper HMAC proves both
configured secrets at startup, readiness, and backup verification. It may be
initialized automatically only for an empty database; nonempty pre-sentinel
state fails closed rather than trusting an unprovable pepper.

The isolated backup tool uses SQLite online backup, a streaming fixed-size
media index, an independent manifest HMAC, and full encrypted-state/media
verification. It establishes a consistent recovery point but not freshness:
production activation additionally needs an external recovery epoch and
revocation watermark so later credentials, cursors, and idempotency receipts
cannot roll back silently.

SQLite can later be replaced by PostgreSQL without changing the Mellon
protocol. A multi-node deployment additionally needs a transactional outbox,
leader-safe host command claiming, and globally ordered per-account streams.

## Attachments and artifacts

Uploads are bounded, authenticated, authorized to a project/thread, MIME
allowlisted/sniffed, and SHA-256 verified. Storage names are random; filenames
are never paths. Active HTML/SVG and archive expansion are rejected. Private
bytes are encrypted at rest.

Artifact manifests are durable independently of stream events. Download
authorization is evaluated for each request. The MVP decrypts a bounded object
then serves validated single ranges with `200`/`206`, correct `Content-Range`,
`Accept-Ranges: bytes`, and a safe content disposition.

Generated bytes first enter an owner-only, bounded host queue. The host drains
the durable `item.completed` outbox before uploading and retries with a stable
artifact key after network loss or process restart. The control plane stores a
host-scoped idempotency receipt in the same database transaction as the
encrypted object row, manifest, and event. A timeout after server commit can
therefore replay without creating another object, manifest, or announcement.
Each host queue file is a bounded, self-describing envelope written to a
process-unique staging name, file-fsynced, atomically renamed, and
directory-fsynced. Restart reconciliation recovers a complete envelope left
before the state-file commit, discards incomplete staging files, and honors
completion tombstones before parsing redundant bytes. It also promotes a
fail-safe staging item back to pending when its complete envelope is recovered,
so clients never replay a false failure before the upload. The host uploads at
most one queued artifact per poll pass and rejects new turns while the queue is
full.
An image that cannot be staged becomes an explicit error item, never a permanent
`artifactPending` item.

The encrypted server object is written to an owner-only staging name, fsynced,
atomically hard-linked into place without replacement, and directory-fsynced
while SQLite holds the write transaction. Startup
reconciliation takes the same write lock, removes abandoned staging/final
objects, preserves every referenced object, and fails closed if committed media
is missing or is not a regular file. Exact receipt replay is checked before
mutable MIME/size policy, while noncanonical host filenames are rejected rather
than silently changed.

## Push

APNs/FCM tokens belong to one device and rotate/revoke with it. Push outbox
payloads contain only an opaque event ID and generic state (`attention`,
`completed`, `failed`). The client fetches the event after wake. Provider
delivery adapters and production credentials are deployment concerns, never
committed configuration.

## Observability

Client, control plane, host, and bridge emit structured allowlisted fields:

`request_id`, hashed `device_id`/`user_id`, `project_id`, `thread_id`,
`turn_id`, `item_id`, `host_id`, event sequence, Codex version, protocol
version, terminal status, and error category.

Prompts, tokens, cookies, paths, filenames, environment values, tool output,
approval arguments, and media bytes are never logged. Public verification data
is synthetic and independently scanned before publication.

## Deployment boundary

V2 uses unique ports, service/container names, data directories, application
IDs, browser profiles, and report run IDs. It never calls the legacy
`deploy/redeploy-web.sh`. Production cutover, store uploads, and history
migration require a later explicit decision and are outside this branch.
