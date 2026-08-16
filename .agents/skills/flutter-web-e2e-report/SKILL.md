---
name: flutter-web-e2e-report
description: Build, serve, exercise, and verify Mellon Chat's Flutter web application in a real browser, then publish one privacy-safe evidence report with exact build identifiers, assertions, logs, screenshots, and an H.264 video when safe. Use when asked to implement or verify a Flutter web change, diagnose a Mellon Chat browser issue, test the running app, prove a fix, record a working demo, or publish an E2E verification report.
---

# Flutter Web E2E Verification Report

Exercise the real Mellon Chat web application, prove the expected state, and give the human one remote report link. A screenshot or green test alone is insufficient: require agreement between browser input, visible output, application or persisted state, logs, network/service health, and the served build.

## Read the project contract

Before changing or testing anything:

1. Read the root `AGENTS.md` router.
2. Run path-aware context retrieval for the exact claim and likely files:

   ```sh
   node scripts/agent_context.mjs pack \
     --query "<web surface>" \
     --query "<operation or evidence>" \
     --path <likely/repository/file>
   ```

3. Read every DIRECT source and its hard dependencies completely and use every
   required skill. Treat CANDIDATE and RELATED branches as optional review
   leads.
4. Read `deploy/redeploy-web.sh`, `deploy/nginx.conf`,
   `deploy/dev-log-server.mjs`, `web/index.html`, `web/_headers`,
   `test_driver/integration_test.dart`, and the relevant file under
   `integration_test/`.
5. Inspect the current Git status and preserve unrelated work.
6. Inspect live containers, listeners, browser automation, and report services.
   Do not restart a sibling or human-facing server during the isolated loop.

Use the repository-local FVM SDK:

```sh
export PATH="$PWD/.fvm/flutter_sdk/bin:$PATH"
flutter --version
```

The current project contract is:

- Flutter 3.41.1 and Dart 3.11.0 from `.fvm/flutter_sdk`.
- JavaScript release build (`dart2js`) with CanvasKit and source maps.
- Human-facing, always-on release-style nginx: `http://127.0.0.1:8081` and `https://chat.mellon.chat`.
- Local Matrix fixture homeserver: `http://127.0.0.1:6167` when the `conduit` container is running.
- Debug receiver: `http://127.0.0.1:8092/?format=json`, public path `https://chat.mellon.chat/__mellon_debug_logs?format=json`, local file `/tmp/mellon-chat/subchat-routing.jsonl`.
- Report origin: `report_root=/tmp/mellon-chat/verification-share`.
- Public report base: `report_base_url=https://verify.mellon.chat`.
- Range-capable report service: LaunchAgent `com.mellonchat.verify-artifacts` on `127.0.0.1:8766`.

Treat these as discoverable defaults, not excuses to skip a live status check.

## Keep the human server separate

Do not run `./deploy/redeploy-web.sh` during ordinary inner-loop iteration. It replaces the `mellon-chat-web` container and therefore updates the human-facing web target.

Use an isolated run ID, build directory, container name, browser profile, and free localhost port for the agent loop:

```text
/tmp/mellon-chat/web-e2e/<run-id>/build
mellon-chat-e2e-<run-id>
http://127.0.0.1:<free-port>
```

Serialize Flutter builds that share `.dart_tool`. Build with the flags used by `deploy/redeploy-web.sh`: release mode, source maps, local CanvasKit, and the `MELLON_*` build defines. Write a `mellon-build.json` using the same schema. Serve the isolated output through nginx on `mellon-chat-net`, derived from `deploy/nginx.conf`; preserve the debug-log proxy and include the COOP/COEP headers required by local Matrix cryptography. Detect port collisions before launch and stop only the run's own container during cleanup.

When the final isolated gate passes and the user wants the real app updated, deploy only through:

```sh
./deploy/redeploy-web.sh
```

Then verify local `/`, local `config.json`, public `mellon-build.json`, and browser `mellon.startup.app_build` agree on `build_id`, `git_sha`, and dirty state.

## Identify the exact claim and build

Write the user-visible claim before testing. Capture:

- App version from `pubspec.yaml`.
- Full and short Git SHA plus dirty/clean state.
- `build_id`, `build_time`, and `main_js_path` from `mellon-build.json`.
- Flutter and Dart versions.
- `dart2js`/CanvasKit, release or debug mode, and source-map state.
- Browser name/version, isolated URL, and relevant Matrix/OpenClaw versions.
- The browser debug `session_id` used to filter the log file.

Never call a stale server verified. Match the manifest to `mellon.browser.build_info` and `mellon.startup.app_build` before claiming success.

## Run the verification loop

After each meaningful change:

1. Run targeted `flutter analyze` and focused unit/widget tests.
2. Build or restart the isolated web target.
3. Open it in a fresh isolated browser profile with verbose debug logging when diagnosing: `?debug_logs=verbose`.
4. Wait for a positive readiness signal: a rendered `flutter-view`, expected route/state, matching build log, or a concrete API invariant. Do not use blind reload loops.
5. Exercise the behavior with real pointer and keyboard input.
6. Assert visible state and authoritative Matrix/application state.
7. Check browser errors, Dart errors, failed critical requests, debug logs, and service health.
8. Capture the final privacy-safe screenshot only after assertions pass.
9. Clean up fixtures, temporary profiles, isolated containers, secret files, and private captures.

Finish with the complete gate required by `AGENTS.md`, not only the fastest focused test.

## Drive Flutter semantics, not guessed coordinates

Use the active browser-control skill or the project's existing browser wrapper. Probe the live accessibility tree before choosing locators. Flutter may render visible content without ordinary DOM text.

Prefer:

- `Semantics(identifier: ...)` and stable accessibility labels.
- Button, text-field, tooltip, and menu roles.
- Small DOM evaluations, screenshots, and the debug log when the Flutter tree is sparse.

If an interactive surface has no usable semantic target, improve the application semantics. Use coordinates only when derived from a discovered target's geometry. Wait for hydrated rows and overlays to stop moving before interaction.

## Authenticate and manage data safely

For local fixtures, use the existing integration-test account mechanism and homeserver scripts. Do not copy test credentials into this skill, test output, reports, or command lines.

For a real Matrix account:

- List Keychain item metadata first; read a secret only after selecting the exact service/account pair.
- Distinguish login passwords from `Matrix Recovery Code` backup keys.
- Pass secrets through a temporary mode-`0600` define or environment file and delete it when the command exits.
- Use a dedicated temporary browser profile, then log out or delete that profile after evidence capture.
- Never publish credentials, recovery UI, browser storage, access tokens, account identifiers, or unrelated chat history.

The local UI login path is: Sign in, enter and select `http://127.0.0.1:6167`, continue, log in, close backup setup if it appears, and confirm Skip. Do not use Matrix-ID login for local `@…:localhost` accounts.

Do not retry a state-mutating click blindly. Require a cleared composer and/or `mellon.subchat.send_ack` for message-send proof.

## Use logs as evidence

Mellon Chat posts non-blocking browser and app diagnostics to `/__mellon_debug_logs`. Filter `/tmp/mellon-chat/subchat-routing.jsonl` by the run's `session_id`, room/thread identifiers, and the events relevant to the claim.

For subchat work, start with:

```text
mellon.browser.build_info
mellon.startup.app_build
mellon.subchat.send_ack
mellon.subchat_timing.open_done
fetch_rounds
hydration_cache_restore
thread_hydrate_end
edit_hydrate_done
```

Treat uncaught Dart exceptions, `window.onerror`, unhandled promise rejections, failed critical requests, error toasts, broken invariants, or a frozen loading state as failures unless explicitly expected. Sanitize copied excerpts; keep the raw log outside `report_root`.

## Assert authoritative state

For a state-changing action, assert at least one model, Matrix, API, or persisted result in addition to visible output. Examples include the new Matrix event, matching thread root, media download HTTP status, updated model response, visible event-count growth, cleared composer, or persisted route/selection.

For a bug fix, run a negative control when practical and confirm the new check detects the original failure. Restore the fix before the final run. Run timing-, drag-, hover-, or async-sensitive tests repeatedly with retries disabled.

## Capture privacy-safe evidence

Capture the smallest final region that proves the claim. Exclude unrelated conversations, credentials, tokens, recovery information, private identifiers, and browser chrome. Keep full private frames outside `report_root`; delete them once the safe crop exists.

Integration-driver screenshots land in `screenshots/`. Copy only task-specific safe artifacts to `/tmp/mellon-chat/` and remove generated screenshots before handoff.

## Record the final passing run

Record a short video by default for a user-visible web E2E when it can be privacy-safe. This is required when the user asks for a working demo or video. Record only the final passing run, with retries disabled, beginning on a stable screen and holding the final state long enough to understand it.

Use synthetic data for public recordings. For a real-user workflow, tightly frame the relevant UI or omit the video if unrelated private content cannot be excluded; disclose the omission.

The video is a human artifact, not the correctness oracle. Decide whether to keep it from test status, assertions, screenshot, state, logs, network evidence, and health checks. Do not open, play, watch, inspect, transcribe, or analyze the recording itself.

Convert the passing clip to fast-start H.264 MP4:

```sh
ffmpeg -y -i <clip.webm-or-mov> \
  -map 0:v:0 -map '0:a?' \
  -c:v libx264 -pix_fmt yuv420p \
  -crf 22 -preset medium \
  -c:a aac -movflags +faststart \
  <report-run>/demo.mp4
```

Verify without playing it:

```sh
ffprobe -v error -select_streams v:0 \
  -show_entries stream=codec_name,pix_fmt,width,height \
  -of json <report-run>/demo.mp4
```

Require `codec_name=h264` and `pix_fmt=yuv420p`.

## Publish one report

Generate a cryptographically random run ID and create:

```text
/tmp/mellon-chat/verification-share/runs/<run-id>/
```

Publish it as:

```text
https://verify.mellon.chat/runs/<run-id>/
```

Copy `assets/report-template.html` to `index.html` and replace every placeholder. Include, in order:

1. PASS, PARTIAL, or FAIL.
2. Plain-language outcome.
3. Build, exercised workflow, and health cards.
4. Privacy-safe hero screenshot.
5. Exact tested steps and results.
6. Sanitized assertion/state/log evidence.
7. Limitations.
8. Inline `demo.mp4` when safe.
9. `evidence.json`.

Treat the run directory as public. List it before publication and include only intended artifacts.

## Validate remote delivery

Check locally and publicly:

```sh
curl -fsSI "https://verify.mellon.chat/runs/<run-id>/"
curl -fsSI "https://verify.mellon.chat/runs/<run-id>/hero.png"
curl -fsS "https://verify.mellon.chat/runs/<run-id>/evidence.json" | jq -e . >/dev/null
```

For video, require all of the following from the exact public URL:

```sh
curl -fsSI "https://verify.mellon.chat/runs/<run-id>/demo.mp4"
curl -fsS -D - -H 'Range: bytes=0-1' \
  "https://verify.mellon.chat/runs/<run-id>/demo.mp4" -o /dev/null
```

- Normal request: HTTP 200.
- `Content-Type: video/mp4`.
- `Content-Disposition: inline`.
- `Accept-Ranges: bytes`.
- Range request: HTTP 206 with the correct `Content-Range`.

Open the public report at desktop and narrow mobile widths. Confirm no horizontal overflow, correct screenshot scaling, a loadable video element, valid relative links, and identifiers matching the tested build. Do not return the link until every public check passes.

## Hand off

Lead with the verdict and one report link. Summarize the strongest assertion, exact tested build/browser, video inclusion, and any remaining limitation. Do not make the human reconstruct proof from separate artifacts.
