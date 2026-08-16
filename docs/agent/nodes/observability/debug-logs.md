---
{
  "schema_version": 1,
  "id": "observability.debug-logs",
  "title": "Sanitized debug-log loop",
  "kind": "observability-contract",
  "summary": "Owns Mellon Chat's non-blocking, privacy-safe browser diagnostics and local-only log-reading boundary.",
  "match": {
    "phrases": [
      "inspect Mellon debug logs",
      "reproduce with verbose logs",
      "subchat routing logs",
      "web debug log receiver"
    ],
    "paths": [
      "deploy/dev-log-server*.mjs",
      "deploy/nginx.conf",
      "lib/utils/dev_log_sink.dart"
    ],
    "symbols": [
      "DevLogSink",
      "mellon.startup.app_build",
      "mellon.subchat.send_ack"
    ]
  },
  "edges": {
    "related": [
      "ai.model-switching",
      "release.web-deployment",
      "verification.web-e2e"
    ]
  },
  "evidence": {
    "code": [
      "deploy/dev-log-server.mjs",
      "deploy/nginx.conf",
      "lib/utils/dev_log_sink.dart"
    ],
    "tests": [
      "deploy/dev-log-server.test.mjs",
      "test/dev_log_sink_test.dart"
    ],
    "docs": []
  },
  "audience": "repository-default",
  "volatility": "durable"
}
---

# Sanitized debug-log loop

## Applicability

Use this contract for deployed-browser reproductions, build identification,
subchat/model hydration diagnostics, or changes to the web log receiver.

## Invariants

- The browser posts sanitized events to `POST /__mellon_debug_logs`.
- Raw local records live at
  `/tmp/mellon-chat/subchat-routing.jsonl`; keep files and rotations mode
  `0600`.
- Public `GET` is denied. Human/JSON reads are local-only.
- Read the receiver from inside `mellon-chat-dev-log`; a host request to its
  loopback-bound port arrives from the container bridge and is deliberately
  denied.
- Default logging is allowlisted. `?debug_logs=verbose` adds startup, route,
  timeline, and candidate hydration detail for a controlled reproduction.
- `DevLogSink` is non-blocking and must never throw into UI behavior. Failed log
  delivery never changes chat behavior.
- Logs pseudonymize identifiers and must not contain credentials, tokens,
  message bodies, or private account identifiers.

## Safe change path

Filter by the run `session_id` plus the relevant room/thread pseudonyms and
events. Prefer `mellon.subchat.send_ack`,
`mellon.subchat_timing.open_done`, `fetch_rounds`, and build events over noisy
unscoped tails.

## Verification

Run `node --test deploy/dev-log-server.test.mjs` and the focused Dart log-sink
tests, then prove public write/local read behavior and non-blocking failure
handling.
