import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mellon_v2_flutter/src/api/control_plane_client.dart';
import 'package:mellon_v2_flutter/src/api/api_transport.dart';
import 'package:mellon_v2_flutter/src/api/fake_api_transport.dart';
import 'package:mellon_v2_flutter/src/models.dart';
import 'package:mellon_v2_flutter/src/security/auth_attempt_store_memory.dart'
    as memory_auth;
import 'package:mellon_v2_flutter/src/security/token_store_memory.dart';
import 'package:mellon_v2_flutter/src/security/push_token_provider.dart';
import 'package:mellon_v2_flutter/src/state/app_controller.dart';

void main() {
  late FakeApiTransport transport;
  late AppController controller;

  setUp(() async {
    transport = FakeApiTransport(autoCompleteTurns: false);
    controller = AppController(
      client: ControlPlaneClient(
        transport: transport,
        baseUri: Uri.parse('https://control.test'),
        tokenStore: PlatformTokenStore(),
        authAttemptStore: memory_auth.PlatformAuthAttemptStore(),
      ),
      syntheticAuthEnabled: true,
      deviceIdentity: const DeviceIdentity(
        name: 'Controller test browser',
        kind: 'browser',
      ),
      pollInterval: const Duration(days: 1),
    );
    await controller.initialize();
    await controller.signInSynthetic();
  });

  tearDown(() => controller.dispose());

  test('authorization registers explicit platform device metadata', () {
    final tokenRequest = transport.requests.singleWhere(
      (request) =>
          request.path == '/oauth/token' &&
          request.body?['grant_type'] == 'authorization_code',
    );
    expect(tokenRequest.body?['device_name'], 'Controller test browser');
    expect(tokenRequest.body?['device_kind'], 'browser');
    expect(controller.currentUser?.displayName, 'Test controller');
    expect(controller.currentUser?.roleLabel, 'Approver');
  });

  test(
    'failed workspace bootstrap clears issued credentials and account data',
    () async {
      final failedTransport = FakeApiTransport(autoCompleteTurns: false);
      final tokenStore = PlatformTokenStore();
      final failedController = AppController(
        client: ControlPlaneClient(
          transport: failedTransport,
          baseUri: Uri.parse('https://control.test'),
          tokenStore: tokenStore,
          authAttemptStore: memory_auth.PlatformAuthAttemptStore(),
        ),
        syntheticAuthEnabled: true,
        pollInterval: const Duration(days: 1),
      );
      addTearDown(failedController.dispose);
      await failedController.initialize();
      failedTransport.failWorkspaceLoadOnce();

      await failedController.signInSynthetic();

      expect(failedController.signedIn, isFalse);
      expect(failedController.client.hasSession, isFalse);
      expect(await tokenStore.read(), isNull);
      expect(failedController.errorMessage, isNotEmpty);
      _expectAccountDataPurged(failedController);
      expect(failedController.diagnostics, [
        containsPair('event', 'auth.failed'),
      ]);
    },
  );

  test(
    'loads two independent conversations without cross-loading history',
    () async {
      await controller.openConversation('thread-release');

      expect(controller.itemsByConversation, contains('thread-release'));
      expect(
        controller.itemsByConversation,
        isNot(contains('thread-accessibility')),
      );
      expect(
        transport.requests.where((request) {
          return request.path == '/v1/threads/thread-release' &&
              request.method == 'GET';
        }),
        hasLength(1),
      );
      expect(
        transport.requests.where((request) {
          return request.path == '/v1/threads/thread-accessibility' &&
              request.method == 'GET';
        }),
        isEmpty,
      );

      await controller.openConversation('thread-accessibility');
      expect(
        controller.itemsByConversation['thread-release']!
            .singleWhere((item) => item.id == 'seed-user')
            .text,
        'Check the release checklist.',
      );
      expect(
        controller.itemsByConversation['thread-accessibility']!.single.text,
        contains('Touch targets'),
      );
    },
  );

  test('failed optimistic messages remain visible as not sent', () async {
    await controller.openConversation('thread-accessibility');
    transport.setOffline(true);

    await controller.sendPrompt('thread-accessibility', 'Keep my draft');

    final message = controller.itemsByConversation['thread-accessibility']!
        .singleWhere((item) => item.text == 'Keep my draft');
    expect(message.kind, ItemKind.userMessage);
    expect(message.data['deliveryStatus'], 'failed');
    expect(controller.errorMessage, isNotEmpty);
  });

  test(
    'artifact event received while a chat is closed is recovered on reopen',
    () async {
      final bytes = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10, 42]);
      transport.emitArtifactManifest(
        threadId: 'thread-accessibility',
        turnId: 'closed-artifact-turn',
        artifactId: 'closed-artifact',
        fileName: 'closed-chat.png',
        mediaType: 'image/png',
        bytes: bytes,
      );

      await controller.pollNow();
      expect(
        controller.itemsByConversation,
        isNot(contains('thread-accessibility')),
      );

      await controller.openConversation('thread-accessibility');
      final artifact = controller.itemsByConversation['thread-accessibility']!
          .singleWhere((item) => item.data['artifactId'] == 'closed-artifact');
      expect(artifact.kind, ItemKind.image);
      expect(
        (await controller.downloadArtifact(artifact)).bytes,
        orderedEquals(bytes),
      );
    },
  );

  test(
    'truncated authoritative snapshot forces bounded thread rehydration',
    () async {
      transport.truncateNextSnapshotHistory();
      transport.expireCursorOnce();

      await controller.pollNow();
      expect(controller.itemsByConversation['thread-release'], isEmpty);

      await controller.openConversation('thread-release');
      expect(
        controller.itemsByConversation['thread-release']!.any(
          (item) => item.data['artifactId'] == 'artifact-release',
        ),
        isTrue,
      );
      expect(
        transport.requests.where(
          (request) =>
              request.method == 'GET' &&
              request.path == '/v1/threads/thread-release',
        ),
        hasLength(1),
      );
    },
  );

  test('reconnect reconciles an authoritative terminal state once', () async {
    await controller.openConversation('thread-accessibility');
    await controller.sendPrompt('thread-accessibility', 'Inspect semantics');
    final turn = controller.activeTurn('thread-accessibility')!;
    expect(
      controller.isThinking('thread-accessibility'),
      isTrue,
      reason:
          'status=${controller.syncStatus} turns=${controller.turns.map((key, value) => MapEntry(key, value.phase.name))} diagnostics=${controller.diagnostics}',
    );

    transport.setOffline(true);
    await controller.pollNow();
    expect(controller.syncStatus, SyncStatus.offline);
    expect(controller.isThinking('thread-accessibility'), isFalse);

    transport.emitTerminal(turn.id, 'completed');
    transport.setOffline(false);
    await controller.reconnect();

    expect(controller.syncStatus, SyncStatus.connected);
    expect(controller.turns[turn.id]!.phase, TurnPhase.completed);
    expect(controller.isThinking('thread-accessibility'), isFalse);
    final userItems = controller.itemsByConversation['thread-accessibility']!
        .where((item) => item.kind == ItemKind.userMessage)
        .toList();
    expect(userItems, hasLength(1));
  });

  test(
    'approval decision is bound to and preserves the action digest',
    () async {
      await controller.openConversation('thread-release');
      final approval = controller.itemsByConversation['thread-release']!
          .singleWhere((item) => item.kind == ItemKind.approval);

      await controller.decideApproval(approval, true);

      final updated = controller.itemsByConversation['thread-release']!
          .singleWhere((item) => item.id == approval.id);
      expect(updated.data['decision'], 'accepted');
      final request = transport.requests.lastWhere(
        (request) => request.path.endsWith('/decisions'),
      );
      expect(request.body?['actionDigest'], approval.data['actionDigest']);
      expect(request.body?['decision'], 'accept');
      expect(request.path, '/v1/approvals/approval-resource-seed/decisions');
    },
  );

  test(
    'materializes canonical item events and declines by approval resource id',
    () async {
      await controller.openConversation('thread-accessibility');
      transport.emitCanonicalItem(
        threadId: 'thread-accessibility',
        turnId: 'canonical-turn',
        itemId: 'canonical-approval-item',
        itemType: 'approval',
        payload: {
          'approvalId': 'canonical-approval-resource',
          'actionDigest': 'sha256:canonical',
          'title': 'Run protected tool',
          'decision': 'pending',
        },
      );
      await controller.pollNow();
      final item = controller.itemsByConversation['thread-accessibility']!
          .singleWhere(
            (candidate) => candidate.id == 'canonical-approval-item',
          );
      expect(item.kind, ItemKind.approval);
      await controller.decideApproval(item, false);
      final request = transport.requests.lastWhere(
        (candidate) => candidate.path.endsWith('/decisions'),
      );
      expect(
        request.path,
        '/v1/approvals/canonical-approval-resource/decisions',
      );
      expect(request.body?['decision'], 'decline');
    },
  );

  test(
    'real wire item kinds and card data match live replay and authoritative reopen',
    () async {
      const threadId = 'thread-accessibility';
      const turnId = 'wire-turn';
      await controller.openConversation(threadId);
      transport.emitCanonicalItem(
        threadId: threadId,
        turnId: turnId,
        itemId: 'wire-user',
        itemType: 'userMessage',
        payload: {'text': 'Please verify the wire.'},
        eventKind: 'itemCompleted',
      );
      transport.emitCanonicalItem(
        threadId: threadId,
        turnId: turnId,
        itemId: 'wire-assistant',
        itemType: 'assistantMessage',
        payload: {'text': ''},
      );
      transport.emitCanonicalItem(
        threadId: threadId,
        turnId: turnId,
        itemId: 'wire-assistant',
        itemType: 'assistantMessage',
        payload: {'text': 'The wire is '},
        eventKind: 'itemDelta',
      );
      await controller.pollNow();
      expect(
        controller.itemsByConversation[threadId]!
            .singleWhere((item) => item.id == 'wire-assistant')
            .text,
        'The wire is ',
      );
      transport.emitCanonicalItem(
        threadId: threadId,
        turnId: turnId,
        itemId: 'wire-assistant',
        itemType: 'assistantMessage',
        payload: {'text': 'The wire is stable.'},
        eventKind: 'itemCompleted',
      );
      transport.emitCanonicalItem(
        threadId: threadId,
        turnId: turnId,
        itemId: 'wire-file',
        itemType: 'fileChange',
        payload: {
          'path': 'lib/card.dart',
          'status': 'completed',
          'changes': [
            {'path': 'lib/card.dart', 'kind': 'update', 'diff': '+stable'},
          ],
        },
        eventKind: 'itemCompleted',
      );
      await controller.pollNow();

      void expectStableCards() {
        final byId = {
          for (final item in controller.itemsByConversation[threadId]!)
            item.id: item,
        };
        expect(byId['wire-user']?.kind, ItemKind.userMessage);
        expect(byId['wire-user']?.text, 'Please verify the wire.');
        expect(byId['wire-assistant']?.kind, ItemKind.assistantMessage);
        expect(byId['wire-assistant']?.text, 'The wire is stable.');
        expect(byId['wire-file']?.kind, ItemKind.fileChange);
        expect(byId['wire-file']?.data['path'], 'lib/card.dart');
        expect(
          byId.values.where((item) => item.kind == ItemKind.error),
          isEmpty,
        );
      }

      expectStableCards();
      transport.expireCursorOnce();
      await controller.pollNow();
      expectStableCards();
    },
  );

  test(
    'attachment upload and durable artifact reconcile into one chat',
    () async {
      await controller.openConversation('thread-accessibility');
      await controller.uploadAttachment(
        threadId: 'thread-accessibility',
        name: 'sample.png',
        mimeType: 'image/png',
        bytes: Uint8List.fromList([137, 80, 78, 71]),
      );
      expect(
        controller.pendingAttachments['thread-accessibility'],
        hasLength(1),
      );
      final upload = transport.requests.lastWhere(
        (request) => request.path == '/v1/attachments',
      );
      expect(upload.binaryBody, orderedEquals([137, 80, 78, 71]));
      expect(upload.contentType, 'image/png');
      expect(upload.headers['X-Project-Id'], 'project-orbit');
      expect(upload.headers['X-Thread-Id'], 'thread-accessibility');
      expect(upload.headers['X-Content-Sha256'], hasLength(64));
      expect(upload.headers['X-Filename'], 'sample.png');
      expect(upload.headers['X-Filename-Display-B64'], isNotEmpty);
      expect(upload.body, isNull);

      transport.emitItem(
        threadId: 'thread-accessibility',
        turnId: 'artifact-turn',
        kind: 'artifact',
        data: {
          'name': 'report.html',
          'mimeType': 'text/html',
          'size': 820,
          'artifactId': 'artifact-1',
        },
      );
      final parsedEvents = await controller.client.events(0);
      expect(parsedEvents.events, isNotEmpty);
      await controller.pollNow();

      expect(
        controller.itemsByConversation['thread-accessibility']!.where(
          (item) => item.kind == ItemKind.artifact,
        ),
        hasLength(1),
        reason:
            'cursor=${controller.cursor} status=${controller.syncStatus} diagnostics=${controller.diagnostics}',
      );
    },
  );

  test('revoking the current device terminates client connectivity', () async {
    await controller.openConversation('thread-accessibility');
    await controller.sendPrompt('thread-accessibility', 'Keep this private');
    await controller.uploadAttachment(
      threadId: 'thread-accessibility',
      name: 'private.txt',
      mimeType: 'text/plain',
      bytes: Uint8List.fromList('private attachment'.codeUnits),
    );
    final current = controller.devices.singleWhere((device) => device.current);
    await controller.revokeDevice(current);

    expect(controller.syncStatus, SyncStatus.revoked);
    expect(controller.signedIn, isFalse);
    expect(controller.client.hasSession, isFalse);
    _expectAccountDataPurged(controller);
    expect(controller.diagnostics, isEmpty);
    await controller.pollNow();
    expect(controller.syncStatus, SyncStatus.revoked);
  });

  test('current-device replay revocation clears the local session', () async {
    await controller.openConversation('thread-accessibility');
    await controller.sendPrompt('thread-accessibility', 'Keep this private');
    await controller.uploadAttachment(
      threadId: 'thread-accessibility',
      name: 'private.txt',
      mimeType: 'text/plain',
      bytes: Uint8List.fromList('private attachment'.codeUnits),
    );
    transport.emitDeviceRevoked('device-browser');

    await controller.pollNow();

    expect(controller.syncStatus, SyncStatus.revoked);
    expect(controller.signedIn, isFalse);
    expect(controller.client.hasSession, isFalse);
    _expectAccountDataPurged(controller);
    expect(controller.diagnostics, isEmpty);
  });

  test('cursor expiry snapshot terminalizes a stale active turn', () async {
    await controller.openConversation('thread-accessibility');
    await controller.sendPrompt('thread-accessibility', 'Long operation');
    final active = controller.activeTurn('thread-accessibility')!;
    transport.omitTurnFromNextSnapshot(active.id);
    transport.expireCursorOnce();

    await controller.pollNow();

    expect(controller.syncStatus, SyncStatus.connected);
    expect(controller.turns[active.id]!.phase, TurnPhase.failed);
    expect(controller.isThinking('thread-accessibility'), isFalse);
    expect(
      controller.diagnostics.any(
        (event) => event['event'] == 'sync.snapshot_reconciled',
      ),
      isTrue,
    );
  });

  test('canonical activeTurns snapshot retains a live turn', () async {
    await controller.openConversation('thread-accessibility');
    await controller.sendPrompt('thread-accessibility', 'Keep working');
    final turn = controller.activeTurn('thread-accessibility')!;

    transport.expireCursorOnce();
    await controller.pollNow();

    expect(controller.turns[turn.id]?.phase, TurnPhase.running);
    expect(controller.isThinking('thread-accessibility'), isTrue);
  });

  test('authoritative empty snapshot removes stale collections', () async {
    expect(controller.projects, isNotEmpty);
    expect(controller.hosts, isNotEmpty);
    expect(controller.devices, isNotEmpty);

    transport.clearAuthoritativeCollections();
    transport.expireCursorOnce();
    await controller.pollNow();

    expect(controller.projects, isEmpty);
    expect(controller.hosts, isEmpty);
    expect(controller.devices, isEmpty);
    expect(controller.conversationsByProject, isEmpty);
    expect(controller.itemsByConversation, isEmpty);
  });

  test(
    'server cursor advances across invisible interleaved account events',
    () async {
      transport.advanceGlobalCursor(7);
      await controller.pollNow();
      expect(controller.cursor, 7);
      expect(controller.syncStatus, SyncStatus.connected);
      expect(
        controller.diagnostics.any(
          (event) => event['event'] == 'sync.gap_detected',
        ),
        isFalse,
      );
    },
  );

  test('creates a project from a registered opaque workspace ID', () async {
    final created = await controller.createProject(
      name: 'New workspace',
      hostId: 'host-studio',
      workspaceId: 'workspace-mobile-release',
    );
    expect(created?.workspaceLabel, 'Mobile release workspace');
    final request = transport.requests.lastWhere(
      (item) => item.path == '/v1/projects' && item.method == 'POST',
    );
    expect(request.body?['workspaceId'], 'workspace-mobile-release');
    expect(request.body, isNot(contains('workspaceRef')));
    expect(request.body, isNot(contains('workspaceLabel')));
    expect(request.body.toString(), isNot(contains('/Users/')));
  });

  test(
    'new conversations omit the nullable host-default model and host',
    () async {
      final created = await controller.createConversation('project-orbit');
      expect(created, isNotNull);
      expect(created!.model, isEmpty);
      expect(created.hostId, 'host-studio');
      final request = transport.requests.lastWhere(
        (item) =>
            item.path == '/v1/projects/project-orbit/threads' &&
            item.method == 'POST',
      );
      expect(request.body, isNot(contains('model')));
      expect(request.body, isNot(contains('hostId')));
    },
  );

  test(
    'first-seen host and remote project/thread events upsert full state',
    () async {
      final now = DateTime.now().toUtc().toIso8601String();
      transport.emitHostStatus({
        'id': 'host-new',
        'displayName': 'New build host',
        'platform': 'linux',
        'status': 'online',
        'lastSeenAt': now,
        'revokedAt': null,
      });
      transport.emitProjectUpsert({
        'id': 'project-remote',
        'name': 'Remote project',
        'hostId': 'host-new',
        'workspaceLabel': 'Safe remote workspace',
        'updatedAt': now,
        'archivedAt': null,
      });
      transport.emitThreadUpsert({
        'id': 'thread-remote',
        'projectId': 'project-remote',
        'title': 'Created elsewhere',
        'model': null,
        'hostId': 'host-new',
        'updatedAt': now,
        'archivedAt': null,
      });
      await controller.pollNow();

      expect(controller.host('host-new')?.name, 'New build host');
      expect(
        controller.project('project-remote')?.workspaceLabel,
        'Safe remote workspace',
      );
      expect(
        controller.conversation('thread-remote')?.title,
        'Created elsewhere',
      );

      transport.emitProjectUpsert({
        'id': 'project-remote',
        'name': 'Renamed project',
        'hostId': 'host-new',
        'workspaceLabel': 'Safe remote workspace',
        'updatedAt': now,
        'archivedAt': null,
      }, created: false);
      transport.emitThreadUpsert({
        'id': 'thread-remote',
        'projectId': 'project-remote',
        'title': 'Renamed elsewhere',
        'model': 'gpt-5.5',
        'hostId': 'host-new',
        'updatedAt': now,
        'archivedAt': null,
      }, created: false);
      await controller.pollNow();

      expect(controller.project('project-remote')?.name, 'Renamed project');
      expect(
        controller.conversation('thread-remote')?.title,
        'Renamed elsewhere',
      );
      expect(controller.conversation('thread-remote')?.model, 'gpt-5.5');
    },
  );

  test(
    'steering carries pending attachments and clears only on success',
    () async {
      await controller.openConversation('thread-accessibility');
      await controller.sendPrompt('thread-accessibility', 'Start a long task');
      await controller.uploadAttachment(
        threadId: 'thread-accessibility',
        name: 'résumé 🚀.txt',
        mimeType: 'text/plain',
        bytes: Uint8List.fromList('safe note'.codeUnits),
      );
      final attachment =
          controller.pendingAttachments['thread-accessibility']!.single;

      await controller.steer('thread-accessibility', 'Use the note too');

      final request = transport.requests.lastWhere(
        (item) =>
            item.path.endsWith('/commands') && item.body?['action'] == 'steer',
      );
      expect(request.body?['attachmentIds'], [attachment.id]);
      expect(controller.pendingAttachments['thread-accessibility'], isEmpty);
      final upload = transport.requests.lastWhere(
        (item) => item.path == '/v1/attachments',
      );
      expect(
        upload.headers['X-Filename'],
        matches(RegExp(r'^[A-Za-z0-9._-]+$')),
      );
      expect(upload.headers['X-Filename'], isNot(contains('🚀')));
      expect(attachment.name, 'résumé 🚀.txt');

      await controller.uploadAttachment(
        threadId: 'thread-accessibility',
        name: 'retry.txt',
        mimeType: 'text/plain',
        bytes: Uint8List.fromList('retry me'.codeUnits),
      );
      transport.setOffline(true);
      await controller.steer(
        'thread-accessibility',
        'This should remain queued',
      );
      expect(
        controller.pendingAttachments['thread-accessibility'],
        hasLength(1),
      );
    },
  );

  test('attachment MIME map matches the control-plane allowlist exactly', () {
    expect(AppController.attachmentMimeType('png'), 'image/png');
    expect(AppController.attachmentMimeType('JPEG'), 'image/jpeg');
    expect(AppController.attachmentMimeType('webp'), 'image/webp');
    expect(AppController.attachmentMimeType('pdf'), 'application/pdf');
    expect(AppController.attachmentMimeType('json'), 'application/json');
    expect(AppController.attachmentMimeType('md'), 'text/plain');
    expect(AppController.attachmentMimeType('gif'), isNull);
    expect(AppController.attachmentMimeType('zip'), isNull);
    expect(AppController.supportedAttachmentMimeTypes.values.toSet(), {
      'image/png',
      'image/jpeg',
      'image/webp',
      'application/pdf',
      'application/json',
      'text/plain',
    });
  });

  test(
    'artifact bytes support full, range, integrity, and auth checks',
    () async {
      final full = await controller.client.downloadArtifact('artifact-release');
      expect(full.statusCode, 200);
      expect(full.bytes, isNotEmpty);
      final contentRequest = transport.requests.lastWhere(
        (request) => request.path == '/v1/artifacts/artifact-release/content',
      );
      expect(contentRequest.accessToken, isNotEmpty);
      final range = await controller.client.downloadArtifact(
        'artifact-release',
        rangeStart: 2,
        rangeEnd: 8,
      );
      expect(range.statusCode, 206);
      expect(range.contentRange, startsWith('bytes 2-8/'));

      transport.corruptArtifactOnce();
      await expectLater(
        controller.client.downloadArtifact('artifact-release'),
        throwsA(
          isA<ApiException>().having(
            (error) => error.category,
            'category',
            'artifact_hash_mismatch',
          ),
        ),
      );
      transport.sessionRevoked = true;
      await expectLater(
        controller.client.downloadArtifact('artifact-release'),
        throwsA(
          isA<ApiException>().having(
            (error) => error.statusCode,
            'status',
            401,
          ),
        ),
      );
    },
  );

  test('registers only an opaque push token for the active device', () async {
    final pushTransport = FakeApiTransport(autoCompleteTurns: false);
    final pushController = AppController(
      client: ControlPlaneClient(
        transport: pushTransport,
        baseUri: Uri.parse('https://control.test'),
        tokenStore: PlatformTokenStore(),
        authAttemptStore: memory_auth.PlatformAuthAttemptStore(),
      ),
      syntheticAuthEnabled: true,
      pushTokenProvider: const _TestPushProvider(),
      pollInterval: const Duration(days: 1),
    );
    await pushController.initialize();
    await pushController.signInSynthetic();
    final request = pushTransport.requests.singleWhere(
      (item) => item.path == '/v1/devices/device-browser/push-token',
    );
    expect(request.body, {'provider': 'fcm', 'token': 'opaque-test-token'});
    expect(request.body.toString(), isNot(contains('prompt')));
    pushController.dispose();
  });
}

class _TestPushProvider implements PushTokenProvider {
  const _TestPushProvider();

  @override
  Future<PushRegistration?> registration() async =>
      const PushRegistration(provider: 'fcm', token: 'opaque-test-token');
}

void _expectAccountDataPurged(AppController controller) {
  expect(controller.projects, isEmpty);
  expect(controller.hosts, isEmpty);
  expect(controller.devices, isEmpty);
  expect(controller.currentUser, isNull);
  expect(controller.conversationsByProject, isEmpty);
  expect(controller.workspacesByHost, isEmpty);
  expect(controller.itemsByConversation, isEmpty);
  expect(controller.turns, isEmpty);
  expect(controller.pendingAttachments, isEmpty);
  expect(controller.pairingCode, isNull);
  expect(controller.cursor, 0);
}
