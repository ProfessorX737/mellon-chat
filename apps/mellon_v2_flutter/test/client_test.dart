import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:mellon_v2_flutter/src/api/api_transport.dart';
import 'package:mellon_v2_flutter/src/api/control_plane_client.dart';
import 'package:mellon_v2_flutter/src/api/fake_api_transport.dart';
import 'package:mellon_v2_flutter/src/models.dart';
import 'package:mellon_v2_flutter/src/security/auth_attempt_store_memory.dart'
    as memory_auth;
import 'package:mellon_v2_flutter/src/security/token_store_memory.dart';

void main() {
  test('generated protocol tokens always satisfy the server alphabet', () {
    for (final length in [8, 22, 64]) {
      final token = generateProtocolToken(length, random: _MaximumRandom());
      expect(token, hasLength(length));
      expect(token, matches(RegExp(r'^[A-Za-z0-9_-]+$')));
      expect(token, isNot(contains('~')));
    }
  });

  test('PKCE authorization URL exposes only challenge and state', () async {
    final client = ControlPlaneClient(
      transport: FakeApiTransport(),
      baseUri: Uri.parse('https://control.test'),
      tokenStore: PlatformTokenStore(),
      authAttemptStore: memory_auth.PlatformAuthAttemptStore(),
    );

    final attempt = await client.beginAuthorization(
      clientId: 'chat.mellon.v2.dev',
      redirectUri: Uri.parse('mellon-v2://auth/callback'),
    );

    expect(attempt.authorizationUri.path, '/oauth/authorize');
    expect(
      attempt.authorizationUri.queryParameters['code_challenge_method'],
      'S256',
    );
    expect(
      attempt.authorizationUri.queryParameters['code_challenge'],
      isNotEmpty,
    );
    expect(
      attempt.authorizationUri.queryParameters,
      isNot(contains('code_verifier')),
    );
    expect(attempt.authorizationUri.queryParameters['state'], attempt.state);
    client.close();
  });

  test(
    'authorization code exchange requires the exact persisted state',
    () async {
      final transport = FakeApiTransport();
      final authStore = memory_auth.PlatformAuthAttemptStore();
      final client = ControlPlaneClient(
        transport: transport,
        baseUri: Uri.parse('https://control.test'),
        tokenStore: PlatformTokenStore(),
        authAttemptStore: authStore,
      );
      final attempt = await client.beginAuthorization(
        clientId: 'chat.mellon.v2.dev',
        redirectUri: Uri.parse('mellon-v2://auth/callback'),
      );

      for (final state in <String?>[null, 'wrong-state']) {
        await expectLater(
          client.exchangeAuthorizationCode(code: 'unused-code', state: state),
          throwsA(
            isA<ApiException>().having(
              (error) => error.category,
              'category',
              'oauth_state_mismatch',
            ),
          ),
        );
        expect((await authStore.read())?.state, attempt.state);
      }
      expect(
        transport.requests.where((request) => request.path == '/oauth/token'),
        isEmpty,
      );
      client.close();
    },
  );

  test('sign out fences an in-flight authorization token exchange', () async {
    final delegate = FakeApiTransport();
    final transport = _GatedTokenTransport(
      delegate: delegate,
      gatedGrantType: 'authorization_code',
    );
    final store = PlatformTokenStore();
    final client = ControlPlaneClient(
      transport: transport,
      baseUri: Uri.parse('https://control.test'),
      tokenStore: store,
      authAttemptStore: memory_auth.PlatformAuthAttemptStore(),
    );
    final attempt = await client.beginAuthorization(
      clientId: 'mellon-v2-test',
      redirectUri: Uri.parse('http://127.0.0.1/callback'),
      syntheticAccount: 'controller',
    );
    final authorization = await transport.send(
      ApiRequest(
        method: 'GET',
        path: '/oauth/authorize',
        query: attempt.authorizationUri.queryParameters,
        followRedirects: false,
      ),
    );
    final code = Uri.parse(
      authorization.headers['location']!,
    ).queryParameters['code']!;

    final exchange = client.exchangeAuthorizationCode(
      code: code,
      state: attempt.state,
    );
    final exchangeExpectation = expectLater(
      exchange,
      throwsA(
        isA<ApiException>().having(
          (error) => error.category,
          'category',
          'session_changed',
        ),
      ),
    );
    await transport.responseReady.future;
    await client.signOut();
    transport.releaseResponse.complete();

    await exchangeExpectation;
    expect(client.hasSession, isFalse);
    expect(await store.read(), isNull);
    client.close();
  });

  test(
    'a newer authorization attempt supersedes an in-flight exchange',
    () async {
      final delegate = FakeApiTransport();
      final transport = _GatedTokenTransport(
        delegate: delegate,
        gatedGrantType: 'authorization_code',
      );
      final authStore = memory_auth.PlatformAuthAttemptStore();
      final tokenStore = PlatformTokenStore();
      final client = ControlPlaneClient(
        transport: transport,
        baseUri: Uri.parse('https://control.test'),
        tokenStore: tokenStore,
        authAttemptStore: authStore,
      );
      final firstAttempt = await client.beginAuthorization(
        clientId: 'mellon-v2-test',
        redirectUri: Uri.parse('http://127.0.0.1/callback'),
        syntheticAccount: 'controller',
      );
      final authorization = await transport.send(
        ApiRequest(
          method: 'GET',
          path: '/oauth/authorize',
          query: firstAttempt.authorizationUri.queryParameters,
          followRedirects: false,
        ),
      );
      final code = Uri.parse(
        authorization.headers['location']!,
      ).queryParameters['code']!;

      final exchange = client.exchangeAuthorizationCode(
        code: code,
        state: firstAttempt.state,
      );
      final exchangeExpectation = expectLater(
        exchange,
        throwsA(
          isA<ApiException>().having(
            (error) => error.category,
            'category',
            'oauth_state_mismatch',
          ),
        ),
      );
      await transport.responseReady.future;
      final secondAttempt = await client.beginAuthorization(
        clientId: 'mellon-v2-test',
        redirectUri: Uri.parse('http://127.0.0.1/callback'),
        syntheticAccount: 'controller',
      );
      transport.releaseResponse.complete();

      await exchangeExpectation;
      expect(client.hasSession, isFalse);
      expect(await tokenStore.read(), isNull);
      expect((await authStore.read())?.state, secondAttempt.state);
      client.close();
    },
  );

  test('sign out fences an in-flight rotating refresh', () async {
    final delegate = FakeApiTransport();
    final transport = _GatedTokenTransport(
      delegate: delegate,
      gatedGrantType: 'refresh_token',
    );
    final store = PlatformTokenStore();
    final client = ControlPlaneClient(
      transport: transport,
      baseUri: Uri.parse('https://control.test'),
      tokenStore: store,
      authAttemptStore: memory_auth.PlatformAuthAttemptStore(),
    );
    await client.signInSynthetic();
    delegate.expireAccessToken();

    final projects = client.projects();
    final projectsExpectation = expectLater(
      projects,
      throwsA(
        isA<ApiException>().having(
          (error) => error.category,
          'category',
          'session_changed',
        ),
      ),
    );
    await transport.responseReady.future;
    await client.signOut();
    transport.releaseResponse.complete();

    await projectsExpectation;
    expect(client.hasSession, isFalse);
    expect(await store.read(), isNull);
    client.close();
  });

  test('concurrent 401s share one rotating refresh and retry once', () async {
    final transport = FakeApiTransport();
    final store = PlatformTokenStore();
    final client = ControlPlaneClient(
      transport: transport,
      baseUri: Uri.parse('https://control.test'),
      tokenStore: store,
      authAttemptStore: memory_auth.PlatformAuthAttemptStore(),
    );
    await client.signInSynthetic();
    final originalRefresh = (await store.read())!.refreshToken;
    transport.expireAccessToken();

    final results = await Future.wait([client.projects(), client.hosts()]);

    expect(results[0], isNotEmpty);
    expect(results[1], isNotEmpty);
    expect(transport.refreshRequestCount, 1);
    expect((await store.read())!.refreshToken, isNot(originalRefresh));
    expect(
      transport.requests.where((request) => request.path == '/v1/projects'),
      hasLength(2),
    );
    expect(
      transport.requests.where((request) => request.path == '/v1/hosts'),
      hasLength(2),
    );
    client.close();
  });

  test('expired restored access token refreshes before API use', () async {
    final transport = FakeApiTransport();
    final store = PlatformTokenStore();
    final firstClient = ControlPlaneClient(
      transport: transport,
      baseUri: Uri.parse('https://control.test'),
      tokenStore: store,
      authAttemptStore: memory_auth.PlatformAuthAttemptStore(),
    );
    await firstClient.signInSynthetic();
    final issued = (await store.read())!;
    await store.write(
      SessionTokens(
        accessToken: issued.accessToken,
        refreshToken: issued.refreshToken,
        expiresAt: DateTime.now().subtract(const Duration(minutes: 1)),
      ),
    );
    final restoredClient = ControlPlaneClient(
      transport: transport,
      baseUri: Uri.parse('https://control.test'),
      tokenStore: store,
      authAttemptStore: memory_auth.PlatformAuthAttemptStore(),
    );

    expect(await restoredClient.restoreSession(), isTrue);
    expect(transport.refreshRequestCount, 1);
    expect((await store.read())!.accessToken, restoredClient.accessToken);
    restoredClient.close();
  });

  test('refresh replay is terminal and clears persisted credentials', () async {
    final transport = FakeApiTransport();
    final store = PlatformTokenStore();
    final client = ControlPlaneClient(
      transport: transport,
      baseUri: Uri.parse('https://control.test'),
      tokenStore: store,
      authAttemptStore: memory_auth.PlatformAuthAttemptStore(),
    );
    await client.signInSynthetic();
    transport.expireAccessToken();
    transport.rejectRefreshAsReplay = true;

    await expectLater(
      client.projects(),
      throwsA(
        isA<ApiException>().having(
          (error) => error.category,
          'category',
          'refresh_reuse_detected',
        ),
      ),
    );
    expect(client.hasSession, isFalse);
    expect(await store.read(), isNull);
    expect(transport.refreshRequestCount, 1);
    client.close();
  });

  test('device revocation never attempts credential refresh', () async {
    final transport = FakeApiTransport();
    final store = PlatformTokenStore();
    final client = ControlPlaneClient(
      transport: transport,
      baseUri: Uri.parse('https://control.test'),
      tokenStore: store,
      authAttemptStore: memory_auth.PlatformAuthAttemptStore(),
    );
    await client.signInSynthetic();
    transport.sessionRevoked = true;

    await expectLater(
      client.projects(),
      throwsA(
        isA<ApiException>().having(
          (error) => error.category,
          'category',
          'device_revoked',
        ),
      ),
    );
    expect(transport.refreshRequestCount, 0);
    expect(client.hasSession, isFalse);
    expect(await store.read(), isNull);
    client.close();
  });
}

class _MaximumRandom implements Random {
  @override
  bool nextBool() => true;

  @override
  double nextDouble() => 0.9999999999999999;

  @override
  int nextInt(int max) => max - 1;
}

class _GatedTokenTransport implements ApiTransport {
  _GatedTokenTransport({required this.delegate, required this.gatedGrantType});

  final FakeApiTransport delegate;
  final String gatedGrantType;
  final Completer<void> responseReady = Completer<void>();
  final Completer<void> releaseResponse = Completer<void>();

  @override
  Future<ApiResponse> send(ApiRequest request) async {
    final response = await delegate.send(request);
    if (request.path == '/oauth/token' &&
        request.body?['grant_type'] == gatedGrantType) {
      if (!responseReady.isCompleted) responseReady.complete();
      await releaseResponse.future;
    }
    return response;
  }

  @override
  void close() => delegate.close();
}
