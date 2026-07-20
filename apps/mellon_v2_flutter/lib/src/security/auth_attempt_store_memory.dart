import 'auth_attempt_store_base.dart';

class PlatformAuthAttemptStore implements AuthAttemptStore {
  PendingAuthorization? _attempt;

  @override
  Future<void> clear() async => _attempt = null;

  @override
  Future<PendingAuthorization?> read() async => _attempt;

  @override
  Future<void> write(PendingAuthorization attempt) async => _attempt = attempt;
}
