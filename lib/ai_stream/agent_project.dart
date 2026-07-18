import 'dart:async';
import 'dart:convert';

import 'package:matrix/matrix.dart';

import 'package:fluffychat/utils/dev_log_sink.dart';

/// Matrix state marker for a non-chat agent project container.
const agentProjectStateType = 'org.mellonchat.agent_project';

/// Matrix state marker for an independent room-scoped agent conversation.
const agentConversationStateType = 'org.mellonchat.agent_conversation';

/// User account-data key for non-destructively hidden project conversations.
const archivedAgentConversationsAccountDataType =
    'org.mellonchat.archived_agent_conversations';

const agentProjectSchemaVersion = 2;
const agentProjectKind = 'agent_project';
const agentConversationProtocolVersion = 1;
const agentConversationKind = 'agent_conversation';
const agentConversationSessionScope = 'room';
const defaultAgentConversationTitle = 'New chat';

class AgentProjectLegacyRequestSnapshot {
  final int parentTimelineRequests;
  final int threadRootRequests;

  const AgentProjectLegacyRequestSnapshot({
    required this.parentTimelineRequests,
    required this.threadRootRequests,
  });
}

/// Measured counters for the two legacy compatibility requests that must never
/// occur while an independent project conversation opens.
class AgentProjectRequestDiagnostics {
  static final Map<String, int> _parentTimelines = {};
  static final Map<String, int> _threadRoots = {};

  static void recordParentTimelineRequest(String legacyRoomId) {
    _parentTimelines.update(
      legacyRoomId,
      (value) => value + 1,
      ifAbsent: () => 1,
    );
  }

  static void recordThreadRootRequest(String legacyRoomId) {
    _threadRoots.update(legacyRoomId, (value) => value + 1, ifAbsent: () => 1);
  }

  static AgentProjectLegacyRequestSnapshot snapshot(String? legacyRoomId) {
    if (legacyRoomId == null) {
      return const AgentProjectLegacyRequestSnapshot(
        parentTimelineRequests: 0,
        threadRootRequests: 0,
      );
    }
    return AgentProjectLegacyRequestSnapshot(
      parentTimelineRequests: _parentTimelines[legacyRoomId] ?? 0,
      threadRootRequests: _threadRoots[legacyRoomId] ?? 0,
    );
  }
}

enum AgentConversationFutureCatchUpFinishReason {
  alreadyLive,
  live,
  scopeChanged,
  noProgress,
  roundLimit,
}

class AgentConversationFutureCatchUpRound {
  final int round;
  final int requestAttempts;
  final int recoveryAttempts;
  final bool progressed;
  final bool canRequestFuture;

  const AgentConversationFutureCatchUpRound({
    required this.round,
    required this.requestAttempts,
    required this.recoveryAttempts,
    required this.progressed,
    required this.canRequestFuture,
  });
}

class AgentConversationFutureCatchUpResult {
  final int fetchRounds;
  final int requestAttempts;
  final int recoveryAttempts;
  final int progressRounds;
  final bool scopeStayedActive;
  final bool canRequestFuture;
  final bool stalled;
  final bool coalescedTrigger;
  final bool followUpPerformed;
  final bool pendingAfterFollowUp;
  final AgentConversationFutureCatchUpFinishReason finishReason;

  const AgentConversationFutureCatchUpResult({
    required this.fetchRounds,
    required this.requestAttempts,
    required this.recoveryAttempts,
    required this.progressRounds,
    required this.scopeStayedActive,
    required this.canRequestFuture,
    required this.stalled,
    required this.coalescedTrigger,
    required this.followUpPerformed,
    required this.pendingAfterFollowUp,
    required this.finishReason,
  });
}

class _AgentConversationFutureCatchUpPass {
  final int fetchRounds;
  final int requestAttempts;
  final int recoveryAttempts;
  final int progressRounds;
  final bool scopeStayedActive;
  final bool canRequestFuture;
  final bool stalled;
  final AgentConversationFutureCatchUpFinishReason finishReason;

  const _AgentConversationFutureCatchUpPass({
    required this.fetchRounds,
    required this.requestAttempts,
    required this.recoveryAttempts,
    required this.progressRounds,
    required this.scopeStayedActive,
    required this.canRequestFuture,
    required this.stalled,
    required this.finishReason,
  });
}

/// Runs one bounded future-pagination loop and shares it across concurrent
/// timeline callbacks.
///
/// The controller supplies the independent-room scope predicate. Keeping the
/// coordinator unaware of Matrix rooms makes the single-flight and bound
/// guarantees independently testable without ever consulting a project space,
/// a legacy parent timeline, or Matrix thread roots.
class AgentConversationFutureCatchUpCoordinator {
  Future<AgentConversationFutureCatchUpResult>? _inFlight;
  bool _pendingTrigger = false;

  bool get isRunning => _inFlight != null;
  Future<AgentConversationFutureCatchUpResult>? get inFlight => _inFlight;

  /// Coalesces any number of timeline callbacks into one pending follow-up.
  Future<AgentConversationFutureCatchUpResult>? coalescePendingTrigger() {
    final current = _inFlight;
    if (current != null) _pendingTrigger = true;
    return current;
  }

  Future<AgentConversationFutureCatchUpResult> run({
    required bool Function() scopeIsActive,
    required bool Function() canRequestFuture,
    required Object? Function() progressMarker,
    required Future<void> Function() requestFuture,
    required Future<bool> Function(
      Object error,
      StackTrace stackTrace,
      int requestAttempt,
    )
    recoverAfterRequestError,
    required bool Function() needsFollowUp,
    required Future<void> Function() reconcileBoundary,
    void Function(AgentConversationFutureCatchUpRound round)? onRoundDone,
    required int maxRounds,
  }) {
    if (maxRounds <= 0) {
      throw ArgumentError.value(maxRounds, 'maxRounds', 'must be positive');
    }
    final current = _inFlight;
    if (current != null) {
      _pendingTrigger = true;
      return current;
    }

    _pendingTrigger = false;
    final completer = Completer<AgentConversationFutureCatchUpResult>();
    _inFlight = completer.future;
    unawaited(
      _drive(
        completer: completer,
        scopeIsActive: scopeIsActive,
        canRequestFuture: canRequestFuture,
        progressMarker: progressMarker,
        requestFuture: requestFuture,
        recoverAfterRequestError: recoverAfterRequestError,
        needsFollowUp: needsFollowUp,
        reconcileBoundary: reconcileBoundary,
        onRoundDone: onRoundDone,
        maxRounds: maxRounds,
      ),
    );
    return completer.future;
  }

  Future<void> _drive({
    required Completer<AgentConversationFutureCatchUpResult> completer,
    required bool Function() scopeIsActive,
    required bool Function() canRequestFuture,
    required Object? Function() progressMarker,
    required Future<void> Function() requestFuture,
    required Future<bool> Function(
      Object error,
      StackTrace stackTrace,
      int requestAttempt,
    )
    recoverAfterRequestError,
    required bool Function() needsFollowUp,
    required Future<void> Function() reconcileBoundary,
    void Function(AgentConversationFutureCatchUpRound round)? onRoundDone,
    required int maxRounds,
  }) async {
    try {
      final result = await _run(
        scopeIsActive: scopeIsActive,
        canRequestFuture: canRequestFuture,
        progressMarker: progressMarker,
        requestFuture: requestFuture,
        recoverAfterRequestError: recoverAfterRequestError,
        needsFollowUp: needsFollowUp,
        reconcileBoundary: reconcileBoundary,
        onRoundDone: onRoundDone,
        maxRounds: maxRounds,
      );
      if (identical(_inFlight, completer.future)) {
        _inFlight = null;
        _pendingTrigger = false;
      }
      completer.complete(result);
    } catch (error, stackTrace) {
      if (identical(_inFlight, completer.future)) {
        _inFlight = null;
        _pendingTrigger = false;
      }
      completer.completeError(error, stackTrace);
    }
  }

  Future<AgentConversationFutureCatchUpResult> _run({
    required bool Function() scopeIsActive,
    required bool Function() canRequestFuture,
    required Object? Function() progressMarker,
    required Future<void> Function() requestFuture,
    required Future<bool> Function(
      Object error,
      StackTrace stackTrace,
      int requestAttempt,
    )
    recoverAfterRequestError,
    required bool Function() needsFollowUp,
    required Future<void> Function() reconcileBoundary,
    void Function(AgentConversationFutureCatchUpRound round)? onRoundDone,
    required int maxRounds,
  }) async {
    final firstPass = await _runPass(
      scopeIsActive: scopeIsActive,
      canRequestFuture: canRequestFuture,
      progressMarker: progressMarker,
      requestFuture: requestFuture,
      recoverAfterRequestError: recoverAfterRequestError,
      onRoundDone: onRoundDone,
      startingRound: 0,
      maxRounds: maxRounds,
    );
    var finalPass = firstPass;
    var fetchRounds = firstPass.fetchRounds;
    var requestAttempts = firstPass.requestAttempts;
    var recoveryAttempts = firstPass.recoveryAttempts;
    var progressRounds = firstPass.progressRounds;
    final coalescedTrigger = _pendingTrigger;
    var followUpPerformed = false;

    if (scopeIsActive() && needsFollowUp()) {
      followUpPerformed = true;
      _pendingTrigger = false;
      await Future<void>.delayed(Duration.zero);
      final roundsRemaining = maxRounds - fetchRounds;
      if (!firstPass.stalled && roundsRemaining > 0 && canRequestFuture()) {
        final followUpPass = await _runPass(
          scopeIsActive: scopeIsActive,
          canRequestFuture: canRequestFuture,
          progressMarker: progressMarker,
          requestFuture: requestFuture,
          recoverAfterRequestError: recoverAfterRequestError,
          onRoundDone: onRoundDone,
          startingRound: fetchRounds,
          maxRounds: roundsRemaining,
        );
        finalPass = followUpPass;
        fetchRounds += followUpPass.fetchRounds;
        requestAttempts += followUpPass.requestAttempts;
        recoveryAttempts += followUpPass.recoveryAttempts;
        progressRounds += followUpPass.progressRounds;
      }
      if (scopeIsActive()) await reconcileBoundary();
    }

    final pendingAfterFollowUp = _pendingTrigger;
    _pendingTrigger = false;
    final scopeStayedActive = scopeIsActive();
    final canStillRequestFuture = scopeStayedActive && canRequestFuture();
    final finishReason = !scopeStayedActive
        ? AgentConversationFutureCatchUpFinishReason.scopeChanged
        : !canStillRequestFuture && firstPass.fetchRounds > 0
        ? AgentConversationFutureCatchUpFinishReason.live
        : finalPass.finishReason;
    return AgentConversationFutureCatchUpResult(
      fetchRounds: fetchRounds,
      requestAttempts: requestAttempts,
      recoveryAttempts: recoveryAttempts,
      progressRounds: progressRounds,
      scopeStayedActive: scopeStayedActive,
      canRequestFuture: canStillRequestFuture,
      stalled: firstPass.stalled || finalPass.stalled,
      coalescedTrigger: coalescedTrigger,
      followUpPerformed: followUpPerformed,
      pendingAfterFollowUp: pendingAfterFollowUp,
      finishReason: finishReason,
    );
  }

  Future<_AgentConversationFutureCatchUpPass> _runPass({
    required bool Function() scopeIsActive,
    required bool Function() canRequestFuture,
    required Object? Function() progressMarker,
    required Future<void> Function() requestFuture,
    required Future<bool> Function(
      Object error,
      StackTrace stackTrace,
      int requestAttempt,
    )
    recoverAfterRequestError,
    void Function(AgentConversationFutureCatchUpRound round)? onRoundDone,
    required int startingRound,
    required int maxRounds,
  }) async {
    var fetchRounds = 0;
    var requestAttempts = 0;
    var recoveryAttempts = 0;
    var progressRounds = 0;
    var stalled = false;
    final scopeWasActiveInitially = scopeIsActive();
    final requestedFutureInitially =
        scopeWasActiveInitially && canRequestFuture();
    while (scopeIsActive() && canRequestFuture() && fetchRounds < maxRounds) {
      fetchRounds++;
      final markerBefore = progressMarker();
      var roundRequestAttempts = 0;
      var roundRecoveryAttempts = 0;
      for (var attempt = 1; attempt <= 2; attempt++) {
        roundRequestAttempts++;
        requestAttempts++;
        try {
          await requestFuture();
          break;
        } catch (error, stackTrace) {
          roundRecoveryAttempts++;
          recoveryAttempts++;
          final recovered = await recoverAfterRequestError(
            error,
            stackTrace,
            attempt,
          );
          if (!recovered || !scopeIsActive() || attempt == 2) rethrow;
          await Future<void>.delayed(Duration.zero);
        }
      }
      final progressed = progressMarker() != markerBefore;
      if (progressed) progressRounds++;
      final canRequestAfterRound = scopeIsActive() && canRequestFuture();
      onRoundDone?.call(
        AgentConversationFutureCatchUpRound(
          round: startingRound + fetchRounds,
          requestAttempts: roundRequestAttempts,
          recoveryAttempts: roundRecoveryAttempts,
          progressed: progressed,
          canRequestFuture: canRequestAfterRound,
        ),
      );
      if (!progressed && canRequestAfterRound) {
        stalled = true;
        break;
      }
      if (canRequestAfterRound && fetchRounds < maxRounds) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    final scopeStayedActive = scopeIsActive();
    final canStillRequestFuture = scopeStayedActive && canRequestFuture();
    final finishReason = !scopeWasActiveInitially || !scopeStayedActive
        ? AgentConversationFutureCatchUpFinishReason.scopeChanged
        : !requestedFutureInitially
        ? AgentConversationFutureCatchUpFinishReason.alreadyLive
        : stalled
        ? AgentConversationFutureCatchUpFinishReason.noProgress
        : !canStillRequestFuture
        ? AgentConversationFutureCatchUpFinishReason.live
        : AgentConversationFutureCatchUpFinishReason.roundLimit;
    return _AgentConversationFutureCatchUpPass(
      fetchRounds: fetchRounds,
      requestAttempts: requestAttempts,
      recoveryAttempts: recoveryAttempts,
      progressRounds: progressRounds,
      scopeStayedActive: scopeStayedActive,
      canRequestFuture: canStillRequestFuture,
      stalled: stalled,
      finishReason: finishReason,
    );
  }
}

class CreatedAgentConversation {
  final Room room;
  final bool spaceLinked;
  final bool agentJoined;

  const CreatedAgentConversation({
    required this.room,
    required this.spaceLinked,
    required this.agentJoined,
  });
}

enum AgentConversationMemberObservationSource {
  localState,
  serverState,
  serverRejected,
  timeout,
}

class AgentConversationMemberWaitResult {
  final bool joined;
  final AgentConversationMemberObservationSource source;
  final int serverAttempts;
  final int serverErrors;
  final int elapsedMilliseconds;
  final String? lastErrorType;
  final String? lastErrorCode;
  final String? lastMembership;

  const AgentConversationMemberWaitResult({
    required this.joined,
    required this.source,
    required this.serverAttempts,
    required this.serverErrors,
    required this.elapsedMilliseconds,
    this.lastErrorType,
    this.lastErrorCode,
    this.lastMembership,
  });
}

typedef AgentConversationLocalMembershipReader = String? Function();
typedef AgentConversationServerMembershipReader =
    Future<Map<String, Object?>> Function();
typedef AgentConversationRoomKeySender =
    Future<void> Function(
      List<DeviceKeys> devices,
      String eventType,
      Map<String, dynamic> content,
    );
typedef AgentConversationRoomKeyDeliveryVerifier =
    Future<bool> Function(
      DeviceKeys device,
      String eventType,
      Map<String, dynamic> content,
    );

class AgentConversationRoomVersionContract {
  final String? roomVersion;
  final bool includeCreatorPowerLevel;

  const AgentConversationRoomVersionContract({
    required this.roomVersion,
    required this.includeCreatorPowerLevel,
  });
}

/// Delivers the newly-created Megolm session directly to the agent devices and
/// does not complete until Matrix has accepted that targeted to-device send.
///
/// matrix-dart-sdk intentionally backgrounds device chunks after the first 20.
/// Accounts with many stale own devices can therefore finish
/// [KeyManager.prepareOutboundGroupSession] before the agent's device appears
/// in a later chunk. Awaiting this targeted delivery prevents the first user
/// message from racing ahead of the agent's room key.
Future<void> shareAgentConversationRoomKey({
  required List<DeviceKeys> agentDevices,
  required String roomId,
  required String sessionId,
  required String sessionKey,
  required AgentConversationRoomKeySender send,
  required AgentConversationRoomKeyDeliveryVerifier verifyDelivery,
}) async {
  if (agentDevices.isEmpty || sessionId.isEmpty || sessionKey.isEmpty) {
    throw StateError('Agent room-key delivery prerequisites are missing');
  }
  final content = <String, dynamic>{
    'algorithm': AlgorithmTypes.megolmV1AesSha2,
    'room_id': roomId,
    'session_id': sessionId,
    'session_key': sessionKey,
  };
  await send(List<DeviceKeys>.of(agentDevices), EventTypes.RoomKey, content);
  for (final device in agentDevices) {
    if (!await verifyDelivery(device, EventTypes.RoomKey, content)) {
      throw StateError('Agent room-key delivery could not be confirmed');
    }
  }
}

class AgentConversationCreationException implements Exception {
  final String causeType;
  final List<String> cleanupFailureTypes;

  const AgentConversationCreationException({
    required this.causeType,
    required this.cleanupFailureTypes,
  });

  @override
  String toString() => cleanupFailureTypes.isEmpty
      ? 'Agent conversation creation failed ($causeType)'
      : 'Agent conversation creation failed ($causeType; cleanup incomplete)';
}

class AgentProjectCreationException implements Exception {
  final String causeType;
  final List<String> cleanupFailureTypes;

  const AgentProjectCreationException({
    required this.causeType,
    required this.cleanupFailureTypes,
  });

  @override
  String toString() => cleanupFailureTypes.isEmpty
      ? 'Agent project creation failed ($causeType)'
      : 'Agent project creation failed ($causeType; cleanup incomplete)';
}

/// Strict routing metadata stored as server-visible `m.space` room state.
class AgentProjectMetadata {
  final String agentUserId;
  final DateTime createdAt;
  final String? legacyRoomId;

  const AgentProjectMetadata({
    required this.agentUserId,
    required this.createdAt,
    this.legacyRoomId,
  });

  Map<String, Object?> toJson() => {
    'version': agentProjectSchemaVersion,
    'kind': agentProjectKind,
    'agent_user_id': agentUserId,
    'created_at': createdAt.toUtc().toIso8601String(),
    if (legacyRoomId != null) 'legacy_room_id': legacyRoomId,
  };
}

/// Strict server-visible routing metadata stored on each conversation room.
class AgentConversationMetadata {
  final String projectRoomId;
  final String agentUserId;
  final DateTime createdAt;

  const AgentConversationMetadata({
    required this.projectRoomId,
    required this.agentUserId,
    required this.createdAt,
  });

  String get sessionScope => agentConversationSessionScope;

  Map<String, Object?> toJson() => {
    'version': agentConversationProtocolVersion,
    'kind': agentConversationKind,
    'session_scope': agentConversationSessionScope,
    'project_room_id': projectRoomId,
    'agent_user_id': agentUserId,
    'created_at': createdAt.toUtc().toIso8601String(),
  };
}

/// A project conversation and how its project association was recovered.
class AgentProjectConversation {
  final Room room;
  final AgentConversationMetadata? metadata;
  final bool isSpaceChild;
  final bool isMetadataFallback;
  final bool isLegacyRoom;

  const AgentProjectConversation({
    required this.room,
    required this.metadata,
    required this.isSpaceChild,
    required this.isMetadataFallback,
    required this.isLegacyRoom,
  });

  /// The conversation marker survived but the canonical space edge did not.
  bool get needsSpaceChildRepair => metadata != null && !isSpaceChild;
}

class AgentProjectConversationGroup {
  final Room project;
  final AgentProjectMetadata metadata;
  final List<AgentProjectConversation> conversations;

  const AgentProjectConversationGroup({
    required this.project,
    required this.metadata,
    required this.conversations,
  });
}

/// Work counters for [AgentProjectIndex].
///
/// These are deliberately structural rather than timing based so tests can
/// prove that indexing performs bounded passes regardless of machine speed.
class AgentProjectIndexStats {
  final int roomClassificationVisits;
  final int fallbackRoutingVisits;
  final int spaceChildVisits;

  const AgentProjectIndexStats({
    required this.roomClassificationVisits,
    required this.fallbackRoutingVisits,
    required this.spaceChildVisits,
  });

  int get workUnits =>
      roomClassificationVisits + fallbackRoutingVisits + spaceChildVisits;
}

/// A pure, already-synced view of agent projects and their conversations.
///
/// The room list is classified once. Conversation markers are then routed
/// directly to their canonical project, while owner-authored space edges are
/// visited once. No Matrix request or reconciliation write occurs here.
class AgentProjectIndex {
  final List<Room> projects;
  final Set<String> projectRoomIds;
  final Set<String> groupedRoomIds;
  final Map<String, AgentProjectConversationGroup> _groupsByProjectId;
  final Map<String, Set<String>> _equivalentProjectIds;
  final List<Room> projectsNeedingReconciliation;
  final String reconciliationFingerprint;
  final AgentProjectIndexStats stats;

  const AgentProjectIndex._({
    required this.projects,
    required this.projectRoomIds,
    required this.groupedRoomIds,
    required Map<String, AgentProjectConversationGroup> groupsByProjectId,
    required Map<String, Set<String>> equivalentProjectIds,
    required this.projectsNeedingReconciliation,
    required this.reconciliationFingerprint,
    required this.stats,
  }) : _groupsByProjectId = groupsByProjectId,
       _equivalentProjectIds = equivalentProjectIds;

  factory AgentProjectIndex.fromRooms(Iterable<Room> rooms) {
    final roomsById = <String, Room>{};
    final orderedJoinedRooms = <Room>[];
    final projectMetadataById = <String, AgentProjectMetadata>{};
    final conversationMetadataById = <String, AgentConversationMetadata>{};
    var roomClassificationVisits = 0;

    for (final room in rooms) {
      roomClassificationVisits++;
      if (room.membership == Membership.join) {
        roomsById[room.id] = room;
        orderedJoinedRooms.add(room);
      }
      final projectMetadata = agentProjectMetadataForRoom(room);
      if (room.isSpace && projectMetadata != null) {
        projectMetadataById[room.id] = projectMetadata;
        continue;
      }
      final conversationMetadata = agentConversationMetadataForRoom(room);
      if (!room.isSpace && conversationMetadata != null) {
        conversationMetadataById[room.id] = conversationMetadata;
      }
    }

    final identityGroups = <String, List<Room>>{};
    for (final entry in projectMetadataById.entries) {
      final metadata = entry.value;
      final identity =
          '${metadata.legacyRoomId ?? entry.key}\u0000${metadata.agentUserId}';
      identityGroups
          .putIfAbsent(identity, () => <Room>[])
          .add(roomsById[entry.key]!);
    }

    int compareProjects(Room a, Room b) {
      final aMetadata = projectMetadataById[a.id]!;
      final bMetadata = projectMetadataById[b.id]!;
      final byCreated = aMetadata.createdAt.compareTo(bMetadata.createdAt);
      return byCreated != 0 ? byCreated : a.id.compareTo(b.id);
    }

    final canonicalProjects = <Room>[];
    final canonicalProjectIdByProjectId = <String, String>{};
    final equivalentProjectIds = <String, Set<String>>{};
    for (final equivalentRooms in identityGroups.values) {
      equivalentRooms.sort(compareProjects);
      final canonical = equivalentRooms.first;
      final equivalentIds = equivalentRooms.map((room) => room.id).toSet();
      canonicalProjects.add(canonical);
      for (final projectId in equivalentIds) {
        canonicalProjectIdByProjectId[projectId] = canonical.id;
        equivalentProjectIds[projectId] = Set.unmodifiable(equivalentIds);
      }
    }
    canonicalProjects.sort(compareProjects);

    final mutableGroups = <String, _MutableAgentProjectGroup>{
      for (final project in canonicalProjects)
        project.id: _MutableAgentProjectGroup(
          project: project,
          metadata: projectMetadataById[project.id]!,
          equivalentProjectIds: equivalentProjectIds[project.id]!,
        ),
    };

    var spaceChildVisits = 0;
    for (final project in canonicalProjects) {
      final group = mutableGroups[project.id]!;
      final ownerUserId = project.client.userID;
      for (final child in project.spaceChildren) {
        spaceChildVisits++;
        final roomId = child.roomId;
        if (roomId == null ||
            ownerUserId == null ||
            project.getState(EventTypes.SpaceChild, roomId)?.senderId !=
                ownerUserId) {
          continue;
        }
        final room = roomsById[roomId];
        if (room != null) {
          group.addRoom(
            room,
            metadata: conversationMetadataById[room.id],
            isSpaceChild: true,
          );
        }
      }
    }

    final legacyProjectsByRoomId = <String, List<_MutableAgentProjectGroup>>{};
    for (final group in mutableGroups.values) {
      final legacyRoomId = group.metadata.legacyRoomId;
      if (legacyRoomId != null) {
        legacyProjectsByRoomId
            .putIfAbsent(legacyRoomId, () => <_MutableAgentProjectGroup>[])
            .add(group);
      }
    }

    var fallbackRoutingVisits = 0;
    for (final room in orderedJoinedRooms) {
      fallbackRoutingVisits++;
      final conversationMetadata = conversationMetadataById[room.id];
      if (conversationMetadata != null) {
        final canonicalProjectId =
            canonicalProjectIdByProjectId[conversationMetadata.projectRoomId];
        final group = canonicalProjectId == null
            ? null
            : mutableGroups[canonicalProjectId];
        group?.addRoom(
          room,
          metadata: conversationMetadata,
          isSpaceChild: false,
        );
      }
      for (final group
          in legacyProjectsByRoomId[room.id] ??
              const <_MutableAgentProjectGroup>[]) {
        group.addRoom(
          room,
          metadata: conversationMetadata,
          isSpaceChild: false,
        );
      }
    }

    final groupsByProjectId = <String, AgentProjectConversationGroup>{};
    final groupedRoomIds = <String>{};
    final projectsNeedingReconciliation = <Room>[];
    final fingerprintParts = <String>[];
    for (final project in canonicalProjects) {
      final mutable = mutableGroups[project.id]!;
      final group = mutable.freeze();
      groupsByProjectId[project.id] = group;
      groupedRoomIds.addAll(
        group.conversations.map((conversation) => conversation.room.id),
      );
      final equivalentIds = equivalentProjectIds[project.id]!.toList()..sort();
      final repairIds =
          group.conversations
              .where((conversation) => conversation.needsSpaceChildRepair)
              .map((conversation) => conversation.room.id)
              .toList()
            ..sort();
      if (equivalentIds.length > 1 || repairIds.isNotEmpty) {
        projectsNeedingReconciliation.add(project);
        fingerprintParts.add(
          '${project.id}:${equivalentIds.join(',')}:${repairIds.join(',')}',
        );
      }
    }

    return AgentProjectIndex._(
      projects: List.unmodifiable(canonicalProjects),
      projectRoomIds: Set.unmodifiable(projectMetadataById.keys.toSet()),
      groupedRoomIds: Set.unmodifiable(groupedRoomIds),
      groupsByProjectId: Map.unmodifiable(groupsByProjectId),
      equivalentProjectIds: Map.unmodifiable(equivalentProjectIds),
      projectsNeedingReconciliation: List.unmodifiable(
        projectsNeedingReconciliation,
      ),
      reconciliationFingerprint: fingerprintParts.join('|'),
      stats: AgentProjectIndexStats(
        roomClassificationVisits: roomClassificationVisits,
        fallbackRoutingVisits: fallbackRoutingVisits,
        spaceChildVisits: spaceChildVisits,
      ),
    );
  }

  AgentProjectConversationGroup? groupForProject(Room project) =>
      _groupsByProjectId[project.id];

  Set<String> equivalentIdsForProject(Room project) =>
      _equivalentProjectIds[project.id] ?? {project.id};
}

class _MutableAgentProjectGroup {
  final Room project;
  final AgentProjectMetadata metadata;
  final Set<String> equivalentProjectIds;
  final Set<String> _addedRoomIds = {};
  final List<AgentProjectConversation> _conversations = [];

  _MutableAgentProjectGroup({
    required this.project,
    required this.metadata,
    required this.equivalentProjectIds,
  });

  void addRoom(
    Room room, {
    required AgentConversationMetadata? metadata,
    required bool isSpaceChild,
  }) {
    if (room.id == project.id || _addedRoomIds.contains(room.id)) return;
    final isLegacyRoom = this.metadata.legacyRoomId == room.id;
    final metadataMatches =
        equivalentProjectIds.contains(metadata?.projectRoomId) &&
        metadata?.agentUserId == this.metadata.agentUserId;
    final agentIsJoined =
        room
            .getState(EventTypes.RoomMember, this.metadata.agentUserId)
            ?.content['membership'] ==
        Membership.join.name;
    if (!isLegacyRoom &&
        (!metadataMatches || (!isSpaceChild && !agentIsJoined))) {
      return;
    }
    _addedRoomIds.add(room.id);
    _conversations.add(
      AgentProjectConversation(
        room: room,
        metadata: metadataMatches ? metadata : null,
        isSpaceChild: isSpaceChild,
        isMetadataFallback: metadataMatches && !isSpaceChild,
        isLegacyRoom: isLegacyRoom,
      ),
    );
  }

  AgentProjectConversationGroup freeze() => AgentProjectConversationGroup(
    project: project,
    metadata: metadata,
    conversations: List.unmodifiable(_conversations),
  );
}

AgentProjectMetadata? parseAgentProjectMetadata(Object? value) {
  final content = _stringKeyedMap(value);
  if (content == null ||
      content['version'] is! int ||
      content['version'] != agentProjectSchemaVersion ||
      content['kind'] != agentProjectKind) {
    return null;
  }

  final agentUserId = _matrixId(content['agent_user_id'], '@');
  final createdAt = _utcDateTime(content['created_at']);
  if (agentUserId == null || createdAt == null) return null;

  final rawLegacyRoomId = content['legacy_room_id'];
  final legacyRoomId = rawLegacyRoomId == null
      ? null
      : _matrixId(rawLegacyRoomId, '!');
  if (rawLegacyRoomId != null && legacyRoomId == null) return null;

  return AgentProjectMetadata(
    agentUserId: agentUserId,
    createdAt: createdAt,
    legacyRoomId: legacyRoomId,
  );
}

AgentConversationMetadata? parseAgentConversationMetadata(Object? value) {
  final content = _stringKeyedMap(value);
  if (content == null ||
      content['version'] is! int ||
      content['version'] != agentConversationProtocolVersion ||
      content['kind'] != agentConversationKind ||
      content['session_scope'] != agentConversationSessionScope) {
    return null;
  }

  final projectRoomId = _matrixId(content['project_room_id'], '!');
  final agentUserId = _matrixId(content['agent_user_id'], '@');
  final createdAt = _utcDateTime(content['created_at']);
  if (projectRoomId == null || agentUserId == null || createdAt == null) {
    return null;
  }

  return AgentConversationMetadata(
    projectRoomId: projectRoomId,
    agentUserId: agentUserId,
    createdAt: createdAt,
  );
}

AgentProjectMetadata? agentProjectMetadataForRoom(Room room) {
  final creation = room.getState(EventTypes.RoomCreate);
  final marker = room.getState(agentProjectStateType);
  final ownerUserId = room.client.userID;
  if (room.membership != Membership.join ||
      ownerUserId == null ||
      creation?.senderId != ownerUserId ||
      marker?.senderId != ownerUserId) {
    return null;
  }
  return parseAgentProjectMetadata(marker?.content);
}

/// Returns owner-authored routing metadata before applying the E2EE gate.
///
/// Callers should normally use [agentConversationMetadataForRoom]. This lower
/// level reader exists so the UI can quarantine a marked room whose encryption
/// state is missing instead of accidentally exposing it as an ordinary chat.
AgentConversationMetadata? agentConversationMarkerMetadataForRoom(Room room) {
  final creation = room.getState(EventTypes.RoomCreate);
  final marker = room.getState(agentConversationStateType);
  final ownerUserId = room.client.userID;
  if (room.membership != Membership.join ||
      ownerUserId == null ||
      creation?.senderId != ownerUserId ||
      marker?.senderId != ownerUserId) {
    return null;
  }
  return parseAgentConversationMetadata(marker?.content);
}

bool isAgentConversationEncryptionUnavailable(Room room) {
  if (room.isSpace || agentConversationMarkerMetadataForRoom(room) == null) {
    return false;
  }
  return !room.encrypted ||
      !room.client.encryptionEnabled ||
      room.client.encryption == null;
}

AgentConversationMetadata? agentConversationMetadataForRoom(Room room) {
  final metadata = agentConversationMarkerMetadataForRoom(room);
  if (metadata == null || !room.encrypted) return null;
  return metadata;
}

/// A project must be both a real Matrix space and carry a valid v2 marker.
bool isAgentProjectRoom(Room room) =>
    room.isSpace && agentProjectMetadataForRoom(room) != null;

/// Conversation classification is explicit and never relies on room names.
bool isAgentConversationRoom(Room room) =>
    !room.isSpace && agentConversationMetadataForRoom(room) != null;

/// Waits until a newly created Matrix room has been fully hydrated, rather
/// than treating the first non-null [Client.getRoomById] result as ready.
///
/// Matrix inserts a room into [Client.rooms] while the same sync is still
/// applying its state. On slower devices that briefly exposes a valid room ID
/// without the creation, routing, or encryption state required to classify an
/// agent project/conversation. Listen to concrete room-state and sync progress
/// signals and re-check the authoritative room object after each one.
Future<Room> _waitForAgentRoomHydration({
  required Client client,
  required String roomId,
  required String kind,
  required bool Function(Room room) isReady,
  void Function(Room room)? onReady,
  required Duration timeout,
}) async {
  final stopwatch = Stopwatch()..start();
  var relevantStateUpdates = 0;
  var syncStatusUpdates = 0;
  final initialRoom = client.getRoomById(roomId);
  if (initialRoom != null && isReady(initialRoom)) {
    onReady?.call(initialRoom);
    return initialRoom;
  }

  DevLogSink.event('mellon.project_chat.room_hydration_wait_start', {
    'room_id': roomId,
    'kind': kind,
    'had_room': initialRoom != null,
    'timeout_ms': timeout.inMilliseconds,
  });

  final completer = Completer<Room>();
  void checkReady() {
    if (completer.isCompleted) return;
    final room = client.getRoomById(roomId);
    if (room != null && isReady(room)) {
      onReady?.call(room);
      completer.complete(room);
    }
  }

  final stateSubscription = client.onRoomState.stream.listen((update) {
    if (update.roomId != roomId) return;
    relevantStateUpdates++;
    checkReady();
  });
  final syncStatusSubscription = client.onSyncStatus.stream.listen((_) {
    syncStatusUpdates++;
    checkReady();
  });

  // Close the subscription/check race: the state may have completed between
  // the initial fast path and installing the listeners above.
  checkReady();
  try {
    final room = await completer.future.timeout(timeout);
    DevLogSink.event('mellon.project_chat.room_hydration_wait_done', {
      'room_id': roomId,
      'kind': kind,
      'elapsed_ms': stopwatch.elapsedMilliseconds,
      'state_updates': relevantStateUpdates,
      'sync_status_updates': syncStatusUpdates,
    });
    return room;
  } on TimeoutException {
    DevLogSink.event('mellon.project_chat.room_hydration_wait_timeout', {
      'room_id': roomId,
      'kind': kind,
      'elapsed_ms': stopwatch.elapsedMilliseconds,
      'state_updates': relevantStateUpdates,
      'sync_status_updates': syncStatusUpdates,
    });
    rethrow;
  } finally {
    await stateSubscription.cancel();
    await syncStatusSubscription.cancel();
  }
}

/// Makes the owner-authored project marker the space's non-chat preview.
///
/// Matrix 6 automatically requests one `/messages` page when a limited room
/// sync has no last event. A project space intentionally has no transcript, so
/// its canonical empty-state-key marker is the authoritative preview event.
/// Installing it while the same sync is still applying state prevents that
/// generic history fallback without affecting independent child chats.
bool useAgentProjectMarkerAsNonChatPreview(Room room) {
  if (room.lastEvent != null || !isAgentProjectRoom(room)) return false;
  final marker = room.getState(agentProjectStateType);
  if (marker is! Event) return false;
  room.lastEvent = marker;
  DevLogSink.event('mellon.agent_project.non_chat_preview_ready', {
    'project_room_id': room.id,
    'source_kind': 'project_marker',
  });
  return true;
}

Future<Room> waitForAgentProjectRoomInSync({
  required Client client,
  required String roomId,
  Duration timeout = const Duration(seconds: 30),
}) => _waitForAgentRoomHydration(
  client: client,
  roomId: roomId,
  kind: 'project',
  isReady: isAgentProjectRoom,
  onReady: useAgentProjectMarkerAsNonChatPreview,
  timeout: timeout,
);

Future<Room> waitForAgentConversationRoomInSync({
  required Client client,
  required String roomId,
  Duration timeout = const Duration(seconds: 30),
}) => _waitForAgentRoomHydration(
  client: client,
  roomId: roomId,
  kind: 'conversation',
  isReady: isAgentConversationRoom,
  timeout: timeout,
);

Room? agentProjectForLegacyRoom(Room legacyRoom) {
  final projects = agentProjectsForLegacyRoom(legacyRoom);
  return projects.isEmpty ? null : projects.first;
}

/// Returns every locally-synced project for a legacy agent room in stable
/// canonical order. The oldest marker wins, with room ID as a deterministic
/// tie-breaker for concurrent multi-device creation.
List<Room> agentProjectsForLegacyRoom(Room legacyRoom) {
  final projects = <Room>[];
  for (final candidate in legacyRoom.client.rooms) {
    final metadata = agentProjectMetadataForRoom(candidate);
    if (candidate.membership == Membership.join &&
        candidate.isSpace &&
        metadata?.legacyRoomId == legacyRoom.id &&
        metadata?.agentUserId == legacyRoom.directChatMatrixID) {
      projects.add(candidate);
    }
  }
  projects.sort(_compareAgentProjects);
  return projects;
}

int _compareAgentProjects(Room a, Room b) {
  final aCreated = agentProjectMetadataForRoom(a)!.createdAt;
  final bCreated = agentProjectMetadataForRoom(b)!.createdAt;
  final byCreated = aCreated.compareTo(bCreated);
  return byCreated != 0 ? byCreated : a.id.compareTo(b.id);
}

/// Returns only canonical project containers, collapsing concurrent duplicates
/// that point at the same legacy room and agent.
List<Room> canonicalAgentProjects(Iterable<Room> rooms) {
  final groups = <String, List<Room>>{};
  for (final room in rooms) {
    final metadata = agentProjectMetadataForRoom(room);
    if (room.membership != Membership.join ||
        !room.isSpace ||
        metadata == null) {
      continue;
    }
    final key =
        '${metadata.legacyRoomId ?? room.id}\u0000${metadata.agentUserId}';
    groups.putIfAbsent(key, () => []).add(room);
  }
  final canonical = <Room>[];
  for (final group in groups.values) {
    group.sort(_compareAgentProjects);
    canonical.add(group.first);
  }
  canonical.sort(_compareAgentProjects);
  return canonical;
}

Set<String> equivalentAgentProjectIds(Room project, Iterable<Room> rooms) {
  final metadata = agentProjectMetadataForRoom(project);
  if (metadata == null) return {project.id};
  return rooms
      .where((candidate) {
        final candidateMetadata = agentProjectMetadataForRoom(candidate);
        return candidate.membership == Membership.join &&
            candidate.isSpace &&
            candidateMetadata != null &&
            _sameAgentProjectIdentity(
              project,
              metadata,
              candidate,
              candidateMetadata,
            );
      })
      .map((candidate) => candidate.id)
      .toSet();
}

bool _sameAgentProjectIdentity(
  Room a,
  AgentProjectMetadata aMetadata,
  Room b,
  AgentProjectMetadata bMetadata,
) {
  if (aMetadata.agentUserId != bMetadata.agentUserId) return false;
  if (a.id == b.id) return true;
  final aLegacy = aMetadata.legacyRoomId;
  final bLegacy = bMetadata.legacyRoomId;
  return aLegacy != null && bLegacy != null && aLegacy == bLegacy;
}

Room? agentProjectForConversation(Room conversation) {
  final metadata = agentConversationMetadataForRoom(conversation);
  if (metadata == null) return null;
  final project = conversation.client.getRoomById(metadata.projectRoomId);
  if (project != null &&
      project.membership == Membership.join &&
      isAgentProjectRoom(project)) {
    final projectMetadata = agentProjectMetadataForRoom(project);
    if (projectMetadata?.agentUserId == metadata.agentUserId) return project;
  }
  final referencedMetadata = project == null
      ? null
      : agentProjectMetadataForRoom(project);
  if (referencedMetadata == null) return null;
  for (final candidate in canonicalAgentProjects(conversation.client.rooms)) {
    final candidateMetadata = agentProjectMetadataForRoom(candidate);
    if (candidateMetadata != null &&
        _sameAgentProjectIdentity(
          project!,
          referencedMetadata,
          candidate,
          candidateMetadata,
        ) &&
        candidateMetadata.agentUserId == metadata.agentUserId) {
      return candidate;
    }
  }
  return null;
}

/// Creation content suitable for `Client.createRoom(creationContent: ...)`.
Map<String, Object?> buildAgentProjectCreationContent() => const {
  'type': RoomCreationTypes.mSpace,
};

/// State suitable for an agent project room's `initialState` list.
StateEvent buildAgentProjectStateEvent({
  required String agentUserId,
  DateTime? createdAt,
  String? legacyRoomId,
}) {
  final metadata = AgentProjectMetadata(
    agentUserId: _requireMatrixId(agentUserId, '@', 'agentUserId'),
    createdAt: (createdAt ?? DateTime.now()).toUtc(),
    legacyRoomId: legacyRoomId == null
        ? null
        : _requireMatrixId(legacyRoomId, '!', 'legacyRoomId'),
  );
  return StateEvent(
    type: agentProjectStateType,
    stateKey: '',
    content: metadata.toJson(),
  );
}

/// State suitable for a new chat room's `createGroupChat`/`startDirectChat`
/// `initialState` list. The room ID, rather than a Matrix thread root, is the
/// agent session boundary.
StateEvent buildAgentConversationStateEvent({
  required String projectRoomId,
  required String agentUserId,
  DateTime? createdAt,
}) {
  final metadata = AgentConversationMetadata(
    projectRoomId: _requireMatrixId(projectRoomId, '!', 'projectRoomId'),
    agentUserId: _requireMatrixId(agentUserId, '@', 'agentUserId'),
    createdAt: (createdAt ?? DateTime.now()).toUtc(),
  );
  return StateEvent(
    type: agentConversationStateType,
    stateKey: '',
    content: metadata.toJson(),
  );
}

/// Least-privilege room power levels for an agent conversation.
///
/// The bot may send ordinary encrypted timeline events and the single
/// unencrypted model-response state event. Only the human creator may rename,
/// invite, kick, ban, redact, or publish any other state.
Map<String, Object?> buildAgentConversationPowerLevels({
  required String creatorUserId,
  required String agentUserId,
  bool includeCreatorPowerLevel = true,
}) => {
  'users': {
    if (includeCreatorPowerLevel)
      _requireMatrixId(creatorUserId, '@', 'creatorUserId'): 100,
    _requireMatrixId(agentUserId, '@', 'agentUserId'): 50,
  },
  'users_default': 0,
  'events': {'org.mellonchat.model_response': 50},
  'events_default': 0,
  'state_default': 100,
  'invite': 100,
  'kick': 100,
  'ban': 100,
  'redact': 100,
};

/// Chooses a known stable room-version contract for power-level auth rules.
///
/// Room v12 gives creators infinite power and rejects any creator entry in the
/// `users` map. Versions through v11 require the traditional explicit creator
/// level. Room versions are opaque, so unknown versions are never guessed.
AgentConversationRoomVersionContract selectAgentConversationRoomVersion({
  required String? defaultRoomVersion,
  required Set<String> stableRoomVersions,
}) {
  if (stableRoomVersions.contains('12')) {
    return const AgentConversationRoomVersionContract(
      roomVersion: '12',
      includeCreatorPowerLevel: false,
    );
  }
  if (stableRoomVersions.contains('11')) {
    return const AgentConversationRoomVersionContract(
      roomVersion: '11',
      includeCreatorPowerLevel: true,
    );
  }
  final knownHistoricVersions =
      stableRoomVersions
          .map(int.tryParse)
          .whereType<int>()
          .where((version) => version >= 1 && version <= 10)
          .toList()
        ..sort();
  if (knownHistoricVersions.isNotEmpty) {
    return AgentConversationRoomVersionContract(
      roomVersion: knownHistoricVersions.last.toString(),
      includeCreatorPowerLevel: true,
    );
  }
  final knownDefault = int.tryParse(defaultRoomVersion ?? '');
  if (knownDefault != null && knownDefault >= 1 && knownDefault <= 10) {
    return AgentConversationRoomVersionContract(
      roomVersion: knownDefault.toString(),
      includeCreatorPowerLevel: true,
    );
  }
  throw StateError('No known stable Matrix room version is available');
}

final Expando<AgentConversationRoomVersionContract>
_agentConversationRoomVersionContracts = Expando();

Future<AgentConversationRoomVersionContract>
_resolveAgentConversationRoomVersion(Client client) async {
  final cached = _agentConversationRoomVersionContracts[client];
  if (cached != null) return cached;
  try {
    final roomVersions = (await client.getCapabilities()).mRoomVersions;
    if (roomVersions != null) {
      final stableVersions = roomVersions.available.entries
          .where((entry) => entry.value == RoomVersionAvailable.stable)
          .map((entry) => entry.key)
          .toSet();
      final contract = selectAgentConversationRoomVersion(
        defaultRoomVersion: roomVersions.default$,
        stableRoomVersions: stableVersions,
      );
      _agentConversationRoomVersionContracts[client] = contract;
      return contract;
    }
    // A capabilities response without m.room_versions is an explicit legacy
    // server signal. Its default uses the pre-v12 creator contract.
  } on MatrixException catch (error) {
    if (error.error != MatrixError.M_UNRECOGNIZED &&
        error.error != MatrixError.M_NOT_FOUND) {
      rethrow;
    }
  }
  const fallback = AgentConversationRoomVersionContract(
    roomVersion: null,
    includeCreatorPowerLevel: true,
  );
  _agentConversationRoomVersionContracts[client] = fallback;
  return fallback;
}

/// Lazily promotes an existing agent DM into a non-chat Matrix project.
///
/// The legacy room remains untouched and is referenced only for read access to
/// historical threads. New work is always created in independent child rooms.
Future<Room> ensureAgentProjectForLegacyRoom({
  required Room legacyRoom,
  required String projectName,
  Duration roomSyncTimeout = const Duration(seconds: 30),
}) async {
  final existingProjects = agentProjectsForLegacyRoom(legacyRoom);
  if (existingProjects.isNotEmpty) {
    return await reconcileAgentProjectsForLegacyRoom(legacyRoom) ??
        existingProjects.first;
  }

  final agentUserId = legacyRoom.directChatMatrixID;
  if (agentUserId == null) {
    throw StateError('Agent project creation requires an agent DM');
  }
  final client = legacyRoom.client;
  final projectId = await client.createRoom(
    name: projectName.trim().isEmpty ? 'Agent project' : projectName.trim(),
    preset: CreateRoomPreset.privateChat,
    visibility: Visibility.private,
    creationContent: buildAgentProjectCreationContent(),
    powerLevelContentOverride: const {'events_default': 100},
    initialState: [
      buildAgentProjectStateEvent(
        agentUserId: agentUserId,
        legacyRoomId: legacyRoom.id,
      ),
    ],
  );
  late final Room project;
  try {
    project = await waitForAgentProjectRoomInSync(
      client: client,
      roomId: projectId,
      timeout: roomSyncTimeout,
    );
  } catch (error, stackTrace) {
    final cleanupFailures = await _cleanupFailedAgentProject(
      client: client,
      roomId: projectId,
    );
    Error.throwWithStackTrace(
      AgentProjectCreationException(
        causeType: error.runtimeType.toString(),
        cleanupFailureTypes: cleanupFailures,
      ),
      stackTrace,
    );
  }
  return await reconcileAgentProjectsForLegacyRoom(legacyRoom) ?? project;
}

final Map<String, Future<Room?>> _projectReconciliations = {};

/// Merges projects created concurrently by different devices into the stable
/// canonical container. Child rooms are relinked and re-marked before an empty
/// duplicate is left, so no conversation transcript is copied or scanned.
Future<Room?> reconcileAgentProjectsForLegacyRoom(Room legacyRoom) async {
  final projects = agentProjectsForLegacyRoom(legacyRoom);
  if (projects.isEmpty) return null;
  return reconcileAgentProject(projects.first);
}

Future<Room> reconcileAgentProject(Room project) {
  final requestedMetadata = agentProjectMetadataForRoom(project);
  if (requestedMetadata == null) {
    throw StateError('Agent project marker is missing');
  }
  final reconciliationKey = requestedMetadata.legacyRoomId ?? project.id;
  return _projectReconciliations
      .putIfAbsent(reconciliationKey, () async {
        try {
          final roomList = project.client.rooms.toList();
          final equivalentIds = equivalentAgentProjectIds(project, roomList);
          final projects =
              roomList.where((room) => equivalentIds.contains(room.id)).toList()
                ..sort(_compareAgentProjects);
          if (projects.isEmpty) {
            throw StateError('Agent project is not joined');
          }
          final canonical = projects.first;
          final metadata = agentProjectMetadataForRoom(canonical)!;
          final projectIds = projects.map((room) => room.id).toSet();
          final conversations = roomList.where((room) {
            final conversation = agentConversationMetadataForRoom(room);
            return room.membership == Membership.join &&
                conversation?.agentUserId == metadata.agentUserId &&
                projectIds.contains(conversation?.projectRoomId);
          }).toList();

          for (final conversation in conversations) {
            final previous = agentConversationMetadataForRoom(conversation)!;
            if (previous.projectRoomId != canonical.id) {
              await conversation.client.setRoomStateWithKey(
                conversation.id,
                agentConversationStateType,
                '',
                AgentConversationMetadata(
                  projectRoomId: canonical.id,
                  agentUserId: previous.agentUserId,
                  createdAt: previous.createdAt,
                ).toJson(),
              );
            }
            if (!canonical.spaceChildren.any(
              (child) => child.roomId == conversation.id,
            )) {
              await canonical.setSpaceChild(conversation.id);
            }
          }

          await _mergeArchivedProjectKeys(canonical, projectIds);
          for (final duplicate in projects.skip(1)) {
            for (final conversation in conversations) {
              try {
                await duplicate.removeSpaceChild(conversation.id);
              } catch (_) {
                // The canonical marker and edge are already authoritative.
              }
            }
            await duplicate.leave();
          }
          return canonical;
        } finally {
          _projectReconciliations.remove(reconciliationKey);
        }
      })
      .then((room) => room!);
}

Future<void> _mergeArchivedProjectKeys(
  Room canonical,
  Set<String> projectIds,
) async {
  if (projectIds.length <= 1) return;
  final client = canonical.client;
  final userId = client.userID;
  if (userId == null) return;
  final event = client.accountData[archivedAgentConversationsAccountDataType];
  final content = mergeArchivedAgentConversationProjectKeys(
    content: event?.content,
    canonicalProjectId: canonical.id,
    projectIds: projectIds,
    updatedAt: DateTime.now().toUtc(),
  );
  if (content == null) return;

  await client.setAccountData(
    userId,
    archivedAgentConversationsAccountDataType,
    content,
  );
  client.accountData[archivedAgentConversationsAccountDataType] = BasicEvent(
    type: archivedAgentConversationsAccountDataType,
    content: content,
  );
}

Map<String, Object?>? mergeArchivedAgentConversationProjectKeys({
  required Object? content,
  required String canonicalProjectId,
  required Set<String> projectIds,
  required DateTime updatedAt,
}) {
  final nextContent = _stringKeyedMap(content);
  final projects = _stringKeyedMap(nextContent?['projects']);
  if (nextContent == null || projects == null) return null;

  final mergedIds = <String>{};
  var foundProjectData = false;
  for (final projectId in projectIds) {
    final projectData = _stringKeyedMap(projects[projectId]);
    final roomIds = projectData?['room_ids'];
    if (projectData == null || roomIds is! List) continue;
    foundProjectData = true;
    mergedIds.addAll(roomIds.whereType<String>());
  }
  if (!foundProjectData) return null;

  for (final projectId in projectIds) {
    if (projectId != canonicalProjectId) projects.remove(projectId);
  }
  final canonicalData =
      _stringKeyedMap(projects[canonicalProjectId]) ?? <String, Object?>{};
  projects[canonicalProjectId] = {
    ...canonicalData,
    'room_ids': mergedIds.toList()..sort(),
    'updated_at': updatedAt.toUtc().toIso8601String(),
  };
  nextContent['projects'] = projects;
  return nextContent;
}

/// Creates one encrypted Matrix room per user-visible agent conversation.
///
/// The marker is part of room creation, so a failed `m.space.child` write can
/// be repaired without losing the room-to-project or room-to-session mapping.
Future<CreatedAgentConversation> createAgentProjectConversation({
  required Room project,
  String title = defaultAgentConversationTitle,
  Duration agentJoinTimeout = const Duration(seconds: 30),
  Duration roomSyncTimeout = const Duration(seconds: 30),
}) async {
  final projectMetadata = agentProjectMetadataForRoom(project);
  if (!project.isSpace || projectMetadata == null) {
    throw StateError('Independent conversations require an agent project');
  }
  final client = project.client;
  final creatorUserId = client.userID;
  if (creatorUserId == null) {
    throw StateError('Independent conversations require a logged-in creator');
  }
  final roomVersionContract = await _resolveAgentConversationRoomVersion(
    client,
  );
  final roomId = await client.createRoom(
    name: title.trim().isEmpty ? defaultAgentConversationTitle : title.trim(),
    invite: [projectMetadata.agentUserId],
    preset: CreateRoomPreset.privateChat,
    visibility: Visibility.private,
    roomVersion: roomVersionContract.roomVersion,
    powerLevelContentOverride: buildAgentConversationPowerLevels(
      creatorUserId: creatorUserId,
      agentUserId: projectMetadata.agentUserId,
      includeCreatorPowerLevel: roomVersionContract.includeCreatorPowerLevel,
    ),
    initialState: [
      buildAgentConversationStateEvent(
        projectRoomId: project.id,
        agentUserId: projectMetadata.agentUserId,
      ),
      StateEvent(
        type: EventTypes.Encryption,
        content: {'algorithm': Client.supportedGroupEncryptionAlgorithms.first},
      ),
    ],
  );
  var spaceLinkMayExist = false;
  try {
    final conversation = await waitForAgentConversationRoomInSync(
      client: client,
      roomId: roomId,
      timeout: roomSyncTimeout,
    );

    var spaceLinked = true;
    try {
      spaceLinkMayExist = true;
      await project.setSpaceChild(roomId);
    } catch (_) {
      // The creation marker is authoritative recovery data. The reconciler
      // repairs this edge without scanning any parent transcript.
      spaceLinked = false;
    }

    final initialMembership = conversation
        .getState(EventTypes.RoomMember, projectMetadata.agentUserId)
        ?.content['membership'];
    DevLogSink.event('mellon.project_chat.agent_join_wait_start', {
      'project_room_id': project.id,
      'conversation_room_id': conversation.id,
      'agent_user_id': projectMetadata.agentUserId,
      'initial_membership': initialMembership,
      'timeout_ms': agentJoinTimeout.inMilliseconds,
      'room_version': roomVersionContract.roomVersion,
    });
    final agentJoin = await observeAgentConversationMember(
      conversation,
      projectMetadata.agentUserId,
      timeout: agentJoinTimeout,
    );
    DevLogSink.event(
      agentJoin.joined
          ? 'mellon.project_chat.agent_join_observed'
          : 'mellon.project_chat.agent_join_timeout',
      {
        'project_room_id': project.id,
        'conversation_room_id': conversation.id,
        'agent_user_id': projectMetadata.agentUserId,
        'observation_source': agentJoin.source.name,
        'server_attempts': agentJoin.serverAttempts,
        'server_errors': agentJoin.serverErrors,
        'elapsed_ms': agentJoin.elapsedMilliseconds,
        'last_error_type': agentJoin.lastErrorType,
        'last_error_code': agentJoin.lastErrorCode,
        'last_membership': agentJoin.lastMembership,
      },
    );
    if (!agentJoin.joined) {
      throw StateError('Agent did not join the independent conversation');
    }
    final encryptionWatch = Stopwatch()..start();
    var encryptableDeviceCount = 0;
    try {
      if (!conversation.encrypted ||
          !client.encryptionEnabled ||
          client.encryption == null) {
        throw StateError('Independent conversation encryption is unavailable');
      }
      await client.updateUserDeviceKeys(
        additionalUsers: {projectMetadata.agentUserId},
      );
      final encryptableAgentDevices =
          client.userDeviceKeys[projectMetadata.agentUserId]?.deviceKeys.values
              .where((device) => device.isValid && device.encryptToDevice)
              .toList(growable: false) ??
          const <DeviceKeys>[];
      encryptableDeviceCount = encryptableAgentDevices.length;
      if (encryptableDeviceCount == 0) {
        throw StateError('Agent has no encryptable Matrix devices');
      }
      await client.encryption!.keyManager.prepareOutboundGroupSession(
        conversation.id,
      );
      final keyManager = client.encryption!.keyManager;
      final outboundSessionRecord = keyManager.getOutboundGroupSession(
        conversation.id,
      );
      final outboundSession = outboundSessionRecord?.outboundGroupSession;
      if (outboundSession == null) {
        throw StateError('Agent conversation has no outbound group session');
      }
      final inboundSession =
          keyManager.getInboundGroupSession(
            conversation.id,
            outboundSession.sessionId,
          ) ??
          await keyManager.loadInboundGroupSession(
            conversation.id,
            outboundSession.sessionId,
          );
      if (inboundSession == null || !inboundSession.isValid) {
        throw StateError('Agent conversation room-key index is unavailable');
      }
      for (final device in encryptableAgentDevices) {
        final deviceId = device.deviceId;
        final curveKey = device.curve25519Key;
        final registeredBlocked = deviceId == null
            ? null
            : outboundSessionRecord?.devices[projectMetadata
                  .agentUserId]?[deviceId];
        final allowedIndex = curveKey == null
            ? null
            : inboundSession.allowedAtIndex[projectMetadata
                  .agentUserId]?[curveKey];
        if (registeredBlocked != false ||
            allowedIndex == null ||
            allowedIndex > outboundSession.messageIndex) {
          throw StateError('Agent device is not covered by the room key');
        }
      }
      final preparedSessionId = outboundSession.sessionId;
      await shareAgentConversationRoomKey(
        agentDevices: encryptableAgentDevices,
        roomId: conversation.id,
        sessionId: preparedSessionId,
        sessionKey: outboundSession.sessionKey,
        send: client.sendToDeviceEncrypted,
        verifyDelivery: (device, eventType, content) async {
          final deviceId = device.deviceId;
          if (deviceId == null) return false;
          final stored = await client.database.getLastSentMessageUserDeviceKey(
            device.userId,
            deviceId,
          );
          if (stored.isEmpty || stored.first.isEmpty) return false;
          final decoded = jsonDecode(stored.first);
          if (decoded is! Map) return false;
          final storedContent = decoded['content'];
          return decoded['type'] == eventType &&
              storedContent is Map &&
              storedContent['algorithm'] == content['algorithm'] &&
              storedContent['room_id'] == content['room_id'] &&
              storedContent['session_id'] == content['session_id'] &&
              storedContent['session_key'] == content['session_key'];
        },
      );
      final deliveredSessionId = keyManager
          .getOutboundGroupSession(conversation.id)
          ?.outboundGroupSession
          ?.sessionId;
      if (deliveredSessionId != preparedSessionId) {
        throw StateError('Agent conversation room key rotated during delivery');
      }
      DevLogSink.event('mellon.project_chat.encryption_ready', {
        'project_room_id': project.id,
        'conversation_room_id': conversation.id,
        'agent_user_id': projectMetadata.agentUserId,
        'device_count': encryptableDeviceCount,
        'targeted_room_key_delivery': true,
        'elapsed_ms': encryptionWatch.elapsedMilliseconds,
      });
    } catch (error) {
      DevLogSink.event('mellon.project_chat.encryption_error', {
        'project_room_id': project.id,
        'conversation_room_id': conversation.id,
        'agent_user_id': projectMetadata.agentUserId,
        'device_count': encryptableDeviceCount,
        'elapsed_ms': encryptionWatch.elapsedMilliseconds,
        'error_type': error.runtimeType.toString(),
      });
      rethrow;
    }
    return CreatedAgentConversation(
      room: conversation,
      spaceLinked: spaceLinked,
      agentJoined: true,
    );
  } catch (error, stackTrace) {
    final cleanupFailures = await _cleanupFailedAgentConversation(
      project: project,
      roomId: roomId,
      agentUserId: projectMetadata.agentUserId,
      spaceLinkMayExist: spaceLinkMayExist,
    );
    Error.throwWithStackTrace(
      AgentConversationCreationException(
        causeType: error.runtimeType.toString(),
        cleanupFailureTypes: cleanupFailures,
      ),
      stackTrace,
    );
  }
}

Future<List<String>> _cleanupFailedAgentProject({
  required Client client,
  required String roomId,
}) => cleanupCreatedAgentRoom(client: client, roomId: roomId);

Future<List<String>> _cleanupFailedAgentConversation({
  required Room project,
  required String roomId,
  required String agentUserId,
  required bool spaceLinkMayExist,
}) async {
  final failures = <String>[];
  if (spaceLinkMayExist) {
    try {
      await project.removeSpaceChild(roomId);
    } catch (error) {
      if (!_isMissingMatrixResource(error)) {
        failures.add('space:${error.runtimeType}');
      }
    }
  }
  failures.addAll(
    await cleanupCreatedAgentRoom(
      client: project.client,
      roomId: roomId,
      agentUserId: agentUserId,
    ),
  );
  return failures;
}

class _MembershipLookup {
  final String? membership;
  final Object? error;
  final bool roomMissing;

  const _MembershipLookup({
    this.membership,
    this.error,
    this.roomMissing = false,
  });
}

bool _isMissingMatrixResource(Object error) =>
    error is MatrixException &&
    (error.error == MatrixError.M_NOT_FOUND ||
        error.error == MatrixError.M_UNKNOWN);

Future<_MembershipLookup> _lookupRoomMembership(
  Client client,
  String roomId,
  String userId,
) async {
  try {
    final state = await client.getRoomStateWithKey(
      roomId,
      EventTypes.RoomMember,
      userId,
    );
    return _MembershipLookup(membership: state['membership']?.toString());
  } catch (error) {
    return _MembershipLookup(
      error: error,
      roomMissing: _isMissingMatrixResource(error),
    );
  }
}

/// Idempotently removes a just-created room after its creation workflow fails.
///
/// The agent is removed before the creator leaves so a partial cleanup cannot
/// strand a bot in an ownerless encrypted room. Missing rooms are success;
/// permission and transport failures remain visible to the caller.
Future<List<String>> cleanupCreatedAgentRoom({
  required Client client,
  required String roomId,
  String? agentUserId,
}) async {
  final failures = <String>[];
  final ownerUserId = client.userID;
  if (ownerUserId == null) return ['self:logged_out'];

  final own = await _lookupRoomMembership(client, roomId, ownerUserId);
  if (own.roomMissing) {
    try {
      await client.database.forgetRoom(roomId);
    } catch (error) {
      failures.add('local_forget:${error.runtimeType}');
    }
    return failures;
  }
  if (own.error != null || own.membership == null) {
    failures.add(
      own.error == null ? 'self:missing' : 'self:${own.error.runtimeType}',
    );
    return failures;
  }

  if (own.membership == Membership.join.name && agentUserId != null) {
    final agent = await _lookupRoomMembership(client, roomId, agentUserId);
    if (agent.error != null && !agent.roomMissing) {
      failures.add('agent_state:${agent.error.runtimeType}');
      return failures;
    }
    if (agent.membership == Membership.join.name ||
        agent.membership == Membership.invite.name) {
      try {
        await client.kick(roomId, agentUserId);
      } catch (error) {
        if (!_isMissingMatrixResource(error)) {
          failures.add('agent:${error.runtimeType}');
          return failures;
        }
      }
    }
  }

  var mayForget =
      own.membership == Membership.leave.name ||
      own.membership == Membership.ban.name;
  if (own.membership == Membership.join.name ||
      own.membership == Membership.invite.name) {
    try {
      await client.leaveRoom(roomId);
      mayForget = true;
    } catch (error) {
      if (_isMissingMatrixResource(error)) {
        mayForget = true;
      } else {
        failures.add('leave:${error.runtimeType}');
      }
    }
  }

  if (mayForget) {
    try {
      await client.database.forgetRoom(roomId);
      await client.forgetRoom(roomId);
    } catch (error) {
      if (!_isMissingMatrixResource(error)) {
        failures.add('forget:${error.runtimeType}');
      }
    }
  }
  return failures;
}

Future<AgentConversationMemberWaitResult> observeAgentConversationMember(
  Room room,
  String agentUserId, {
  Duration timeout = const Duration(seconds: 30),
  Duration retryDelay = const Duration(milliseconds: 100),
  Duration maximumRetryDelay = const Duration(milliseconds: 500),
  Duration requestTimeout = const Duration(seconds: 2),
  AgentConversationLocalMembershipReader? readLocalMembership,
  AgentConversationServerMembershipReader? readServerMembership,
}) async {
  String? localMembership() =>
      readLocalMembership?.call() ??
      room
          .getState(EventTypes.RoomMember, agentUserId)
          ?.content['membership']
          ?.toString();

  Future<Map<String, Object?>> serverMembership() async {
    if (readServerMembership != null) return readServerMembership();
    return room.client.getRoomStateWithKey(
      room.id,
      EventTypes.RoomMember,
      agentUserId,
    );
  }

  final watch = Stopwatch()..start();
  var serverAttempts = 0;
  var serverErrors = 0;
  String? lastErrorType;
  String? lastErrorCode;
  var lastMembership = localMembership();
  var nextRetryDelay = retryDelay;

  AgentConversationMemberWaitResult result(
    bool joined,
    AgentConversationMemberObservationSource source,
  ) => AgentConversationMemberWaitResult(
    joined: joined,
    source: source,
    serverAttempts: serverAttempts,
    serverErrors: serverErrors,
    elapsedMilliseconds: watch.elapsedMilliseconds,
    lastErrorType: lastErrorType,
    lastErrorCode: lastErrorCode,
    lastMembership: lastMembership,
  );

  while (true) {
    lastMembership = localMembership();
    if (lastMembership == Membership.join.name) {
      return result(true, AgentConversationMemberObservationSource.localState);
    }

    final remaining = timeout - watch.elapsed;
    if (remaining <= Duration.zero) break;
    final boundedRequestTimeout = remaining < requestTimeout
        ? remaining
        : requestTimeout;
    serverAttempts++;
    try {
      final content = await serverMembership().timeout(boundedRequestTimeout);
      final membership = content['membership']?.toString();
      lastMembership = membership;
      if (membership == Membership.join.name) {
        // The sync cache can lag a freshly joined invite. Mirror the
        // authoritative state in memory so the newly opened room immediately
        // renders the same participant state that the server authorized.
        room.setState(
          User(
            agentUserId,
            room: room,
            membership: membership,
            displayName: content['displayname'] is String
                ? content['displayname']! as String
                : null,
            avatarUrl: content['avatar_url'] is String
                ? content['avatar_url']! as String
                : null,
          ),
        );
        return result(
          true,
          AgentConversationMemberObservationSource.serverState,
        );
      }
      if (membership == Membership.leave.name ||
          membership == Membership.ban.name) {
        return result(
          false,
          AgentConversationMemberObservationSource.serverRejected,
        );
      }
    } catch (error) {
      serverErrors++;
      lastErrorType = error.runtimeType.toString();
      lastErrorCode = error is MatrixException ? error.errcode : null;
    }

    lastMembership = localMembership();
    if (lastMembership == Membership.join.name) {
      return result(true, AgentConversationMemberObservationSource.localState);
    }
    final delayRemaining = timeout - watch.elapsed;
    if (delayRemaining <= Duration.zero) break;
    final delay = delayRemaining < nextRetryDelay
        ? delayRemaining
        : nextRetryDelay;
    await Future<void>.delayed(delay);
    if (nextRetryDelay > Duration.zero && nextRetryDelay < maximumRetryDelay) {
      final increased = Duration(
        microseconds: (nextRetryDelay.inMicroseconds * 3) ~/ 2,
      );
      nextRetryDelay = increased > maximumRetryDelay
          ? maximumRetryDelay
          : increased;
    }
  }

  lastMembership = localMembership();
  if (lastMembership == Membership.join.name) {
    return result(true, AgentConversationMemberObservationSource.localState);
  }
  return result(false, AgentConversationMemberObservationSource.timeout);
}

Future<bool> waitForAgentConversationMember(
  Room room,
  String agentUserId, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  final result = await observeAgentConversationMember(
    room,
    agentUserId,
    timeout: timeout,
  );
  return result.joined;
}

Set<String> archivedAgentConversationIdsForProject(Room project) {
  final content = _stringKeyedMap(
    project
        .client
        .accountData[archivedAgentConversationsAccountDataType]
        ?.content,
  );
  final projects = _stringKeyedMap(content?['projects']);
  final projectData = _stringKeyedMap(projects?[project.id]);
  final roomIds = projectData?['room_ids'];
  if (roomIds is! List) return const {};
  return roomIds.whereType<String>().toSet();
}

Future<void> archiveAgentConversation({
  required Room project,
  required String conversationRoomId,
}) async {
  final client = project.client;
  final userId = client.userID;
  if (userId == null) return;
  final content =
      _stringKeyedMap(
        client.accountData[archivedAgentConversationsAccountDataType]?.content,
      ) ??
      <String, Object?>{};
  final projects = _stringKeyedMap(content['projects']) ?? <String, Object?>{};
  final projectData =
      _stringKeyedMap(projects[project.id]) ?? <String, Object?>{};
  final ids = switch (projectData['room_ids']) {
    final List value => value.whereType<String>().toSet(),
    _ => <String>{},
  }..add(conversationRoomId);
  projectData['room_ids'] = ids.toList()..sort();
  projectData['updated_at'] = DateTime.now().toUtc().toIso8601String();
  projects[project.id] = projectData;
  content['projects'] = projects;
  await client.setAccountData(
    userId,
    archivedAgentConversationsAccountDataType,
    content,
  );
  client.accountData[archivedAgentConversationsAccountDataType] = BasicEvent(
    type: archivedAgentConversationsAccountDataType,
    content: content,
  );
}

/// Groups independently synced conversation rooms under [project].
///
/// Canonical `m.space.child` edges authored by the logged-in project owner are
/// emitted first in their Matrix order, even while the agent is not joined.
/// A valid conversation marker pointing back to the project is also accepted
/// as a recovery fallback only while the agent is joined, allowing a later
/// reconciler to repair a failed `setSpaceChild` call. A migrated legacy DM is
/// identified only by the project's explicit `legacy_room_id` marker.
AgentProjectConversationGroup? groupAgentProjectConversations({
  required Room project,
  required Iterable<Room> rooms,
}) {
  final projectMetadata = agentProjectMetadataForRoom(project);
  if (project.membership != Membership.join ||
      !project.isSpace ||
      projectMetadata == null) {
    return null;
  }

  final roomsById = <String, Room>{
    for (final room in rooms)
      if (room.id != project.id && room.membership == Membership.join)
        room.id: room,
  };
  final equivalentProjectIds = equivalentAgentProjectIds(project, rooms);
  final ownerUserId = project.client.userID;
  final childIds = project.spaceChildren
      .map((child) => child.roomId)
      .whereType<String>()
      .where(
        (roomId) =>
            ownerUserId != null &&
            project.getState(EventTypes.SpaceChild, roomId)?.senderId ==
                ownerUserId,
      )
      .toList();
  final childIdSet = childIds.toSet();
  final addedRoomIds = <String>{};
  final conversations = <AgentProjectConversation>[];

  void addRoom(Room room, {required bool isSpaceChild}) {
    if (!addedRoomIds.add(room.id)) return;
    final metadata = agentConversationMetadataForRoom(room);
    final isLegacyRoom = projectMetadata.legacyRoomId == room.id;
    final metadataMatches =
        equivalentProjectIds.contains(metadata?.projectRoomId) &&
        metadata?.agentUserId == projectMetadata.agentUserId;
    final agentIsJoined =
        room
            .getState(EventTypes.RoomMember, projectMetadata.agentUserId)
            ?.content['membership'] ==
        Membership.join.name;
    if (!isLegacyRoom &&
        (!metadataMatches || (!isSpaceChild && !agentIsJoined))) {
      addedRoomIds.remove(room.id);
      return;
    }
    conversations.add(
      AgentProjectConversation(
        room: room,
        metadata: metadataMatches ? metadata : null,
        isSpaceChild: isSpaceChild,
        isMetadataFallback: metadataMatches && !isSpaceChild,
        isLegacyRoom: isLegacyRoom,
      ),
    );
  }

  for (final childId in childIds) {
    final room = roomsById[childId];
    if (room != null) addRoom(room, isSpaceChild: true);
  }

  for (final room in roomsById.values) {
    if (childIdSet.contains(room.id)) continue;
    final metadata = agentConversationMetadataForRoom(room);
    final isMetadataFallback =
        equivalentProjectIds.contains(metadata?.projectRoomId) &&
        metadata?.agentUserId == projectMetadata.agentUserId &&
        room
                .getState(EventTypes.RoomMember, projectMetadata.agentUserId)
                ?.content['membership'] ==
            Membership.join.name;
    final isLegacyFallback = projectMetadata.legacyRoomId == room.id;
    if (isMetadataFallback || isLegacyFallback) {
      addRoom(room, isSpaceChild: false);
    }
  }

  return AgentProjectConversationGroup(
    project: project,
    metadata: projectMetadata,
    conversations: List.unmodifiable(conversations),
  );
}

Map<String, Object?>? _stringKeyedMap(Object? value) {
  if (value is! Map) return null;
  return value.map((key, value) => MapEntry(key.toString(), value));
}

String? _matrixId(Object? value, String sigil) {
  if (value is! String || value.trim() != value || value.isEmpty) return null;
  if (!value.isValidMatrixId || value.sigil != sigil) return null;
  return value;
}

String _requireMatrixId(String value, String sigil, String fieldName) {
  final id = _matrixId(value, sigil);
  if (id == null) {
    throw ArgumentError.value(value, fieldName, 'Invalid Matrix ID');
  }
  return id;
}

DateTime? _utcDateTime(Object? value) {
  if (value is! String || value.trim() != value || value.isEmpty) return null;
  if (!RegExp(r'(?:Z|[+-]\d{2}:\d{2})$').hasMatch(value)) return null;
  final parsed = DateTime.tryParse(value);
  return parsed?.toUtc();
}
