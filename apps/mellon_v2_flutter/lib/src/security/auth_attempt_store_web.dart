import 'dart:convert';

import 'package:web/web.dart' as web;

import 'auth_attempt_store_base.dart';

class PlatformAuthAttemptStore implements AuthAttemptStore {
  static const _key = 'mellon.v2.pending-pkce';

  @override
  Future<void> clear() async => web.window.sessionStorage.removeItem(_key);

  @override
  Future<PendingAuthorization?> read() async {
    final raw = web.window.sessionStorage.getItem(_key);
    if (raw == null) return null;
    try {
      final json = Map<String, Object?>.from(jsonDecode(raw) as Map);
      return PendingAuthorization(
        verifier: json['verifier'] as String,
        state: json['state'] as String,
        redirectUri: Uri.parse(json['redirectUri'] as String),
        clientId: json['clientId'] as String,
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
      }),
    );
  }
}
