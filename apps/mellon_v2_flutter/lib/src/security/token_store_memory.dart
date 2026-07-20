import '../models.dart';
import 'token_store_base.dart';

/// Browser sessions intentionally keep rotating credentials in process memory.
/// A production deployment can use an HttpOnly session cookie issued by the
/// control plane without exposing refresh credentials to application storage.
class PlatformTokenStore implements TokenStore {
  SessionTokens? _tokens;

  @override
  Future<void> clear() async => _tokens = null;

  @override
  Future<SessionTokens?> read() async => _tokens;

  @override
  Future<void> write(SessionTokens tokens) async => _tokens = tokens;
}
