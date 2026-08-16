---
{
  "schema_version": 1,
  "id": "release.web-deployment",
  "title": "Web build and deployment",
  "kind": "release-contract",
  "summary": "Owns the release-style Mellon Chat web target, deployment boundary, and served-build identity checks.",
  "match": {
    "phrases": [
      "deploy Mellon Chat web",
      "inspect the real web app",
      "redeploy chat.mellon.chat",
      "release web UI"
    ],
    "paths": [
      "deploy/nginx.conf",
      "deploy/redeploy-web.sh",
      "deploy/run-web-container.sh",
      "web/**"
    ],
    "symbols": [
      "MELLON_BUILD_ID",
      "mellon.startup.app_build"
    ]
  },
  "edges": {
    "requires": [
      "build.flutter-toolchain",
      "skill:mellon-release",
      "verification.web-e2e"
    ],
    "related": [
      "observability.debug-logs"
    ]
  },
  "evidence": {
    "code": [
      "deploy/redeploy-web.sh",
      "deploy/run-web-container.sh",
      "deploy/nginx.conf",
      "web/index.html"
    ],
    "tests": [
      "deploy/dev-log-server.test.mjs"
    ],
    "docs": [
      "pubspec.yaml"
    ]
  },
  "audience": "repository-default",
  "volatility": "operational"
}
---

# Web build and deployment

## Applicability

Use this contract for the real release-style Mellon Chat web app, its nginx
container, public tunnel, build manifest, or cache-busted bundle.

## Invariants

- The human target is `mellon-chat-web` on `127.0.0.1:8081` and
  `https://chat.mellon.chat`.
- Update that target through `./deploy/redeploy-web.sh`; do not substitute an ad
  hoc static server.
- Inner-loop E2E uses isolated build/container/profile/port resources and does
  not replace the human target.
- COOP/COEP headers and the debug-log proxy are part of the runtime contract.
- `mellon-build.json`, the browser build log, and the served JavaScript must
  identify the same build. Its `app_version` comes from `pubspec.yaml`, not the
  iOS or Android store build number.

## Safe change path

Use the `mellon-release` skill for deployment steps and the
`flutter-web-e2e-report` skill for the isolated gate and final evidence.

## Verification

Require successful local `/` and `config.json` checks, public
`mellon-build.json`, a real browser render, and matching `build_id`/`git_sha` in
`mellon.startup.app_build`.
