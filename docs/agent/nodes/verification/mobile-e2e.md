---
{
  "schema_version": 1,
  "id": "verification.mobile-e2e",
  "title": "Mobile simulator and device verification",
  "kind": "verification-contract",
  "summary": "Owns authenticated iOS/Android probes, reliable send assertions, and privacy-safe mobile evidence.",
  "match": {
    "phrases": [
      "run Android emulator test",
      "test Mellon Chat on iOS simulator",
      "verify mobile message send",
      "mobile smoke test"
    ],
    "paths": [
      "integration_test/openclaw_mobile_smoke_test.dart",
      "lib/utils/background_push.dart"
    ],
    "symbols": [
      "E2E_DISABLE_NOTIFICATION_PERMISSION",
      "openclaw_mobile_smoke_test"
    ]
  },
  "edges": {
    "related": [
      "performance.timeline-pagination",
      "release.android-play",
      "verification.matrix-device-safety",
      "verification.web-e2e"
    ]
  },
  "evidence": {
    "code": [
      "lib/utils/background_push.dart"
    ],
    "tests": [
      "integration_test/openclaw_mobile_smoke_test.dart"
    ],
    "docs": []
  },
  "audience": "repository-default",
  "volatility": "durable"
}
---

# Mobile simulator and device verification

## Applicability

Use this contract for iOS Simulator or Android emulator/device probes, Flutter
Drive smoke tests, authenticated message sends, or mobile screenshots.

## Invariants

- Pass existing test-account values through a temporary mode-`0600`
  `--dart-define-from-file`; do not rely on persisted simulator login or expose
  values in process arguments.
- Pass `--dart-define=E2E_DISABLE_NOTIFICATION_PERMISSION=true` to
  `flutter drive`; native permission sheets are outside Flutter widget control.
- Use `flutter drive --no-dds` on Android when the VM service appears but its
  localhost ADB forward never does.
- Dismiss push/device-warning surfaces before actions and evidence.
- A send passes only with a cleared composer and/or the scoped
  `mellon.subchat.send_ack`. Do not suppress missed-tap warnings. If Send has
  become Stop, wait/stop or use another conversation before proving send.
- Integration screenshots initially land in repository `screenshots/`; copy
  task-specific safe artifacts to `/tmp/mellon-chat/` and remove generated test
  captures before handoff.
- Mobile `DevLogSink` evidence is in `flutter drive` stdout, not the browser
  receiver.

## Safe change path

Use localized `L10n` labels rather than hard-coded visible strings, including
Unicode punctuation such as **Load more…**. A test must fail when its requested
action is unavailable.

## Verification

Require load/history, real input, send acknowledgement, response, reopen, and
visible-state assertions appropriate to the change.
