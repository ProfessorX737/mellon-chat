class PushRegistration {
  const PushRegistration({required this.provider, required this.token});

  final String provider;
  final String token;
}

abstract interface class PushTokenProvider {
  Future<PushRegistration?> registration();
}

class NoPushTokenProvider implements PushTokenProvider {
  const NoPushTokenProvider();

  @override
  Future<PushRegistration?> registration() async => null;
}
