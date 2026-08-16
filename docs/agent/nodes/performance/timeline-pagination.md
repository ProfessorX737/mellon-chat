---
{
  "schema_version": 1,
  "id": "performance.timeline-pagination",
  "title": "Timeline pagination and Android performance",
  "kind": "performance-contract",
  "summary": "Owns bounded encrypted-history loading, single-flight requests, and trustworthy Android hang diagnostics.",
  "match": {
    "phrases": [
      "Android app freezes going back",
      "load more chat history",
      "timeline pagination is slow",
      "trace a mobile CPU hang"
    ],
    "paths": [
      "lib/pages/chat/chat.dart",
      "lib/pages/chat/chat_event_list.dart",
      "lib/utils/matrix_sdk_extensions/filtered_timeline_extension.dart"
    ],
    "symbols": [
      "filterByVisibleInGui",
      "historyRequestInFlight",
      "requestHistory"
    ]
  },
  "edges": {
    "requires": [
      "verification.mobile-e2e"
    ],
    "related": [
      "architecture.legacy-subchats",
      "observability.debug-logs"
    ]
  },
  "evidence": {
    "code": [
      "lib/pages/chat/chat.dart",
      "lib/pages/chat/chat_event_list.dart",
      "lib/utils/matrix_sdk_extensions/filtered_timeline_extension.dart"
    ],
    "tests": [
      "integration_test/openclaw_mobile_smoke_test.dart",
      "test/agent_project_test.dart"
    ],
    "docs": []
  },
  "audience": "repository-default",
  "volatility": "durable"
}
---

# Timeline pagination and Android performance

## Applicability

Use this contract for history loading, Back-navigation stalls, encrypted event
decryption pressure, or Android resource diagnosis.

## Invariants

- Timeline history requests are single-flight and are never scheduled from
  widget builds. Rebuild-triggered pagination can saturate one CPU core.
- Explicit encrypted-history pages stay bounded. A 100-event request can stall
  synchronous Matrix decryption/database work; the established manual page is
  10 events with bounded rounds.
- Pagination success is growth in `filterByVisibleInGui`, not merely raw Matrix
  event count; edits/state/subchat metadata may be invisible.
- Reproduce once under `flutter drive`, then confirm suspected performance in a
  normal debug/release app with authenticated state preserved.
- `convertFlutterSurfaceToImage` can add black frames and test-only overhead.
- Use `adb shell top` for frequent samples. Repeated `dumpsys meminfo` forces
  explicit GCs, so collect memory only before and after the action.

## Safe change path

Capture `adb logcat`, periodic `top`, before/after memory, and timed screenshots
together. Keep request scope active, bounded, and observable; do not infer a
production hang solely from driver behavior.

## Verification

Assert visible event growth, request single-flight behavior, bounded rounds,
responsive navigation, and the absence of repeated build-triggered loads.
