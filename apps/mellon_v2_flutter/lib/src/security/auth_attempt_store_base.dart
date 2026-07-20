class PendingAuthorization {
  const PendingAuthorization({
    required this.verifier,
    required this.state,
    required this.redirectUri,
    required this.clientId,
  });

  final String verifier;
  final String state;
  final Uri redirectUri;
  final String clientId;
}

abstract interface class AuthAttemptStore {
  Future<void> write(PendingAuthorization attempt);
  Future<PendingAuthorization?> read();
  Future<void> clear();
}
