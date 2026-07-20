import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mellon_v2_flutter/src/security/auth_attempt_store_base.dart';
import 'package:mellon_v2_flutter/src/security/auth_attempt_store_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test(
    'native PKCE attempt survives a new store instance atomically',
    () async {
      final first = PlatformAuthAttemptStore();
      final attempt = PendingAuthorization(
        verifier:
            'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_',
        state: 'state-for-native-callback',
        redirectUri: Uri(scheme: 'mellon-v2', host: 'auth', path: '/callback'),
        clientId: 'mellon-v2-test',
      );

      await first.write(attempt);
      final restored = await PlatformAuthAttemptStore().read();

      expect(restored, isNotNull);
      expect(restored!.verifier, attempt.verifier);
      expect(restored.state, attempt.state);
      expect(restored.redirectUri, attempt.redirectUri);
      expect(restored.clientId, attempt.clientId);
    },
  );

  test('malformed native PKCE state is deleted and rejected', () async {
    FlutterSecureStorage.setMockInitialValues({
      'mellon.v2.pending-pkce': '{"verifier":"short","state":"bad"}',
    });
    const storage = FlutterSecureStorage();

    expect(await PlatformAuthAttemptStore().read(), isNull);
    expect(await storage.read(key: 'mellon.v2.pending-pkce'), isNull);
  });
}
