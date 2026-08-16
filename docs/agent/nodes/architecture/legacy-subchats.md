---
{
  "schema_version": 1,
  "id": "architecture.legacy-subchats",
  "title": "Legacy Matrix-thread subchats",
  "kind": "compatibility-contract",
  "summary": "Owns read-compatible legacy agent subchats, their local index, archive state, and explicit loading boundary.",
  "match": {
    "phrases": [
      "legacy agent thread",
      "load previous chats",
      "rename a subchat",
      "thread subchat sidebar"
    ],
    "paths": [
      "docs/AGENT_SUBCHATS_DESIGN.md",
      "lib/ai_stream/agent_subchat.dart",
      "lib/pages/chat_list/agent_room_list_item.dart",
      "test/agent_subchat_test.dart"
    ],
    "symbols": [
      "AgentSubchat",
      "agentSubchatsRoomAccountDataKey",
      "fetchServerAgentSubchats",
      "isTitleManual"
    ]
  },
  "edges": {
    "governed_by": [
      "architecture.agent-projects"
    ],
    "related": [
      "ai.model-switching",
      "performance.timeline-pagination"
    ]
  },
  "evidence": {
    "code": [
      "lib/ai_stream/agent_subchat.dart",
      "lib/pages/chat/chat.dart",
      "lib/pages/chat_list/agent_project_list_item.dart",
      "lib/pages/chat_list/agent_room_list_item.dart"
    ],
    "tests": [
      "test/agent_subchat_test.dart",
      "test/threaded_media_send_test.dart"
    ],
    "docs": [
      "docs/AGENT_SUBCHATS_DESIGN.md"
    ]
  },
  "audience": "repository-default",
  "volatility": "durable"
}
---

# Legacy Matrix-thread subchats

## Applicability

Use this contract only for existing `?thread=<root_event_id>` agent history and
the explicit compatibility UI. New work is governed by the independent-room
project contract.

## Invariants

- `org.mellonchat.subchat` marks legacy roots.
  `org.mellonchat.agent_subchats` is the per-room account-data index and
  `org.mellonchat.archived_subchats` is the local hide state.
- Indexed roots render without loading the parent timeline.
- Server `getThreadRoots` pagination runs only after the user explicitly
  chooses **Load previous chats**.
- Merge index, server roots, and an already-loaded timeline without losing
  manually renamed `isTitleManual` titles or reintroducing archived roots.
- Legacy `conversationKey` is `<room_id>:thread:<root_event_id>` and drafts,
  hydration/model caches, current model, and sends remain scoped to it.
- Preserve thread-root/last-event relations for compatibility, while preventing
  them from leaking into independent project rooms.
- Parent timeline and thread-root diagnostics count real compatibility calls.

## Safe change path

Keep legacy loading behind an explicit action, preserve ordinary user-authored
thread visibility, and prefer completed response snapshots/edits according to
the existing display helpers.

## Pitfalls

The legacy design document describes an earlier recommendation to build new
work as threads. Its opening deprecation notice and the current project design
supersede that recommendation; the document remains useful for compatibility
semantics and history only.

## Verification

Run focused subchat merge/title/archive/display tests and confirm no automatic
parent timeline or thread-root requests from project headers or adapters.
