# Mellon Chat v2 identity and device lifecycle

Status: MVP contract. Production identity integration remains a cutover gate.

## Identity boundary

Mellon delegates human authentication to an external OpenID Connect provider.
The production target is OAuth 2.1 authorization code with S256 PKCE;
passwords, passkeys, MFA challenges, recovery codes, and upstream identity
cookies never enter the Mellon database. Production acceptance requires the
control plane to validate issuer, client, redirect URI, state, nonce, code
verifier, signature, audience, expiry, and the provider's subject claim.

The dependency-free control-plane MVP includes a synthetic authorization server
only under `MELLON_V2_TEST_MODE=1`. Its users are fixtures, not a substitute for
provider validation. The non-test adapter pins HTTPS authorization, token,
issuer, user-info, and JWKS endpoints; preserves Mellon state plus S256 PKCE;
and verifies RS256 ID-token signatures, key rotation, issuer, audience,
authorized party, expiry, issued-at time, nonce, subject, and a verified email.
New identities are admitted only when that signed email is in the exact
`MELLON_V2_OIDC_ALLOWED_EMAILS` allowlist. Non-test startup fails closed when
these external settings are absent, non-HTTPS, or malformed.

This is the code-side OIDC boundary, not provider acceptance. A chosen hosted
provider may offer Google, email OTP, passkeys, or another upstream method
without changing Mellon's protocol, because those credentials remain at the
provider. Real traffic remains blocked until the provider tenant, callback,
account lifecycle, logout, recovery, role administration, and web/native flows
pass the conformance work below. No deployment may route real users to test
mode.

## Device enrollment

An authorization-code exchange creates one device record. A device has:

- an opaque identifier and display metadata;
- one user and account scope;
- cumulative roles (`viewer`, `controller`, `approver`, `admin`);
- creation, last-seen, expiry, and revocation timestamps;
- a refresh-token family and optional APNs/FCM registration.

Access credentials are short-lived and device scoped. Refresh credentials are
random bearer secrets, stored only as keyed hashes, rotated on each exchange,
and invalidated as a family when a used predecessor is replayed. Device
revocation immediately invalidates access, refresh, push, approvals, and event
access for that device. IDs never grant access without a fresh authorization
check.

Native refresh credentials belong in Keychain or Android Keystore via secure
storage. A production browser session uses `HttpOnly`, `Secure`,
`SameSite=Strict` cookies plus CSRF protection; the synthetic web fixture keeps
its token only in process memory. Web stores one session-scoped PKCE
transaction for at most five minutes so a cross-origin-isolated full-page OIDC
redirect can complete; success, cancellation, expiry, or malformed state
deletes it. No credential may be placed in a URL,
Flutter navigation state, push body, diagnostic log, screenshot, report, or
command-line argument.

## Authorization matrix

Project membership and an unrevoked device are required before role checks.
Roles are additive but do not imply account-global access.

| Capability | Viewer | Controller | Approver | Admin |
| --- | ---: | ---: | ---: | ---: |
| Read granted projects, threads, events, and media | yes | yes | yes | yes |
| Create/archive projects and independent threads | no | yes | no | yes |
| Send, steer, interrupt, and upload | no | yes | no | yes |
| Accept or deny an exact pending action | no | no | yes | yes |
| Revoke devices/hosts and change grants | no | no | no | yes |

An Anita-like viewer fixture is deliberately denied control and approval
operations in E2E. Cross-account identifiers are returned as an authorization
failure without revealing whether the resource exists.

## Host enrollment

A controller or admin requests an account-bound pairing code. The server stores
only a keyed hash with purpose, expiry, attempt limit, and used timestamp. The
outbound host submits the code once, receives a host-scoped rotating credential,
and never opens an inbound listener. One transaction consumes the code and
creates the host identity; reuse and cross-account substitution fail.

The MVP bearer credential proves workflow and revocation behavior. Production
requires certificate or OS-/hardware-bound host enrollment, mTLS (or a reviewed
equivalent), rotation, and compromise recovery. A user device credential can
never authenticate a host endpoint, and a host credential can never call a
human endpoint.

## Approval identity

Approval is a separate authorization act, not an attribute of an assistant
message. The server binds the authenticated approver device to an unexpired
canonical action digest and atomically transitions `pending` to `accepted` or
`denied`. A stale, modified, revoked, unauthorized, or already resolved request
never reaches Codex. Biometric re-authorization for high-impact approvals is a
recommended production policy and is not claimed by the MVP.

## Required production verification

Before cutover, run provider conformance tests for Google/email login as
configured, native and web redirect flows, key rotation, clock skew,
nonce/state replay, refresh rotation and theft, logout, device revocation,
disabled users, allowlist removal, and role downgrade. Retain a
privacy-safe audit record of actor, device, resource, decision, time, and action
digest—never the bearer credential or private action payload.
