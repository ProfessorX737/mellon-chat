# Mellon Chat v2 threat model

Status: design gate for the Matrix-free MVP. Last reviewed: 2026-07-20.

## Scope and security claim

Mellon Chat v2 lets an authenticated person control a Codex process on an
enrolled execution host through a Mellon control plane. The v2 client,
protocol, control plane, and host agent are separate from the legacy Matrix
application.

The MVP is intended to prove the complete product workflow with synthetic test
accounts and repositories. It is not a production cutover authorization. In
particular, the control-plane process is currently in the content trust base:
TLS protects traffic and envelope encryption protects a stolen database, but a
fully compromised running control-plane process can observe plaintext while it
routes or persists it. Mellon will not claim relay-blind confidentiality until
an independently reviewed, interoperable device-to-host protocol is adopted.
We will not invent or retype a cryptographic protocol to hide content from the
relay.

The execution host and the selected upstream model provider necessarily see
the plaintext needed to execute a turn. Host tools, plugins, skills, and MCP
servers can also see the data explicitly supplied to them.

## Assets

- Account identity, role membership, device grants, and host grants.
- Short-lived access tokens, rotating refresh credentials, host credentials,
  OIDC authorization codes, and PKCE verifiers.
- Project-to-workspace mappings. Raw host paths are host-confidential.
- Conversation prompts, streamed output, tool arguments/results, diffs, and
  reasoning summaries.
- Approval intent and the exact action to which an approval applies.
- Uploaded files, generated images, artifacts, content hashes, and manifests.
- Codex credentials, host environment, repositories, local tools, skills, and
  plugins. These never belong in the client or control-plane event log.
- Audit records and privacy-safe diagnostic correlation identifiers.

## Principals and roles

- **Viewer** may read resources explicitly granted to the account/project.
- **Controller** may create threads, send/steer/interrupt turns, and upload
  attachments, but cannot approve privileged work unless also an approver.
- **Approver** may accept or reject a still-pending, exact action within an
  authorized project.
- **Host agent** may claim only a short-lived account-bound pairing grant and
  may consume commands only for its own host identifier.
- **Control-plane operator** administers service configuration and encryption
  keys but is not implicitly a Mellon application user.
- **Codex app-server** is local to the host and inherits the host user's
  configured sandbox and approval policy.

Authorization is deny-by-default. Every API lookup is scoped by the authenticated
user and device, then by project membership and required role. Possession of a
resource identifier is never authorization.

## Trust boundaries

```text
Flutter secure storage / browser session
        | TLS 1.3, device-scoped credential
        v
Mellon edge + control plane ---- encrypted database / private object storage
        ^
        | outbound TLS, independently enrolled host credential (mTLS later)
Mellon host agent
        | local stdio or owner-only Unix socket
Pinned Codex app-server ---- sandboxed workspace/tools/model provider
```

The public verification host is outside every product trust boundary. Only
synthetic, deliberately sanitized evidence may be copied there.

## Adversaries and controls

### Passive network observer

Threats: credentials, prompts, artifacts, and event traffic intercepted or
modified in transit.

Controls:

- Production endpoints require TLS 1.3 and HSTS. Plain HTTP is accepted only
  by an explicit loopback-only test configuration.
- Native clients use platform trust stores; certificate pinning is considered
  only with an operational rotation plan.
- Host connections are outbound only. Production enrollment requires mTLS or
  an equivalent hardware-/OS-bound host credential.
- Tokens never appear in URLs, logs, push payloads, or command arguments.

### Stolen phone or leaked browser session

Threats: continued account access, approvals, and artifact downloads.

Controls:

- Each installation is a separately enrolled device with a revocable grant.
- Access credentials are short-lived and device scoped. Refresh credentials
  rotate on every use; replay revokes the credential family.
- Native refresh credentials live in Keychain/Android Keystore through secure
  storage. Web uses `HttpOnly`, `Secure`, `SameSite=Strict` cookies in the
  production flow; the test harness never represents localStorage as the
  production credential store.
- Approval requires an unrevoked approver device and an unexpired action.
- Revocation invalidates active tokens and push registrations immediately.

### Rogue enrolled device or cross-account access

Threats: enumerating IDs, reading another user's project, controlling a host,
or approving work outside the device's grant.

Controls:

- All resource queries join through account/project membership and device
  status; handlers do not fetch globally and filter afterward.
- Roles are checked server-side for every command.
- Pairing codes are random, account-bound, host-purpose-bound, single use, and
  short lived. Rate limits and attempt counters apply before lookup details are
  returned.
- Tests exercise cross-user project, host, device, event, approval, and media
  access.

### Replay, duplication, and event reordering

Threats: duplicate prompts/tools/approvals, gaps after reconnect, or an
incorrect terminal state.

Controls:

- Client commands carry a UUID idempotency key unique per logical operation.
  The database has a unique `(device_id, command_kind, idempotency_key)`
  constraint and returns the original result on retry.
- Durable events receive one database-assigned, monotonically increasing
  sequence. Clients resume strictly after an acknowledged cursor and reject a
  lower/equal sequence unless reconciling a snapshot. Production restore must
  change an external recovery epoch and force snapshot hydration; the isolated
  MVP drill does not claim an older database can safely continue newer client
  cursors.
- Host commands are at-least-once. Host effects use stable Mellon and Codex
  correlation identifiers and are acknowledged idempotently.
- Generated artifacts use an owner-only bounded host queue and a stable,
  host-scoped content/binding digest. The server commits the idempotency receipt,
  encrypted object metadata, manifest, and durable event atomically, so a lost
  response cannot duplicate the artifact.
- Host queue envelopes are self-describing and staged under unique names before
  atomic publication. Reconciliation recovers crash-window envelopes, removes
  incomplete staging entries, and uses completion tombstones before touching
  redundant files. Failed staging is rendered explicitly and queue pressure
  rejects new turns rather than leaving an indefinitely pending image.
- Server artifact bytes are staged, file-fsynced, atomically hard-linked without
  replacement, and directory-fsynced before the database commit. Locked startup
  reconciliation deletes only
  unreferenced media and fails closed on missing committed objects; uncertain
  commit outcomes preserve bytes until the receipt can be read authoritatively.
- Every turn reaches exactly one terminal Mellon state: `completed`, `failed`,
  or `interrupted`. Reconnect reconciliation queries both control-plane state
  and the local app-server thread before clearing an active indicator.

### Forged, stale, or modified approval

Threats: an approval is copied to a different command, project, host, turn, or
permission expansion.

Controls:

- The canonical approval document contains protocol version, project, thread,
  turn, item, host, action type, normalized command/tool arguments, requested
  permission delta, creation time, expiry, and nonce.
- The server computes a SHA-256 canonical action digest and stores it with the
  pending request. The client echoes that digest; the server recomputes and
  compares it in constant time.
- A database transaction atomically changes `pending` to one terminal decision.
  Replays, expired records, altered digests, revoked devices, and insufficient
  roles fail closed. Every connected device receives the terminal result.
- The host matches the approval to the still-pending app-server request ID and
  never exposes a generic remote shell endpoint.

### Compromised database or object store

Threats: offline disclosure, row tampering, media substitution, or deleted
history.

Controls:

- Conversation/event payloads and private artifact metadata use versioned
  authenticated envelope encryption. The isolated restore drill keeps keys
  outside the bundle and authenticates its manifest with an independent HMAC
  key. A persisted encrypted challenge verifies both the master key and token
  pepper before startup/readiness/backup. Production still requires KMS-backed
  rotation and an independently encrypted off-host backup envelope because
  operational SQLite metadata is plaintext.
- Tokens and pairing codes are stored only as keyed hashes.
- Artifacts are content addressed with SHA-256, have immutable manifests, and
  are authorized at download time. Ranged responses cannot escape the object's
  validated bounds.
- Event sequence, record identifiers, and authenticated encryption associated
  data bind ciphertext to account/project/thread/type.
- Audit records are append-oriented and exported to a separately protected
  sink in production.

Residual risk: a compromised live control-plane process has access to active
decryption keys and routed plaintext. This is a production cutover blocker if
the relay is required to be content blind. A valid old bundle is authentic but
not fresh; without an external revocation watermark/recovery epoch it can
resurrect credentials and roll back event/idempotency state.

### Malicious attachment, prompt injection, or tool output

Threats: parser exploitation, decompression bombs, unsafe rendering, approval
spoofing, or model-driven exfiltration.

Controls:

- Uploads have bounded request and decoded sizes, allowed MIME types,
  server-side sniffing, SHA-256 verification, random storage names, and no
  executable serving. Images are decoded in platform sandboxes; active HTML,
  SVG script, and archive expansion are rejected in the MVP.
- Artifact filenames are presentation metadata only; storage paths are never
  derived from them.
- Tool output is untrusted display data. It cannot create an approval surface;
  only a typed host/app-server approval request can do so.
- Markdown/URLs are rendered with escaping and explicit schemes. Command cards
  show canonical structured data rather than trusting prose.
- Codex remains inside its host-enforced sandbox. Prompt injection cannot grant
  permissions, change roles, or mint credentials.

### Dependency or build compromise

Threats: malicious package, moving tag, or mismatched schema/runtime.

Controls:

- Pin the Codex binary version/source revision and generate the app-server
  schema from that exact runtime.
- Commit lockfiles, checksums, protocol metadata, SBOMs, licence/NOTICE files,
  source/build identifiers, and reproducible build inputs.
- The architecture test rejects Matrix packages/imports/domains/types in every
  v2 source and verifies the standalone Flutter dependency closure.
- CI runs vulnerability, licence, secret, and generated-schema drift checks.

### Secret leakage through diagnostics, reports, crash data, or push

Controls:

- Structured logs use allowlisted scalar fields and pseudonymized user/device
  identifiers. Prompts, tokens, cookies, paths, environment values, filenames,
  tool output, and approval arguments are never logged.
- Push payloads contain only an opaque event identifier and generic state
  (`attention`, `completed`, or `failed`); the client fetches authenticated
  content after wake.
- Public E2E reports contain synthetic data only and pass automated secret and
  private-identifier scans before publication.

## Security invariants enforced by tests

1. Revoked devices and hosts cannot authenticate, refresh, poll, approve, or
   download media.
2. A viewer cannot send, interrupt, or approve; a controller cannot approve;
   an approver cannot act outside an authorized project.
3. One account cannot infer another account's resource existence.
4. A logical command produces at most one effect despite duplicate transport.
5. Events are replayed in sequence and a reconnect ends every stale thinking
   state in a terminal or explicitly offline state.
6. Approval decision, digest, target, expiry, and pending status are checked in
   one transaction.
7. Media hashes, authorization, MIME/size bounds, and byte ranges are checked
   before bytes are returned.
8. Malformed/oversized frames and slow consumers are bounded and rejected.
9. No v2 dependency or source contains a Matrix protocol dependency.
10. Logs and public artifacts contain no seeded test secrets.

## Cutover gates

Production cutover is **NO-GO** until all of the following are independently
verified:

- A real external OIDC provider and reviewed OAuth 2.1/PKCE web/native flows.
- Production TLS and mTLS-equivalent host identity with rotation/revocation.
- KMS-backed envelope encryption, backup restore, and key rotation drills.
- A non-rollback recovery epoch/revocation watermark, forced client cursor
  reset, and post-restore credential rotation drill.
- A decision on relay content trust. If content blindness is required, adopt
  and review a maintained application-layer protocol/library on every client
  platform before sending real conversations.
- APNs/FCM credentials and opaque-payload delivery/revocation tests.
- Dependency/SBOM review, penetration testing, abuse/rate-limit review, and
  browser/native secure-storage review.
- Full browser, iOS, and Android E2E evidence using the pinned Codex runtime.
