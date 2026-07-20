import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../models.dart';
import 'token_store_base.dart';

class PlatformTokenStore implements TokenStore {
  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(),
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );

  static const _sessionKey = 'mellon.v2.session';
  static const _legacyAccessKey = 'mellon.v2.access';
  static const _legacyRefreshKey = 'mellon.v2.refresh';
  static const _legacyExpiryKey = 'mellon.v2.expiry';

  @override
  Future<void> clear() async {
    await _storage.delete(key: _sessionKey);
    await _deleteLegacyKeys();
  }

  @override
  Future<SessionTokens?> read() async {
    final encoded = await _storage.read(key: _sessionKey);
    if (encoded != null) {
      try {
        final value = jsonDecode(encoded);
        if (value is! Map) return null;
        final json = Map<String, Object?>.from(value);
        final access = json['accessToken'] as String?;
        final refresh = json['refreshToken'] as String?;
        final expiry = DateTime.tryParse(json['expiresAt']?.toString() ?? '');
        if (access == null || refresh == null || expiry == null) return null;
        return SessionTokens(
          accessToken: access,
          refreshToken: refresh,
          expiresAt: expiry,
        );
      } on FormatException {
        return null;
      }
    }

    // One-time migration from the earlier three-key representation. The new
    // representation rotates the complete credential pair in one Keychain or
    // Keystore write, so a crash cannot mix generations.
    final values = await _storage.readAll();
    final access = values[_legacyAccessKey];
    final refresh = values[_legacyRefreshKey];
    final expiry = DateTime.tryParse(values[_legacyExpiryKey] ?? '');
    if (access == null || refresh == null || expiry == null) return null;
    final tokens = SessionTokens(
      accessToken: access,
      refreshToken: refresh,
      expiresAt: expiry,
    );
    await write(tokens);
    return tokens;
  }

  @override
  Future<void> write(SessionTokens tokens) async {
    await _storage.write(
      key: _sessionKey,
      value: jsonEncode({
        'accessToken': tokens.accessToken,
        'refreshToken': tokens.refreshToken,
        'expiresAt': tokens.expiresAt.toUtc().toIso8601String(),
      }),
    );
    await _deleteLegacyKeys();
  }

  Future<void> _deleteLegacyKeys() async {
    await Future.wait([
      _storage.delete(key: _legacyAccessKey),
      _storage.delete(key: _legacyRefreshKey),
      _storage.delete(key: _legacyExpiryKey),
    ]);
  }
}
