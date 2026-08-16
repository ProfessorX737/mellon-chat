---
{
  "schema_version": 1,
  "id": "ai.model-switching",
  "title": "Conversation-scoped model switching",
  "kind": "surface-contract",
  "summary": "Owns model catalogue/current-model state, acknowledgement-gated switching, and per-conversation cache boundaries.",
  "match": {
    "phrases": [
      "model picker shows the wrong model",
      "switch models in a subchat",
      "model pill did not update",
      "set the agent model"
    ],
    "paths": [
      "integration_test/model_pill_test.dart",
      "lib/ai_stream/model_catalog.dart",
      "lib/ai_stream/mellonchat_channel_data.dart",
      "lib/pages/chat/chat.dart"
    ],
    "symbols": [
      "ChatController._setModelSilently",
      "ModelCatalog",
      "conversationKey",
      "org.mellonchat.model_request"
    ]
  },
  "edges": {
    "requires": [
      "architecture.agent-projects"
    ],
    "related": [
      "architecture.ai-streaming",
      "architecture.legacy-subchats",
      "observability.debug-logs",
      "operations.case-agent-models"
    ]
  },
  "evidence": {
    "code": [
      "lib/ai_stream/mellonchat_channel_data.dart",
      "lib/ai_stream/model_catalog.dart",
      "lib/pages/chat/chat.dart"
    ],
    "tests": [
      "integration_test/model_pill_test.dart"
    ],
    "docs": []
  },
  "audience": "repository-default",
  "volatility": "durable"
}
---

# Conversation-scoped model switching

## Applicability

Use this contract for the bottom model pill, catalog fetching/caching, current
model hints, silent switching, or model bugs that cross chat boundaries.

## Invariants

- Model operations use Matrix state, not visible chat commands.
  `_setModelSilently` writes `org.mellonchat.model_request` with
  `action: set_model` and waits for `org.mellonchat.model_response`.
- The UI shows the new model only after a response with the matching
  `request_id` and `ok: true`.
- Independent project rooms use the room ID as `conversationKey`. Legacy
  threads use `<room_id>:thread:<root_event_id>`.
- Catalog cache, auto-fetch attempts, drafts, current model, hydration cache,
  and request state are scoped to the conversation key. A legacy request also
  carries thread root/last-event metadata.
- Current hints may arrive through `org.mellonchat.ai_stream.model` or
  `org.mellonchat.channel_data` (`model_picker` / `current_model`), but stale
  state never masquerades as a fresh acknowledgement.
- Matrix state is homeserver-visible; model metadata contains no secrets.

## Safe change path

Compare `thread_root_event_id`, `conversation_key`, `session_id`, and
`request_id`. Preserve room-scoped behavior for independent chats and legacy
thread scoping only for compatibility.

For load-performance bugs, begin with `hydration_cache_restore`,
`open_initial_hydrate_skip_cache`, `thread_hydrate_end`, and
`edit_hydrate_done`; compare scoped identifiers, counts, and latest
visible/display events.

## Verification

Prove a rejected/timed-out switch leaves the old model visible, a successful
matching response updates only the target conversation, and the deployed build
identity matches the scoped debug logs.
