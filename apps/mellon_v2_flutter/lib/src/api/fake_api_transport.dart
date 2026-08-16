import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:mellon_protocol_dart/mellon_protocol_dart.dart'
    show mellonProtocolVersion;

import 'api_transport.dart';

/// Deterministic in-process control plane used only by explicit demo builds and
/// automated tests. It exercises the same versioned request surface as HTTP.
class FakeApiTransport implements ApiTransport {
  FakeApiTransport({
    this.autoCompleteTurns = true,
    this.turnStartDelay = Duration.zero,
  }) {
    _seed();
  }

  final bool autoCompleteTurns;
  final Duration turnStartDelay;
  final List<ApiRequest> requests = [];
  final List<Map<String, Object?>> _events = [];
  final Map<String, Map<String, Object?>> _projects = {};
  final Map<String, Map<String, Object?>> _threads = {};
  final Map<String, List<Map<String, Object?>>> _items = {};
  final Map<String, Map<String, Object?>> _turns = {};
  final Map<String, Map<String, Object?>> _attachments = {};
  final Map<String, Map<String, Object?>> _artifacts = {};
  final Map<String, Uint8List> _artifactBytes = {};
  final Map<String, Map<String, String>> _oauthCodes = {};
  final Map<String, Map<String, Object?>> _devices = {};
  final Map<String, Map<String, Object?>> _hosts = {};
  final Map<String, List<Map<String, Object?>>> _workspaces = {};
  var _sequence = 0;
  var _counter = 20;
  var _accessToken = 'synthetic-access-0';
  var _refreshToken = 'synthetic-refresh-0';
  bool offline = false;
  bool sessionRevoked = false;
  bool rejectRefreshAsReplay = false;
  bool _accessExpired = false;
  bool _cursorExpiredOnce = false;
  bool _corruptArtifactOnce = false;
  bool _truncateSnapshotHistoryOnce = false;
  bool _workspaceLoadFailsOnce = false;
  final Set<String> _snapshotTurnOmissions = {};

  void setOffline(bool value) => offline = value;

  void expireCursorOnce() => _cursorExpiredOnce = true;

  void truncateNextSnapshotHistory() => _truncateSnapshotHistoryOnce = true;

  void corruptArtifactOnce() => _corruptArtifactOnce = true;

  void expireAccessToken() => _accessExpired = true;

  void failWorkspaceLoadOnce() => _workspaceLoadFailsOnce = true;

  int get refreshRequestCount => requests.where((request) {
    return request.path == '/oauth/token' &&
        request.body?['grant_type'] == 'refresh_token';
  }).length;

  void omitTurnFromNextSnapshot(String turnId) {
    _snapshotTurnOmissions.add(turnId);
  }

  void advanceGlobalCursor(int count) => _sequence += count;

  void clearAuthoritativeCollections() {
    _projects.clear();
    _threads.clear();
    _items.clear();
    _artifacts.clear();
    _artifactBytes.clear();
    _hosts.clear();
    _devices.clear();
  }

  void emitArtifactManifest({
    required String threadId,
    required String turnId,
    required String artifactId,
    required String fileName,
    required String mediaType,
    required Uint8List bytes,
    String? itemId,
  }) {
    final attachmentId = 'artifact-bytes-$artifactId';
    final manifest = <String, Object?>{
      'id': artifactId,
      'projectId': _projectIdForThread(threadId),
      'threadId': threadId,
      'turnId': turnId,
      'itemId': itemId,
      'fileName': fileName,
      'mediaType': mediaType,
      'size': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'attachmentId': attachmentId,
    };
    _artifactBytes[attachmentId] = bytes;
    _artifacts[artifactId] = manifest;
    _emit(
      kind: 'artifactCreated',
      projectId: _projectIdForThread(threadId),
      threadId: threadId,
      turnId: turnId,
      itemId: itemId,
      payload: manifest,
    );
  }

  void emitCanonicalItem({
    required String threadId,
    required String turnId,
    required String itemId,
    required String itemType,
    required Map<String, Object?> payload,
    String eventKind = 'itemStarted',
  }) {
    final item = <String, Object?>{
      'id': itemId,
      'threadId': threadId,
      'turnId': turnId,
      'kind': itemType,
      'status': eventKind == 'itemCompleted' ? 'completed' : 'running',
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'data': payload,
    };
    final items = _items.putIfAbsent(threadId, () => []);
    final existing = items.indexWhere((candidate) => candidate['id'] == itemId);
    if (existing < 0) {
      items.add(item);
    } else {
      items[existing] = item;
    }
    _emit(
      kind: eventKind,
      projectId: _projectIdForThread(threadId),
      threadId: threadId,
      turnId: turnId,
      itemId: itemId,
      payload: item,
    );
  }

  void emitHostStatus(Map<String, Object?> host) {
    final id = host['id'] as String;
    _hosts[id] = Map<String, Object?>.from(host);
    _emit(
      kind: 'hostStatusChanged',
      projectId: '',
      hostId: id,
      payload: _hosts[id]!,
    );
  }

  void emitDeviceRevoked(String deviceId) {
    final device = _devices[deviceId];
    if (device != null) {
      device['revokedAt'] = DateTime.now().toUtc().toIso8601String();
    }
    _emit(kind: 'deviceRevoked', projectId: '', payload: {'id': deviceId});
  }

  void emitProjectUpsert(Map<String, Object?> project, {bool created = true}) {
    final id = project['id'] as String;
    _projects[id] = Map<String, Object?>.from(project);
    _emit(
      kind: created ? 'projectCreated' : 'projectUpdated',
      projectId: id,
      hostId: project['hostId'] as String?,
      payload: _projects[id]!,
    );
  }

  void emitThreadUpsert(Map<String, Object?> thread, {bool created = true}) {
    final id = thread['id'] as String;
    _threads[id] = Map<String, Object?>.from(thread);
    _items.putIfAbsent(id, () => []);
    _emit(
      kind: created ? 'threadCreated' : 'threadUpdated',
      projectId: thread['projectId'] as String,
      hostId: thread['hostId'] as String?,
      threadId: id,
      payload: _threads[id]!,
    );
  }

  void emitThreadDeleted(String threadId) {
    final thread = _threads.remove(threadId);
    if (thread == null) return;
    _items.remove(threadId);
    _artifacts.removeWhere((_, artifact) => artifact['threadId'] == threadId);
    _emit(
      kind: 'threadDeleted',
      projectId: thread['projectId'] as String,
      hostId: thread['hostId'] as String?,
      payload: {'id': threadId, 'threadId': threadId},
    );
  }

  @override
  Future<ApiResponse> send(ApiRequest request) async {
    requests.add(request);
    if (offline) throw const ApiException(0, 'network_unavailable', 'Offline');
    if (sessionRevoked && request.path.startsWith('/v1/')) {
      return _error(401, 'device_revoked', 'This device has been revoked.');
    }
    if (request.path.startsWith('/v1/') &&
        (_accessExpired || request.accessToken != _accessToken)) {
      return _error(401, 'invalid_token', 'Access token expired.');
    }
    if (request.path == '/oauth/authorize' && request.method == 'GET') {
      final redirect = Uri.tryParse(request.query['redirect_uri'] ?? '');
      final challenge = request.query['code_challenge'];
      final state = request.query['state'];
      final account = request.query['account'];
      if (redirect == null ||
          challenge == null ||
          state == null ||
          state.length < 8 ||
          !const {'anita', 'controller', 'admin'}.contains(account)) {
        return _error(400, 'oauth_request_invalid', 'Invalid authorization.');
      }
      final code = 'oauth-code-${++_counter}';
      _oauthCodes[code] = {
        'challenge': challenge,
        'clientId': request.query['client_id'] ?? '',
        'redirectUri': redirect.toString(),
      };
      final location = redirect.replace(
        queryParameters: {'code': code, 'state': state},
      );
      return ApiResponse(
        statusCode: 302,
        data: null,
        headers: {'location': location.toString()},
      );
    }
    if (request.path == '/oauth/token' && request.method == 'POST') {
      final body = request.body ?? const {};
      if (body['grant_type'] == 'refresh_token') {
        if (sessionRevoked) {
          return _error(401, 'credential_revoked', 'Credential is revoked.');
        }
        if (rejectRefreshAsReplay) {
          return _error(
            400,
            'refresh_reuse_detected',
            'Refresh credential reuse revoked this session.',
          );
        }
        if (body['refresh_token'] != _refreshToken) {
          return _error(400, 'invalid_grant', 'Refresh credential is invalid.');
        }
        _accessToken = 'synthetic-access-${++_counter}';
        _refreshToken = 'synthetic-refresh-${++_counter}';
        _accessExpired = false;
        return _ok({
          'access_token': _accessToken,
          'refresh_token': _refreshToken,
          'expires_in': 3600,
          'token_type': 'Bearer',
        });
      }
      final code = body['code'];
      final pending = _oauthCodes.remove(code);
      final verifier = body['code_verifier']?.toString() ?? '';
      final actualChallenge = base64Url
          .encode(sha256.convert(utf8.encode(verifier)).bytes)
          .replaceAll('=', '');
      if (body['grant_type'] != 'authorization_code' ||
          pending == null ||
          pending['challenge'] != actualChallenge ||
          pending['clientId'] != body['client_id'] ||
          pending['redirectUri'] != body['redirect_uri']) {
        return _error(400, 'oauth_code_invalid', 'Invalid authorization code.');
      }
      return _ok({
        'access_token': _accessToken,
        'refresh_token': _refreshToken,
        'expires_in': 3600,
        'token_type': 'Bearer',
      });
    }
    if (request.path == '/v1/projects' && request.method == 'GET') {
      if (_workspaceLoadFailsOnce) {
        _workspaceLoadFailsOnce = false;
        throw const ApiException(
          0,
          'network_unavailable',
          'Workspace bootstrap failed.',
        );
      }
      return _ok({'projects': _projects.values.toList()});
    }
    if (request.path == '/v1/projects' && request.method == 'POST') {
      final hostId = request.body?['hostId']?.toString() ?? '';
      final workspaceId = request.body?['workspaceId']?.toString();
      Map<String, Object?>? workspace;
      for (final candidate in _workspaces[hostId] ?? const []) {
        if (candidate['id'] == workspaceId) {
          workspace = candidate;
          break;
        }
      }
      if (workspace == null) {
        return _error(404, 'workspace_not_found', 'Unknown workspace.');
      }
      final id = 'project-${++_counter}';
      final now = DateTime.now().toUtc().toIso8601String();
      final project = <String, Object?>{
        'id': id,
        'name': request.body?['name'] ?? 'New project',
        'hostId': hostId,
        'workspaceLabel': workspace['workspaceLabel'],
        'createdAt': now,
        'updatedAt': now,
        'archivedAt': null,
      };
      _projects[id] = project;
      _emit(
        kind: 'projectCreated',
        projectId: id,
        hostId: hostId,
        payload: project,
      );
      return _ok(project, status: 201);
    }
    if (request.path == '/v1/hosts' && request.method == 'GET') {
      return _ok({'hosts': _hosts.values.toList()});
    }
    if (request.path == '/v1/devices' && request.method == 'GET') {
      return _ok({'devices': _devices.values.toList()});
    }
    if (request.path == '/v1/me' && request.method == 'GET') {
      return _ok({
        'user': {
          'displayName': 'Test controller',
          'roles': ['controller', 'approver'],
        },
        'deviceId': 'device-browser',
      });
    }
    if (request.path == '/v1/pairing-codes' && request.method == 'POST') {
      return _ok({'code': 'MEL-7Q4-K2P'});
    }
    if (request.path == '/v1/events' && request.method == 'GET') {
      if (_cursorExpiredOnce) {
        _cursorExpiredOnce = false;
        return _error(410, 'cursor_expired', 'Replay cursor expired.');
      }
      final cursor = int.tryParse(request.query['cursor'] ?? '') ?? 0;
      return _ok({
        'events': _events.where((event) {
          return (event['sequence'] as int) > cursor;
        }).toList(),
        'nextCursor': _sequence,
        'hasMore': false,
      });
    }
    if (request.path == '/v1/snapshot' && request.method == 'GET') {
      final truncatedHistory = _truncateSnapshotHistoryOnce;
      _truncateSnapshotHistoryOnce = false;
      return _ok({
        'projects': _projects.values.toList(),
        'threads': _threads.values.toList(),
        'activeTurns': _turns.values
            .where((turn) => !_snapshotTurnOmissions.remove(turn['id']))
            .where(
              (turn) => const {
                'queued',
                'running',
                'waitingForApproval',
              }.contains(turn['state']),
            )
            .toList(),
        'items': truncatedHistory
            ? const <Object?>[]
            : _items.values.expand((items) => items).toList(),
        'artifacts': truncatedHistory
            ? const <Object?>[]
            : _artifacts.values.toList(),
        'approvals': const [],
        'hosts': _hosts.values.toList(),
        'devices': _devices.values.toList(),
        'highWaterCursor': _sequence,
        'truncatedCollections': truncatedHistory
            ? const ['items', 'artifacts']
            : const <String>[],
      });
    }

    final segments = request.path
        .split('/')
        .where((part) => part.isNotEmpty)
        .toList();
    if (segments.length == 4 &&
        segments[0] == 'v1' &&
        segments[1] == 'hosts' &&
        segments[3] == 'workspaces' &&
        request.method == 'GET') {
      return _ok({'workspaces': _workspaces[segments[2]] ?? const []});
    }
    if (segments.length == 4 &&
        segments[0] == 'v1' &&
        segments[1] == 'projects' &&
        segments[3] == 'threads') {
      final projectId = segments[2];
      if (request.method == 'GET') {
        return _ok({
          'threads': _threads.values
              .where((thread) => thread['projectId'] == projectId)
              .toList(),
        });
      }
      if (request.method == 'POST') {
        final id = 'thread-${++_counter}';
        final thread = <String, Object?>{
          'id': id,
          'projectId': projectId,
          'title': request.body?['title'] ?? 'New conversation',
          'model': request.body?['model'],
          'hostId': _projects[projectId]?['hostId'] ?? 'host-studio',
          'updatedAt': DateTime.now().toUtc().toIso8601String(),
          'archived': false,
        };
        _threads[id] = thread;
        _items[id] = [];
        _emit(
          kind: 'threadCreated',
          projectId: projectId,
          hostId: thread['hostId'] as String?,
          threadId: id,
          payload: thread,
        );
        return _ok(thread, status: 201);
      }
    }
    if (segments.length == 3 &&
        segments[0] == 'v1' &&
        segments[1] == 'threads') {
      final id = segments[2];
      final thread = _threads[id];
      if (thread == null) return _error(404, 'not_found', 'Unknown thread.');
      if (request.method == 'GET') {
        return _ok({
          ...thread,
          'items': _items[id] ?? const [],
          'artifacts': _artifacts.values
              .where((artifact) => artifact['threadId'] == id)
              .toList(),
        });
      }
      if (request.method == 'PATCH') {
        if (request.body?.containsKey('hostId') == true) {
          return _error(
            409,
            'thread_host_immutable',
            'Conversation host assignment is immutable.',
          );
        }
        thread.addAll(request.body ?? const {});
        thread['updatedAt'] = DateTime.now().toUtc().toIso8601String();
        _emit(
          kind: 'threadUpdated',
          projectId: thread['projectId'] as String,
          hostId: thread['hostId'] as String?,
          threadId: id,
          payload: thread,
        );
        return _ok(thread);
      }
      if (request.method == 'DELETE') {
        emitThreadDeleted(id);
        return _ok({'threadId': id, 'deleted': true});
      }
    }
    if (segments.length == 4 &&
        segments[0] == 'v1' &&
        segments[1] == 'threads' &&
        segments[3] == 'turns' &&
        request.method == 'POST') {
      if (turnStartDelay > Duration.zero) {
        await Future<void>.delayed(turnStartDelay);
      }
      return _startTurn(segments[2], request);
    }
    if (segments.length == 4 &&
        segments[0] == 'v1' &&
        segments[1] == 'turns' &&
        segments[3] == 'commands' &&
        request.method == 'POST') {
      final turnId = segments[2];
      final action = request.body?['action'];
      if (action == 'interrupt') {
        emitTerminal(turnId, 'interrupted');
      } else if (action == 'steer') {
        final turn = _turns[turnId];
        if (turn != null) {
          emitItem(
            threadId: turn['threadId'] as String,
            turnId: turnId,
            kind: 'userMessage',
            data: {
              'text': request.body?['text'],
              'steering': true,
              'attachmentIds': request.body?['attachmentIds'] ?? const [],
            },
          );
        }
      }
      return _ok({'accepted': true});
    }
    if (segments.length == 5 &&
        segments[0] == 'v1' &&
        segments[1] == 'approvals' &&
        segments[3] == 'decisions' &&
        request.method == 'POST') {
      return _error(404, 'not_found', 'Unknown approval.');
    }
    if (segments.length == 4 &&
        segments[0] == 'v1' &&
        segments[1] == 'approvals' &&
        segments[3] == 'decisions' &&
        request.method == 'POST') {
      final approvalId = segments[2];
      for (final entry in _items.entries) {
        final index = entry.value.indexWhere((item) {
          if (item['id'] == approvalId) return true;
          final data = item['data'];
          return data is Map && data['approvalId'] == approvalId;
        });
        if (index < 0) continue;
        final item = entry.value[index];
        final data = Map<String, Object?>.from(item['data'] as Map);
        if (data['actionDigest'] != request.body?['actionDigest']) {
          return _error(409, 'digest_mismatch', 'Approval digest changed.');
        }
        data['decision'] = request.body?['decision'] == 'accept'
            ? 'accepted'
            : 'declined';
        final updated = {...item, 'data': data};
        entry.value[index] = updated;
        _emit(
          kind: 'item.upserted',
          projectId: _projectIdForThread(entry.key),
          threadId: entry.key,
          turnId: item['turnId'] as String?,
          itemId: approvalId,
          payload: updated,
        );
        return _ok({'recorded': true});
      }
      return _error(404, 'not_found', 'Unknown approval.');
    }
    if (request.path == '/v1/attachments' && request.method == 'POST') {
      return _upload(request);
    }
    if (segments.length == 3 &&
        segments[0] == 'v1' &&
        segments[1] == 'artifacts' &&
        request.method == 'GET') {
      final artifact = _artifacts[segments[2]];
      return artifact == null
          ? _error(404, 'not_found', 'Unknown artifact.')
          : _ok(artifact);
    }
    if (segments.length == 4 &&
        segments[0] == 'v1' &&
        segments[1] == 'artifacts' &&
        segments[3] == 'content' &&
        request.method == 'GET') {
      final artifact = _artifacts[segments[2]];
      final attachmentId = artifact?['attachmentId'] as String?;
      final bytes = attachmentId == null ? null : _artifactBytes[attachmentId];
      if (artifact == null || bytes == null) {
        return _error(404, 'not_found', 'Unknown artifact.');
      }
      final range = request.headers['Range'];
      if (range != null) {
        final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
        if (match == null) {
          return _error(416, 'range_invalid', 'Invalid range.');
        }
        final start = int.parse(match.group(1)!);
        final requestedEnd = int.tryParse(match.group(2) ?? '');
        final end = (requestedEnd ?? bytes.length - 1).clamp(
          start,
          bytes.length - 1,
        );
        return ApiResponse(
          statusCode: 206,
          data: null,
          bodyBytes: Uint8List.sublistView(bytes, start, end + 1),
          headers: {
            'content-type': artifact['mediaType'].toString(),
            'content-range': 'bytes $start-$end/${bytes.length}',
            'accept-ranges': 'bytes',
          },
        );
      }
      final responseBytes = _corruptArtifactOnce
          ? Uint8List.fromList([...bytes, 0])
          : bytes;
      _corruptArtifactOnce = false;
      return ApiResponse(
        statusCode: 200,
        data: null,
        bodyBytes: responseBytes,
        headers: {
          'content-type': artifact['mediaType'].toString(),
          'accept-ranges': 'bytes',
        },
      );
    }
    if (segments.length == 3 &&
        segments[0] == 'v1' &&
        segments[1] == 'devices' &&
        request.method == 'DELETE') {
      final device = _devices[segments[2]];
      if (device == null) return _error(404, 'not_found', 'Unknown device.');
      device['revokedAt'] = DateTime.now().toUtc().toIso8601String();
      if (device['current'] == true) sessionRevoked = true;
      return _ok({'revoked': true});
    }
    if (segments.length == 4 &&
        segments[0] == 'v1' &&
        segments[1] == 'devices' &&
        segments[3] == 'push-token' &&
        request.method == 'PUT') {
      if (!_devices.containsKey(segments[2])) {
        return _error(404, 'not_found', 'Unknown device.');
      }
      final provider = request.body?['provider'];
      if (!const {'apns', 'fcm'}.contains(provider) ||
          (request.body?['token']?.toString().isEmpty ?? true)) {
        return _error(422, 'push_token_invalid', 'Push token is invalid.');
      }
      return _ok({'registered': true});
    }
    if (segments.length == 3 &&
        segments[0] == 'v1' &&
        segments[1] == 'hosts' &&
        request.method == 'DELETE') {
      final host = _hosts[segments[2]];
      if (host == null) return _error(404, 'not_found', 'Unknown host.');
      host['revokedAt'] = DateTime.now().toUtc().toIso8601String();
      host['status'] = 'revoked';
      return _ok({'revoked': true});
    }
    return _error(404, 'not_found', 'Unknown endpoint.');
  }

  ApiResponse _startTurn(String threadId, ApiRequest request) {
    if (!_threads.containsKey(threadId)) {
      return _error(404, 'not_found', 'Unknown thread.');
    }
    final duplicate = _turns.values.where(
      (turn) => turn['idempotencyKey'] == request.idempotencyKey,
    );
    if (duplicate.isNotEmpty) return _ok(duplicate.first);
    final turnId = 'turn-${++_counter}';
    final turn = <String, Object?>{
      'id': turnId,
      'threadId': threadId,
      'state': 'running',
      'idempotencyKey': request.idempotencyKey,
    };
    _turns[turnId] = turn;
    emitItem(
      threadId: threadId,
      turnId: turnId,
      kind: 'userMessage',
      data: {
        'text': request.body?['prompt'] ?? '',
        'attachmentIds': request.body?['attachmentIds'] ?? const [],
      },
    );
    _emit(
      kind: 'turn.updated',
      projectId: _projectIdForThread(threadId),
      threadId: threadId,
      turnId: turnId,
      payload: turn,
    );
    if (autoCompleteTurns) {
      unawaited(_autoComplete(threadId, turnId));
    }
    return _ok(turn, status: 201);
  }

  Future<void> _autoComplete(String threadId, String turnId) async {
    await Future<void>.delayed(const Duration(milliseconds: 40));
    if ((_turns[turnId]?['state']) != 'running') return;
    emitItem(
      threadId: threadId,
      turnId: turnId,
      kind: 'reasoning',
      data: {'summary': 'Checking the project and preparing a safe plan.'},
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));
    if ((_turns[turnId]?['state']) != 'running') return;
    emitItem(
      threadId: threadId,
      turnId: turnId,
      kind: 'assistantMessage',
      data: {'text': 'I reviewed the request and prepared the next step.'},
    );
    emitTerminal(turnId, 'completed');
  }

  void emitTerminal(String turnId, String state) {
    final turn = _turns[turnId];
    if (turn == null) return;
    turn['state'] = state;
    _emit(
      kind: 'turn.updated',
      projectId: _projectIdForThread(turn['threadId'] as String),
      threadId: turn['threadId'] as String,
      turnId: turnId,
      payload: turn,
    );
  }

  Map<String, Object?> emitItem({
    required String threadId,
    required String turnId,
    required String kind,
    required Map<String, Object?> data,
    String? id,
  }) {
    final itemId = id ?? 'item-${++_counter}';
    final item = <String, Object?>{
      'id': itemId,
      'threadId': threadId,
      'turnId': turnId,
      'kind': kind,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'sequence': _sequence + 1,
      'data': data,
    };
    final list = _items.putIfAbsent(threadId, () => []);
    final existing = list.indexWhere((candidate) => candidate['id'] == itemId);
    if (existing < 0) {
      list.add(item);
    } else {
      list[existing] = item;
    }
    _emit(
      kind: 'item.upserted',
      projectId: _projectIdForThread(threadId),
      threadId: threadId,
      turnId: turnId,
      itemId: itemId,
      payload: item,
    );
    return item;
  }

  ApiResponse _upload(ApiRequest request) {
    final bytes = request.binaryBody;
    if (bytes == null) {
      return _error(
        422,
        'invalid_attachment',
        'Attachment bytes are required.',
      );
    }
    final projectId = request.headers['X-Project-Id'];
    final threadId = request.headers['X-Thread-Id'];
    if (projectId == null ||
        threadId == null ||
        _projectIdForThread(threadId) != projectId) {
      return _error(
        403,
        'resource_binding_invalid',
        'Attachment binding failed.',
      );
    }
    if (bytes.length > 10 * 1024 * 1024) {
      return _error(413, 'attachment_too_large', 'Attachment is too large.');
    }
    final expected = sha256.convert(bytes).toString();
    if (expected != request.headers['X-Content-Sha256']) {
      return _error(422, 'attachment_mismatch', 'Attachment did not validate.');
    }
    final id = 'attachment-${++_counter}';
    final manifest = <String, Object?>{
      'id': id,
      'name': _decodedDisplayFilename(request),
      'mimeType': request.contentType,
      'size': bytes.length,
      'sha256': expected,
      'downloadUrl': '/v1/attachments/$id',
    };
    _attachments[id] = manifest;
    return _ok(manifest, status: 201);
  }

  void _emit({
    required String kind,
    required String projectId,
    required Map<String, Object?> payload,
    String? hostId,
    String? threadId,
    String? turnId,
    String? itemId,
  }) {
    final sequence = ++_sequence;
    _events.add({
      'id': 'event-$sequence',
      'sequence': sequence,
      'kind': kind,
      'projectId': projectId,
      'hostId': ?hostId,
      'threadId': ?threadId,
      'turnId': ?turnId,
      'itemId': ?itemId,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'payload': payload,
    });
  }

  String _projectIdForThread(String threadId) =>
      (_threads[threadId]?['projectId'] ?? '') as String;

  String _decodedDisplayFilename(ApiRequest request) {
    final encoded = request.headers['X-Filename-Display-B64'];
    if (encoded == null) return request.headers['X-Filename'] ?? 'attachment';
    return utf8.decode(base64Url.decode(base64Url.normalize(encoded)));
  }

  ApiResponse _ok(Map<String, Object?> data, {int status = 200}) => ApiResponse(
    statusCode: status,
    data: {'protocolVersion': mellonProtocolVersion, 'data': data},
  );

  ApiResponse _error(int status, String category, String message) =>
      ApiResponse(
        statusCode: status,
        data: {
          'protocolVersion': mellonProtocolVersion,
          'error': {'category': category, 'message': message},
        },
      );

  void _seed() {
    final now = DateTime.now().toUtc().toIso8601String();
    final reportBytes = Uint8List.fromList(
      utf8.encode('<h1>Release ready</h1>'),
    );
    _artifactBytes['artifact-bytes-release'] = reportBytes;
    _artifacts['artifact-release'] = {
      'id': 'artifact-release',
      'projectId': 'project-orbit',
      'threadId': 'thread-release',
      'turnId': 'seed-turn',
      'itemId': 'seed-artifact',
      'fileName': 'release-summary.html',
      'mediaType': 'text/html',
      'size': reportBytes.length,
      'sha256': sha256.convert(reportBytes).toString(),
      'createdAt': now,
      'attachmentId': 'artifact-bytes-release',
    };
    final imageBytes = Uint8List.fromList(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      ),
    );
    _artifactBytes['artifact-bytes-image'] = imageBytes;
    _artifacts['artifact-image'] = {
      'id': 'artifact-image',
      'projectId': 'project-orbit',
      'threadId': 'thread-release',
      'turnId': 'seed-turn',
      'itemId': 'seed-image',
      'fileName': 'release-status.png',
      'mediaType': 'image/png',
      'size': imageBytes.length,
      'sha256': sha256.convert(imageBytes).toString(),
      'createdAt': now,
      'attachmentId': 'artifact-bytes-image',
    };
    _projects['project-orbit'] = {
      'id': 'project-orbit',
      'name': 'Orbit launch',
      'hostId': 'host-studio',
      'workspaceLabel': 'Mobile release workspace',
      'createdAt': now,
      'updatedAt': now,
      'archivedAt': null,
    };
    _projects['project-garden'] = {
      'id': 'project-garden',
      'name': 'Garden notes',
      'hostId': 'host-studio',
      'workspaceLabel': 'Research workspace',
      'createdAt': now,
      'updatedAt': now,
      'archivedAt': null,
    };
    _hosts['host-studio'] = {
      'id': 'host-studio',
      'displayName': 'Studio Mac',
      'platform': 'macOS',
      'status': 'online',
      'lastSeenAt': now,
      'revokedAt': null,
    };
    _workspaces['host-studio'] = [
      {
        'id': 'workspace-mobile-release',
        'hostId': 'host-studio',
        'workspaceLabel': 'Mobile release workspace',
        'createdAt': now,
      },
      {
        'id': 'workspace-research',
        'hostId': 'host-studio',
        'workspaceLabel': 'Research workspace',
        'createdAt': now,
      },
    ];
    _hosts['host-lab'] = {
      'id': 'host-lab',
      'displayName': 'Build lab',
      'platform': 'Linux',
      'status': 'offline',
      'lastSeenAt': DateTime.now()
          .subtract(const Duration(hours: 3))
          .toUtc()
          .toIso8601String(),
      'revokedAt': null,
    };
    _workspaces['host-lab'] = const [];
    _devices['device-browser'] = {
      'id': 'device-browser',
      'displayName': 'This browser',
      'platform': 'Web',
      'roles': ['controller', 'approver'],
      'current': true,
      'lastSeenAt': now,
      'revokedAt': null,
    };
    _devices['device-phone'] = {
      'id': 'device-phone',
      'displayName': 'Anita’s phone',
      'platform': 'iOS',
      'roles': ['controller'],
      'current': false,
      'lastSeenAt': now,
      'revokedAt': null,
    };
    _threads['thread-release'] = {
      'id': 'thread-release',
      'projectId': 'project-orbit',
      'title': 'Release readiness',
      'model': 'gpt-5.6-codex',
      'hostId': 'host-studio',
      'updatedAt': now,
      'archived': false,
    };
    _threads['thread-accessibility'] = {
      'id': 'thread-accessibility',
      'projectId': 'project-orbit',
      'title': 'Accessibility pass',
      'model': 'gpt-5.6-codex',
      'hostId': 'host-studio',
      'updatedAt': now,
      'archived': false,
    };
    _threads['thread-research'] = {
      'id': 'thread-research',
      'projectId': 'project-garden',
      'title': 'Research outline',
      'model': 'gpt-5.5',
      'hostId': 'host-studio',
      'updatedAt': now,
      'archived': false,
    };
    _items['thread-release'] = [
      {
        'id': 'seed-user',
        'threadId': 'thread-release',
        'turnId': 'seed-turn',
        'kind': 'userMessage',
        'createdAt': now,
        'data': {'text': 'Check the release checklist.'},
      },
      {
        'id': 'seed-plan',
        'threadId': 'thread-release',
        'turnId': 'seed-turn',
        'kind': 'plan',
        'createdAt': now,
        'data': {
          'title': 'Release pass',
          'steps': ['Run tests', 'Inspect artifacts', 'Prepare rollout'],
          'completedSteps': 1,
        },
      },
      {
        'id': 'seed-command',
        'threadId': 'thread-release',
        'turnId': 'seed-turn',
        'kind': 'command',
        'createdAt': now,
        'data': {
          'command': 'flutter test',
          'status': 'completed',
          'output': 'All tests passed.',
        },
      },
      {
        'id': 'seed-diff',
        'threadId': 'thread-release',
        'turnId': 'seed-turn',
        'kind': 'diff',
        'createdAt': now,
        'data': {
          'path': 'lib/release.dart',
          'added': 12,
          'removed': 3,
          'diff': '+ safe rollout\n- legacy flag',
        },
      },
      {
        'id': 'approval-seed',
        'threadId': 'thread-release',
        'turnId': 'seed-turn',
        'kind': 'approval',
        'createdAt': now,
        'data': {
          'title': 'Run signed release build',
          'detail': 'Allows the build tool to read signing configuration.',
          'host': 'Studio Mac',
          'expiresAt': DateTime.now()
              .add(const Duration(minutes: 8))
              .toUtc()
              .toIso8601String(),
          'actionDigest': 'sha256:5fbd9a8149703a52',
          'approvalId': 'approval-resource-seed',
          'decision': 'pending',
        },
      },
      {
        'id': 'seed-artifact',
        'threadId': 'thread-release',
        'turnId': 'seed-turn',
        'kind': 'artifact',
        'createdAt': now,
        'data': {
          'name': 'release-summary.html',
          'mimeType': 'text/html',
          'size': 18432,
          'artifactId': 'artifact-release',
        },
      },
      {
        'id': 'seed-image',
        'threadId': 'thread-release',
        'turnId': 'seed-turn',
        'kind': 'image',
        'createdAt': now,
        'data': {
          'name': 'release-status.png',
          'mimeType': 'image/png',
          'size': imageBytes.length,
          'artifactId': 'artifact-image',
        },
      },
      {
        'id': 'seed-assistant',
        'threadId': 'thread-release',
        'turnId': 'seed-turn',
        'kind': 'assistantMessage',
        'createdAt': now,
        'data': {
          'text': 'The core checks are green. One signed build needs approval.',
        },
      },
    ];
    _items['thread-accessibility'] = [
      {
        'id': 'a11y-assistant',
        'threadId': 'thread-accessibility',
        'turnId': 'a11y-turn',
        'kind': 'assistantMessage',
        'createdAt': now,
        'data': {
          'text': 'Touch targets and screen-reader labels are ready to review.',
        },
      },
    ];
    _items['thread-research'] = [];
  }

  @override
  void close() {}
}
