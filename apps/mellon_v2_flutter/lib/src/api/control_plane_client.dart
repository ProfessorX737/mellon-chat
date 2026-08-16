import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:mellon_protocol_dart/mellon_protocol_dart.dart'
    show mellonProtocolVersion;

import '../models.dart';
import '../security/auth_attempt_store.dart';
import '../security/token_store.dart';
import 'api_transport.dart';

const _protocolTokenAlphabet =
    'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_';

/// Generates a base64url-alphabet token accepted by every Mellon protocol
/// field that carries client-generated state or idempotency.
String generateProtocolToken(int length, {Random? random}) {
  final source = random ?? Random.secure();
  return List.generate(
    length,
    (_) =>
        _protocolTokenAlphabet[source.nextInt(_protocolTokenAlphabet.length)],
  ).join();
}

class AuthorizationAttempt {
  const AuthorizationAttempt({
    required this.authorizationUri,
    required this.state,
  });

  final Uri authorizationUri;
  final String state;
}

class EventPage {
  const EventPage({
    required this.events,
    required this.nextCursor,
    required this.hasMore,
  });

  final List<ControlPlaneEvent> events;
  final int nextCursor;
  final bool hasMore;
}

class ControlPlaneClient {
  ControlPlaneClient({
    required this.transport,
    required this.baseUri,
    TokenStore? tokenStore,
    AuthAttemptStore? authAttemptStore,
  }) : tokenStore = tokenStore ?? PlatformTokenStore(),
       authAttemptStore = authAttemptStore ?? PlatformAuthAttemptStore();

  final ApiTransport transport;
  final Uri baseUri;
  final TokenStore tokenStore;
  final AuthAttemptStore authAttemptStore;
  SessionTokens? _tokens;
  Future<void> _authorizationMutation = Future<void>.value();
  Future<void> _credentialMutation = Future<void>.value();
  Future<void>? _refreshInFlight;
  int _authorizationGeneration = 0;
  int? _refreshInFlightGeneration;
  int _sessionGeneration = 0;

  String? get accessToken => _tokens?.accessToken;
  bool get hasSession => _tokens != null;

  Future<bool> restoreSession() async {
    final expectedGeneration = _sessionGeneration;
    SessionTokens? restored;
    await _withCredentialMutation(() async {
      final persisted = await tokenStore.read();
      if (expectedGeneration != _sessionGeneration) return;
      _tokens = persisted;
      restored = persisted;
    });
    if (expectedGeneration != _sessionGeneration || restored == null) {
      return false;
    }
    if (_accessTokenIsFresh) return true;
    await _refreshSession(expectedGeneration);
    return expectedGeneration == _sessionGeneration && _tokens != null;
  }

  Future<AuthorizationAttempt> beginAuthorization({
    required String clientId,
    required Uri redirectUri,
    String? syntheticAccount,
  }) async {
    final verifier = _randomToken(64);
    final challenge = base64Url
        .encode(sha256.convert(utf8.encode(verifier)).bytes)
        .replaceAll('=', '');
    final state = _randomToken(24);
    await _withAuthorizationMutation(() async {
      await authAttemptStore.write(
        PendingAuthorization(
          verifier: verifier,
          state: state,
          redirectUri: redirectUri,
          clientId: clientId,
        ),
      );
      _authorizationGeneration += 1;
    });
    return AuthorizationAttempt(
      state: state,
      authorizationUri: baseUri
          .resolve('/oauth/authorize')
          .replace(
            queryParameters: {
              'response_type': 'code',
              'client_id': clientId,
              'redirect_uri': redirectUri.toString(),
              'scope': 'openid offline_access mellon.control',
              'code_challenge_method': 'S256',
              'code_challenge': challenge,
              'state': state,
              'account': ?syntheticAccount,
            },
          ),
    );
  }

  Future<void> exchangeAuthorizationCode({
    required String code,
    String? state,
    String? deviceName,
    String? deviceKind,
  }) async {
    late final PendingAuthorization pending;
    late final int attemptGeneration;
    await _withAuthorizationMutation(() async {
      final current = await authAttemptStore.read();
      if (current == null) {
        throw StateError('Authorization was not started.');
      }
      if (state == null || state.isEmpty || state != current.state) {
        throw const ApiException(
          400,
          'oauth_state_mismatch',
          'State mismatch.',
        );
      }
      pending = current;
      attemptGeneration = _authorizationGeneration;
    });
    final expectedGeneration = _sessionGeneration;
    final data = await _request(
      'POST',
      '/oauth/token',
      authenticated: false,
      body: {
        'grant_type': 'authorization_code',
        'code': code,
        'client_id': pending.clientId,
        'redirect_uri': pending.redirectUri.toString(),
        'code_verifier': pending.verifier,
        if (deviceName != null && deviceName.isNotEmpty)
          'device_name': deviceName,
        if (deviceKind != null && deviceKind.isNotEmpty)
          'device_kind': deviceKind,
      },
    );
    await _withAuthorizationMutation(() async {
      final current = await authAttemptStore.read();
      if (attemptGeneration != _authorizationGeneration ||
          current?.state != pending.state) {
        throw const ApiException(
          400,
          'oauth_state_mismatch',
          'State mismatch.',
        );
      }
      await _storeTokens(
        data,
        expectedGeneration: expectedGeneration,
        replaceSession: true,
      );
      await authAttemptStore.clear();
      _authorizationGeneration += 1;
    });
  }

  Future<void> signInSynthetic({
    String account = 'controller',
    String? deviceName,
    String? deviceKind,
  }) async {
    const clientId = 'mellon-v2-test';
    final redirectUri = baseUri.resolve('/auth/callback');
    final attempt = await beginAuthorization(
      clientId: clientId,
      redirectUri: redirectUri,
      syntheticAccount: account,
    );
    final response = await transport.send(
      ApiRequest(
        method: 'GET',
        path: '/oauth/authorize',
        query: attempt.authorizationUri.queryParameters,
        followRedirects: false,
      ),
    );
    if (response.statusCode != 302) {
      throw const ApiException(
        500,
        'synthetic_authorize_failed',
        'Test authorization failed.',
      );
    }
    final locationValue = response.headers['location'];
    final location = locationValue == null ? null : Uri.tryParse(locationValue);
    if (location == null ||
        location.origin != redirectUri.origin ||
        location.path != redirectUri.path ||
        location.queryParameters['state'] != attempt.state) {
      throw const ApiException(
        400,
        'synthetic_redirect_invalid',
        'Test authorization redirect failed validation.',
      );
    }
    final code = location.queryParameters['code'];
    if (code == null || code.isEmpty) {
      throw const ApiException(400, 'oauth_code_missing', 'Code is missing.');
    }
    await exchangeAuthorizationCode(
      code: code,
      state: attempt.state,
      deviceName: deviceName,
      deviceKind: deviceKind,
    );
  }

  Future<void> cancelAuthorization() => _withAuthorizationMutation(() async {
    await authAttemptStore.clear();
    _authorizationGeneration += 1;
  });

  Future<void> cancelAuthorizationCallback(String? state) async {
    await _withAuthorizationMutation(() async {
      final pending = await authAttemptStore.read();
      if (pending == null ||
          state == null ||
          state.isEmpty ||
          state != pending.state) {
        throw const ApiException(
          400,
          'oauth_state_mismatch',
          'State mismatch.',
        );
      }
      await authAttemptStore.clear();
      _authorizationGeneration += 1;
    });
  }

  Future<void> signOut() async {
    await _clearSession();
  }

  Future<List<Project>> projects() async => _list(
    await _request('GET', '/v1/projects'),
    'projects',
    Project.fromJson,
  );

  Future<Project> createProject({
    required String name,
    required String hostId,
    required String workspaceId,
  }) async => Project.fromJson(
    await _request(
      'POST',
      '/v1/projects',
      body: {'name': name, 'hostId': hostId, 'workspaceId': workspaceId},
      idempotencyKey: _randomToken(22),
    ),
  );

  Future<List<Conversation>> conversations(String projectId) async => _list(
    await _request('GET', '/v1/projects/$projectId/threads'),
    'threads',
    Conversation.fromJson,
  );

  Future<Conversation> createConversation({
    required String projectId,
    required String title,
    String? model,
  }) async => Conversation.fromJson(
    await _request(
      'POST',
      '/v1/projects/$projectId/threads',
      body: {
        'title': title,
        if (model != null && model.isNotEmpty) 'model': model,
      },
    ),
  );

  Future<Conversation> updateConversation(
    String threadId,
    Map<String, Object?> changes,
  ) async => Conversation.fromJson(
    await _request('PATCH', '/v1/threads/$threadId', body: changes),
  );

  Future<void> deleteConversation(String threadId) async {
    final result = await _request('DELETE', '/v1/threads/$threadId');
    if (result['deleted'] != true) {
      throw const ApiException(
        500,
        'delete_not_confirmed',
        'The conversation could not be permanently deleted.',
      );
    }
  }

  Future<List<TimelineItem>> items(String threadId) async {
    final data = await _boundedState('/v1/threads/$threadId', const [
      'items',
      'artifacts',
    ]);
    final items = <String, TimelineItem>{};
    for (final json in _objectMaps(data['items'])) {
      final item = TimelineItem.fromJson(json);
      items[item.id] = item;
    }
    for (final manifest in _objectMaps(data['artifacts'])) {
      final artifact = _artifactTimelineItem(manifest);
      final existing = items[artifact.id];
      items[artifact.id] = existing == null
          ? artifact
          : existing.merge(artifact);
    }
    final ordered = items.values.toList();
    _sortTimeline(ordered);
    return ordered;
  }

  Future<TurnSnapshot> startTurn({
    required String threadId,
    required String prompt,
    required String idempotencyKey,
    required List<String> attachmentIds,
  }) async => TurnSnapshot.fromJson(
    await _request(
      'POST',
      '/v1/threads/$threadId/turns',
      body: {'prompt': prompt, 'attachmentIds': attachmentIds},
      idempotencyKey: idempotencyKey,
    ),
  );

  Future<void> commandTurn(
    String turnId,
    String action, {
    String? text,
    List<String> attachmentIds = const [],
  }) async {
    await _request(
      'POST',
      '/v1/turns/$turnId/commands',
      body: {
        'action': action,
        'text': ?text,
        if (attachmentIds.isNotEmpty) 'attachmentIds': attachmentIds,
      },
      idempotencyKey: _randomToken(22),
    );
  }

  Future<EventPage> events(int cursor) async {
    final data = await _request(
      'GET',
      '/v1/events',
      query: {'cursor': '$cursor', 'limit': '200'},
    );
    return EventPage(
      events: _list(data, 'events', ControlPlaneEvent.fromJson),
      nextCursor: (data['nextCursor'] as num?)?.toInt() ?? cursor,
      hasMore: (data['hasMore'] ?? false) as bool,
    );
  }

  Future<Map<String, Object?>> snapshot() =>
      _boundedState('/v1/snapshot', const [
        'projects',
        'threads',
        'activeTurns',
        'items',
        'artifacts',
        'approvals',
        'hosts',
        'devices',
      ]);

  Future<void> decideApproval({
    required String approvalId,
    required bool accepted,
    required String digest,
  }) async {
    await _request(
      'POST',
      '/v1/approvals/$approvalId/decisions',
      body: {
        'decision': accepted ? 'accept' : 'decline',
        'actionDigest': digest,
      },
      idempotencyKey: _randomToken(22),
    );
  }

  Future<AttachmentManifest> uploadAttachment({
    required String projectId,
    required String threadId,
    String? turnId,
    required String name,
    required String mimeType,
    required Uint8List bytes,
  }) async {
    final digest = sha256.convert(bytes).toString();
    final displayName = _safeDisplayFilename(name);
    final wireName = _safeAsciiFilename(displayName);
    final encodedDisplayName = base64Url
        .encode(utf8.encode(displayName))
        .replaceAll('=', '');
    return AttachmentManifest.fromJson(
      await _request(
        'POST',
        '/v1/attachments',
        binaryBody: bytes,
        contentType: mimeType,
        headers: {
          'X-Project-Id': projectId,
          'X-Thread-Id': threadId,
          'X-Turn-Id': ?turnId,
          'X-Content-Sha256': digest,
          'X-Filename': wireName,
          'X-Filename-Display-B64': encodedDisplayName,
        },
        idempotencyKey: _randomToken(22),
      ),
    );
  }

  Future<DownloadedArtifact> downloadArtifact(
    String artifactId, {
    int? rangeStart,
    int? rangeEnd,
  }) async {
    final manifest = await _request('GET', '/v1/artifacts/$artifactId');
    final response = await _sendRequest(
      authenticated: true,
      build: (token) => ApiRequest(
        method: 'GET',
        path: '/v1/artifacts/$artifactId/content',
        accessToken: token,
        headers: {
          if (rangeStart != null)
            'Range': 'bytes=$rangeStart-${rangeEnd?.toString() ?? ''}',
        },
      ),
    );
    if (response.statusCode != 200 && response.statusCode != 206) {
      final raw = response.data;
      final json = raw is Map ? Map<String, Object?>.from(raw) : const {};
      final nested = json['data'];
      final detail = nested is Map ? Map<String, Object?>.from(nested) : json;
      throw ApiException(
        response.statusCode,
        (detail['category'] ?? 'artifact_download_failed').toString(),
        (detail['message'] ?? 'Artifact download failed.').toString(),
      );
    }
    final bytes = response.bodyBytes ?? Uint8List(0);
    final expectedHash = (manifest['sha256'] ?? '') as String;
    if (response.statusCode == 200 &&
        expectedHash.isNotEmpty &&
        sha256.convert(bytes).toString() != expectedHash) {
      throw const ApiException(
        422,
        'artifact_hash_mismatch',
        'Artifact integrity check failed.',
      );
    }
    return DownloadedArtifact(
      id: artifactId,
      name: (manifest['fileName'] ?? manifest['name'] ?? 'artifact').toString(),
      mimeType:
          (manifest['mediaType'] ??
                  manifest['mimeType'] ??
                  'application/octet-stream')
              .toString(),
      sha256: expectedHash,
      bytes: bytes,
      statusCode: response.statusCode,
      contentRange: response.headers['content-range'],
    );
  }

  Future<List<MellonHost>> hosts() async =>
      _list(await _request('GET', '/v1/hosts'), 'hosts', MellonHost.fromJson);

  Future<List<RegisteredWorkspace>> hostWorkspaces(String hostId) async =>
      _list(
        await _request('GET', '/v1/hosts/$hostId/workspaces'),
        'workspaces',
        RegisteredWorkspace.fromJson,
      );

  Future<List<EnrolledDevice>> devices() async => _list(
    await _request('GET', '/v1/devices'),
    'devices',
    EnrolledDevice.fromJson,
  );

  Future<CurrentSession> currentSession() async {
    final data = await _request('GET', '/v1/me');
    return CurrentSession.fromJson(data);
  }

  Future<void> registerPushToken({
    required String deviceId,
    required String provider,
    required String token,
  }) async {
    await _request(
      'PUT',
      '/v1/devices/$deviceId/push-token',
      body: {'provider': provider, 'token': token},
    );
  }

  Future<String> createPairingCode() async {
    final data = await _request('POST', '/v1/pairing-codes', body: const {});
    return (data['code'] ?? '') as String;
  }

  Future<void> revokeDevice(String id) async {
    await _request('DELETE', '/v1/devices/$id');
  }

  Future<void> revokeHost(String id) async {
    await _request('DELETE', '/v1/hosts/$id');
  }

  Future<Map<String, Object?>> _boundedState(
    String path,
    List<String> collectionKeys,
  ) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final collections = <String, List<Object?>>{
          for (final key in collectionKeys) key: <Object?>[],
        };
        Map<String, Object?>? metadata;
        String? pageCursor;
        final seenCursors = <String>{};
        for (var pageCount = 0; pageCount < 2048; pageCount++) {
          final page = await _request(
            'GET',
            path,
            query: {'pageCursor': ?pageCursor},
          );
          metadata ??= Map<String, Object?>.from(page);
          for (final key in collectionKeys) {
            final values = page[key];
            if (values is List) collections[key]!.addAll(values);
          }
          if (page['hasMore'] != true) {
            return {
              ...metadata,
              for (final entry in collections.entries) entry.key: entry.value,
              'hasMore': false,
              'nextPageCursor': null,
            };
          }
          final next = page['nextPageCursor']?.toString();
          if (next == null || next.isEmpty || !seenCursors.add(next)) {
            throw const ApiException(
              409,
              'snapshot_pagination_invalid',
              'Bounded state pagination did not advance.',
            );
          }
          pageCursor = next;
        }
        throw const ApiException(
          409,
          'snapshot_pagination_exhausted',
          'Bounded state exceeded the safe page count.',
        );
      } on ApiException catch (error) {
        if (error.category == 'snapshot_changed' && attempt < 2) continue;
        rethrow;
      }
    }
    throw const ApiException(
      409,
      'snapshot_changed',
      'State continued changing while it was being read.',
    );
  }

  TimelineItem _artifactTimelineItem(Map<String, Object?> manifest) {
    final artifactId = (manifest['id'] ?? manifest['artifactId']).toString();
    final mediaType =
        (manifest['mediaType'] ??
                manifest['mimeType'] ??
                'application/octet-stream')
            .toString();
    return TimelineItem.fromJson({
      'id': manifest['itemId'] ?? 'artifact-$artifactId',
      'threadId': manifest['threadId'] ?? manifest['thread_id'],
      'turnId': manifest['turnId'] ?? manifest['turn_id'] ?? '',
      'kind': mediaType.startsWith('image/') ? 'image' : 'artifact',
      'createdAt': manifest['createdAt'] ?? manifest['created_at'],
      'data': {
        'artifactId': artifactId,
        'name': manifest['fileName'] ?? manifest['filename'] ?? 'Artifact',
        'mimeType': mediaType,
        'size': manifest['size'] ?? manifest['byteSize'] ?? 0,
        'sha256': manifest['sha256'] ?? '',
        'downloadPath': manifest['downloadPath'],
      },
    });
  }

  static List<Map<String, Object?>> _objectMaps(Object? value) => value is List
      ? value
            .whereType<Map>()
            .map((item) => Map<String, Object?>.from(item))
            .toList(growable: false)
      : const [];

  static int _timelineOrder(TimelineItem first, TimelineItem second) {
    final byTime = first.createdAt.compareTo(second.createdAt);
    if (byTime != 0) return byTime;
    return first.sequence.compareTo(second.sequence);
  }

  static void _sortTimeline(List<TimelineItem> items) {
    final originalPositions = <TimelineItem, int>{
      for (var index = 0; index < items.length; index++) items[index]: index,
    };
    items.sort((first, second) {
      final chronological = _timelineOrder(first, second);
      if (chronological != 0) return chronological;
      return originalPositions[first]!.compareTo(originalPositions[second]!);
    });
  }

  Future<Map<String, Object?>> _request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, Object?>? body,
    Uint8List? binaryBody,
    Map<String, String> headers = const {},
    String contentType = 'application/json',
    bool authenticated = true,
    String? idempotencyKey,
  }) async {
    final response = await _sendRequest(
      authenticated: authenticated,
      build: (token) => ApiRequest(
        method: method,
        path: path,
        query: query,
        body: body,
        binaryBody: binaryBody,
        headers: headers,
        contentType: contentType,
        accessToken: token,
        idempotencyKey: idempotencyKey,
      ),
    );
    final json = _responseJson(response);
    if (!response.isSuccess) {
      throw _responseException(response);
    }
    if (json['protocolVersion'] != null &&
        json['protocolVersion'] != mellonProtocolVersion) {
      throw const ApiException(500, 'protocol_mismatch', 'Protocol mismatch.');
    }
    final data = json['data'];
    return data is Map ? Map<String, Object?>.from(data) : json;
  }

  Future<ApiResponse> _sendRequest({
    required bool authenticated,
    required ApiRequest Function(String? accessToken) build,
  }) async {
    if (!authenticated) return transport.send(build(null));
    if (_tokens == null) {
      throw const ApiException(
        401,
        'authentication_required',
        'Sign in is required.',
      );
    }
    if (!_accessTokenIsFresh) await _refreshSession(_sessionGeneration);

    final requestGeneration = _sessionGeneration;
    final tokenUsed = accessToken;
    var response = await transport.send(build(tokenUsed));
    _ensureSessionGeneration(requestGeneration);
    if (response.statusCode != 401) return response;

    final initialFailure = _responseException(response);
    if (_isTerminalCredentialCategory(initialFailure.category)) {
      await _clearSessionIfCurrent(requestGeneration);
      throw initialFailure;
    }

    // Another request may already have rotated the credential after this
    // request was sent. In that case reuse the new access token instead of
    // consuming the newly rotated refresh token again.
    if (accessToken == tokenUsed) {
      await _refreshSession(requestGeneration);
    }
    _ensureSessionGeneration(requestGeneration);
    response = await transport.send(build(accessToken));
    _ensureSessionGeneration(requestGeneration);
    if (response.statusCode == 401) {
      final terminalFailure = _responseException(response);
      await _clearSessionIfCurrent(requestGeneration);
      throw terminalFailure;
    }
    return response;
  }

  bool get _accessTokenIsFresh =>
      _tokens?.expiresAt.isAfter(
        DateTime.now().toUtc().add(const Duration(seconds: 15)),
      ) ??
      false;

  Future<void> _refreshSession(int expectedGeneration) {
    _ensureSessionGeneration(expectedGeneration);
    final active = _refreshInFlight;
    if (active != null && _refreshInFlightGeneration == expectedGeneration) {
      return active;
    }
    late final Future<void> started;
    started = _performRefresh(expectedGeneration).whenComplete(() {
      if (identical(_refreshInFlight, started)) {
        _refreshInFlight = null;
        _refreshInFlightGeneration = null;
      }
    });
    _refreshInFlight = started;
    _refreshInFlightGeneration = expectedGeneration;
    return started;
  }

  Future<void> _performRefresh(int expectedGeneration) async {
    _ensureSessionGeneration(expectedGeneration);
    final refreshToken = _tokens?.refreshToken;
    if (refreshToken == null || refreshToken.isEmpty) {
      await _clearSessionIfCurrent(expectedGeneration);
      throw const ApiException(
        401,
        'session_expired',
        'The session cannot be refreshed.',
      );
    }
    final response = await transport.send(
      ApiRequest(
        method: 'POST',
        path: '/oauth/token',
        body: {'grant_type': 'refresh_token', 'refresh_token': refreshToken},
      ),
    );
    _ensureSessionGeneration(expectedGeneration);
    if (!response.isSuccess) {
      final failure = _responseException(response);
      if (response.statusCode == 400 ||
          response.statusCode == 401 ||
          _isTerminalCredentialCategory(failure.category)) {
        await _clearSessionIfCurrent(expectedGeneration);
      }
      throw failure;
    }
    try {
      await _storeTokens(
        _responseData(response),
        expectedGeneration: expectedGeneration,
        replaceSession: false,
      );
    } on ApiException {
      await _clearSessionIfCurrent(expectedGeneration);
      rethrow;
    } on Object {
      await _clearSessionIfCurrent(expectedGeneration);
      throw const ApiException(
        502,
        'oauth_token_response_invalid',
        'The refreshed credential response is invalid.',
      );
    }
  }

  bool _isTerminalCredentialCategory(String category) => const {
    'credential_revoked',
    'device_revoked',
    'refresh_reuse_detected',
  }.contains(category);

  Map<String, Object?> _responseJson(ApiResponse response) {
    final raw = response.data;
    return raw is Map ? Map<String, Object?>.from(raw) : <String, Object?>{};
  }

  Map<String, Object?> _responseData(ApiResponse response) {
    final json = _responseJson(response);
    final data = json['data'];
    return data is Map ? Map<String, Object?>.from(data) : json;
  }

  ApiException _responseException(ApiResponse response) {
    final json = _responseJson(response);
    final envelopeData = json['data'];
    final error = json['error'];
    final detail = envelopeData is Map
        ? Map<String, Object?>.from(envelopeData)
        : error is Map
        ? Map<String, Object?>.from(error)
        : json;
    return ApiException(
      response.statusCode,
      (detail['category'] ?? detail['error'] ?? 'request_failed').toString(),
      (detail['message'] ?? 'The request could not be completed.').toString(),
    );
  }

  Future<void> _clearSession() async {
    _sessionGeneration += 1;
    _tokens = null;
    await _withCredentialMutation(tokenStore.clear);
  }

  Future<void> _clearSessionIfCurrent(int expectedGeneration) async {
    if (expectedGeneration != _sessionGeneration) return;
    await _clearSession();
  }

  Future<void> _storeTokens(
    Map<String, Object?> data, {
    required int expectedGeneration,
    required bool replaceSession,
  }) async {
    final access = (data['accessToken'] ?? data['access_token'])?.toString();
    final refresh = (data['refreshToken'] ?? data['refresh_token'])?.toString();
    if (access == null ||
        access.isEmpty ||
        refresh == null ||
        refresh.isEmpty) {
      throw const ApiException(
        502,
        'oauth_token_response_invalid',
        'The credential response is incomplete.',
      );
    }
    final tokens = SessionTokens(
      accessToken: access,
      refreshToken: refresh,
      expiresAt: DateTime.now().add(
        Duration(
          seconds:
              ((data['expiresIn'] ?? data['expires_in']) as num?)?.toInt() ??
              900,
        ),
      ),
    );
    await _withCredentialMutation(() async {
      _ensureGeneration(expectedGeneration);
      var commitGeneration = expectedGeneration;
      if (replaceSession) {
        _sessionGeneration += 1;
        commitGeneration = _sessionGeneration;
        _tokens = null;
      }
      try {
        await tokenStore.write(tokens);
      } on Object {
        if (commitGeneration == _sessionGeneration) {
          _tokens = null;
          await tokenStore.clear();
        }
        rethrow;
      }
      if (commitGeneration != _sessionGeneration) {
        throw _sessionChangedException;
      }
      _tokens = tokens;
    });
  }

  Future<T> _withCredentialMutation<T>(Future<T> Function() action) async {
    final preceding = _credentialMutation;
    final release = Completer<void>();
    _credentialMutation = release.future;
    await preceding;
    try {
      return await action();
    } finally {
      release.complete();
    }
  }

  Future<T> _withAuthorizationMutation<T>(Future<T> Function() action) async {
    final preceding = _authorizationMutation;
    final release = Completer<void>();
    _authorizationMutation = release.future;
    await preceding;
    try {
      return await action();
    } finally {
      release.complete();
    }
  }

  void _ensureSessionGeneration(int expectedGeneration) {
    _ensureGeneration(expectedGeneration);
    if (_tokens == null) {
      throw _sessionChangedException;
    }
  }

  void _ensureGeneration(int expectedGeneration) {
    if (expectedGeneration != _sessionGeneration) {
      throw _sessionChangedException;
    }
  }

  ApiException get _sessionChangedException => const ApiException(
    401,
    'session_changed',
    'The session changed while the request was in progress.',
  );

  List<T> _list<T>(
    Map<String, Object?> data,
    String key,
    T Function(Map<String, Object?>) decode,
  ) {
    final raw = data[key] ?? data['items'] ?? const [];
    return (raw as List)
        .map((item) => decode(Map<String, Object?>.from(item as Map)))
        .toList(growable: false);
  }

  String _randomToken(int length) {
    return generateProtocolToken(length);
  }

  String _safeDisplayFilename(String value) {
    final sanitized = value
        .replaceAll(RegExp(r'[\\/\x00-\x1f\x7f]'), '_')
        .trim();
    final runes = (sanitized.isEmpty ? 'attachment' : sanitized).runes;
    return String.fromCharCodes(runes.take(160));
  }

  String _safeAsciiFilename(String value) {
    final buffer = StringBuffer();
    for (final rune in value.runes) {
      final allowed =
          (rune >= 0x30 && rune <= 0x39) ||
          (rune >= 0x41 && rune <= 0x5a) ||
          (rune >= 0x61 && rune <= 0x7a) ||
          rune == 0x2e ||
          rune == 0x5f ||
          rune == 0x2d;
      buffer.writeCharCode(allowed ? rune : 0x5f);
      if (buffer.length >= 120) break;
    }
    final sanitized = buffer.toString().replaceAll(RegExp(r'_+'), '_');
    return sanitized.isEmpty ? 'attachment' : sanitized;
  }

  void close() => transport.close();
}
