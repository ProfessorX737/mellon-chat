---
{
  "schema_version": 1,
  "id": "architecture.agent-projects",
  "title": "Agent projects and independent conversations",
  "kind": "architecture-contract",
  "summary": "Owns the current Matrix space plus independent encrypted room model for new agent chats.",
  "match": {
    "phrases": [
      "agent project chat",
      "create a new agent task",
      "independent agent conversations",
      "separate OpenClaw sessions"
    ],
    "paths": [
      "docs/AGENT_PROJECTS_DESIGN.md",
      "integration_test/agent_project_rooms_test.dart",
      "lib/ai_stream/agent_project.dart",
      "lib/pages/chat_list/agent_project_list_item.dart",
      "test/agent_project_test.dart"
    ],
    "symbols": [
      "AgentProjectIndex",
      "agentConversationStateType",
      "createAgentProjectConversation",
      "isAgentConversationRoom"
    ]
  },
  "edges": {
    "requires": [
      "verification.web-e2e"
    ],
    "related": [
      "ai.model-switching",
      "architecture.legacy-subchats",
      "architecture.matrix-free-v2"
    ]
  },
  "evidence": {
    "code": [
      "lib/ai_stream/agent_project.dart",
      "lib/pages/chat/chat.dart",
      "lib/pages/chat_list/agent_project_list_item.dart",
      "lib/pages/chat_list/chat_list_body.dart"
    ],
    "tests": [
      "integration_test/agent_project_rooms_test.dart",
      "test/agent_project_test.dart"
    ],
    "docs": [
      "docs/AGENT_PROJECTS_DESIGN.md"
    ]
  },
  "audience": "repository-default",
  "volatility": "durable"
}
---

# Agent projects and independent conversations

## Applicability

This is the current storage and routing contract for newly created agent chats.
[`docs/AGENT_PROJECTS_DESIGN.md`](../../../../docs/AGENT_PROJECTS_DESIGN.md) is
the authoritative protocol/design reference.

## Invariants

- A project is a Matrix `m.space` with
  `org.mellonchat.agent_project` version 2 state. It is a folder and context
  boundary, never a timeline.
- Each user-visible chat is its own encrypted child room with
  `org.mellonchat.agent_conversation` version 1 state and
  `session_scope: room`.
- The child room ID is the OpenClaw/OpenAI session boundary. New routes are
  `/rooms/<child_room_id>` with no `thread` query or `m.thread` relation.
- The project/conversation markers are server-visible routing metadata. Never
  store project instructions, files, secrets, or chat content in them.
- Parsers fail closed. Project and child markers must be owner-authored;
  conversation classification also requires encryption.
- Room creation includes the conversation marker atomically, chooses a known
  stable room version (prefer v12, then v11), and grants the agent only ordinary
  timeline sending plus `org.mellonchat.model_response`.
- Room synchronization waits for real marker/encryption state rather than a
  merely non-null SDK room stub.
- The child marker is authoritative recovery data when the non-atomic
  `m.space.child` write fails. Concurrent duplicate projects reconcile
  deterministically.
- New chats retain **New chat** until an explicit rename; prompt text is not
  copied into server-visible room state. Archive hides without deleting/leaving.
- Project list rendering uses already-synced state and does not implicitly load
  timelines, space hierarchy, or thread roots.

## Safe change path

Preserve the compatibility adapter for legacy agent DMs, the sidebar fallback
grouping for marked children, least-privilege state, encryption readiness, and
bounded reconciliation. Never copy legacy encrypted history into a new room.

## Required verification

Prove `activeThreadId == null`, no `thread` query or thread relation, distinct
project/legacy/conversation room IDs, zero parent timeline or `/threads`
requests, room-scoped text/model/media, separate sessions across two chats,
stable reopen behavior, and clean browser/Matrix/OpenClaw/app logs. In-process
counters are not a substitute for inspecting real network traffic.
