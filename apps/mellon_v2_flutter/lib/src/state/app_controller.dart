import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/api_transport.dart';
import '../api/control_plane_client.dart';
import '../models.dart';
import '../security/push_token_provider.dart';

@immutable
class DeviceIdentity {
  const DeviceIdentity({required this.name, required this.kind});

  final String name;
  final String kind;

  factory DeviceIdentity.current() {
    if (kIsWeb) {
      return const DeviceIdentity(name: 'Mellon Chat v2 Web', kind: 'browser');
    }
    return switch (defaultTargetPlatform) {
      TargetPlatform.iOS => const DeviceIdentity(
        name: 'Mellon Chat v2 iOS',
        kind: 'ios',
      ),
      TargetPlatform.android => const DeviceIdentity(
        name: 'Mellon Chat v2 Android',
        kind: 'android',
      ),
      _ => const DeviceIdentity(
        name: 'Mellon Chat v2 Desktop',
        kind: 'desktop',
      ),
    };
  }
}

class AppController extends ChangeNotifier {
  AppController({
    required this.client,
    this.syntheticAuthEnabled = false,
    this.fakeApiEnabled = false,
    PushTokenProvider? pushTokenProvider,
    DeviceIdentity? deviceIdentity,
    this.pollInterval = const Duration(seconds: 1),
  }) : pushTokenProvider = pushTokenProvider ?? const NoPushTokenProvider(),
       deviceIdentity = deviceIdentity ?? DeviceIdentity.current();

  final ControlPlaneClient client;
  final bool syntheticAuthEnabled;
  final bool fakeApiEnabled;
  final PushTokenProvider pushTokenProvider;
  final DeviceIdentity deviceIdentity;
  final Duration pollInterval;

  bool initialized = false;
  bool signedIn = false;
  bool loading = false;
  String? errorMessage;
  SyncStatus syncStatus = SyncStatus.connected;
  int cursor = 0;
  Timer? _pollTimer;
  bool _polling = false;
  int _idCounter = 0;

  List<Project> projects = const [];
  List<MellonHost> hosts = const [];
  List<EnrolledDevice> devices = const [];
  CurrentUser? currentUser;
  final Map<String, List<Conversation>> conversationsByProject = {};
  final Map<String, List<RegisteredWorkspace>> workspacesByHost = {};
  final Map<String, List<TimelineItem>> itemsByConversation = {};
  final Set<String> _fullyHydratedThreads = {};
  final Map<String, TurnSnapshot> turns = {};
  final Map<String, List<AttachmentManifest>> pendingAttachments = {};
  final List<Map<String, Object?>> diagnostics = [];
  String? pairingCode;

  static const availableModels = [
    '',
    'gpt-5.6-codex',
    'gpt-5.5',
    'gpt-5.4-mini',
  ];

  Future<void> initialize() async {
    if (initialized) return;
    try {
      signedIn = await client.restoreSession();
      if (signedIn) await _loadWorkspace();
    } catch (_) {
      try {
        await client.signOut();
      } finally {
        signedIn = false;
        _purgeAccountData();
      }
    } finally {
      initialized = true;
      notifyListeners();
    }
  }

  Future<AuthorizationAttempt> beginAuthorization({
    String? syntheticAccount,
  }) async => client.beginAuthorization(
    clientId: const String.fromEnvironment(
      'MELLON_OIDC_CLIENT_ID',
      defaultValue: 'mellon-v2-test',
    ),
    redirectUri: _redirectUri,
    syntheticAccount: syntheticAccount,
  );

  Uri get _redirectUri {
    const configured = String.fromEnvironment('MELLON_REDIRECT_URI');
    if (configured.isNotEmpty) return Uri.parse(configured);
    if (kIsWeb) return Uri.base.resolve('/auth/callback');
    return Uri.parse('mellon-v2://auth/callback');
  }

  Future<void> completeAuthorization(String code, {String? state}) =>
      _authenticate(() {
        return client.exchangeAuthorizationCode(
          code: code,
          state: state,
          deviceName: deviceIdentity.name,
          deviceKind: deviceIdentity.kind,
        );
      });

  Future<void> cancelAuthorization() => client.cancelAuthorization();

  Future<void> signInSynthetic({String account = 'controller'}) {
    if (!syntheticAuthEnabled) {
      throw StateError('Synthetic authentication is disabled.');
    }
    return _authenticate(
      () => client.signInSynthetic(
        account: account,
        deviceName: deviceIdentity.name,
        deviceKind: deviceIdentity.kind,
      ),
    );
  }

  Future<void> _authenticate(Future<void> Function() action) async {
    loading = true;
    errorMessage = null;
    notifyListeners();
    try {
      await action();
      signedIn = true;
      syncStatus = SyncStatus.connected;
      await _loadWorkspace();
      _record('auth.succeeded');
    } on ApiException catch (error) {
      try {
        await client.signOut();
      } finally {
        signedIn = false;
        _purgeAccountData();
        errorMessage = error.message;
        _record('auth.failed', errorCategory: error.category);
      }
    } on Object {
      try {
        await client.signOut();
      } finally {
        signedIn = false;
        _purgeAccountData();
        errorMessage = 'The account could not be loaded.';
        _record('auth.failed', errorCategory: 'workspace_load_failed');
      }
    } finally {
      loading = false;
      notifyListeners();
    }
  }

  Future<void> _loadWorkspace() async {
    final results = await Future.wait<Object?>([
      client.projects(),
      client.hosts(),
      client.devices(),
      client.currentSession(),
    ]);
    projects = results[0] as List<Project>;
    hosts = results[1] as List<MellonHost>;
    devices = results[2] as List<EnrolledDevice>;
    final currentSession = results[3] as CurrentSession;
    currentUser = currentSession.user;
    final currentDeviceId = currentSession.deviceId;
    devices = devices
        .map((device) => device.copyWith(current: device.id == currentDeviceId))
        .toList();
    final workspaceLists = await Future.wait(
      hosts.map((host) => client.hostWorkspaces(host.id)),
    );
    workspacesByHost.clear();
    for (var index = 0; index < hosts.length; index++) {
      workspacesByHost[hosts[index].id] = workspaceLists[index].toList();
    }
    final threadLists = await Future.wait(
      projects.map((project) => client.conversations(project.id)),
    );
    conversationsByProject.clear();
    for (var index = 0; index < projects.length; index++) {
      conversationsByProject[projects[index].id] = threadLists[index].toList();
    }
    final registration = await pushTokenProvider.registration();
    if (registration != null && currentDeviceId != null) {
      await client.registerPushToken(
        deviceId: currentDeviceId,
        provider: registration.provider,
        token: registration.token,
      );
      _record('push.registered');
    }
    _startPolling();
    notifyListeners();
  }

  List<Conversation> conversationsFor(String projectId) =>
      (conversationsByProject[projectId] ?? const [])
          .where((conversation) => !conversation.archived)
          .toList(growable: false);

  Conversation? conversation(String threadId) {
    for (final conversations in conversationsByProject.values) {
      for (final conversation in conversations) {
        if (conversation.id == threadId) return conversation;
      }
    }
    return null;
  }

  Project? project(String projectId) {
    for (final project in projects) {
      if (project.id == projectId) return project;
    }
    return null;
  }

  MellonHost? host(String hostId) {
    for (final host in hosts) {
      if (host.id == hostId) return host;
    }
    return null;
  }

  List<RegisteredWorkspace> workspacesForHost(String hostId) =>
      List.unmodifiable(workspacesByHost[hostId] ?? const []);

  Future<List<RegisteredWorkspace>> refreshHostWorkspaces(String hostId) async {
    final workspaces = await client.hostWorkspaces(hostId);
    workspacesByHost[hostId] = workspaces.toList();
    notifyListeners();
    return workspaces;
  }

  Future<void> openConversation(String threadId) async {
    if (itemsByConversation.containsKey(threadId) &&
        _fullyHydratedThreads.contains(threadId)) {
      return;
    }
    try {
      itemsByConversation[threadId] = (await client.items(threadId)).toList();
      _fullyHydratedThreads.add(threadId);
      _record('thread.opened', threadId: threadId);
      notifyListeners();
    } on ApiException catch (error) {
      errorMessage = error.message;
      _record(
        'thread.open_failed',
        threadId: threadId,
        errorCategory: error.category,
      );
      notifyListeners();
    }
  }

  Future<Conversation?> createConversation(String projectId) async {
    final project = this.project(projectId);
    if (project == null) return null;
    final thread = await client.createConversation(
      projectId: projectId,
      title: 'New conversation',
      model: null,
    );
    conversationsByProject.putIfAbsent(projectId, () => []).insert(0, thread);
    itemsByConversation[thread.id] = [];
    _fullyHydratedThreads.add(thread.id);
    _record('thread.created', projectId: projectId, threadId: thread.id);
    notifyListeners();
    return thread;
  }

  Future<Project?> createProject({
    required String name,
    required String hostId,
    required String workspaceId,
  }) async {
    try {
      final created = await client.createProject(
        name: name.trim(),
        hostId: hostId,
        workspaceId: workspaceId,
      );
      _upsertProject(created);
      conversationsByProject[created.id] = [];
      _record('project.created', projectId: created.id);
      notifyListeners();
      return created;
    } on ApiException catch (error) {
      errorMessage = error.message;
      _record('project.create_failed', errorCategory: error.category);
      notifyListeners();
      return null;
    }
  }

  Future<void> archiveConversation(String threadId) async {
    final updated = await client.updateConversation(threadId, const {
      'archived': true,
    });
    _replaceConversation(updated);
    _record(
      'thread.archived',
      projectId: updated.projectId,
      threadId: threadId,
    );
    notifyListeners();
  }

  Future<bool> renameConversation(String threadId, String title) async {
    final normalized = title.trim();
    if (normalized.isEmpty) return false;
    try {
      final updated = await client.updateConversation(threadId, {
        'title': normalized,
      });
      _replaceConversation(updated);
      errorMessage = null;
      _record(
        'thread.renamed',
        projectId: updated.projectId,
        threadId: threadId,
      );
      notifyListeners();
      return true;
    } on ApiException catch (error) {
      errorMessage = error.message;
      _record(
        'thread.rename_failed',
        threadId: threadId,
        errorCategory: error.category,
      );
      notifyListeners();
      return false;
    }
  }

  Future<bool> deleteConversation(String threadId) async {
    if (activeTurn(threadId) != null) {
      errorMessage =
          'Stop the active response before permanently deleting this conversation.';
      notifyListeners();
      return false;
    }
    final existing = conversation(threadId);
    if (existing == null) return false;
    try {
      await client.deleteConversation(threadId);
      _removeConversation(threadId);
      errorMessage = null;
      _record(
        'thread.deleted',
        projectId: existing.projectId,
        threadId: threadId,
      );
      notifyListeners();
      return true;
    } on ApiException catch (error) {
      errorMessage = error.message;
      _record(
        'thread.delete_failed',
        projectId: existing.projectId,
        threadId: threadId,
        errorCategory: error.category,
      );
      notifyListeners();
      return false;
    }
  }

  Future<void> setConversationModel(String threadId, String model) async {
    final updated = await client.updateConversation(threadId, {
      'model': model.isEmpty ? null : model,
    });
    _replaceConversation(updated);
    notifyListeners();
  }

  void _replaceConversation(Conversation updated) {
    final list = conversationsByProject.putIfAbsent(
      updated.projectId,
      () => [],
    );
    final index = list.indexWhere((item) => item.id == updated.id);
    if (index >= 0) {
      list[index] = updated;
    } else {
      list.insert(0, updated);
    }
  }

  void _removeConversation(String threadId) {
    for (final conversations in conversationsByProject.values) {
      conversations.removeWhere((conversation) => conversation.id == threadId);
    }
    itemsByConversation.remove(threadId);
    _fullyHydratedThreads.remove(threadId);
    pendingAttachments.remove(threadId);
    turns.removeWhere((_, turn) => turn.threadId == threadId);
  }

  TurnSnapshot? activeTurn(String threadId) {
    final candidates = turns.values
        .where((turn) => turn.threadId == threadId && !turn.phase.isTerminal)
        .toList();
    return candidates.isEmpty ? null : candidates.last;
  }

  bool isThinking(String threadId) =>
      syncStatus == SyncStatus.connected && activeTurn(threadId) != null;

  TimelineItem _appendOptimisticUserMessage({
    required String threadId,
    required String text,
    required String clientMutationId,
    required List<String> attachmentIds,
    String turnId = '',
  }) {
    final list = itemsByConversation.putIfAbsent(threadId, () => []);
    var nextSequence = 0;
    for (final item in list) {
      if (item.sequence >= nextSequence) nextSequence = item.sequence + 1;
    }
    final item = TimelineItem(
      id: 'optimistic-$clientMutationId',
      threadId: threadId,
      turnId: turnId,
      kind: ItemKind.userMessage,
      createdAt: DateTime.now().toUtc(),
      sequence: nextSequence,
      data: {
        'text': text,
        'attachmentIds': attachmentIds,
        'clientMutationId': clientMutationId,
        'deliveryStatus': 'sending',
      },
    );
    list.add(item);
    _sortTimeline(list);
    _record('message.optimistic_added', threadId: threadId, itemId: item.id);
    notifyListeners();
    return item;
  }

  void _updateOptimisticUserMessage({
    required String threadId,
    required String itemId,
    required String deliveryStatus,
    String? turnId,
  }) {
    final list = itemsByConversation[threadId];
    if (list == null) return;
    final index = list.indexWhere((item) => item.id == itemId);
    if (index < 0) return;
    final current = list[index];
    list[index] = TimelineItem(
      id: current.id,
      threadId: current.threadId,
      turnId: turnId ?? current.turnId,
      kind: current.kind,
      createdAt: current.createdAt,
      sequence: current.sequence,
      data: {...current.data, 'deliveryStatus': deliveryStatus},
    );
  }

  Future<void> sendPrompt(String threadId, String prompt) async {
    final text = prompt.trim();
    if (text.isEmpty || syncStatus != SyncStatus.connected) return;
    final attachments = pendingAttachments[threadId] ?? const [];
    final key =
        'flutter-${DateTime.now().microsecondsSinceEpoch}-${++_idCounter}';
    final optimistic = _appendOptimisticUserMessage(
      threadId: threadId,
      text: text,
      clientMutationId: key,
      attachmentIds: attachments.map((item) => item.id).toList(),
    );
    try {
      final turn = await client.startTurn(
        threadId: threadId,
        prompt: text,
        idempotencyKey: key,
        attachmentIds: attachments.map((item) => item.id).toList(),
      );
      turns[turn.id] = turn;
      _updateOptimisticUserMessage(
        threadId: threadId,
        itemId: optimistic.id,
        deliveryStatus: 'sending',
        turnId: turn.id,
      );
      pendingAttachments[threadId] = [];
      _record('turn.started', threadId: threadId, turnId: turn.id);
      notifyListeners();
      await pollNow();
    } on ApiException catch (error) {
      _updateOptimisticUserMessage(
        threadId: threadId,
        itemId: optimistic.id,
        deliveryStatus: 'failed',
      );
      errorMessage = error.message;
      _record(
        'turn.start_failed',
        threadId: threadId,
        errorCategory: error.category,
      );
      notifyListeners();
    }
  }

  Future<void> steer(String threadId, String text) async {
    final turn = activeTurn(threadId);
    if (turn == null || text.trim().isEmpty) return;
    final attachments = pendingAttachments[threadId] ?? const [];
    final key =
        'flutter-steer-${DateTime.now().microsecondsSinceEpoch}-${++_idCounter}';
    final optimistic = _appendOptimisticUserMessage(
      threadId: threadId,
      text: text.trim(),
      clientMutationId: key,
      attachmentIds: attachments.map((item) => item.id).toList(),
      turnId: turn.id,
    );
    try {
      await client.commandTurn(
        turn.id,
        'steer',
        text: text.trim(),
        attachmentIds: attachments.map((item) => item.id).toList(),
      );
      pendingAttachments[threadId] = [];
      _record('turn.steered', threadId: threadId, turnId: turn.id);
      notifyListeners();
      await pollNow();
    } on ApiException catch (error) {
      _updateOptimisticUserMessage(
        threadId: threadId,
        itemId: optimistic.id,
        deliveryStatus: 'failed',
      );
      errorMessage = error.message;
      _record(
        'turn.steer_failed',
        threadId: threadId,
        turnId: turn.id,
        errorCategory: error.category,
      );
      notifyListeners();
    }
  }

  Future<void> interrupt(String threadId) async {
    final turn = activeTurn(threadId);
    if (turn == null) return;
    await client.commandTurn(turn.id, 'interrupt');
    _record('turn.interrupt_requested', threadId: threadId, turnId: turn.id);
    await pollNow();
  }

  Future<void> decideApproval(TimelineItem item, bool accepted) async {
    final digest =
        (item.data['actionDigest'] ?? item.data['digest']) as String?;
    final approvalId = (item.data['approvalId'] ?? item.id).toString();
    if (digest == null || approvalId.isEmpty) return;
    await client.decideApproval(
      approvalId: approvalId,
      accepted: accepted,
      digest: digest,
    );
    _record(
      'approval.decided',
      threadId: item.threadId,
      turnId: item.turnId,
      itemId: item.id,
    );
    await pollNow();
  }

  Future<void> uploadAttachment({
    required String threadId,
    required String name,
    required String mimeType,
    required Uint8List bytes,
  }) async {
    final attachment = await client.uploadAttachment(
      projectId: conversation(threadId)?.projectId ?? '',
      threadId: threadId,
      turnId: activeTurn(threadId)?.id,
      name: name,
      mimeType: mimeType,
      bytes: bytes,
    );
    pendingAttachments.putIfAbsent(threadId, () => []).add(attachment);
    _record('attachment.uploaded', threadId: threadId);
    notifyListeners();
  }

  static const supportedAttachmentMimeTypes = <String, String>{
    'png': 'image/png',
    'jpg': 'image/jpeg',
    'jpeg': 'image/jpeg',
    'webp': 'image/webp',
    'pdf': 'application/pdf',
    'json': 'application/json',
    'txt': 'text/plain',
    'md': 'text/plain',
  };

  static String? attachmentMimeType(String? extension) =>
      supportedAttachmentMimeTypes[extension?.toLowerCase()];

  void removePendingAttachment(String threadId, String attachmentId) {
    pendingAttachments[threadId]?.removeWhere(
      (item) => item.id == attachmentId,
    );
    notifyListeners();
  }

  Future<DownloadedArtifact> downloadArtifact(TimelineItem item) {
    final artifactId = (item.data['artifactId'] ?? item.data['id']).toString();
    return client.downloadArtifact(artifactId);
  }

  Future<void> createPairingCode() async {
    pairingCode = await client.createPairingCode();
    _record('pairing.created');
    notifyListeners();
  }

  Future<void> revokeDevice(EnrolledDevice device) async {
    await client.revokeDevice(device.id);
    devices = devices
        .map(
          (item) => item.id == device.id ? item.copyWith(revoked: true) : item,
        )
        .toList();
    _record('device.revoked');
    if (device.current) {
      await _terminateRevokedSession();
    }
    notifyListeners();
  }

  Future<void> _terminateRevokedSession() async {
    try {
      await client.signOut();
    } finally {
      signedIn = false;
      syncStatus = SyncStatus.revoked;
      _pollTimer?.cancel();
      _purgeAccountData();
    }
  }

  void _purgeAccountData() {
    projects = const [];
    hosts = const [];
    devices = const [];
    currentUser = null;
    conversationsByProject.clear();
    workspacesByHost.clear();
    itemsByConversation.clear();
    _fullyHydratedThreads.clear();
    turns.clear();
    pendingAttachments.clear();
    diagnostics.clear();
    pairingCode = null;
    cursor = 0;
    _idCounter = 0;
  }

  Future<void> revokeHost(MellonHost target) async {
    await client.revokeHost(target.id);
    hosts = hosts
        .map(
          (host) => host.id == target.id
              ? host.copyWith(revoked: true, state: PresenceState.offline)
              : host,
        )
        .toList();
    _record('host.revoked');
    notifyListeners();
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(pollInterval, (_) => unawaited(pollNow()));
  }

  Future<void> pollNow() async {
    if (_polling || !signedIn || syncStatus == SyncStatus.revoked) return;
    _polling = true;
    try {
      var pages = 0;
      var hasMore = true;
      while (hasMore && pages++ < 20) {
        final page = await client.events(cursor);
        var previousSequence = cursor;
        for (final event in page.events) {
          if (event.sequence <= cursor) continue;
          if (event.sequence <= previousSequence) {
            throw const ApiException(
              409,
              'event_order_invalid',
              'Event ordering is invalid.',
            );
          }
          await _applyEvent(event);
          previousSequence = event.sequence;
          if (!signedIn || syncStatus == SyncStatus.revoked) return;
        }
        cursor = page.nextCursor > cursor ? page.nextCursor : previousSequence;
        hasMore = page.hasMore;
      }
      syncStatus = SyncStatus.connected;
      errorMessage = null;
    } on ApiException catch (error) {
      if (error.category == 'cursor_expired' ||
          error.category == 'event_order_invalid') {
        try {
          await _reconcileSnapshot(await client.snapshot());
          syncStatus = SyncStatus.connected;
          errorMessage = null;
          _record('sync.snapshot_reconciled');
        } on ApiException catch (snapshotError) {
          final terminalAuth =
              snapshotError.statusCode == 401 || !client.hasSession;
          syncStatus = terminalAuth ? SyncStatus.revoked : SyncStatus.offline;
          if (terminalAuth) {
            await _terminateRevokedSession();
          }
          _record(
            'sync.snapshot_failed',
            errorCategory: snapshotError.category,
          );
        }
      } else if (error.statusCode == 401 ||
          error.category == 'device_revoked' ||
          !client.hasSession) {
        await _terminateRevokedSession();
      } else {
        syncStatus = SyncStatus.offline;
      }
      _record('sync.failed', errorCategory: error.category);
    } catch (error, stackTrace) {
      assert(() {
        debugPrint('Mellon sync exception: ${error.runtimeType}\n$stackTrace');
        return true;
      }());
      syncStatus = SyncStatus.offline;
      _record('sync.failed', errorCategory: 'transport_error');
    } finally {
      _polling = false;
      notifyListeners();
    }
  }

  Future<void> _reconcileSnapshot(Map<String, Object?> data) async {
    final previousTurns = Map<String, TurnSnapshot>.from(turns);
    String? currentDeviceId;
    for (final device in devices) {
      if (device.current) currentDeviceId = device.id;
    }
    final snapshotProjects = _maps(
      data['projects'],
    ).map(Project.fromJson).toList();
    final snapshotThreads = _maps(
      data['threads'],
    ).map(Conversation.fromJson).toList();
    final snapshotHosts = _maps(
      data['hosts'],
    ).map(MellonHost.fromJson).toList();
    final snapshotDevices = _maps(data['devices'])
        .map(EnrolledDevice.fromJson)
        .map((device) {
          return device.copyWith(current: device.id == currentDeviceId);
        })
        .toList();
    final snapshotTurns = _maps(
      data.containsKey('activeTurns') ? data['activeTurns'] : data['turns'],
    ).map(TurnSnapshot.fromJson).toList();
    final snapshotItems = _maps(
      data['items'],
    ).map(TimelineItem.fromJson).toList();
    final snapshotArtifacts = _maps(
      data['artifacts'],
    ).map(_artifactTimelineItem).toList();

    projects = snapshotProjects;
    hosts = snapshotHosts;
    devices = snapshotDevices;
    conversationsByProject.clear();
    for (final project in projects) {
      conversationsByProject[project.id] = [];
    }
    for (final thread in snapshotThreads) {
      conversationsByProject
          .putIfAbsent(thread.projectId, () => [])
          .add(thread);
    }

    itemsByConversation.clear();
    _fullyHydratedThreads.removeWhere(
      (threadId) => !snapshotThreads.any((thread) => thread.id == threadId),
    );
    for (final thread in snapshotThreads) {
      itemsByConversation[thread.id] = [];
    }
    for (final item in snapshotItems) {
      itemsByConversation.putIfAbsent(item.threadId, () => []).add(item);
    }
    for (final artifact in snapshotArtifacts) {
      final list = itemsByConversation.putIfAbsent(artifact.threadId, () => []);
      final index = list.indexWhere((item) => item.id == artifact.id);
      if (index < 0) {
        list.add(artifact);
      } else {
        list[index] = list[index].merge(artifact);
      }
    }
    for (final approval in _maps(data['approvals'])) {
      final threadId = approval['threadId']?.toString();
      final turnId = approval['turnId']?.toString();
      final itemId = approval['itemId']?.toString();
      if (threadId == null || turnId == null || itemId == null) continue;
      final list = itemsByConversation.putIfAbsent(threadId, () => []);
      if (list.any((item) => item.id == itemId)) continue;
      list.add(
        TimelineItem.fromJson({
          'id': itemId,
          'threadId': threadId,
          'turnId': turnId,
          'kind': 'approval',
          'createdAt':
              approval['createdAt'] ?? DateTime.now().toUtc().toIso8601String(),
          'data': {
            ...Map<String, Object?>.from(
              approval['action'] is Map ? approval['action'] as Map : const {},
            ),
            'approvalId': approval['id'],
            'actionDigest': approval['actionDigest'] ?? approval['digest'],
            'expiresAt': approval['expiresAt'],
            'decision': approval['status'] ?? 'pending',
          },
        }),
      );
    }

    for (final list in itemsByConversation.values) {
      _sortTimeline(list);
    }
    final truncatedCollections = data['truncatedCollections'] is List
        ? (data['truncatedCollections'] as List)
              .map((value) => value.toString())
              .toSet()
        : const <String>{};
    if (truncatedCollections.contains('items') ||
        truncatedCollections.contains('artifacts')) {
      _fullyHydratedThreads.clear();
    } else {
      _fullyHydratedThreads
        ..clear()
        ..addAll(snapshotThreads.map((thread) => thread.id));
    }

    turns
      ..clear()
      ..addEntries(snapshotTurns.map((turn) => MapEntry(turn.id, turn)));
    for (final previous in previousTurns.values) {
      if (!previous.phase.isTerminal && !turns.containsKey(previous.id)) {
        turns[previous.id] = previous.copyWith(
          phase: TurnPhase.failed,
          errorCategory: 'snapshot_turn_absent',
        );
      }
    }
    for (final entry in turns.entries.toList()) {
      final turn = entry.value;
      if (turn.phase.isTerminal) continue;
      final thread = conversation(turn.threadId);
      final assignedHost = thread == null ? null : host(thread.hostId);
      if (assignedHost == null ||
          assignedHost.revoked ||
          assignedHost.state == PresenceState.offline ||
          assignedHost.state == PresenceState.revoked) {
        turns[entry.key] = turn.copyWith(
          phase: TurnPhase.failed,
          errorCategory: 'host_unavailable_after_reconcile',
        );
      }
    }
    cursor = (data['highWaterCursor'] as num?)?.toInt() ?? cursor;
  }

  List<Map<String, Object?>> _maps(Object? value) => value is List
      ? value
            .whereType<Map>()
            .map((item) => Map<String, Object?>.from(item))
            .toList()
      : const [];

  Future<void> reconnect() async {
    if (syncStatus == SyncStatus.revoked) return;
    syncStatus = SyncStatus.reconnecting;
    _record('sync.reconnect_started');
    notifyListeners();
    await pollNow();
    if (syncStatus == SyncStatus.connected) _startPolling();
  }

  Future<void> _applyEvent(ControlPlaneEvent event) async {
    switch (event.kind) {
      case 'projectCreated':
      case 'projectUpdated':
        final projectId =
            (event.payload['id'] ??
                    event.payload['projectId'] ??
                    event.projectId)
                .toString();
        if (projectId.isEmpty) return;
        final existing = project(projectId);
        final updated = Project.fromJson({
          'id': projectId,
          'name': event.payload['name'] ?? existing?.name,
          'hostId':
              event.payload['hostId'] ?? event.hostId ?? existing?.hostId ?? '',
          'workspaceLabel':
              event.payload['workspaceLabel'] ?? existing?.workspaceLabel ?? '',
          'description':
              event.payload['description'] ?? existing?.description ?? '',
        });
        _upsertProject(updated);
      case 'threadCreated':
      case 'threadUpdated':
        final threadId =
            (event.payload['id'] ?? event.payload['threadId'] ?? event.threadId)
                ?.toString();
        if (threadId == null || threadId.isEmpty) return;
        final existing = conversation(threadId);
        final eventProjectId =
            event.payload['projectId']?.toString() ?? event.projectId;
        final projectId = eventProjectId.isNotEmpty
            ? eventProjectId
            : existing?.projectId;
        if (projectId == null || projectId.isEmpty) return;
        final updated = Conversation.fromJson({
          'id': threadId,
          'projectId': projectId,
          'title': event.payload['title'] ?? existing?.title,
          'model': event.payload.containsKey('model')
              ? event.payload['model']
              : existing?.model,
          'hostId':
              event.payload['hostId'] ?? event.hostId ?? existing?.hostId ?? '',
          'lastActivityAt':
              event.payload['lastActivityAt'] ??
              event.payload['updatedAt'] ??
              event.createdAt.toUtc().toIso8601String(),
          'archivedAt': event.payload.containsKey('archivedAt')
              ? event.payload['archivedAt']
              : (existing?.archived == true
                    ? event.createdAt.toUtc().toIso8601String()
                    : null),
        });
        _replaceConversation(updated);
      case 'threadDeleted':
        final threadId =
            (event.payload['id'] ?? event.payload['threadId'] ?? event.threadId)
                ?.toString();
        if (threadId == null || threadId.isEmpty) return;
        _removeConversation(threadId);
      case 'item.upserted':
      case 'itemStarted':
      case 'itemDelta':
      case 'itemCompleted':
        final threadId = event.threadId;
        if (threadId == null || !itemsByConversation.containsKey(threadId)) {
          return;
        }
        final payload = event.payload;
        final list = itemsByConversation[threadId]!;
        final itemId =
            (payload['id'] ?? event.itemId ?? payload['itemId'] ?? event.id)
                .toString();
        final index = list.indexWhere((candidate) => candidate.id == itemId);
        final rawData = payload['data'] ?? payload['payload'];
        final data = rawData is Map
            ? Map<String, Object?>.from(rawData)
            : <String, Object?>{
                if (payload['delta'] != null) 'text': payload['delta'],
              };
        final stableKind =
            payload['kind'] ??
            payload['itemKind'] ??
            payload['itemType'] ??
            payload['item_type'] ??
            (index >= 0 ? list[index].kind.name : 'error');
        final item = TimelineItem.fromJson({
          'id': itemId,
          'threadId': payload['threadId'] ?? threadId,
          'turnId': payload['turnId'] ?? event.turnId ?? '',
          'kind': stableKind,
          'createdAt':
              payload['createdAt'] ?? event.createdAt.toUtc().toIso8601String(),
          'sequence': payload['sequence'] ?? event.sequence,
          'data': data,
        });
        if (index < 0) {
          final optimisticIndex = item.kind == ItemKind.userMessage
              ? list.indexWhere(
                  (candidate) =>
                      candidate.kind == ItemKind.userMessage &&
                      candidate.data['deliveryStatus'] == 'sending' &&
                      candidate.turnId == item.turnId,
                )
              : -1;
          if (optimisticIndex < 0) {
            list.add(item);
          } else {
            list[optimisticIndex] = item;
            _record(
              'message.optimistic_reconciled',
              threadId: threadId,
              turnId: item.turnId,
              itemId: item.id,
            );
          }
        } else {
          if (event.kind == 'itemDelta') {
            final previous = list[index];
            final appendField = switch (previous.kind) {
              ItemKind.reasoning => 'summary',
              ItemKind.command || ItemKind.fileChange => 'output',
              ItemKind.diff => 'diff',
              _ => 'text',
            };
            final previousChunk = previous.data[appendField];
            final deltaChunk = item.data[appendField];
            final mergedData = {...item.data};
            if (previousChunk is String && deltaChunk is String) {
              mergedData[appendField] = '$previousChunk$deltaChunk';
            }
            list[index] = previous.merge(
              TimelineItem(
                id: item.id,
                threadId: item.threadId,
                turnId: item.turnId,
                kind: previous.kind,
                createdAt: item.createdAt,
                sequence: item.sequence,
                data: mergedData,
              ),
            );
          } else {
            list[index] = list[index].merge(item);
          }
        }
      case 'turn.updated':
      case 'turnStatusChanged':
      case 'turnStarted':
      case 'turnQueued':
        final turn = TurnSnapshot.fromJson({
          ...event.payload,
          if (event.payload['id'] == null && event.turnId != null)
            'id': event.turnId,
          if (event.payload['threadId'] == null && event.threadId != null)
            'threadId': event.threadId,
        });
        turns[turn.id] = turn;
        _record(
          turn.phase.isTerminal ? 'turn.terminal' : 'turn.progress',
          threadId: turn.threadId,
          turnId: turn.id,
          terminalStatus: turn.phase.name,
        );
      case 'approvalRequested':
      case 'approvalResolved':
        final threadId = event.threadId;
        final itemId = event.itemId ?? event.payload['itemId']?.toString();
        if (threadId == null ||
            itemId == null ||
            !itemsByConversation.containsKey(threadId)) {
          return;
        }
        final action = event.payload['action'];
        final data = <String, Object?>{
          if (action is Map) ...Map<String, Object?>.from(action),
          ...event.payload,
          'approvalId': event.payload['approvalId'],
          'actionDigest': event.payload['actionDigest'],
          'decision': event.payload['status'] ?? 'pending',
        };
        final approval = TimelineItem(
          id: itemId,
          threadId: threadId,
          turnId: event.turnId ?? event.payload['turnId']?.toString() ?? '',
          kind: ItemKind.approval,
          createdAt: event.createdAt,
          sequence: event.sequence,
          data: data,
        );
        final approvals = itemsByConversation[threadId]!;
        final approvalIndex = approvals.indexWhere((item) => item.id == itemId);
        if (approvalIndex < 0) {
          approvals.add(approval);
        } else {
          approvals[approvalIndex] = approvals[approvalIndex].merge(approval);
        }
      case 'artifactCreated':
        final threadId = event.threadId;
        if (threadId == null || !itemsByConversation.containsKey(threadId)) {
          return;
        }
        final payload = event.payload;
        final artifactId = (payload['artifactId'] ?? payload['id'])?.toString();
        if (artifactId == null) return;
        final mediaType = (payload['mediaType'] ?? 'application/octet-stream')
            .toString();
        final itemId = event.itemId ?? 'artifact-$artifactId';
        final artifact = TimelineItem(
          id: itemId,
          threadId: threadId,
          turnId: event.turnId ?? '',
          kind: mediaType.startsWith('image/')
              ? ItemKind.image
              : ItemKind.artifact,
          createdAt: event.createdAt,
          sequence: event.sequence,
          data: {
            ...payload,
            'artifactId': artifactId,
            'name': payload['fileName'] ?? payload['filename'] ?? 'Artifact',
            'mimeType': mediaType,
            'size': payload['size'] ?? payload['byteSize'] ?? 0,
          },
        );
        final artifacts = itemsByConversation[threadId]!;
        final artifactIndex = artifacts.indexWhere((item) => item.id == itemId);
        if (artifactIndex < 0) {
          artifacts.add(artifact);
        } else {
          artifacts[artifactIndex] = artifacts[artifactIndex].merge(artifact);
        }
      case 'hostStatusChanged':
        final updated = MellonHost.fromJson(event.payload);
        final index = hosts.indexWhere((host) => host.id == updated.id);
        if (index < 0) {
          hosts = [...hosts, updated];
          workspacesByHost.putIfAbsent(updated.id, () => []);
        } else {
          hosts = [...hosts]..[index] = updated;
        }
      case 'deviceRevoked':
        final id = event.payload['id'] ?? event.payload['deviceId'];
        final currentWasRevoked = devices.any(
          (device) => device.current && device.id == id,
        );
        devices = devices
            .map(
              (device) =>
                  device.id == id ? device.copyWith(revoked: true) : device,
            )
            .toList();
        if (currentWasRevoked) await _terminateRevokedSession();
      default:
        break;
    }
  }

  void _upsertProject(Project updated) {
    final index = projects.indexWhere((project) => project.id == updated.id);
    if (index < 0) {
      projects = [...projects, updated];
    } else {
      projects = [...projects]..[index] = updated;
    }
    conversationsByProject.putIfAbsent(updated.id, () => []);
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
      'sequence': manifest['sequence'] ?? 0,
      'data': {
        ...manifest,
        'artifactId': artifactId,
        'name': manifest['fileName'] ?? manifest['filename'] ?? 'Artifact',
        'mimeType': mediaType,
        'size': manifest['size'] ?? manifest['byteSize'] ?? 0,
      },
    });
  }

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

  void _record(
    String event, {
    String? projectId,
    String? threadId,
    String? turnId,
    String? itemId,
    String? errorCategory,
    String? terminalStatus,
  }) {
    diagnostics.add({
      'event': event,
      'time': DateTime.now().toUtc().toIso8601String(),
      'project_id': ?projectId,
      'thread_id': ?threadId,
      'turn_id': ?turnId,
      'item_id': ?itemId,
      'error_category': ?errorCategory,
      'terminal_status': ?terminalStatus,
      'event_sequence': cursor,
      'protocol_version': '1.0',
    });
    if (diagnostics.length > 300) diagnostics.removeAt(0);
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    client.close();
    super.dispose();
  }
}
