import 'dart:convert';

import 'package:web/web.dart' as web;

import 'auth_attempt_store_base.dart';

/// Persists only the short-lived PKCE transaction across a full-page OIDC
/// navigation. Bearer credentials remain process-local on web.
class PlatformAuthAttemptStore implements AuthAttemptStore {
  static const _key = 'mellon.v2.pending-pkce';
  static const _lifetime = Duration(minutes: 5);

  @override
  Future<void> clear() async => web.window.sessionStorage.removeItem(_key);

  @override
  Future<PendingAuthorization?> read() async {
    final encoded = web.window.sessionStorage.getItem(_key);
    if (encoded == null) return null;
    try {
      final decoded = jsonDecode(encoded);
      if (decoded is! Map) {
        throw const FormatException('PKCE value is not a map');
      }
      final json = Map<String, Object?>.from(decoded);
      final verifier = json['verifier'];
      final state = json['state'];
      final redirect = json['redirectUri'];
      final clientId = json['clientId'];
      final expiresAtMs = json['expiresAtMs'];
      if (verifier is! String ||
          !RegExp(r'^[A-Za-z0-9._~-]{43,128}$').hasMatch(verifier) ||
          state is! String ||
          !RegExp(r'^[A-Za-z0-9_-]{8,512}$').hasMatch(state) ||
          redirect is! String ||
          clientId is! String ||
          clientId.isEmpty ||
          clientId.length > 256 ||
          expiresAtMs is! int ||
          expiresAtMs <= DateTime.now().millisecondsSinceEpoch) {
        throw const FormatException('PKCE fields are invalid or expired');
      }
      final redirectUri = Uri.tryParse(redirect);
      if (redirectUri == null ||
          (redirectUri.scheme != 'http' && redirectUri.scheme != 'https') ||
          redirectUri.origin != Uri.base.origin) {
        throw const FormatException('PKCE redirect is invalid');
      }
      return PendingAuthorization(
        verifier: verifier,
        state: state,
        redirectUri: redirectUri,
        clientId: clientId,
      );
    } on Object {
      await clear();
      return null;
    }
  }

  @override
  Future<void> write(PendingAuthorization attempt) async {
    web.window.sessionStorage.setItem(
      _key,
      jsonEncode({
        'verifier': attempt.verifier,
        'state': attempt.state,
        'redirectUri': attempt.redirectUri.toString(),
        'clientId': attempt.clientId,
        'expiresAtMs': DateTime.now().add(_lifetime).millisecondsSinceEpoch,
      }),
    );
  }
}
