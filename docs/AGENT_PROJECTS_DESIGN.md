# Agent projects and independent conversations

## Status

This is the current storage model for newly created agent chats. Matrix-thread
subchats remain a read-compatible legacy format; they are not used for new
work.

## Product model

- A project is a Matrix `m.space` carrying
  `org.mellonchat.agent_project` state.
- A chat inside that project is its own encrypted Matrix room carrying
  `org.mellonchat.agent_conversation` state.
- The project space is a folder and context boundary, not a chat timeline.
- A conversation room ID is the OpenClaw/OpenAI conversation boundary.
- Mellon routes a project chat as `/rooms/<conversation_room_id>` with no
  `thread` query parameter.

This maps the product to the same broad shape used by ChatGPT Projects and
Codex workspaces: shared project context groups independent conversations; one
parent transcript is not scanned to reconstruct every chat.

## Project marker (v2)

The empty-state-key event `org.mellonchat.agent_project` is stored on a real
Matrix space:

```json
{
  "version": 2,
  "kind": "agent_project",
  "agent_user_id": "@agent:example.org",
  "created_at": "2026-07-18T00:00:00.000Z",
  "legacy_room_id": "!optional-legacy-room:example.org"
}
```

`legacy_room_id` is optional and only links the old agent DM so its historical
threads remain accessible. Project instructions, files, secrets, and user
content must not be stored in the unencrypted space marker.
Room IDs, bot IDs, timestamps, space names, and space-child edges are Matrix
state metadata and remain visible to the homeserver; only conversation timeline
content is end-to-end encrypted.

## Conversation marker (v1 routing protocol)

The empty-state-key event `org.mellonchat.agent_conversation` is included
atomically in each child room's creation request:

```json
{
  "version": 1,
  "kind": "agent_conversation",
  "session_scope": "room",
  "project_room_id": "!project:example.org",
  "agent_user_id": "@agent:example.org",
  "created_at": "2026-07-18T00:00:00.000Z"
}
```

Parsers fail closed when a required discriminator or identifier is missing or
invalid. Unknown fields are ignored for forward compatibility. The marker has
no Matrix thread-root identifier.

The OpenClaw Matrix bridge preserves direct-message access semantics for the
two-person room, but resolves both ordinary inbound messages and model-picker
requests against a room peer. Two project rooms therefore produce distinct,
stable agent sessions.

## Creation and recovery

1. Lazily create the project space when a user first starts new work from a
   legacy agent DM.
2. Create an encrypted private room, invite the project's agent, and include
   the v1 conversation marker in `initial_state`.
   Negotiate a known stable room version from `m.room_versions`: prefer v12,
   otherwise v11. In v12 the creator has infinite power and must be omitted
   from the `users` map; in v11 the creator is explicitly level 100. The agent
   has level 50 only for ordinary timeline messages and
   `org.mellonchat.model_response`. All other state changes, invites,
   moderation, and renames remain creator-only.
3. Add the room as an `m.space.child`.
4. Wait for the agent to join, then open the child room without a thread query.

Room creation is not considered synchronized merely because the SDK can return
a non-null room object. On slower devices the room can appear while its state is
still being applied. Project creation waits for the space creation event and v2
owner marker; conversation creation waits for its owner marker and encryption
state. Both waits are driven by room-state/sync signals, are bounded, and emit
sanitized hydration timing diagnostics. The project marker is also the space's
non-chat preview event, preventing Matrix's generic limited-timeline fallback
from requesting `/messages` for a container that deliberately has no transcript.

Room creation and the space-child link are not one atomic Matrix operation.
The child marker is authoritative recovery data: the sidebar groups a valid
marked room under its referenced project even when the space edge failed, so a
reconciler can repair the edge later without losing the session mapping.

Concurrent first-use creation is reconciled deterministically by the oldest
project marker and room ID. Marked child rooms and archive keys are merged into
that canonical project before duplicate spaces are left.

New rooms retain the generic **New chat** name until the user explicitly
renames them. Mellon deliberately does not copy prompt text into `m.room.name`:
room names are server-visible Matrix state even when messages are encrypted.

Archiving is user account data and hides a room without deleting messages or
leaving the room.

## Legacy compatibility

- Existing `?thread=<root_event_id>` routes keep working.
- Indexed legacy threads render without loading the parent timeline.
- Server thread roots are fetched only after the user explicitly chooses
  **Load previous chats**.
- Legacy history is never copied into a new room. Copying would not preserve
  Matrix event identity, signatures, sender authenticity, or encryption.

## Performance and correctness invariants

Opening an independent project chat must prove all of the following:

- `activeThreadId == null`;
- the URL has no `thread` query;
- the conversation room differs from the project and legacy room;
- no parent timeline is opened;
- no Matrix `/threads` or `m.thread` relation request is made;
- text, model state, uploads, and generated media use the child room with no
  thread relation;
- two child rooms keep separate OpenClaw sessions and responses;
- reopening a child returns to the same room/session;
- browser, Matrix, OpenClaw, and application logs report no uncaught error.

The app has instrumented counters around the known legacy parent-timeline and
thread-root call sites. Final web verification must additionally inspect real
network traffic, because in-process counters are not a complete HTTP oracle.

The legacy thread implementation remains generic Matrix functionality. New
project-chat verification must use the independent-room path and must fail if
it silently falls back to a thread.
