---
{
  "schema_version": 1,
  "id": "verification.web-e2e",
  "title": "Flutter web end-to-end evidence",
  "kind": "verification-contract",
  "summary": "Owns the autonomous real-browser verification gate and privacy-safe evidence handoff for Mellon Chat web changes.",
  "match": {
    "phrases": [
      "prove the web fix",
      "publish verification report",
      "record a working web demo",
      "test Mellon Chat in a browser"
    ],
    "paths": [
      ".agents/skills/flutter-web-e2e-report/**",
      "integration_test/**",
      "test_driver/**"
    ],
    "symbols": [
      "mellon.browser.build_info",
      "mellon.startup.app_build"
    ]
  },
  "edges": {
    "requires": [
      "skill:flutter-web-e2e-report"
    ],
    "related": [
      "observability.debug-logs",
      "verification.matrix-device-safety",
      "verification.mobile-e2e"
    ]
  },
  "evidence": {
    "code": [
      "deploy/redeploy-web.sh",
      "deploy/nginx.conf",
      "test_driver/integration_test.dart"
    ],
    "tests": [
      "integration_test/**"
    ],
    "docs": [
      ".agents/skills/flutter-web-e2e-report/SKILL.md"
    ]
  },
  "audience": "repository-default",
  "volatility": "durable"
}
---

# Flutter web end-to-end evidence

## Applicability

Use this contract for requested product changes, browser issue diagnosis,
working demos, screenshots/video proof, and release-web verification.

## Invariants

- Definition of done includes an autonomous E2E loop wherever existing access
  permits. Do not delegate routine test steps to Xavier.
- The hot human target stays separate during the isolated loop. Serialize
  builds sharing `.dart_tool`; use a unique build directory, container, profile,
  and free port while preserving the debug proxy and COOP/COEP headers.
- A green test or screenshot alone is insufficient. Browser input, visible
  output, authoritative application/Matrix state, logs, service/network health,
  and exact served build must agree.
- Requested actions unavailable in a test fail the test; they are never silently
  skipped.
- Public evidence is privacy-safe, mobile-friendly, single-scroll, and limited
  to intended artifacts. Manual help is reserved for irreducible login,
  passkey, CAPTCHA, legal agreement, or approval boundaries.

## Safe change path

Use the `flutter-web-e2e-report` skill. It owns build isolation, browser control,
authentication hygiene, evidence capture, H.264 conversion, publication under
`verify.mellon.chat`, range checks, and final handoff.

## Verification

Require exact build identifiers, explicit assertions, sanitized logs, relevant
screenshots, and video when requested/safely feasible. Verify the public report
and at least one published media artifact before returning its link.
