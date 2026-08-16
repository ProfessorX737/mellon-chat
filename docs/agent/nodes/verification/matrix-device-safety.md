---
{
  "schema_version": 1,
  "id": "verification.matrix-device-safety",
  "title": "Matrix device and login safety",
  "kind": "verification-contract",
  "summary": "Owns safe handling of Matrix device verification warnings, local login, and Keychain-backed test credentials.",
  "match": {
    "phrases": [
      "device is not verified warning",
      "log into local Matrix",
      "Matrix Keychain credentials",
      "verify my Matrix device"
    ],
    "paths": [
      "lib/pages/bootstrap/**",
      "lib/pages/device_settings/**",
      "lib/pages/sign_in/**"
    ],
    "symbols": [
      "DeviceKeys.setVerified",
      "deleteDevices",
      "userDeviceKeys"
    ]
  },
  "edges": {
    "related": [
      "verification.mobile-e2e",
      "verification.web-e2e"
    ]
  },
  "evidence": {
    "code": [
      "lib/pages/bootstrap/bootstrap_dialog.dart",
      "lib/pages/device_settings/device_settings.dart",
      "lib/pages/sign_in/sign_in_page.dart"
    ],
    "tests": [
      "integration_test/app_test.dart"
    ],
    "docs": []
  },
  "audience": "repository-default",
  "volatility": "durable"
}
---

# Matrix device and login safety

## Applicability

Use this contract for the unverified-device snackbar, local homeserver login,
browser storage resets, Matrix device cleanup, or retrieving test-account
material.

## Invariants

- The snackbar is driven by own-user keys in
  `client.userDeviceKeys[client.userID]?.deviceKeys`, not only `/devices`.
- Clearing browser storage can leave server-side devices behind.
  `deleteDevices` logs those sessions out. When a real user's active session may
  be present, prefer marking current unblocked own-device keys verified with
  `DeviceKeys.setVerified(true)`.
- Local UI login is: Sign in, enter and select `http://127.0.0.1:6167`,
  continue, log in, close backup setup, and confirm Skip. Matrix-ID login for a
  local `@…:localhost` account incorrectly targets `https://localhost`.
- Keychain entries differ by account. List metadata first, select the exact
  service/account pair, then read only the required secret. `Matrix Recovery
  Code` is a backup key, not a login password.
- Never record account names or secret values in the repository, graph, command
  lines, logs, screenshots, or reports.

## Safe change path

Pass secrets through a temporary mode-`0600` `--dart-define-from-file` and
remove it when the command exits. Dismiss warning surfaces before assertions or
screenshots without ending unrelated sessions.

## Verification

Confirm the current device-key state and warning behavior without deleting
unknown sessions, and prove local login through the current screen rather than
stale intro-text helpers.
