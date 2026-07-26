# Mellon Chat v2 client

Standalone Flutter client for the Matrix-free Mellon protocol. This package is
separate from the legacy application and has its own resolved dependencies,
platform identifiers, storage, routes, and tests.

## Local verification

Use the repository-pinned Flutter SDK:

```sh
/Users/xavier/mellon-chat/.fvm/flutter_sdk/bin/flutter pub get
/Users/xavier/mellon-chat/.fvm/flutter_sdk/bin/flutter analyze
/Users/xavier/mellon-chat/.fvm/flutter_sdk/bin/flutter test
```

An isolated in-process UI fixture uses:

```sh
flutter run -d chrome \
  --dart-define=MELLON_FAKE_API=true
```

For real synthetic-identity E2E, build release web and use the isolated nginx
edge in `deploy/mellon_v2`; web always calls the current origin, whose `/oauth`
and `/v1` routes proxy to the test control plane.

`MELLON_SYNTHETIC_AUTH` only exposes the clearly labelled test identities; it
still executes the authorization-code S256 PKCE exchange against the configured
control plane. Its primary action explicitly chooses the Controller fixture so
it cannot send an account-less synthetic authorization request.
`MELLON_FAKE_API=true` is a separate, non-networked widget/demo fixture and must
never be set in release evidence.

Web defaults to the current origin so an HTTPS deployment can proxy `/oauth`
and `/v1` without placing tokens in URLs or browser storage. Native rotating
credentials use Keychain/Android Keystore through secure storage. Only the
five-minute pending PKCE transaction is kept in the browser session, allowing
the cross-origin-isolated OIDC navigation to return safely; bearer tokens
remain process-local. The local
loopback cleartext allowances are development-only; production control-plane
URLs require HTTPS.

See [`../../docs/mellon_v2/README.md`](../../docs/mellon_v2/README.md) for the
architecture, threat model, operations, and production cutover gates.
