# Mellon protocol 1.0

The canonical machine-readable schema is
`packages/mellon_protocol/schema/mellon-v1.schema.json`. This document defines
transport and lifecycle rules that JSON Schema alone cannot express.

## Envelope and errors

Mellon domain and host JSON messages use:

```json
{
  "protocolVersion": "1.0",
  "requestId": "req_opaque",
  "data": {}
}
```

Unsupported versions fail closed with `400 unsupported_protocol_version`
before a domain operation is performed. Readers
ignore optional fields introduced within a compatible version but fail closed
on unknown command kinds, approval decisions, and terminal statuses.

OAuth authorization/token endpoints keep their standards-defined redirect,
form, response, and error shapes rather than wrapping them in a Mellon
envelope. `/healthz` is likewise an operational response, not domain data.

HTTP errors use a stable code/category and a safe message. They never reflect
tokens, raw private payloads, SQL, paths, or exception stacks.

## Authentication

### Test issuer

Only when `MELLON_V2_TEST_MODE=1`:

1. Client creates a high-entropy verifier and S256 code challenge.
2. `GET /oauth/authorize` validates client, redirect URI, challenge, state,
   account selection, and one-time authorization intent.
3. It returns a short-lived, single-use authorization code.
4. `POST /oauth/token` accepts the code, exact redirect URI, client ID, and
   verifier. The server verifies S256 and consumes the code atomically.
5. The response creates an independently enrolled device and returns a
   short-lived access token plus rotating refresh credential.

Synthetic identities exist only for E2E. Production startup fails if test mode
is enabled or the configured external issuer/client/redirect allowlist is
incomplete.

Access tokens are sent only as `Authorization: Bearer`. Refresh credentials are
accepted only by the token endpoint and rotate on use. Replaying an already
rotated credential revokes its family.

## Resources

All resource endpoints require explicit authorization after lookup by account
and project membership.

| Method | Path | Required role | Purpose |
| --- | --- | --- | --- |
| GET | `/v1/devices` | viewer | List the caller's enrolled devices |
| POST | `/v1/devices/:id/revoke` | admin/self | Revoke a device and push tokens |
| GET | `/v1/hosts` | viewer | List authorized hosts and status |
| POST | `/v1/pairing-codes` | controller/admin | Mint an account-bound one-time code |
| POST | `/v1/hosts/pair` | pairing code | Enroll a host from its outbound connection |
| POST | `/v1/hosts/:id/revoke` | admin | Revoke a host and its command access |
| GET | `/v1/hosts/:id/workspaces` | viewer | List opaque registered workspace IDs and safe labels |
| GET/POST | `/v1/projects` | viewer/controller | List/create authorized projects |
| GET/PATCH | `/v1/projects/:id` | viewer/controller | Read/update/archive project metadata |
| GET/POST | `/v1/projects/:id/threads` | viewer/controller | List/create independent conversations |
| GET/PATCH | `/v1/threads/:id` | viewer/controller | Read/update/archive one conversation |
| POST | `/v1/threads/:id/turns` | controller | Idempotently start a turn |
| POST | `/v1/turns/:id/commands` | controller | Steer or interrupt an active turn |
| GET | `/v1/events?cursor=N&limit=L` | viewer | Replay authorized durable events |
| POST | `/v1/approvals/:id/decisions` | approver | Resolve an exact pending action |
| POST/GET | `/v1/attachments` | controller/viewer | Upload/list authorized attachments |
| GET | `/v1/attachments/:id` | viewer | Authorized full or ranged bytes |
| GET | `/v1/artifacts/:id` | viewer | Artifact manifest or ranged bytes |
| PUT | `/v1/devices/:id/push-token` | viewer/self | Register or rotate the caller device's opaque APNs/FCM token |

There is no parent transcript endpoint, main-chat identifier, legacy timeline,
or query-based thread selection. A URL query named `thread` is rejected by the
v2 architecture gate.

The outbound host uses `POST /v1/host/artifacts` with a required stable
`idempotencyKey`. The key binds the authenticated host, project, conversation,
turn, item, MIME type, filename, kind, content hash, and byte size. An exact
retry returns the original manifest with HTTP `200`; the first commit returns
`201`; reuse with changed content or bindings returns
`409 idempotency_conflict`.

Project creation selects a workspace returned by the host-workspace endpoint:

```json
{
  "name": "Mobile release",
  "hostId": "host_opaque",
  "workspaceId": "workspace_opaque"
}
```

The control plane resolves the encrypted host-local reference and authoritative
safe label. The client never asks a person to enter, and never receives, that
reference. A conversation inherits its project host; host reassignment is
rejected so an update cannot silently become a no-op. Omitting `model`, or
explicitly setting it to `null`, selects the host's Codex default.

## Turns and idempotency

Starting a turn requires:

```json
{
  "idempotencyKey": "uuid-created-on-device",
  "prompt": "private text",
  "attachmentIds": ["attachment_opaque"],
  "model": "optional-model-id"
}
```

The same device, operation, and key return the originally created turn. The
same key with a different request hash returns `409 idempotency_conflict`.
Different devices cannot collide because the device is part of the unique key.

The control plane queues exactly one `startTurn` host command. It does not
report the turn as running until the host acknowledges and app-server emits a
start/accepted state. Every accepted turn produces exactly one durable terminal
status.

Steering accepts text/attachments only when the host reports that the current
Codex turn permits same-turn steering. Otherwise it returns `409 not_steerable`
without silently starting another turn.

Interruption is idempotent. A request against an already terminal turn returns
the terminal snapshot. A successful interrupt still waits for the host's
authoritative interrupted terminal event before clearing client activity.

## Event replay

Example response:

```json
{
  "protocolVersion": "1.0",
  "data": {
    "events": [
      {
        "id": "event_opaque",
        "sequence": 42,
        "kind": "turnStatusChanged",
        "userId": "user_opaque",
        "projectId": "project_opaque",
        "threadId": "conversation_opaque",
        "turnId": "turn_opaque",
        "itemId": null,
        "hostId": "host_opaque",
        "createdAt": "2026-07-20T00:00:00Z",
        "payload": { "status": "completed" }
      }
    ],
    "nextCursor": 42,
    "retentionFloor": 1,
    "hasMore": false
  }
}
```

Rules:

- Sequences are committed, monotonically increasing integers.
- Only events authorized to the current account/device appear. The cursor is a
  global ordering token, not a permission bypass.
- Clients deduplicate `sequence <= appliedCursor` and advance using the
  server's `nextCursor`. Sequence values are globally ordered, so a client may
  legitimately observe numeric gaps where events for another account were
  authorization-filtered; a gap alone never reveals or implies missing data.
- If `cursor < retentionFloor`, the server returns `410 cursor_expired` and an
  authenticated snapshot cursor; clients replace reconciled state before
  resuming replay.
- Batches and long polls are bounded. Slow clients reconnect with exponential
  backoff and jitter.

## Host transport

The enrolled host uses its independent bearer/mTLS identity on:

| Method | Path | Purpose |
| --- | --- | --- |
| GET | `/v1/host/commands` | Claim/poll pending commands for this host only |
| POST | `/v1/host/commands/:id/ack` | Idempotently acknowledge dispatch/result |
| POST | `/v1/host/events` | Send typed bridge events and heartbeats |

The command union is finite:

```text
startTurn | steerTurn | interruptTurn | resolveApproval | reconcileThread
```

Unknown commands fail closed. Commands include host, project, thread, turn,
item, command ID, and idempotency key. The host checks that every identifier
matches its persisted mapping before touching app-server.

The host translates safe app-server correlation IDs but never sends Codex
credentials, raw environment, unrestricted process methods, or arbitrary host
paths. Lines and payloads are size bounded; overload is retried with jitter.

## App-server item translation

| Codex notification/item | Mellon item/event |
| --- | --- |
| `turn/started` | `turnStarted`, status `running` |
| `item/started` agent message | `assistantMessage` started |
| `item/agentMessage/delta` | `assistantMessage` delta |
| reasoning summary/delta | `reasoning` |
| plan delta/item | `plan` |
| command execution | `command` |
| MCP/dynamic tool | `tool` |
| file change/patch | `fileChange` + `diff` |
| approval server request | `approvalRequested` |
| `item/completed` | matching item completed/failed/declined |
| `turn/completed` | exactly one terminal Mellon status |

Unknown item variants are preserved as a safe `error`/unsupported item rather
than flattened into assistant text or used as executable instructions.

## Approval binding

Canonicalization recursively sorts object keys, encodes UTF-8 JSON without
insignificant whitespace, normalizes line endings, and rejects non-finite
numbers/duplicate keys. The document is:

```json
{
  "protocolVersion": "1.0",
  "projectId": "...",
  "threadId": "...",
  "turnId": "...",
  "itemId": "...",
  "hostId": "...",
  "actionType": "commandExecution",
  "action": {},
  "permissionDelta": {},
  "createdAt": "...",
  "expiresAt": "...",
  "nonce": "..."
}
```

`actionDigest = hex(SHA-256(canonicalUtf8))`.

Decision requests include `decision` and the displayed `actionDigest`. In one
transaction the server verifies membership/approver role, device and host not
revoked, exact digest, pending state, and expiry; then it records the actor and
terminal decision. Modified, stale, replayed, unauthorized, or duplicate
decisions never reach the host.

## Media

Uploads require project/thread ownership metadata, declared MIME, byte length,
and optional client SHA-256. The server caps bytes before buffering, sniffs the
supported type, verifies the hash, encrypts the bytes, and stores an immutable
manifest.

Binary uploads use an ASCII-safe `X-Filename` fallback plus a canonical
base64url UTF-8 `X-Filename-Display-B64`. The latter preserves a sanitized
display label without placing Unicode or control characters directly in an
HTTP header. Only PNG, JPEG, WebP, PDF, JSON, and plain text are accepted.

Authenticated downloads support no range or one valid `bytes=start-end`
range. Multiple, suffix-overflow, inverted, and out-of-bounds ranges return
`416` with `Content-Range: bytes */size`. Successful ranges return `206`, exact
`Content-Range`, `Content-Length`, `Accept-Ranges: bytes`, safe MIME, and inline
or attachment disposition as appropriate.

## Push

Push registrations bind provider, opaque token hash, device, and rotation
time. Durable completion/failure/approval events enqueue only:

```json
{ "eventId": "opaque", "state": "attention" }
```

Content, titles, prompts, paths, filenames, and people identifiers are fetched
only after authenticated wake.
