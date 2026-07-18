import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fluffychat/ai_stream/agent_project.dart';
import 'package:fluffychat/config/setting_keys.dart';
import 'package:fluffychat/l10n/l10n.dart';
import 'package:fluffychat/pages/chat/chat.dart';
import 'package:fluffychat/pages/chat_list/agent_project_list_item.dart';
import 'package:fluffychat/widgets/matrix.dart' as app;

import 'utils/test_client.dart';

void main() {
  late Client client;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    client = await prepareTestClient(loggedIn: true);
  });

  test('project builders emit a strict v2 m.space contract', () {
    final createdAt = DateTime.parse('2026-07-17T23:30:00+10:00');
    final state = buildAgentProjectStateEvent(
      agentUserId: '@xavier2:example.invalid',
      legacyRoomId: '!legacy:example.invalid',
      createdAt: createdAt,
    );

    expect(buildAgentProjectCreationContent(), {
      'type': RoomCreationTypes.mSpace,
    });
    expect(state.type, agentProjectStateType);
    expect(state.stateKey, '');
    expect(state.content, {
      'version': 2,
      'kind': 'agent_project',
      'agent_user_id': '@xavier2:example.invalid',
      'created_at': '2026-07-17T13:30:00.000Z',
      'legacy_room_id': '!legacy:example.invalid',
    });
    expect(
      buildAgentProjectStateEvent(
        agentUserId: '@xavier2:example.invalid',
        createdAt: createdAt,
      ).content,
      isNot(contains('legacy_room_id')),
    );
  });

  test('conversation builder emits the canonical room-scoped v1 marker', () {
    final state = buildAgentConversationStateEvent(
      projectRoomId: '!project:example.invalid',
      agentUserId: '@xavier2:example.invalid',
      createdAt: DateTime.utc(2026, 7, 18),
    );

    expect(state.type, agentConversationStateType);
    expect(state.stateKey, '');
    expect(state.content, {
      'version': 1,
      'kind': 'agent_conversation',
      'session_scope': 'room',
      'project_room_id': '!project:example.invalid',
      'agent_user_id': '@xavier2:example.invalid',
      'created_at': '2026-07-18T00:00:00.000Z',
    });
    expect(state.content, isNot(contains('thread_root_event_id')));
  });

  test('project hydration does not accept a non-null state stub', () async {
    final originalRooms = client.rooms.toList();
    final project = Room(
      id: '!hydrating-project:example.invalid',
      client: client,
      membership: Membership.join,
    );
    client.rooms = [...originalRooms, project];
    try {
      var completed = false;
      final hydrated = waitForAgentProjectRoomInSync(
        client: client,
        roomId: project.id,
        timeout: const Duration(seconds: 2),
      ).whenComplete(() => completed = true);

      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse);
      _setState(project, EventTypes.RoomCreate, {
        'type': RoomCreationTypes.mSpace,
      });
      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse);
      final marker = Event(
        originServerTs: DateTime.utc(2026, 7, 18),
        type: agentProjectStateType,
        content: buildAgentProjectStateEvent(
          agentUserId: '@xavier2:example.invalid',
          legacyRoomId: '!legacy:example.invalid',
          createdAt: DateTime.utc(2026, 7, 18),
        ).content,
        room: project,
        eventId: r'$hydrating-project-marker',
        senderId: client.userID!,
        stateKey: '',
      );
      project.setState(marker);

      expect(await hydrated, same(project));
      expect(completed, isTrue);
      expect(project.lastEvent, same(marker));
      expect(project.lastEvent?.type, agentProjectStateType);
    } finally {
      client.rooms = originalRooms;
    }
  });

  test(
    'conversation hydration waits for marker and encryption state',
    () async {
      final originalRooms = client.rooms.toList();
      final conversation = Room(
        id: '!hydrating-conversation:example.invalid',
        client: client,
        membership: Membership.join,
      );
      client.rooms = [...originalRooms, conversation];
      try {
        var completed = false;
        final hydrated = waitForAgentConversationRoomInSync(
          client: client,
          roomId: conversation.id,
          timeout: const Duration(seconds: 2),
        ).whenComplete(() => completed = true);

        _setState(conversation, EventTypes.RoomCreate, const {});
        _setState(
          conversation,
          agentConversationStateType,
          buildAgentConversationStateEvent(
            projectRoomId: '!project:example.invalid',
            agentUserId: '@xavier2:example.invalid',
            createdAt: DateTime.utc(2026, 7, 18),
          ).content,
        );
        await Future<void>.delayed(Duration.zero);
        expect(completed, isFalse);
        _setState(conversation, EventTypes.Encryption, {
          'algorithm': AlgorithmTypes.megolmV1AesSha2,
        });

        expect(await hydrated, same(conversation));
        expect(completed, isTrue);
      } finally {
        client.rooms = originalRooms;
      }
    },
  );

  test('conversation power levels grant only the model response state', () {
    final powerLevels = buildAgentConversationPowerLevels(
      creatorUserId: '@alice:example.invalid',
      agentUserId: '@xavier2:example.invalid',
    );

    expect(powerLevels['users'], {
      '@alice:example.invalid': 100,
      '@xavier2:example.invalid': 50,
    });
    expect(powerLevels['events'], {'org.mellonchat.model_response': 50});
    expect(powerLevels['events_default'], 0);
    expect(powerLevels['state_default'], 100);
    expect(powerLevels['invite'], 100);
    expect(powerLevels['kick'], 100);
  });

  test('encryption readiness awaits a targeted agent room-key send', () async {
    final agentDevice = DeviceKeys.fromJson({
      'user_id': '@xavier2:example.invalid',
      'device_id': 'AGENTDEVICE',
      'algorithms': const [AlgorithmTypes.olmV1Curve25519AesSha2],
      'keys': const {
        'curve25519:AGENTDEVICE': 'curve-key',
        'ed25519:AGENTDEVICE': 'signing-key',
      },
      'signatures': const <String, Object?>{},
    }, client);
    final deliveryGate = Completer<void>();
    var sendStarted = false;
    var returned = false;

    final delivery = shareAgentConversationRoomKey(
      agentDevices: [agentDevice],
      roomId: '!conversation:example.invalid',
      sessionId: 'session-id',
      sessionKey: 'session-key',
      send: (devices, eventType, content) async {
        sendStarted = true;
        expect(devices, [same(agentDevice)]);
        expect(eventType, EventTypes.RoomKey);
        expect(content, {
          'algorithm': AlgorithmTypes.megolmV1AesSha2,
          'room_id': '!conversation:example.invalid',
          'session_id': 'session-id',
          'session_key': 'session-key',
        });
        await deliveryGate.future;
      },
      verifyDelivery: (device, eventType, content) async => true,
    ).whenComplete(() => returned = true);

    await Future<void>.delayed(Duration.zero);
    expect(sendStarted, isTrue);
    expect(returned, isFalse);
    deliveryGate.complete();
    await delivery;
    expect(returned, isTrue);
  });

  test('targeted agent room-key send fails closed without devices', () async {
    var sendCalled = false;
    await expectLater(
      shareAgentConversationRoomKey(
        agentDevices: const [],
        roomId: '!conversation:example.invalid',
        sessionId: 'session-id',
        sessionKey: 'session-key',
        send: (devices, eventType, content) async {
          sendCalled = true;
        },
        verifyDelivery: (device, eventType, content) async => true,
      ),
      throwsStateError,
    );
    expect(sendCalled, isFalse);
  });

  test('targeted room-key sender failures propagate', () async {
    final agentDevice = DeviceKeys.fromJson({
      'user_id': '@xavier2:example.invalid',
      'device_id': 'AGENTDEVICE',
      'algorithms': const [AlgorithmTypes.olmV1Curve25519AesSha2],
      'keys': const {
        'curve25519:AGENTDEVICE': 'curve-key',
        'ed25519:AGENTDEVICE': 'signing-key',
      },
      'signatures': const <String, Object?>{},
    }, client);
    var verifierCalled = false;

    await expectLater(
      shareAgentConversationRoomKey(
        agentDevices: [agentDevice],
        roomId: '!conversation:example.invalid',
        sessionId: 'session-id',
        sessionKey: 'session-key',
        send: (devices, eventType, content) async {
          throw StateError('synthetic send failure');
        },
        verifyDelivery: (device, eventType, content) async {
          verifierCalled = true;
          return true;
        },
      ),
      throwsStateError,
    );
    expect(verifierCalled, isFalse);
  });

  test('unconfirmed targeted room-key delivery fails closed', () async {
    final agentDevice = DeviceKeys.fromJson({
      'user_id': '@xavier2:example.invalid',
      'device_id': 'AGENTDEVICE',
      'algorithms': const [AlgorithmTypes.olmV1Curve25519AesSha2],
      'keys': const {
        'curve25519:AGENTDEVICE': 'curve-key',
        'ed25519:AGENTDEVICE': 'signing-key',
      },
      'signatures': const <String, Object?>{},
    }, client);

    await expectLater(
      shareAgentConversationRoomKey(
        agentDevices: [agentDevice],
        roomId: '!conversation:example.invalid',
        sessionId: 'session-id',
        sessionKey: 'session-key',
        send: (devices, eventType, content) async {},
        verifyDelivery: (device, eventType, content) async => false,
      ),
      throwsStateError,
    );
  });

  test('room v12 power levels omit its infinitely privileged creator', () {
    final powerLevels = buildAgentConversationPowerLevels(
      creatorUserId: '@alice:example.invalid',
      agentUserId: '@xavier2:example.invalid',
      includeCreatorPowerLevel: false,
    );

    expect(powerLevels['users'], {'@xavier2:example.invalid': 50});
  });

  test('selects only known stable room-version power contracts', () {
    final v12 = selectAgentConversationRoomVersion(
      defaultRoomVersion: '12',
      stableRoomVersions: {'11', '12'},
    );
    expect(v12.roomVersion, '12');
    expect(v12.includeCreatorPowerLevel, isFalse);

    final v11 = selectAgentConversationRoomVersion(
      defaultRoomVersion: '11',
      stableRoomVersions: {'11'},
    );
    expect(v11.roomVersion, '11');
    expect(v11.includeCreatorPowerLevel, isTrue);

    final historic = selectAgentConversationRoomVersion(
      defaultRoomVersion: '2',
      stableRoomVersions: {'1', '2', 'com.example.future'},
    );
    expect(historic.roomVersion, '2');
    expect(historic.includeCreatorPowerLevel, isTrue);

    expect(
      () => selectAgentConversationRoomVersion(
        defaultRoomVersion: 'com.example.future',
        stableRoomVersions: {'com.example.future'},
      ),
      throwsStateError,
    );
  });

  test('authoritative membership bypasses a stale invite cache', () async {
    var serverAttempts = 0;
    final result = await observeAgentConversationMember(
      _room(client, '!membership-lag:example.invalid'),
      '@xavier2:example.invalid',
      timeout: const Duration(seconds: 1),
      retryDelay: Duration.zero,
      readLocalMembership: () => Membership.invite.name,
      readServerMembership: () async {
        serverAttempts++;
        return {
          'membership': serverAttempts == 1
              ? Membership.invite.name
              : Membership.join.name,
        };
      },
    );

    expect(result.joined, isTrue);
    expect(result.source, AgentConversationMemberObservationSource.serverState);
    expect(result.serverAttempts, 2);
    expect(result.serverErrors, 0);
  });

  test(
    'membership wait records server errors before local sync wins',
    () async {
      var locallyJoined = false;
      final result = await observeAgentConversationMember(
        _room(client, '!membership-recovery:example.invalid'),
        '@xavier2:example.invalid',
        timeout: const Duration(seconds: 1),
        retryDelay: Duration.zero,
        readLocalMembership: () =>
            locallyJoined ? Membership.join.name : Membership.invite.name,
        readServerMembership: () async {
          locallyJoined = true;
          throw StateError('synthetic transport failure');
        },
      );

      expect(result.joined, isTrue);
      expect(
        result.source,
        AgentConversationMemberObservationSource.localState,
      );
      expect(result.serverAttempts, 1);
      expect(result.serverErrors, 1);
      expect(result.lastErrorType, 'StateError');
    },
  );

  test(
    'membership wait stops when the invited agent rejects the room',
    () async {
      final result = await observeAgentConversationMember(
        _room(client, '!membership-rejected:example.invalid'),
        '@xavier2:example.invalid',
        timeout: const Duration(seconds: 1),
        readLocalMembership: () => Membership.invite.name,
        readServerMembership: () async => {'membership': Membership.leave.name},
      );

      expect(result.joined, isFalse);
      expect(
        result.source,
        AgentConversationMemberObservationSource.serverRejected,
      );
      expect(result.serverAttempts, 1);
      expect(result.lastMembership, Membership.leave.name);
    },
  );

  test(
    'project parsing is strict, ignores safe extras, and requires a space',
    () {
      final project = _room(client, '!project:example.invalid');
      _setState(project, EventTypes.RoomCreate, {
        'type': RoomCreationTypes.mSpace,
      });
      _setState(project, agentProjectStateType, {
        'version': 2,
        'kind': 'agent_project',
        'agent_user_id': '@xavier2:example.invalid',
        'created_at': '2026-07-18T00:00:00Z',
        'legacy_room_id': '!legacy:example.invalid',
        'future_safe_field': true,
      });

      final metadata = agentProjectMetadataForRoom(project);
      expect(isAgentProjectRoom(project), isTrue);
      expect(metadata?.agentUserId, '@xavier2:example.invalid');
      expect(metadata?.legacyRoomId, '!legacy:example.invalid');
      expect(metadata?.createdAt, DateTime.utc(2026, 7, 18));

      final ordinaryRoom = _room(client, '!ordinary:example.invalid');
      _setState(ordinaryRoom, agentProjectStateType, {
        'version': 2,
        'kind': 'agent_project',
        'agent_user_id': '@xavier2:example.invalid',
        'created_at': '2026-07-18T00:00:00Z',
      });
      expect(
        parseAgentProjectMetadata(
          ordinaryRoom.getState(agentProjectStateType)?.content,
        ),
        isNotNull,
      );
      expect(agentProjectMetadataForRoom(ordinaryRoom), isNull);
      expect(isAgentProjectRoom(ordinaryRoom), isFalse);

      for (final invalidContent in <Map<String, Object?>>[
        {
          'version': 1,
          'kind': 'agent_project',
          'agent_user_id': '@xavier2:example.invalid',
          'created_at': '2026-07-18T00:00:00Z',
        },
        {
          'version': 2.0,
          'kind': 'agent_project',
          'agent_user_id': '@xavier2:example.invalid',
          'created_at': '2026-07-18T00:00:00Z',
        },
        {
          'version': 2,
          'kind': 'project',
          'agent_user_id': '@xavier2:example.invalid',
          'created_at': '2026-07-18T00:00:00Z',
        },
        {
          'version': 2,
          'kind': 'agent_project',
          'agent_user_id': 'xavier2',
          'created_at': '2026-07-18T00:00:00Z',
        },
        {
          'version': 2,
          'kind': 'agent_project',
          'agent_user_id': '@xavier2:example.invalid',
          'created_at': '2026-07-18T00:00:00',
        },
        {
          'version': 2,
          'kind': 'agent_project',
          'agent_user_id': '@xavier2:example.invalid',
          'created_at': '2026-07-18T00:00:00Z',
          'legacy_room_id': 'not-a-room',
        },
      ]) {
        expect(parseAgentProjectMetadata(invalidContent), isNull);
      }
    },
  );

  test('conversation parsing fails closed on malformed routing metadata', () {
    final room = _room(client, '!conversation:example.invalid');
    final validContent = <String, Object?>{
      'version': 1,
      'kind': 'agent_conversation',
      'session_scope': 'room',
      'project_room_id': '!project:example.invalid',
      'agent_user_id': '@xavier2:example.invalid',
      'created_at': '2026-07-18T00:00:00Z',
      'future_safe_field': 'ignored',
    };
    _setState(room, EventTypes.RoomCreate, const {});
    _setState(room, agentConversationStateType, validContent);
    _setState(room, EventTypes.Encryption, {
      'algorithm': AlgorithmTypes.megolmV1AesSha2,
    });

    final metadata = agentConversationMetadataForRoom(room);
    expect(isAgentConversationRoom(room), isTrue);
    expect(metadata?.projectRoomId, '!project:example.invalid');
    expect(metadata?.agentUserId, '@xavier2:example.invalid');

    for (final mutation in <String, Object?>{
      'version': 2,
      'kind': 'conversation',
      'session_scope': 'thread',
      'project_room_id': '@not-a-room:example.invalid',
      'agent_user_id': '!not-a-user:example.invalid',
      'created_at': '2026-07-18T00:00:00',
    }.entries) {
      final invalid = {...validContent, mutation.key: mutation.value};
      expect(
        parseAgentConversationMetadata(invalid),
        isNull,
        reason: mutation.key,
      );
    }
  });

  test('joined third-party markers never become trusted projects or chats', () {
    final forgedProject = _projectRoom(
      client,
      id: '!forged-project:example.invalid',
      agentUserId: '@xavier2:example.invalid',
      markerSenderId: '@mallory:example.invalid',
      createdAt: DateTime.utc(2000),
    );
    final foreignCreatorProject = _projectRoom(
      client,
      id: '!foreign-creator-project:example.invalid',
      agentUserId: '@xavier2:example.invalid',
      creatorSenderId: '@mallory:example.invalid',
      createdAt: DateTime.utc(1999),
    );
    final fullyForeignProject = _projectRoom(
      client,
      id: '!fully-foreign-project:example.invalid',
      agentUserId: '@xavier2:example.invalid',
      creatorSenderId: '@mallory:example.invalid',
      markerSenderId: '@mallory:example.invalid',
      createdAt: DateTime.utc(1998),
    );
    final trustedProject = _projectRoom(
      client,
      id: '!trusted-project:example.invalid',
      agentUserId: '@xavier2:example.invalid',
    );
    final forgedConversation = _conversationRoom(
      client,
      id: '!forged-conversation:example.invalid',
      projectRoomId: trustedProject.id,
      agentUserId: '@xavier2:example.invalid',
      markerSenderId: '@mallory:example.invalid',
    );
    final injectedConversation = _conversationRoom(
      client,
      id: '!bot-injection:example.invalid',
      projectRoomId: trustedProject.id,
      agentUserId: '@xavier2:example.invalid',
      creatorSenderId: '@xavier2:example.invalid',
      markerSenderId: '@xavier2:example.invalid',
    );
    _addSpaceChild(trustedProject, forgedConversation.id, order: 'a');

    expect(
      parseAgentProjectMetadata(
        forgedProject.getState(agentProjectStateType)?.content,
      ),
      isNotNull,
    );
    expect(agentProjectMetadataForRoom(forgedProject), isNull);
    expect(isAgentProjectRoom(forgedProject), isFalse);
    expect(agentProjectMetadataForRoom(foreignCreatorProject), isNull);
    expect(agentProjectMetadataForRoom(fullyForeignProject), isNull);
    expect(
      canonicalAgentProjects([
        forgedProject,
        foreignCreatorProject,
        fullyForeignProject,
        trustedProject,
      ]),
      [trustedProject],
    );
    expect(() => reconcileAgentProject(fullyForeignProject), throwsStateError);
    expect(
      parseAgentConversationMetadata(
        forgedConversation.getState(agentConversationStateType)?.content,
      ),
      isNotNull,
    );
    expect(agentConversationMetadataForRoom(forgedConversation), isNull);
    expect(isAgentConversationRoom(forgedConversation), isFalse);
    expect(agentConversationMetadataForRoom(injectedConversation), isNull);
    expect(isAgentConversationRoom(injectedConversation), isFalse);
    expect(
      groupAgentProjectConversations(
        project: trustedProject,
        rooms: [trustedProject, forgedConversation, injectedConversation],
      )?.conversations,
      isEmpty,
    );
  });

  test('trusted conversation markers fail closed without encryption', () {
    final project = _projectRoom(
      client,
      id: '!encrypted-project:example.invalid',
      agentUserId: '@xavier2:example.invalid',
    );
    final conversation = _conversationRoom(
      client,
      id: '!unencrypted-conversation:example.invalid',
      projectRoomId: project.id,
      agentUserId: '@xavier2:example.invalid',
      encrypted: false,
    );

    expect(agentConversationMarkerMetadataForRoom(conversation), isNotNull);
    expect(isAgentConversationEncryptionUnavailable(conversation), isTrue);
    expect(agentConversationMetadataForRoom(conversation), isNull);
    expect(isAgentConversationRoom(conversation), isFalse);
    expect(
      AgentProjectIndex.fromRooms([
        project,
        conversation,
      ]).groupForProject(project)?.conversations,
      isEmpty,
    );
  });

  test('independent chat rooms discard legacy thread route parameters', () {
    final conversation = _conversationRoom(
      client,
      id: '!independent:example.invalid',
      projectRoomId: '!project:example.invalid',
      agentUserId: '@xavier2:example.invalid',
    );
    final ordinary = _room(client, '!ordinary-thread:example.invalid');

    expect(effectiveChatThreadIdForRoom(conversation, r'$forged'), isNull);
    expect(
      effectiveChatThreadIdForRoom(ordinary, r'$legitimate'),
      r'$legitimate',
    );

    final onlyThread = canonicalRoomScopedConversationUri(
      Uri.parse('/rooms/abc?thread=%24forged#message'),
    );
    expect(onlyThread.query, isEmpty);
    expect(onlyThread.fragment, 'message');

    final withOtherParameters = canonicalRoomScopedConversationUri(
      Uri.parse(
        '/rooms/abc?client=one&thread=%24forged&client=two&event=%24event'
        '&body=hello#message',
      ),
    );
    expect(withOtherParameters.queryParametersAll['thread'], isNull);
    expect(withOtherParameters.queryParametersAll['client'], ['one', 'two']);
    expect(withOtherParameters.queryParameters['event'], r'$event');
    expect(withOtherParameters.queryParameters['body'], 'hello');
    expect(withOtherParameters.fragment, 'message');
  });

  test('transient room-version discovery failures are not cached', () async {
    const roomId = '!1234:fakeServer.notExisting';
    final api = FakeMatrixApi.currentApi!;
    final project = _projectRoom(
      client,
      id: '!version-project:example.invalid',
      agentUserId: '@xavier2:example.invalid',
    );
    final createsBefore =
        FakeMatrixApi.calledEndpoints['/client/v3/createRoom']?.length ?? 0;
    api.api['GET']!['/client/v3/capabilities'] = (request) => {
      'errcode': 'M_UNKNOWN',
      'error': 'Synthetic transient failure',
    };

    await expectLater(
      createAgentProjectConversation(project: project),
      throwsA(isA<MatrixException>()),
    );
    expect(
      FakeMatrixApi.calledEndpoints['/client/v3/createRoom']?.length ?? 0,
      createsBefore,
    );

    api.api['GET']!['/client/v3/capabilities'] = (request) => {
      'capabilities': {
        'm.room_versions': {
          'default': '12',
          'available': {'11': 'stable', '12': 'stable'},
        },
      },
    };
    api.api['GET']![_memberEndpoint(roomId, client.userID!)] = (request) => {
      'membership': Membership.join.name,
    };
    api.api['GET']![_memberEndpoint(roomId, '@xavier2:example.invalid')] =
        (request) => {'membership': Membership.invite.name};
    api.api['POST']![_forgetEndpoint(roomId)] = (request) =>
        <String, Object?>{};

    await expectLater(
      createAgentProjectConversation(
        project: project,
        roomSyncTimeout: Duration.zero,
      ),
      throwsA(isA<AgentConversationCreationException>()),
    );
    expect(
      FakeMatrixApi.calledEndpoints['/client/v3/createRoom']!.length -
          createsBefore,
      1,
    );
  });

  test('conversation sync failure cleans up the created room', () async {
    const roomId = '!1234:fakeServer.notExisting';
    final api = FakeMatrixApi.currentApi!;
    api.api['GET']![_memberEndpoint(roomId, client.userID!)] = (request) => {
      'membership': Membership.join.name,
    };
    api.api['GET']![_memberEndpoint(roomId, '@xavier2:example.invalid')] =
        (request) => {'membership': Membership.invite.name};
    api.api['POST']![_forgetEndpoint(roomId)] = (request) =>
        <String, Object?>{};
    final project = _projectRoom(
      client,
      id: '!cleanup-project:example.invalid',
      agentUserId: '@xavier2:example.invalid',
    );

    await expectLater(
      createAgentProjectConversation(
        project: project,
        roomSyncTimeout: Duration.zero,
      ),
      throwsA(isA<AgentConversationCreationException>()),
    );

    expect(
      FakeMatrixApi
          .calledEndpoints['/client/v3/rooms/!1234%3AfakeServer.notExisting/leave'],
      isNotEmpty,
    );
    expect(
      FakeMatrixApi
          .calledEndpoints['/client/v3/rooms/!1234%3AfakeServer.notExisting/forget'],
      isNotEmpty,
    );
    expect(
      FakeMatrixApi.calledEndpoints.keys.any(
        (endpoint) =>
            endpoint.contains('/state/m.space.child/') &&
            endpoint.contains(Uri.encodeComponent(roomId)),
      ),
      isFalse,
    );
  });

  test('project sync failure cleans up the created space', () async {
    const roomId = '!1234:fakeServer.notExisting';
    const agentUserId = '@xavier2:example.invalid';
    final api = FakeMatrixApi.currentApi!;
    api.api['GET']![_memberEndpoint(roomId, client.userID!)] = (request) => {
      'membership': Membership.join.name,
    };
    api.api['POST']![_forgetEndpoint(roomId)] = (request) =>
        <String, Object?>{};
    final legacy = _room(client, '!cleanup-legacy:example.invalid');
    final previousDirect = client.accountData['m.direct'];
    client.accountData['m.direct'] = BasicEvent(
      type: 'm.direct',
      content: {
        agentUserId: [legacy.id],
      },
    );
    try {
      await expectLater(
        ensureAgentProjectForLegacyRoom(
          legacyRoom: legacy,
          projectName: 'Cleanup project',
          roomSyncTimeout: Duration.zero,
        ),
        throwsA(isA<AgentProjectCreationException>()),
      );
    } finally {
      if (previousDirect == null) {
        client.accountData.remove('m.direct');
      } else {
        client.accountData['m.direct'] = previousDirect;
      }
    }

    expect(
      FakeMatrixApi
          .calledEndpoints['/client/v3/rooms/!1234%3AfakeServer.notExisting/leave'],
      isNotEmpty,
    );
    expect(
      FakeMatrixApi
          .calledEndpoints['/client/v3/rooms/!1234%3AfakeServer.notExisting/forget'],
      isNotEmpty,
    );
  });

  test('created-room cleanup is ordered and idempotent', () async {
    const roomId = '!cleanup-idempotent:example.invalid';
    const agentUserId = '@xavier2:example.invalid';
    final api = FakeMatrixApi.currentApi!;
    var ownMembership = Membership.join.name;
    var agentMembership = Membership.invite.name;
    api.api['GET']![_memberEndpoint(roomId, client.userID!)] = (request) => {
      'membership': ownMembership,
    };
    api.api['GET']![_memberEndpoint(roomId, agentUserId)] = (request) => {
      'membership': agentMembership,
    };
    api.api['POST']![_kickEndpoint(roomId)] = (request) {
      agentMembership = Membership.leave.name;
      return <String, Object?>{};
    };
    api.api['POST']![_leaveEndpoint(roomId)] = (request) {
      ownMembership = Membership.leave.name;
      return <String, Object?>{};
    };
    api.api['POST']![_forgetEndpoint(roomId)] = (request) =>
        <String, Object?>{};
    final kickBefore =
        FakeMatrixApi.calledEndpoints[_kickEndpoint(roomId)]?.length ?? 0;
    final leaveBefore =
        FakeMatrixApi.calledEndpoints[_leaveEndpoint(roomId)]?.length ?? 0;
    final forgetBefore =
        FakeMatrixApi.calledEndpoints[_forgetEndpoint(roomId)]?.length ?? 0;

    expect(
      await cleanupCreatedAgentRoom(
        client: client,
        roomId: roomId,
        agentUserId: agentUserId,
      ),
      isEmpty,
    );
    expect(
      await cleanupCreatedAgentRoom(
        client: client,
        roomId: roomId,
        agentUserId: agentUserId,
      ),
      isEmpty,
    );

    expect(
      FakeMatrixApi.calledEndpoints[_kickEndpoint(roomId)]!.length - kickBefore,
      1,
    );
    expect(
      FakeMatrixApi.calledEndpoints[_leaveEndpoint(roomId)]!.length -
          leaveBefore,
      1,
    );
    expect(
      FakeMatrixApi.calledEndpoints[_forgetEndpoint(roomId)]!.length -
          forgetBefore,
      2,
    );
  });

  test(
    'grouping uses canonical space order and metadata recovery fallback',
    () {
      final project = _projectRoom(
        client,
        id: '!project:example.invalid',
        agentUserId: '@xavier2:example.invalid',
        legacyRoomId: '!legacy:example.invalid',
      );
      final first = _conversationRoom(
        client,
        id: '!first:example.invalid',
        projectRoomId: project.id,
        agentUserId: '@xavier2:example.invalid',
      );
      final fallback = _conversationRoom(
        client,
        id: '!fallback:example.invalid',
        projectRoomId: project.id,
        agentUserId: '@xavier2:example.invalid',
      );
      final legacy = _room(client, '!legacy:example.invalid');
      final wrongProject = _conversationRoom(
        client,
        id: '!wrong-project:example.invalid',
        projectRoomId: '!elsewhere:example.invalid',
        agentUserId: '@xavier2:example.invalid',
      );
      final wrongAgent = _conversationRoom(
        client,
        id: '!wrong-agent:example.invalid',
        projectRoomId: project.id,
        agentUserId: '@other:example.invalid',
      );
      final genericChild = _room(client, '!generic:example.invalid');

      _addSpaceChild(project, first.id, order: 'a');
      _addSpaceChild(project, wrongProject.id, order: 'b');
      _addSpaceChild(project, genericChild.id, order: 'c');
      _addSpaceChild(project, legacy.id, order: 'd');

      final group = groupAgentProjectConversations(
        project: project,
        rooms: [
          fallback,
          wrongAgent,
          legacy,
          genericChild,
          wrongProject,
          first,
          project,
        ],
      );

      expect(group, isNotNull);
      expect(group!.conversations.map((entry) => entry.room.id), [
        first.id,
        legacy.id,
        fallback.id,
      ]);
      final canonical = group.conversations[0];
      expect(canonical.isSpaceChild, isTrue);
      expect(canonical.isMetadataFallback, isFalse);
      expect(canonical.needsSpaceChildRepair, isFalse);
      expect(canonical.metadata?.projectRoomId, project.id);

      final legacyEntry = group.conversations[1];
      expect(legacyEntry.isLegacyRoom, isTrue);
      expect(legacyEntry.metadata, isNull);
      expect(legacyEntry.isSpaceChild, isTrue);

      final fallbackEntry = group.conversations[2];
      expect(fallbackEntry.isSpaceChild, isFalse);
      expect(fallbackEntry.isMetadataFallback, isTrue);
      expect(fallbackEntry.needsSpaceChildRepair, isTrue);
    },
  );

  test(
    'owner-linked conversation survives agent leave but fallback does not',
    () {
      final project = _projectRoom(
        client,
        id: '!project:example.invalid',
        agentUserId: '@xavier2:example.invalid',
      );
      final ownerLinked = _conversationRoom(
        client,
        id: '!owner-linked:example.invalid',
        projectRoomId: project.id,
        agentUserId: '@xavier2:example.invalid',
        agentMembership: Membership.leave,
      );
      final unlinked = _conversationRoom(
        client,
        id: '!unlinked:example.invalid',
        projectRoomId: project.id,
        agentUserId: '@xavier2:example.invalid',
        agentMembership: Membership.leave,
      );
      final nonOwnerLinked = _conversationRoom(
        client,
        id: '!non-owner-linked:example.invalid',
        projectRoomId: project.id,
        agentUserId: '@xavier2:example.invalid',
        agentMembership: Membership.leave,
      );
      _addSpaceChild(project, ownerLinked.id, order: 'a');
      _addSpaceChild(
        project,
        nonOwnerLinked.id,
        order: 'b',
        senderId: '@xavier2:example.invalid',
      );

      final group = groupAgentProjectConversations(
        project: project,
        rooms: [project, ownerLinked, unlinked, nonOwnerLinked],
      );

      expect(group?.conversations.map((entry) => entry.room.id), [
        ownerLinked.id,
      ]);
      expect(group?.conversations.single.isSpaceChild, isTrue);
      expect(group?.conversations.single.isMetadataFallback, isFalse);
    },
  );

  test('legacy marker can recover a missing space edge without guessing', () {
    final project = _projectRoom(
      client,
      id: '!project:example.invalid',
      agentUserId: '@xavier2:example.invalid',
      legacyRoomId: '!legacy:example.invalid',
    );
    final legacy = _room(client, '!legacy:example.invalid');

    final group = groupAgentProjectConversations(
      project: project,
      rooms: [legacy],
    );

    expect(group?.conversations, hasLength(1));
    expect(group?.conversations.single.isLegacyRoom, isTrue);
    expect(group?.conversations.single.needsSpaceChildRepair, isFalse);
    expect(group?.conversations.single.isMetadataFallback, isFalse);
  });

  test('concurrent duplicate projects collapse into one canonical group', () {
    final newer = _projectRoom(
      client,
      id: '!newer:example.invalid',
      agentUserId: '@xavier2:example.invalid',
      legacyRoomId: '!legacy:example.invalid',
      createdAt: DateTime.utc(2026, 7, 18, 0, 0, 1),
    );
    final older = _projectRoom(
      client,
      id: '!older:example.invalid',
      agentUserId: '@xavier2:example.invalid',
      legacyRoomId: '!legacy:example.invalid',
      createdAt: DateTime.utc(2026, 7, 18),
    );
    final racedConversation = _conversationRoom(
      client,
      id: '!raced:example.invalid',
      projectRoomId: newer.id,
      agentUserId: '@xavier2:example.invalid',
    );

    expect(canonicalAgentProjects([newer, older]), [older]);
    expect(equivalentAgentProjectIds(older, [newer, older]), {
      newer.id,
      older.id,
    });
    final group = groupAgentProjectConversations(
      project: older,
      rooms: [newer, older, racedConversation],
    );
    expect(group?.conversations.map((entry) => entry.room.id), [
      racedConversation.id,
    ]);
    expect(group?.conversations.single.isMetadataFallback, isTrue);
  });

  test('native projects for the same agent remain independent', () {
    final first = _projectRoom(
      client,
      id: '!native-one:example.invalid',
      agentUserId: '@xavier2:example.invalid',
    );
    final second = _projectRoom(
      client,
      id: '!native-two:example.invalid',
      agentUserId: '@xavier2:example.invalid',
    );
    final secondConversation = _conversationRoom(
      client,
      id: '!native-two-chat:example.invalid',
      projectRoomId: second.id,
      agentUserId: '@xavier2:example.invalid',
    );

    expect(canonicalAgentProjects([first, second]), [first, second]);
    expect(equivalentAgentProjectIds(first, [first, second]), {first.id});
    expect(
      groupAgentProjectConversations(
        project: first,
        rooms: [first, second, secondConversation],
      )?.conversations,
      isEmpty,
    );
  });

  test('an invited self-marked room cannot enter a trusted project', () {
    final project = _projectRoom(
      client,
      id: '!trusted-project:example.invalid',
      agentUserId: '@xavier2:example.invalid',
      legacyRoomId: '!legacy:example.invalid',
    );
    final invited = _conversationRoom(
      client,
      id: '!untrusted-invite:example.invalid',
      projectRoomId: project.id,
      agentUserId: '@xavier2:example.invalid',
      membership: Membership.invite,
    );

    expect(
      groupAgentProjectConversations(
        project: project,
        rooms: [project, invited],
      )?.conversations,
      isEmpty,
    );
  });

  test('legacy request diagnostics count actual compatibility calls', () {
    const legacyRoomId = '!diagnostics:example.invalid';
    final before = AgentProjectRequestDiagnostics.snapshot(legacyRoomId);
    AgentProjectRequestDiagnostics.recordParentTimelineRequest(legacyRoomId);
    AgentProjectRequestDiagnostics.recordThreadRootRequest(legacyRoomId);
    final after = AgentProjectRequestDiagnostics.snapshot(legacyRoomId);
    expect(after.parentTimelineRequests - before.parentTimelineRequests, 1);
    expect(after.threadRootRequests - before.threadRootRequests, 1);
  });

  test(
    'future catch-up coalesces a boundary trigger into one follow-up',
    () async {
      final coordinator = AgentConversationFutureCatchUpCoordinator();
      final requestGate = Completer<void>();
      var canRequestFuture = true;
      var progress = 0;
      var targetPresent = false;
      var requests = 0;
      var reconciliations = 0;

      Future<void> requestFuture() async {
        requests++;
        await requestGate.future;
        progress++;
        canRequestFuture = false;
      }

      final first = coordinator.run(
        scopeIsActive: () => true,
        canRequestFuture: () => canRequestFuture,
        progressMarker: () => progress,
        requestFuture: requestFuture,
        recoverAfterRequestError: (error, stackTrace, attempt) async => false,
        needsFollowUp: () => !targetPresent,
        reconcileBoundary: () async {
          reconciliations++;
          targetPresent = true;
        },
        maxRounds: 10,
      );
      final second = coordinator.coalescePendingTrigger();

      expect(identical(first, second), isTrue);
      expect(coordinator.isRunning, isTrue);
      expect(requests, 1);
      requestGate.complete();

      final result = await first;
      expect(result.fetchRounds, 1);
      expect(result.canRequestFuture, isFalse);
      expect(result.coalescedTrigger, isTrue);
      expect(result.followUpPerformed, isTrue);
      expect(result.pendingAfterFollowUp, isFalse);
      expect(reconciliations, 1);
      expect(targetPresent, isTrue);
      expect(
        result.finishReason,
        AgentConversationFutureCatchUpFinishReason.live,
      );
      expect(coordinator.isRunning, isFalse);
      expect(coordinator.coalescePendingTrigger(), isNull);
    },
  );

  test(
    'future catch-up stops immediately when a round makes no progress',
    () async {
      final coordinator = AgentConversationFutureCatchUpCoordinator();
      var requests = 0;

      final result = await coordinator.run(
        scopeIsActive: () => true,
        canRequestFuture: () => true,
        progressMarker: () => 0,
        requestFuture: () async {
          requests++;
        },
        recoverAfterRequestError: (error, stackTrace, attempt) async => false,
        needsFollowUp: () => false,
        reconcileBoundary: () async {},
        maxRounds: 10,
      );

      expect(requests, 1);
      expect(result.fetchRounds, 1);
      expect(result.canRequestFuture, isTrue);
      expect(result.stalled, isTrue);
      expect(result.progressRounds, 0);
      expect(
        result.finishReason,
        AgentConversationFutureCatchUpFinishReason.noProgress,
      );
    },
  );

  test('future catch-up keeps all pagination inside the round limit', () async {
    final coordinator = AgentConversationFutureCatchUpCoordinator();
    var progress = 0;

    final result = await coordinator.run(
      scopeIsActive: () => true,
      canRequestFuture: () => true,
      progressMarker: () => progress,
      requestFuture: () async {
        progress++;
      },
      recoverAfterRequestError: (error, stackTrace, attempt) async => false,
      needsFollowUp: () => true,
      reconcileBoundary: () async {},
      maxRounds: 3,
    );

    expect(progress, 3);
    expect(result.fetchRounds, 3);
    expect(
      result.finishReason,
      AgentConversationFutureCatchUpFinishReason.roundLimit,
    );
  });

  test(
    'a trigger during follow-up remains pending for reconciliation',
    () async {
      final coordinator = AgentConversationFutureCatchUpCoordinator();
      final reconciliationStarted = Completer<void>();
      final reconciliationGate = Completer<void>();

      final future = coordinator.run(
        scopeIsActive: () => true,
        canRequestFuture: () => false,
        progressMarker: () => 0,
        requestFuture: () async {},
        recoverAfterRequestError: (error, stackTrace, attempt) async => false,
        needsFollowUp: () => true,
        reconcileBoundary: () async {
          reconciliationStarted.complete();
          await reconciliationGate.future;
        },
        maxRounds: 10,
      );

      await reconciliationStarted.future;
      expect(coordinator.coalescePendingTrigger(), same(future));
      reconciliationGate.complete();
      final result = await future;

      expect(result.followUpPerformed, isTrue);
      expect(result.pendingAfterFollowUp, isTrue);
      expect(coordinator.coalescePendingTrigger(), isNull);
    },
  );

  test(
    'future catch-up stops when its independent-room scope changes',
    () async {
      final coordinator = AgentConversationFutureCatchUpCoordinator();
      var scopeIsActive = true;
      var progress = 0;

      final result = await coordinator.run(
        scopeIsActive: () => scopeIsActive,
        canRequestFuture: () => true,
        progressMarker: () => progress,
        requestFuture: () async {
          progress++;
          scopeIsActive = false;
        },
        recoverAfterRequestError: (error, stackTrace, attempt) async => false,
        needsFollowUp: () => false,
        reconcileBoundary: () async {},
        maxRounds: 10,
      );

      expect(result.fetchRounds, 1);
      expect(result.scopeStayedActive, isFalse);
      expect(
        result.finishReason,
        AgentConversationFutureCatchUpFinishReason.scopeChanged,
      );
    },
  );

  test(
    'future catch-up retries after a successful timeline recovery',
    () async {
      final coordinator = AgentConversationFutureCatchUpCoordinator();
      var canRequestFuture = true;
      var timelineGeneration = 0;
      var requests = 0;
      var recoveries = 0;

      final result = await coordinator.run(
        scopeIsActive: () => true,
        canRequestFuture: () => canRequestFuture,
        progressMarker: () => timelineGeneration,
        requestFuture: () async {
          requests++;
          if (requests == 1) throw StateError('synthetic request failure');
          canRequestFuture = false;
        },
        recoverAfterRequestError: (error, stackTrace, attempt) async {
          recoveries++;
          timelineGeneration++;
          return true;
        },
        needsFollowUp: () => false,
        reconcileBoundary: () async {},
        maxRounds: 10,
      );

      expect(requests, 2);
      expect(recoveries, 1);
      expect(result.requestAttempts, 2);
      expect(result.recoveryAttempts, 1);
      expect(result.progressRounds, 1);
      expect(
        result.finishReason,
        AgentConversationFutureCatchUpFinishReason.live,
      );
    },
  );

  test(
    'future catch-up clears single-flight state after failed recovery',
    () async {
      final coordinator = AgentConversationFutureCatchUpCoordinator();

      await expectLater(
        coordinator.run(
          scopeIsActive: () => true,
          canRequestFuture: () => true,
          progressMarker: () => 0,
          requestFuture: () => Future<void>.error(StateError('test failure')),
          recoverAfterRequestError: (error, stackTrace, attempt) async => false,
          needsFollowUp: () => false,
          reconcileBoundary: () async {},
          maxRounds: 1,
        ),
        throwsStateError,
      );
      await Future<void>.delayed(Duration.zero);
      expect(coordinator.isRunning, isFalse);

      final recovered = await coordinator.run(
        scopeIsActive: () => true,
        canRequestFuture: () => false,
        progressMarker: () => 0,
        requestFuture: () async {},
        recoverAfterRequestError: (error, stackTrace, attempt) async => false,
        needsFollowUp: () => false,
        reconcileBoundary: () async {},
        maxRounds: 1,
      );
      expect(
        recovered.finishReason,
        AgentConversationFutureCatchUpFinishReason.alreadyLive,
      );
    },
  );

  test('fresh room timeline recovers Matrix requestFuture poison', () async {
    final room = Room(
      id: '!future-poison:example.invalid',
      client: client,
      roomAccountData: const {},
    );
    final poisoned = Timeline(
      room: room,
      chunk: TimelineChunk(
        events: const [],
        nextBatch: 'synthetic-future-token',
      ),
    );
    var activeTimeline = poisoned;
    final coordinator = AgentConversationFutureCatchUpCoordinator();

    final result = await coordinator.run(
      scopeIsActive: () => true,
      canRequestFuture: () => activeTimeline.canRequestFuture,
      progressMarker: () => (
        timeline: identityHashCode(activeTimeline),
        events: activeTimeline.events.length,
        nextBatch: activeTimeline.chunk.nextBatch,
      ),
      requestFuture: () => activeTimeline.requestFuture(historyCount: 10),
      recoverAfterRequestError: (error, stackTrace, attempt) async {
        expect(poisoned.isRequestingFuture, isTrue);
        final replacement = await room.getTimeline();
        activeTimeline = replacement;
        poisoned.cancelSubscriptions();
        return true;
      },
      needsFollowUp: () => false,
      reconcileBoundary: () async {},
      maxRounds: 10,
    );

    expect(poisoned.isRequestingFuture, isTrue);
    expect(activeTimeline, isNot(same(poisoned)));
    expect(activeTimeline.isRequestingFuture, isFalse);
    expect(activeTimeline.canRequestFuture, isFalse);
    expect(result.requestAttempts, 2);
    expect(result.recoveryAttempts, 1);
    expect(
      result.finishReason,
      AgentConversationFutureCatchUpFinishReason.live,
    );
    activeTimeline.cancelSubscriptions();
  });

  test(
    'fragmented Matrix timeline reports then drops a new sync event',
    () async {
      final room = Room(
        id: '!fragmented-future:example.invalid',
        client: client,
        roomAccountData: const {},
      );
      final incoming = Event.fromJson({
        'type': EventTypes.Message,
        'content': {
          'body': 'synthetic boundary event',
          'msgtype': MessageTypes.Text,
        },
        'event_id': r'$fragmented-boundary',
        'sender': '@agent:example.invalid',
        'origin_server_ts': 1000,
      }, room);
      var callbackCount = 0;
      String? boundaryObservedByCallback;
      final fragmented = Timeline(
        room: room,
        chunk: TimelineChunk(
          events: const [],
          nextBatch: 'synthetic-future-token',
        ),
        onNewEvent: () {
          callbackCount++;
          boundaryObservedByCallback = room.lastEvent?.eventId;
        },
      );

      // Client.handleSync updates Room.lastEvent before publishing the SDK's
      // onTimelineEvent callback. Reproduce that ordering without involving a
      // server: the real Timeline listener must report the callback and then
      // reject insertion while its cursor is fragmented.
      room.lastEvent = incoming;
      client.onTimelineEvent.add(incoming);
      await Future<void>.delayed(Duration.zero);

      expect(callbackCount, 1);
      expect(boundaryObservedByCallback, incoming.eventId);
      expect(room.lastEvent?.eventId, incoming.eventId);
      expect(fragmented.canRequestFuture, isTrue);
      expect(
        fragmented.events.any((event) => event.eventId == incoming.eventId),
        isFalse,
      );
      fragmented.cancelSubscriptions();
    },
  );

  test('duplicate archive keys merge without dropping future fields', () {
    final merged = mergeArchivedAgentConversationProjectKeys(
      content: {
        'version': 1,
        'projects': {
          '!canonical:example.invalid': {
            'room_ids': ['!one:example.invalid'],
            'future_field': true,
          },
          '!duplicate:example.invalid': {
            'room_ids': ['!two:example.invalid'],
          },
        },
      },
      canonicalProjectId: '!canonical:example.invalid',
      projectIds: {'!canonical:example.invalid', '!duplicate:example.invalid'},
      updatedAt: DateTime.utc(2026, 7, 18),
    );

    expect(merged?['version'], 1);
    final projects = merged?['projects'] as Map;
    expect(projects, isNot(contains('!duplicate:example.invalid')));
    expect(projects['!canonical:example.invalid'], {
      'room_ids': ['!one:example.invalid', '!two:example.invalid'],
      'future_field': true,
      'updated_at': '2026-07-18T00:00:00.000Z',
    });
  });

  test('invalid project classification produces no grouping', () {
    final room = _room(client, '!not-project:example.invalid');
    expect(
      groupAgentProjectConversations(project: room, rooms: const []),
      isNull,
    );
  });

  test('project index performs bounded passes and preserves every group', () {
    const projectCount = 40;
    const conversationsPerProject = 5;
    const linkedConversationsPerProject = 3;
    final rooms = <Room>[];
    final projects = <Room>[];
    for (var projectIndex = 0; projectIndex < projectCount; projectIndex++) {
      final project = _projectRoom(
        client,
        id: '!scale-project-$projectIndex:example.invalid',
        agentUserId: '@xavier2:example.invalid',
        createdAt: DateTime.utc(
          2026,
          7,
          18,
        ).add(Duration(seconds: projectIndex)),
      );
      projects.add(project);
      rooms.add(project);
      for (
        var conversationIndex = 0;
        conversationIndex < conversationsPerProject;
        conversationIndex++
      ) {
        final conversation = _conversationRoom(
          client,
          id: '!scale-chat-$projectIndex-$conversationIndex:example.invalid',
          projectRoomId: project.id,
          agentUserId: '@xavier2:example.invalid',
        );
        rooms.add(conversation);
        if (conversationIndex < linkedConversationsPerProject) {
          _addSpaceChild(
            project,
            conversation.id,
            order: conversationIndex.toString().padLeft(2, '0'),
          );
        }
      }
    }

    final index = AgentProjectIndex.fromRooms(rooms);

    expect(index.projects, projects);
    expect(index.projectRoomIds, hasLength(projectCount));
    expect(
      index.groupedRoomIds,
      hasLength(projectCount * conversationsPerProject),
    );
    for (final project in projects) {
      expect(
        index.groupForProject(project)?.conversations,
        hasLength(conversationsPerProject),
      );
    }
    expect(index.stats.roomClassificationVisits, rooms.length);
    expect(index.stats.fallbackRoutingVisits, rooms.length);
    expect(
      index.stats.spaceChildVisits,
      projectCount * linkedConversationsPerProject,
    );
    expect(
      index.stats.workUnits,
      rooms.length * 2 + projectCount * linkedConversationsPerProject,
    );
  });

  test('rebuilding a repairable project index is pure', () {
    final project = _projectRoom(
      client,
      id: '!pure-rebuild-project:example.invalid',
      agentUserId: '@xavier2:example.invalid',
    );
    final fallback = _conversationRoom(
      client,
      id: '!pure-rebuild-chat:example.invalid',
      projectRoomId: project.id,
      agentUserId: '@xavier2:example.invalid',
    );
    int reconciliationMutationCount() => FakeMatrixApi.calledEndpoints.entries
        .where(
          (entry) =>
              entry.key.contains('/state/m.space.child/') ||
              entry.key.endsWith('/leave'),
        )
        .fold(0, (total, entry) => total + entry.value.length);
    final before = reconciliationMutationCount();

    String? fingerprint;
    for (var rebuild = 0; rebuild < 100; rebuild++) {
      final index = AgentProjectIndex.fromRooms([project, fallback]);
      fingerprint ??= index.reconciliationFingerprint;
      expect(index.reconciliationFingerprint, fingerprint);
      expect(index.projectsNeedingReconciliation, [project]);
    }

    expect(reconciliationMutationCount(), before);
  });

  testWidgets('explicit legacy room remains visible as Previous chat', (
    tester,
  ) async {
    final project = _projectRoom(
      client,
      id: '!previous-chat-project:example.invalid',
      agentUserId: '@xavier2:example.invalid',
      legacyRoomId: '!previous-chat-room:example.invalid',
    );
    final legacyRoom = _room(client, '!previous-chat-room:example.invalid');
    _setState(project, EventTypes.RoomName, {'name': 'Project'});
    _setState(legacyRoom, EventTypes.RoomName, {'name': 'Old agent room'});
    final group = AgentProjectIndex.fromRooms([
      project,
      legacyRoom,
    ]).groupForProject(project)!;
    expect(group.conversations.map((conversation) => conversation.room.id), [
      legacyRoom.id,
    ]);
    Room? openedLegacyRoom;
    var legacyThreadTapCount = 0;
    final store = await SharedPreferences.getInstance();

    await tester.pumpWidget(
      app.Matrix(
        clients: [client],
        store: store,
        child: MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(
            body: AgentProjectListItem(
              group: group,
              onCreateNew: () {},
              onConversationTap: (_) {},
              onLegacyRoomTap: (room) => openedLegacyRoom = room,
              onLegacyThreadTap: (_, _) => legacyThreadTapCount++,
              onArchiveConversation: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Previous chat'), findsOneWidget);
    await tester.tap(find.text('Previous chat'));
    await tester.pump();
    expect(openedLegacyRoom, same(legacyRoom));
    expect(legacyThreadTapCount, 0);
  });

  testWidgets('conversation menu has separate stable semantics', (
    tester,
  ) async {
    final project = _projectRoom(
      client,
      id: '!menu-project:example.invalid',
      agentUserId: '@xavier2:example.invalid',
    );
    final conversation = _conversationRoom(
      client,
      id: '!menu-chat:example.invalid',
      projectRoomId: project.id,
      agentUserId: '@xavier2:example.invalid',
    );
    _setState(project, EventTypes.RoomName, {'name': 'Project'});
    _setState(conversation, EventTypes.RoomName, {'name': 'Independent chat'});
    _addSpaceChild(project, conversation.id, order: '01');
    final group = AgentProjectIndex.fromRooms([
      project,
      conversation,
    ]).groupForProject(project)!;
    final store = await SharedPreferences.getInstance();
    final semantics = tester.ensureSemantics();
    var conversationTapCount = 0;

    await tester.pumpWidget(
      app.Matrix(
        clients: [client],
        store: store,
        child: MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(
            body: AgentProjectListItem(
              group: group,
              onCreateNew: () {},
              onConversationTap: (_) => conversationTapCount++,
              onLegacyRoomTap: (_) {},
              onLegacyThreadTap: (_, _) {},
              onArchiveConversation: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final identifier = 'mellon.sidebar.conversation.${conversation.id}.options';
    final options = find.byWidgetPredicate(
      (widget) =>
          widget is Semantics && widget.properties.identifier == identifier,
      description: 'Semantics identifier "$identifier"',
    );
    expect(options, findsOneWidget);
    expect(tester.getSemantics(options).identifier, identifier);
    expect(find.byTooltip('Chat options'), findsOneWidget);

    await tester.tap(find.byTooltip('Chat options'));
    await tester.pumpAndSettle();
    expect(find.text('Archive'), findsOneWidget);
    expect(conversationTapCount, 0);

    semantics.dispose();
  });

  test('builders reject invalid Matrix identifiers', () {
    expect(
      () => buildAgentProjectStateEvent(agentUserId: 'xavier2'),
      throwsArgumentError,
    );
    expect(
      () => buildAgentConversationStateEvent(
        projectRoomId: '@project:example.invalid',
        agentUserId: '@xavier2:example.invalid',
      ),
      throwsArgumentError,
    );
  });
}

Room _room(Client client, String id) => Room(id: id, client: client);

Room _projectRoom(
  Client client, {
  required String id,
  required String agentUserId,
  String? legacyRoomId,
  DateTime? createdAt,
  String? markerSenderId,
  String? creatorSenderId,
}) {
  final room = _room(client, id);
  _setState(room, EventTypes.RoomCreate, {
    'type': RoomCreationTypes.mSpace,
  }, senderId: creatorSenderId ?? client.userID!);
  _setState(
    room,
    agentProjectStateType,
    buildAgentProjectStateEvent(
      agentUserId: agentUserId,
      legacyRoomId: legacyRoomId,
      createdAt: createdAt ?? DateTime.utc(2026, 7, 18),
    ).content,
    senderId: markerSenderId ?? client.userID!,
  );
  return room;
}

Room _conversationRoom(
  Client client, {
  required String id,
  required String projectRoomId,
  required String agentUserId,
  Membership membership = Membership.join,
  Membership agentMembership = Membership.join,
  bool encrypted = true,
  String? markerSenderId,
  String? creatorSenderId,
}) {
  final room = Room(id: id, client: client, membership: membership);
  _setState(
    room,
    EventTypes.RoomCreate,
    const {},
    senderId: creatorSenderId ?? client.userID!,
  );
  _setState(
    room,
    agentConversationStateType,
    buildAgentConversationStateEvent(
      projectRoomId: projectRoomId,
      agentUserId: agentUserId,
      createdAt: DateTime.utc(2026, 7, 18),
    ).content,
    senderId: markerSenderId ?? client.userID!,
  );
  if (encrypted) {
    _setState(room, EventTypes.Encryption, {
      'algorithm': AlgorithmTypes.megolmV1AesSha2,
    });
  }
  _setState(room, EventTypes.RoomMember, {
    'membership': agentMembership.name,
  }, stateKey: agentUserId);
  return room;
}

void _addSpaceChild(
  Room project,
  String roomId, {
  required String order,
  String? senderId,
}) {
  _setState(
    project,
    EventTypes.SpaceChild,
    {
      'via': ['example.invalid'],
      'order': order,
    },
    stateKey: roomId,
    senderId: senderId ?? project.client.userID!,
  );
}

void _setState(
  Room room,
  String type,
  Map<String, Object?> content, {
  String stateKey = '',
  String? senderId,
}) {
  room.setState(
    StrippedStateEvent(
      type: type,
      content: content,
      senderId: senderId ?? room.client.userID!,
      stateKey: stateKey,
    ),
  );
}

String _memberEndpoint(String roomId, String userId) =>
    '/client/v3/rooms/${Uri.encodeComponent(roomId)}/state/'
    'm.room.member/${Uri.encodeComponent(userId)}';

String _kickEndpoint(String roomId) =>
    '/client/v3/rooms/${Uri.encodeComponent(roomId)}/kick';

String _leaveEndpoint(String roomId) =>
    '/client/v3/rooms/${Uri.encodeComponent(roomId)}/leave';

String _forgetEndpoint(String roomId) =>
    '/client/v3/rooms/${Uri.encodeComponent(roomId)}/forget';
