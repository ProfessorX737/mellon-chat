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

An isolated synthetic-identity build backed by a real test control plane uses:

```sh
flutter run -d chrome \
  --dart-define=MELLON_SYNTHETIC_AUTH=true \
  --dart-define=MELLON_CONTROL_PLANE_URL=http://127.0.0.1:8788
```

`MELLON_SYNTHETIC_AUTH` only exposes the clearly labelled test identities; it
still executes the authorization-code S256 PKCE exchange against the configured
control plane. `MELLON_FAKE_API=true` is a separate, non-networked widget/demo
fixture and must never be set in release evidence.

Web defaults to the current origin so an HTTPS deployment can proxy `/oauth`
and `/v1` without placing tokens in URLs or browser storage. Native rotating
credentials use Keychain/Android Keystore through secure storage. The local
loopback cleartext allowances are development-only; production control-plane
URLs require HTTPS.

See [`../../docs/mellon_v2/README.md`](../../docs/mellon_v2/README.md) for the
architecture, threat model, operations, and production cutover gates.
