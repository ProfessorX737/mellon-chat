# Mellon Chat Agent Notes

## Note Hygiene

Keep `AGENTS.md` lean. Add only durable rules or facts that are likely to help
future sessions, prefer short entries, and avoid archiving transient debugging
details once the issue is resolved.

## Daniel's OpenClaw Agent

Daniel uses the OpenClaw `case-agent` (CASE), workspace
`/Users/xavier/.openclaw/workspace-case`, and Matrix account label `case`. As of
July 18, 2026, CASE's primary, sub-agent, heartbeat, and existing stored-session
model overrides were set to `openai/gpt-5.6-sol`; Claude remains only as the
per-agent fallback.

For future CASE model upgrades, update all inheritance surfaces together:
`models.providers.openai` plus `agents.defaults.models`, the CASE `model`,
`subagents.model`, and `heartbeat.model`, and existing CASE session
`modelOverride` / `providerOverride` values. Also update `CODEX_PROXY_MODELS` in
`/Users/xavier/Library/LaunchAgents/ai.openclaw.openai-codex-api-proxy.plist`.
A launchd `kickstart` does not reload changed plist environment variables; use
`bootout` + `bootstrap`, then verify `/v1/models`,
`openclaw models status --agent case-agent`, a live response's provider/model
metadata, and `openclaw status --deep` Matrix health.

Do not treat `openclaw agent --agent case-agent --session-id ...` as a
disposable verification session: it still uses `agent:case-agent:main` and
appends to Daniel's real main transcript. Prefer non-mutating checks, or remove
the exact test records and restore prior session metadata afterward.

## Build And Release

Use the repo-local FVM Flutter first:

```sh
export PATH="$PWD/.fvm/flutter_sdk/bin:$PATH"
flutter --version
```

The repo's `.fvm/flutter_sdk` points at `/Users/xavier/fvm/versions/3.41.1`.
`/Users/xavier/fvm` is a symlink to the external SSD at
`/Volumes/MacMiniSSD - Data/OffloadedFromInternal/xavier/home/fvm`, so the SSD
must be mounted before building.

Do not reuse App Store Connect build numbers. Build `0.1.0 (3554)` was assigned
to the TestFlight Company and External groups on July 14, 2026, so future
uploads should use a higher build number unless App Store Connect says
otherwise.

### Web

When Xavier wants to inspect a web UI change on the real app, prefer
`./deploy/redeploy-web.sh` over ad hoc local static serving. The script builds
release web, cache-busts `main.dart.js`, reloads/starts the `mellon-chat-web`
nginx container on `127.0.0.1:8081`, and relies on the existing tunnel. After it
runs, verify `curl -fsSI http://127.0.0.1:8081/` and
`curl -fsS http://127.0.0.1:8081/config.json` before handing back.
Also check `https://chat.mellon.chat/mellon-build.json`, render the public URL in
a browser, and match its `build_id` / `git_sha` to `mellon.startup.app_build` in
the debug log. The manifest's `app_version` comes from `pubspec.yaml`; it is not
the iOS or Android store build number.

### iOS

There are repo scripts:

- `scripts/build-ios.sh`: legacy helper that ends with `flutter build ipa --release`.
- `scripts/release-ios-testflight.sh`: mutates dependencies/pods and then runs
  Fastlane. It previously reached the Apple ID prompt, so prefer Transporter
  unless the user explicitly wants Fastlane auth.

Known-good manual build:

```sh
export PATH="$PWD/.fvm/flutter_sdk/bin:$PATH"
flutter clean
flutter pub get
flutter build ipa --release --build-name=0.1.0 --build-number=<next_build_number>
```

Before Transporter, verify the IPA `Info.plist` has the intended
`CFBundleShortVersionString` and `CFBundleVersion`. On June 6, 2026,
`flutter build ipa --build-number=3548` produced an IPA with
`CFBundleVersion=1`; the corrected build used an Xcode archive/export with
`CURRENT_PROJECT_VERSION=3548` and `MARKETING_VERSION=0.1.0`.

Output:

```sh
build/ios/ipa/Mellon Chat.ipa
```

Upload path: open the IPA in Transporter and deliver it from there. Do not store
Apple ID credentials in repo notes.

After upload processing finishes, verify the intended build in App Store
Connect > TestFlight > iOS. `Ready to Submit` means the build can be used by an
internal group but external testing has not started. To release externally, add
the External group, provide `What to Test`, keep automatic notification enabled
unless Xavier asks otherwise, and submit. Do not stop at the successful action:
reopen the builds list and confirm the build says `Testing` and shows both the
Company and External groups.

In App Store Connect's final `What to Test` dialog, the editable control is a
`contenteditable` element rather than the background textarea. If browser
automation fills the apparent textbox but submission remains disabled, scope
the locator to the dialog and target its visible `[contenteditable=true]`.

### Android

Use the repo-local FVM Flutter and the local Android SDK:

```sh
export PATH="$PWD/.fvm/flutter_sdk/bin:$HOME/Library/Android/sdk/cmdline-tools/latest/bin:$PATH"
export ANDROID_HOME="$HOME/Library/Android/sdk"
export ANDROID_SDK_ROOT="$HOME/Library/Android/sdk"
export JAVA_HOME="/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home"
flutter doctor -v
```

The local Android SDK was set up on June 5, 2026. A healthy setup had Android
SDK 36, Java 17, accepted Android licenses, and these on-demand packages already
installed/cached by the first release build: platform/build-tools 36, platform
35/34/33/31, build-tools 35, NDK 28.2.13676358, NDK 27.0.12077973, and CMake
3.22.1. If another first-build-style setup error appears, install the missing
package with `sdkmanager --sdk_root="$HOME/Library/Android/sdk" ...` and rerun
`flutter doctor -v`.

Known-good Play Store app bundle build:

```sh
flutter build appbundle --release --target-platform android-arm,android-arm64 \
  --build-name=2.4.0 --build-number=<next_build_number>
```

Prefer passing `--build-name` and `--build-number` explicitly so `pubspec.yaml`
does not need to be mutated for a release. Internal testing used
`3547 (2.4.0)` on June 5, 2026; Google Play then consumed version code `3548`
during a June 6 upload attempt, and `3549 (2.4.0)` was prepared after that.
`3551 (2.4.0)`, `3552 (2.4.0)`, and `3553 (2.4.0)` were published to
internal testing on July 13, 2026. `3554 (2.4.0)` was published on July 14,
2026, so use a version code higher than `3554` next time.

Output:

```sh
build/app/outputs/bundle/release/app-release.aab
```

The release signing config reads `android/key.properties`, which should stay
untracked. The keystore lives at `android/app/mellon-release.keystore`.

There are existing Android/Fastlane scripts, but do not use them by default:
`scripts/prepare-android-release.sh` installs/runs Fastlane and mutates
`pubspec.yaml` after querying Google Play, and `android/fastlane/keys.json` is
not present locally. The manual `flutter build appbundle ...` plus Play Console
upload path is currently the lower-risk release path.

For Google Play internal testing, use the Play Console developer/app URL:

```sh
https://play.google.com/console/u/0/developers/8695014147651820678/app/4974249455423960822/app-dashboard
```

Use the Chrome profile that already has Play Console access. A signed-in Google
account without developer access redirects to Play Console signup.

Upload path: go to Test and release > Testing > Internal testing, create a new
release, upload `build/app/outputs/bundle/release/app-release.aab`, continue to
Preview and confirm, then use `Save and publish` for internal testing only after
the user confirms. On the June 5, 2026 upload, Play showed no device support
losses for version `3547 (2.4.0)`.

After publishing, independently confirm that the latest release says `Available
to internal testers`. In the track's Testers tab, verify that the Google account
selected on the Android device belongs to the tester list, then use this opt-in
page before opening the Play Store listing:

```sh
https://play.google.com/apps/internaltest/4699562639328216790
```

The device flow is opt in, open the Play Store listing, then tap Update or
Install. A Play Console release alone does not prove that this path works. When
Xavier is remote and asks for it, send the exact opt-in link to his own inbox
using Gmail self-delivery (`to: me`) rather than waiting for a Play-generated
email.

### macOS

`scripts/build-macos.sh` exists, but it only runs `flutter build macos --release`
and still prints the old `FluffyChat.app` name. For a local unsigned-ish release
app, this worked:

```sh
export PATH="$PWD/.fvm/flutter_sdk/bin:$PATH"
flutter build macos --release --build-name=0.1.0 --build-number=<next_build_number>
```

Local app output:

```sh
build/macos/Build/Products/Release/Mellon Chat.app
```

For an App Store Connect/Transporter package, use an Xcode archive/export flow.
Automatic signing worked; forcing `CODE_SIGN_IDENTITY=Apple Distribution`
caused CocoaPods signing conflicts.

```sh
export PATH="$PWD/.fvm/flutter_sdk/bin:$PATH"
rm -rf build/macos/archive build/macos/export

xcodebuild \
  -workspace macos/Runner.xcworkspace \
  -scheme Runner \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$PWD/build/macos/archive/Runner.xcarchive" \
  archive \
  -allowProvisioningUpdates \
  DEVELOPMENT_TEAM=2C95M5M4MV \
  FLUTTER_BUILD_NAME=0.1.0 \
  FLUTTER_BUILD_NUMBER=<next_build_number>

cat > /tmp/mellon-macos-export.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>app-store-connect</string>
  <key>destination</key>
  <string>export</string>
  <key>teamID</key>
  <string>2C95M5M4MV</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>stripSwiftSymbols</key>
  <true/>
  <key>uploadSymbols</key>
  <true/>
</dict>
</plist>
PLIST

xcodebuild \
  -exportArchive \
  -archivePath "$PWD/build/macos/archive/Runner.xcarchive" \
  -exportPath "$PWD/build/macos/export" \
  -exportOptionsPlist /tmp/mellon-macos-export.plist \
  -allowProvisioningUpdates
```

Package output:

```sh
build/macos/export/Mellon Chat.pkg
```

Open it in Transporter:

```sh
open -a Transporter "build/macos/export/Mellon Chat.pkg"
```

Only click Deliver after the user confirms the upload.

### Cleanup And Space Notes

Safe generated cleanup after a release:

```sh
rm -rf .dart_tool build/macos/archive build/web build/native_assets
```

Keep `build/macos/export/Mellon Chat.pkg` if the macOS package still needs to be
uploaded. The iOS/macOS build process can also refill simulator caches. If disk
space gets tight, inspect first with `du -sh`, then ask before deleting or
moving anything non-generated.

## Debug Logs

Mellon Chat has a lightweight web debug-log loop for reproductions on the deployed app.

- Client logger: `lib/utils/dev_log_sink.dart`
- Receiver/server: `deploy/dev-log-server.mjs`
- Browser endpoint: `POST /__mellon_debug_logs`
- Local log file: `/tmp/mellon-chat/subchat-routing.jsonl`
- Human/JSON reads are intentionally local-only. The public endpoint accepts
  sanitized browser `POST`s but returns `403` for `GET`.

Useful local commands:

```sh
tail -n 200 /tmp/mellon-chat/subchat-routing.jsonl
docker exec mellon-chat-dev-log node -e \
  'fetch("http://127.0.0.1:8092/?format=json").then(r => r.text()).then(console.log)'
```

Because the receiver runs in a container, a host request to the loopback-bound
port arrives from the container bridge and is deliberately denied. Read it from
inside `mellon-chat-dev-log`, and keep log files/rotations mode `0600`.

Default deployed logging is intentionally allowlisted so normal use is not too
noisy. For a deep reproduction, open the app with `?debug_logs=verbose` to
include startup, route, timeline, and per-candidate hydration logs.

## Code Map For Agent/Subchat Work

- `lib/ai_stream/agent_project.dart`: v2 agent project (`m.space`) and canonical
  v1 independent-conversation room markers. New agent chats are encrypted child
  rooms whose room ID is the OpenClaw/OpenAI session boundary; project spaces
  are folders, never chat timelines. New routes must not include `?thread=`.
- `lib/pages/chat_list/agent_project_list_item.dart`: project header and child
  room UI. It uses already-synced state and must not automatically call
  `getTimeline`, `getSpaceHierarchy`, or `getThreadRoots`; legacy roots load only
  after an explicit user action.
- `lib/ai_stream/agent_subchat.dart`: canonical helpers for subchat root metadata
  (`org.mellonchat.subchat`), the room account-data index
  (`org.mellonchat.agent_subchats`), archived local hides
  (`org.mellonchat.archived_subchats`), Matrix `getThreadRoots` merging, and
  active AI stream state per thread. Preserve manual `isTitleManual` titles and
  archive filtering when changing sidebar behavior.
- `lib/pages/chat_list/agent_room_list_item.dart`: compatibility adapter for an
  unmigrated agent DM. New task creates/opens a v2 project child room; parent
  timeline and thread-root loading are explicit legacy actions only.
- `lib/pages/chat_list/chat_list_body.dart`: groups project child rooms under
  `AgentProjectListItem`, hides them from the top level only while their project
  is present, and preserves legacy `?thread=` routes.
- `lib/pages/chat/chat.dart`: `activeThreadId` comes from the route query,
  `conversationKey` is either the room id or `<room_id>:thread:<root_event_id>`,
  and sends pass Matrix `threadRootEventId` / `threadLastEventId`. Drafts,
  hydration cache, model catalog cache, and model state are scoped by that key.
- `lib/ai_stream/model_catalog.dart`, `lib/ai_stream/mellonchat_channel_data.dart`,
  and `lib/ai_stream/mellon_response.dart`: parse/cache model picker state,
  current-model hints, and visible response snapshots. Model switching uses
  Matrix state events, not chat text.
- `test/agent_subchat_test.dart`: focused unit coverage for subchat merge,
  manual rename, completed-stream edit preference, and native response snapshot
  display regressions. `integration_test/openclaw_mobile_smoke_test.dart`
  covers mobile history/send/reopen smoke when local test-account
  `--dart-define` values are available.

Independent project-chat E2E must assert `activeThreadId == null`, no `thread`
query or `m.thread` relation, zero parent timeline/thread-root requests, and
separate room/session behavior across two chats. Preserve legacy thread routes
for read compatibility; do not copy old encrypted history into new rooms.

## Matrix-Free Codex MVP Direction

Treat a future Matrix-free Mellon v2 as an isolated, clean implementation, not
an incremental Matrix adapter migration: v2 must have no Matrix dependencies or
Matrix-shaped domain types, while the current app remains untouched until one
fully verified cutover. Reuse a version-pinned open-source Codex app-server and
generated schema for the agent runtime, but keep it host-local over stdio or a
Unix socket behind an authenticated outbound Mellon host/relay; its public
WebSocket transport is not the mobile protocol and must not be internet-exposed.
The proprietary OpenAI clients and secure relay are not reusable source.

## End-To-End Verification

Repository skill: `.agents/skills/flutter-web-e2e-report/SKILL.md`. Use it for
Flutter web browser verification, working demos, and public evidence reports.
The human hot-running web target is the release-style `mellon-chat-web` nginx
container on `127.0.0.1:8081` / `chat.mellon.chat`; do not replace it during an
isolated agent loop, and update it only with `./deploy/redeploy-web.sh` after the
isolated gate passes. Use a unique `/tmp/mellon-chat/web-e2e/<run-id>` build,
container, browser profile, and free port for agent iteration; serialize builds
that share `.dart_tool` and preserve the debug-log proxy plus COOP/COEP headers.

Verification publication uses
`report_root=/tmp/mellon-chat/verification-share` and
`report_base_url=https://verify.mellon.chat`. For remote video, publish only a
privacy-safe fast-start H.264/yuv420p `demo.mp4` in the run directory and require
HTTP 200, inline `video/mp4`, byte ranges, and a public HTTP 206 range response.

For requested product changes and releases, definition of done includes an
autonomous end-to-end verification loop wherever existing access permits. Do
not make Xavier perform routine test steps: deploy the real target, exercise the
affected workflow on web and relevant mobile platforms, inspect logs, verify
store/deployment status, and collect evidence. Ask for manual help only for an
irreducible login, passkey, CAPTCHA, legal agreement, or approval boundary.

Prefer one mobile-friendly, single-scroll report page per run. Include a concise
summary, exact build identifiers, tested steps and outcomes, inline screenshots
and videos, and relevant filtered logs so Xavier can review everything from one
link without opening separate artifacts.

Use `https://verify.mellon.chat/runs/<unguessable-run-id>/` for remote-shareable
verification artifacts. The hostname is routed through the existing Cloudflare
tunnel to `http://127.0.0.1:8766`, served from
`/tmp/mellon-chat/verification-share` by LaunchAgent
`com.mellonchat.verify-artifacts`. Put screenshots, logs, and any `.mp4`
walkthroughs in a per-run directory with an `index.html`, then verify the page
and at least one image/video with `curl -I https://verify.mellon.chat/...`
before reporting the link. If Xavier asks for video proof, record a short
simulator/browser walkthrough when feasible and include it on that page.

For local Mellon Chat web checks, use the current auth path: Sign in, enter and
select `http://127.0.0.1:6167`, continue, log in, then close the backup/SSSS
setup and confirm Skip. Do not use Matrix-ID login for local `@...:localhost`
accounts; it tries `https://localhost`. Older integration helpers that wait for
the intro text `Let's start` are stale for the current login screen.

### Matrix Device Verification

The "One of your devices is not verified" snackbar is driven by own-user device
keys in `client.userDeviceKeys[client.userID]?.deviceKeys`, not only by the
server's `/devices` session list. Clearing browser storage can leave server-side
Matrix devices behind, and `deleteDevices` logs those sessions out. If a real
user's active session might be in the list, prefer marking current unblocked
own-device keys verified with `DeviceKeys.setVerified(true)`; it clears the
warning without ending anyone's session.

Flutter web can expose little useful DOM text, and Browser `domSnapshot()` may
fail with `incrementalAriaSnapshot`; use screenshots, small DOM evaluations,
and `/tmp/mellon-chat/subchat-routing.jsonl` as the web log source of truth.
Filter by `session_id`, `mellon.subchat.send_ack`,
`mellon.subchat_timing.open_done`, and `fetch_rounds`.
Local web runs need `Cross-Origin-Opener-Policy: same-origin` and
`Cross-Origin-Embedder-Policy: require-corp` for Matrix cryptography. If a web
integration driver logs `runApp` but the page remains on the static splash with
no `flutter-view`, treat the driver harness as failed and verify through a
normal header-enabled web run.

For OpenClaw-in-Mellon browser-control checks, the OpenAI Codex API proxy needs
to run Codex with full filesystem sandbox access. If nested `openclaw browser`
calls report `gateway closed (1006)` even though the Chrome extension says
`relay-ok`, inspect/reload the proxy LaunchAgent environment before debugging
Mellon code.

For simulator probes, pass the repo's existing local test-account
`--dart-define` values instead of relying on persisted simulator login. Dismiss
push warnings and device-verification snackbars before actions/screenshots.
Matrix Keychain entries are not uniform across accounts. Possible service names
include `Matrix Login` (password), `Matrix Homeserver` (homeserver), `Matrix
Access Token` (token), and `Matrix Recovery Code` (chat-backup recovery key, not
a login password). Some accounts only have login/recovery-code entries; do not
assume a missing homeserver or access token means the username is wrong. Select
entries with matching Keychain account metadata, and do not record discovered
account names or secret values in `AGENTS.md`.
When unsure which Matrix items exist, list metadata only before reading secrets;
do not use `-w` until the exact account/service pair is identified.
Pass secrets through a temporary mode-`0600` `--dart-define-from-file` and
remove it when the command exits rather than exposing them in process arguments
or repo files.
Pass `--dart-define=E2E_DISABLE_NOTIFICATION_PERMISSION=true` to `flutter drive`;
the driver reinstalls the app and resets iOS notification authorization, while
native permission sheets cannot be dismissed through Flutter widget tests.
Use `flutter drive --no-dds` for the Android emulator if the tool reports a VM
service URL but never creates its localhost ADB forward.
Message-send verification should require a cleared composer and/or
`mellon.subchat.send_ack`; do not suppress missed-tap warnings. A running bot can
replace Send with Stop, so stop/wait or choose another conversation before
proving send behavior.

Integration driver screenshots land in repo `screenshots/`; copy task-specific
artifacts to `/tmp/mellon-chat/` and remove generated screenshots before final.
Mobile `DevLogSink` events appear in `flutter drive` stdout, not the web
debug-log receiver.

For Android hangs, reproduce once under `flutter drive`, then install and launch
a normal debug/release APK with the authenticated app data preserved before
drawing performance conclusions. `convertFlutterSurfaceToImage` can introduce
black screenshot frames and test-only overhead. Capture `adb logcat`, periodic
`adb shell top`, `dumpsys meminfo`, and timed screenshots together. Timeline
history requests must be single-flight and must not be scheduled from widget
builds; rebuild-triggered pagination can saturate one CPU core and make Back
navigation appear frozen.

Keep explicit encrypted-history pagination bounded; requesting 100 events at
once can stall mobile UI during synchronous Matrix decryption/database work,
while 10-event manual pages remain responsive. For high-frequency resource
sampling use `adb shell top`; repeated `dumpsys meminfo` triggers explicit GCs,
so capture memory only before and after the action.

E2E tests must fail when a requested action is unavailable rather than silently
skip it. Resolve visible labels through `L10n` instead of hard-coding text,
especially punctuation such as the Unicode ellipsis in `Load more…`.
For timeline pagination, assert that `filterByVisibleInGui` grows; a larger raw
Matrix event count may contain only edits, state, or subchat events and prove no
visible user outcome.

### Model Switching Debugging

The bottom model pill uses Matrix state events, not chat text:
`ChatController._setModelSilently` writes `org.mellonchat.model_request` with
`action: set_model`, waits for `org.mellonchat.model_response`, and should only
show the new model after an `ok: true` response. Current model hints also arrive
via `org.mellonchat.ai_stream.model` and `org.mellonchat.channel_data`
(`model_picker` / `current_model`).

For subchat model bugs, compare `thread_root_event_id`, `conversation_key`,
`session_id`, and response `request_id`; the target is per subchat/session, not
a whole-bot global switch. To confirm the deployed web build, check
`mellon.startup.app_build` / `DevLogSink` fields (`build_id`, `git_sha`) in
`/__mellon_debug_logs`.

When debugging subchat load performance, remember that repeat opens use a
session-only hydration cache in `lib/pages/chat/chat.dart`. Start with
`hydration_cache_restore`, `open_initial_hydrate_skip_cache`,
`thread_hydrate_end`, and `edit_hydrate_done`; compare `room_id`,
`thread_root_event_id`, `conversation_key`, `session_id`, hydration counts, and
latest visible/display event fields.

Logging must stay non-blocking. `DevLogSink` should never throw into UI flows,
and failures to post logs should not affect chat behavior.
