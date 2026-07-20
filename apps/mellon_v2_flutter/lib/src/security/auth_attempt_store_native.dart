import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'auth_attempt_store_base.dart';

/// Stores one complete PKCE attempt so an external browser callback cannot
/// mix fields from different authorization generations after process restart.
class PlatformAuthAttemptStore implements AuthAttemptStore {
  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(),
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );
  static const _key = 'mellon.v2.pending-pkce';

  @override
  Future<void> clear() => _storage.delete(key: _key);

  @override
  Future<PendingAuthorization?> read() async {
    final encoded = await _storage.read(key: _key);
    if (encoded == null) {
      return null;
    }
    try {
      final decoded = jsonDecode(encoded);
      if (decoded is! Map) {
        throw const FormatException('PKCE value is not a map');
      }
      final value = Map<String, Object?>.from(decoded);
      final verifier = value['verifier'];
      final state = value['state'];
      final redirect = value['redirectUri'];
      final clientId = value['clientId'];
      if (verifier is! String ||
          !RegExp(r'^[A-Za-z0-9._~-]{43,128}$').hasMatch(verifier) ||
          state is! String ||
          state.length < 8 ||
          state.length > 512 ||
          redirect is! String ||
          clientId is! String ||
          clientId.isEmpty ||
          clientId.length > 256) {
        throw const FormatException('PKCE fields are invalid');
      }
      final redirectUri = Uri.tryParse(redirect);
      if (redirectUri == null || !redirectUri.hasScheme) {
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
  Future<void> write(PendingAuthorization attempt) => _storage.write(
    key: _key,
    value: jsonEncode({
      'verifier': attempt.verifier,
      'state': attempt.state,
      'redirectUri': attempt.redirectUri.toString(),
      'clientId': attempt.clientId,
    }),
  );
}
