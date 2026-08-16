---
{
  "schema_version": 1,
  "id": "architecture.ai-streaming",
  "title": "AI streaming and response snapshots",
  "kind": "protocol-contract",
  "summary": "Owns AI stream metadata, visible response snapshot selection, tool lifecycle, and independent-room compatibility.",
  "match": {
    "phrases": [
      "AI response streaming",
      "render tool calls",
      "streaming message snapshot",
      "stop button for agent response"
    ],
    "paths": [
      "docs/AI_STREAMING_PROTOCOL.md",
      "lib/ai_stream/ai_message_wrapper.dart",
      "lib/ai_stream/ai_stream_model.dart",
      "lib/ai_stream/ai_streaming_indicator.dart",
      "lib/ai_stream/ai_todo_list.dart",
      "lib/ai_stream/mellon_response.dart",
      "lib/ai_stream/streaming_gpt_markdown.dart",
      "test/agent_subchat_test.dart"
    ],
    "symbols": [
      "AIStreamContent",
      "MellonResponseMeta",
      "latestMellonResponseEvents",
      "mellonResponseContentKey"
    ]
  },
  "edges": {
    "requires": [
      "verification.web-e2e"
    ],
    "related": [
      "ai.model-switching",
      "architecture.agent-projects",
      "observability.debug-logs"
    ]
  },
  "evidence": {
    "code": [
      "lib/ai_stream/ai_stream_model.dart",
      "lib/ai_stream/mellon_response.dart",
      "lib/ai_stream/streaming_gpt_markdown.dart"
    ],
    "tests": [
      "test/agent_subchat_test.dart",
      "test/ai_stream_model_test.dart"
    ],
    "docs": [
      "docs/AI_STREAMING_PROTOCOL.md"
    ]
  },
  "audience": "repository-default",
  "volatility": "durable"
}
---

# AI streaming and response snapshots

## Applicability

Use this contract for `org.mellonchat.ai_stream`,
`org.mellonchat.response`, bot message rendering, tools/todos, streamed text,
or stop behavior. The protocol document is the authoritative external contract.

## Invariants

- A response has a stable `response_id`; visible snapshot messages increase
  `sequence`, and Mellon renders only the newest visible snapshot for that
  response/sender.
- Native snapshots are the current preferred mechanism. Matrix edits remain a
  legacy fallback, not the primary architecture.
- In independent `org.mellonchat.agent_conversation` rooms, room ID is the
  session boundary. Snapshots and media carry no `m.thread` relation or thread
  root.
- Plain `body` remains the compatibility surface for ordinary Matrix clients.
- Only one active tool indicator renders at once. Completed tools become static
  collapsed history.
- Model catalogue state is server-visible Matrix state; it never contains
  secrets.
- Stream activity and media correlation fail closed rather than letting an
  unrelated event terminate a response.

## Safe change path

Preserve forward-compatible parsing, response grouping, final-status ordering,
human-message rendering, and legacy edit support. Do not revive the old plan's
custom renderer or edit-only assumptions without current code/protocol evidence.

## Verification

Run parser/display snapshot tests, exercise streaming/tool/final transitions in
a real browser, and verify visible output agrees with event state and sanitized
logs.
