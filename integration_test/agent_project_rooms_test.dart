import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:collection/collection.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/matrix.dart' as matrix show Visibility;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fluffychat/ai_stream/agent_project.dart';
import 'package:fluffychat/ai_stream/agent_subchat.dart';
import 'package:fluffychat/l10n/l10n.dart';
import 'package:fluffychat/main.dart' as app;
import 'package:fluffychat/pages/chat/chat.dart';
import 'package:fluffychat/pages/chat/chat_view.dart';
import 'package:fluffychat/pages/chat_list/chat_list_body.dart';
import 'package:fluffychat/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:fluffychat/widgets/matrix.dart';

import 'extensions/default_flows.dart';
import 'extensions/wait_for.dart';

class _ProjectRoomHistoryRequestRecorder extends http.BaseClient {
  final http.Client inner;
  final String legacyRoomId;
  final String projectRoomId;
  final List<String> forbiddenContainerEndpoints = [];
  final List<String> forwardMessageRoomIds = [];

  _ProjectRoomHistoryRequestRecorder({
    required this.inner,
    required this.legacyRoomId,
    required this.projectRoomId,
  });

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final pathSegments = request.url.pathSegments;
    final roomsIndex = pathSegments.lastIndexOf('rooms');
    final roomId = roomsIndex >= 0 && roomsIndex + 1 < pathSegments.length
        ? pathSegments[roomsIndex + 1]
        : null;
    const historySegments = {
      'messages',
      'context',
      'relations',
      'threads',
      'event',
      'hierarchy',
    };
    final endpoint = pathSegments.lastWhere(
      historySegments.contains,
      orElse: () => '',
    );
    if (endpoint.isNotEmpty &&
        (roomId == legacyRoomId || roomId == projectRoomId)) {
      forbiddenContainerEndpoints.add(
        '${request.method}:${roomId == legacyRoomId ? 'legacy' : 'project'}:'
        '$endpoint',
      );
    }
    if (endpoint == 'messages' && request.url.queryParameters['dir'] == 'f') {
      forwardMessageRoomIds.add(roomId ?? '<missing-room>');
    }
    return inner.send(request);
  }

  @override
  void close() {
    // The Matrix client owns the shared transport; this wrapper is temporary.
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const screenshotPrefix = String.fromEnvironment(
    'SCREENSHOT_PREFIX',
    defaultValue: 'project_rooms',
  );
  const targetAgent = String.fromEnvironment(
    'TARGET_CHAT',
    defaultValue: 'TARS',
  );
  const markerPrefix = String.fromEnvironment(
    'OPENCLAW_PROBE_MARKER',
    defaultValue: 'MELLON_PROJECT_ROOM',
  );
  const configuredUser = String.fromEnvironment('USER1_NAME');
  const configuredPassword = String.fromEnvironment('USER1_PW');
  const configuredHomeserver = String.fromEnvironment(
    'HOMESERVER_URL',
    defaultValue: String.fromEnvironment('HOMESERVER'),
  );

  Finder semanticsIdentifier(String identifier) => find.byWidgetPredicate(
    (widget) =>
        widget is Semantics && widget.properties.identifier == identifier,
    description: 'Semantics identifier "$identifier"',
  );

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({
      'chat.fluffy.show_no_google': false,
    });
  });

  testWidgets('project tasks are independent rooms and sessions', (
    tester,
  ) async {
    final markerA = '${markerPrefix}_A';
    final markerB = '${markerPrefix}_B';
    final projectName =
        '$targetAgent verification ${markerPrefix.toLowerCase()}';
    final createdRooms = <String, Room>{};
    Room? project;
    Room? standaloneProject;
    Room? syntheticLegacyRoom;
    http.Client? originalHttpClient;
    _ProjectRoomHistoryRequestRecorder? historyRequestRecorder;
    var testSucceeded = false;

    String sanitizeFailure(Object error) {
      final detail = error is FlutterError
          ? '${error.toString()} ${error.diagnostics.map((node) => node.toStringDeep()).join(' ')}'
          : error.toString();
      return detail
          .replaceAll(RegExp(r'@[A-Za-z0-9._=+/-]+:[A-Za-z0-9.:-]+'), '<user>')
          .replaceAll(RegExp(r'![A-Za-z0-9._=+/-]+:[A-Za-z0-9.:-]+'), '<room>')
          .replaceAll(RegExp(r'\$[A-Za-z0-9._=+/-]+'), '<event>')
          .replaceAll(RegExp(r'https?://\S+'), '<url>');
    }

    String renderOverflowContext() {
      final renderTree = tester.binding.rootElement?.renderObject
          ?.toStringDeep();
      if (renderTree == null) return 'render tree unavailable';
      final lines = renderTree.split('\n');
      final overflowIndex = lines.indexWhere(
        (line) => line.contains('OVERFLOWING'),
      );
      if (overflowIndex < 0) return 'overflowing render object unavailable';
      final start = (overflowIndex - 8).clamp(0, lines.length);
      final end = (overflowIndex + 14).clamp(start, lines.length);
      return sanitizeFailure(lines.sublist(start, end).join('\n'));
    }

    void assertNoFlutterExceptions(String stage) {
      final failures = <String>[];
      Object? failure;
      while ((failure = tester.takeException()) != null) {
        failures.add('${failure.runtimeType}: ${sanitizeFailure(failure!)}');
      }
      if (failures.isNotEmpty) {
        throw StateError('$stage: ${failures.join(' | ')}');
      }
    }

    void assertNoLegacyHistoryRequests(String stage) {
      final recorder = historyRequestRecorder;
      final requests = recorder?.forbiddenContainerEndpoints ?? const [];
      if (requests.isNotEmpty) {
        throw StateError(
          '$stage: unexpected project/legacy history requests $requests',
        );
      }
      final unexpectedForwardRooms =
          recorder?.forwardMessageRoomIds
              .where((roomId) => !createdRooms.containsKey(roomId))
              .map((_) => '<non-conversation-room>')
              .toList() ??
          const <String>[];
      if (unexpectedForwardRooms.isNotEmpty) {
        throw StateError(
          '$stage: forward pagination escaped the independent conversations '
          '$unexpectedForwardRooms',
        );
      }
    }

    Future<void> dismissDeviceWarning() async {
      const warning = 'One of your devices is not verified';
      final warningText = find.text(warning);
      await tester.pump();
      if (warningText.evaluate().isEmpty) return;

      final snackBar = find.ancestor(
        of: warningText,
        matching: find.byType(SnackBar),
      );
      final close = find
          .descendant(of: snackBar, matching: find.byIcon(Icons.close))
          .hitTestable();
      if (close.evaluate().isNotEmpty) {
        await tester.tap(close.first);
      } else {
        // The Material close icon is not always exposed as hit-testable on
        // mobile integration builds. Clearing this unrelated account-health
        // notice does not bypass the project/chat action under test.
        final chatView = find.byType(ChatView);
        if (chatView.evaluate().isNotEmpty) {
          ScaffoldMessenger.maybeOf(tester.element(chatView))?.clearSnackBars();
        }
      }
      await tester.pumpAndSettle();
      expect(warningText, findsNothing);
    }

    Room? findLegacyAgentRoom(Client client) {
      return client.rooms.firstWhereOrNull(
        (room) =>
            room.membership == Membership.join &&
            !room.isSpace &&
            !isAgentConversationRoom(room) &&
            isLikelyAgentRoom(room) &&
            room.getLocalizedDisplayname().toLowerCase() ==
                targetAgent.toLowerCase(),
      );
    }

    Future<void> waitUntil(
      bool Function() predicate, {
      Duration timeout = const Duration(seconds: 30),
      String reason = 'condition',
    }) async {
      final end = DateTime.now().add(timeout);
      while (!predicate()) {
        if (DateTime.now().isAfter(end)) {
          throw StateError('Timed out waiting for $reason');
        }
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    ChatController? currentChatController() {
      final chatViews = find.byType(ChatView);
      if (chatViews.evaluate().length != 1) return null;
      return tester.widget<ChatView>(chatViews).controller;
    }

    Future<ChatController> createTaskFromSidebar(
      Room legacyRoom,
      Room standaloneProjectRoom,
    ) async {
      project = standaloneProjectRoom;
      final newTask = semanticsIdentifier(
        'mellon.sidebar.project.${standaloneProjectRoom.id}.new_task',
      );
      final roomIdsBeforeCreate = legacyRoom.client.rooms
          .map((room) => room.id)
          .toSet();
      await tester.waitFor(newTask, timeout: const Duration(seconds: 30));
      await tester.ensureVisible(newTask);
      await tester.tap(newTask);
      await tester.pump(const Duration(milliseconds: 200));
      final createTapFailure = tester.takeException();
      if (createTapFailure != null) {
        await binding.takeScreenshot(
          '${screenshotPrefix}_debug_create_chat_tap',
        );
        throw StateError(
          'create_chat_tap: ${createTapFailure.runtimeType}: '
          '${sanitizeFailure(createTapFailure)}\n${renderOverflowContext()}',
        );
      }
      assertNoFlutterExceptions('create_chat_tap');
      await waitUntil(
        () {
          final controller = currentChatController();
          if (controller == null) return false;
          final room = controller.room;
          return !roomIdsBeforeCreate.contains(room.id) &&
              !room.isSpace &&
              room.id != legacyRoom.id &&
              agentConversationMetadataForRoom(room) != null;
        },
        timeout: const Duration(seconds: 75),
        reason: 'navigation to the newly created independent chat',
      );
      assertNoFlutterExceptions('create_chat_open');

      final controller = currentChatController()!;
      final conversation = controller.room;
      final isNewConversationRoom =
          !roomIdsBeforeCreate.contains(conversation.id) &&
          !conversation.isSpace &&
          conversation.id != legacyRoom.id;
      if (isNewConversationRoom) {
        createdRooms[conversation.id] = conversation;
      }
      await dismissDeviceWarning();
      final metadata = agentConversationMetadataForRoom(conversation);
      expect(isNewConversationRoom, isTrue);
      expect(metadata, isNotNull);
      expect(controller.activeThreadId, isNull);
      expect(conversation.id, isNot(legacyRoom.id));
      expect(conversation.encrypted, isTrue);
      expect(metadata!.sessionScope, agentConversationSessionScope);
      expect(metadata.projectRoomId, standaloneProjectRoom.id);
      expect(
        GoRouterState.of(
          tester.element(find.byType(ChatView)),
        ).uri.queryParameters['thread'],
        isNull,
      );

      project ??= conversation.client.getRoomById(metadata.projectRoomId);
      expect(project, isNotNull);
      expect(isAgentProjectRoom(project!), isTrue);
      await waitUntil(
        () => project!.spaceChildren.any(
          (child) => child.roomId == conversation.id,
        ),
        reason: 'project space child link',
      );
      expect(
        conversation
            .getState(EventTypes.RoomMember, metadata.agentUserId)
            ?.content['membership'],
        Membership.join.name,
      );
      expect(
        conversation
            .client
            .userDeviceKeys[metadata.agentUserId]
            ?.deviceKeys
            .values
            .where((device) => device.isValid && device.encryptToDevice),
        isNotEmpty,
      );
      expect(
        conversation.client.encryption?.keyManager
            .getOutboundGroupSession(conversation.id)
            ?.isValid,
        isTrue,
      );
      final cachedPowerLevels = conversation.getState(
        EventTypes.RoomPowerLevels,
      );
      final powerLevelContent = cachedPowerLevels?.content['users'] is Map
          ? cachedPowerLevels!.content
          : await conversation.client.getRoomStateWithKey(
              conversation.id,
              EventTypes.RoomPowerLevels,
              '',
            );
      expect(powerLevelContent['users'], isA<Map>());
      expect((powerLevelContent['users'] as Map)[metadata.agentUserId], 50);
      expect(
        (powerLevelContent['events'] as Map)['org.mellonchat.model_response'],
        50,
      );
      await waitUntil(
        () =>
            conversation
                .getState('org.mellonchat.model_response')
                ?.content['type'] ==
            'model_picker',
        timeout: const Duration(seconds: 30),
        reason: 'agent model catalogue state response',
      );
      await waitUntil(
        () =>
            controller.modelCatalog?.catalog.any(
              (provider) => provider.models.isNotEmpty,
            ) ??
            false,
        timeout: const Duration(seconds: 30),
        reason: 'model catalogue in the independent chat UI',
      );
      return controller;
    }

    Future<Event> sendAndWaitForAgentReply(
      ChatController controller,
      String marker,
    ) async {
      await waitUntil(
        () => !controller.isBotRunning,
        timeout: const Duration(seconds: 30),
        reason: 'idle agent before send',
      );
      await dismissDeviceWarning();
      final composer = find.descendant(
        of: semanticsIdentifier('mellon.chat.composer.input'),
        matching: find.byType(TextField),
      );
      try {
        await tester.waitFor(
          composer.hitTestable(),
          timeout: const Duration(seconds: 10),
        );
      } catch (error) {
        await binding.takeScreenshot(
          '${screenshotPrefix}_debug_composer_blocked',
        );
        final rects = composer
            .evaluate()
            .map(
              (element) => tester.getRect(
                find.byElementPredicate(
                  (candidate) => identical(candidate, element),
                ),
              ),
            )
            .toList(growable: false);
        final barriers = find.byType(ModalBarrier).evaluate().length;
        throw StateError(
          'composer_not_hit_testable: rects=$rects '
          'modal_barriers=$barriers device_warning_visible='
          '${find.text('One of your devices is not verified').evaluate().isNotEmpty} '
          'cause=${sanitizeFailure(error)}',
        );
      }
      await tester.tap(composer.hitTestable());
      await tester.enterText(
        composer,
        'Reply with exactly this token: $marker',
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(controller.sendController.text, contains(marker));
      final send = semanticsIdentifier('mellon.chat.send');
      await tester.waitFor(send);
      await tester.ensureVisible(send);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.waitFor(send.hitTestable());
      await tester.tap(send.hitTestable());
      await tester.pump();
      assertNoFlutterExceptions('send_prompt');

      await waitUntil(
        () => controller.timeline!.events.any(
          (event) =>
              event.senderId == controller.room.client.userID &&
              event.body.contains(marker),
        ),
        reason: 'outbound send acknowledgement',
      );
      expect(controller.sendController.text, isEmpty);
      final ownEvent = controller.timeline!.events.firstWhere(
        (event) =>
            event.senderId == controller.room.client.userID &&
            event.body.contains(marker),
      );
      expect(ownEvent.relationshipType, isNot(RelationshipTypes.thread));
      expect(ownEvent.content['thread_root_event_id'], isNull);

      await waitUntil(
        () =>
            controller.timeline?.events
                .filterByVisibleInGui(threadId: controller.activeThreadId)
                .any(
                  (event) =>
                      event.senderId != controller.room.client.userID &&
                      event.body.trim() == marker,
                ) ??
            false,
        timeout: const Duration(seconds: 180),
        reason: 'agent response',
      );
      final reply = controller.timeline!.events.firstWhere(
        (event) =>
            event.senderId != controller.room.client.userID &&
            event.body.trim() == marker,
      );
      expect(reply.relationshipType, isNot(RelationshipTypes.thread));
      expect(reply.content['thread_root_event_id'], isNull);
      await waitUntil(
        () => !controller.isBotRunning,
        timeout: const Duration(seconds: 180),
        reason: 'terminal agent response',
      );
      expect(find.textContaining(marker), findsWidgets);
      await tester.pump(const Duration(milliseconds: 500));
      return reply;
    }

    Future<void> returnToSidebar() async {
      final back = find.byType(BackButton).hitTestable();
      if (back.evaluate().isNotEmpty) {
        await tester.tap(back.first);
        await tester.pump(const Duration(milliseconds: 300));
      }
      await tester.waitFor(
        find.byType(ChatListViewBody),
        timeout: const Duration(seconds: 30),
      );
    }

    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      await binding.convertFlutterSurfaceToImage();
    }

    try {
      expect(configuredUser, isNotEmpty);
      expect(configuredPassword, isNotEmpty);
      expect(configuredHomeserver, isNotEmpty);
      expect(targetAgent, isNotEmpty);
      expect(markerPrefix, isNot('MELLON_PROJECT_ROOM'));
      app.main();
      await tester.ensureAppStartedHomescreen(
        timeout: const Duration(seconds: 60),
      );
      await tester.waitFor(find.byType(ChatListViewBody));
      final listContext = tester.element(find.byType(ChatListViewBody));
      final client = Matrix.of(listContext).client;
      final configuredUserMatches = configuredUser.startsWith('@')
          ? client.userID.toString() == configuredUser
          : client.userID?.localpart == configuredUser;
      expect(configuredUserMatches, isTrue);
      Room? legacyRoom;
      await waitUntil(
        () {
          if (client.prevBatch == null) return false;
          legacyRoom = findLegacyAgentRoom(client);
          return legacyRoom != null;
        },
        timeout: const Duration(seconds: 90),
        reason: 'initial sync and target agent room',
      );
      final syncedLegacyRoom = legacyRoom!;
      final agentUserId = syncedLegacyRoom.directChatMatrixID;
      expect(agentUserId, isNotNull);
      final syntheticLegacyRoomId = await client.createRoom(
        name: 'Previous chat fixture ${markerPrefix.toLowerCase()}',
        preset: CreateRoomPreset.privateChat,
        visibility: matrix.Visibility.private,
      );
      if (client.getRoomById(syntheticLegacyRoomId) == null) {
        await client.waitForRoomInSync(syntheticLegacyRoomId, join: true);
      }
      syntheticLegacyRoom = client.getRoomById(syntheticLegacyRoomId);
      if (syntheticLegacyRoom == null) {
        throw StateError('Synthetic legacy fixture did not arrive in sync');
      }
      final standaloneProjectId = await client.createRoom(
        name: projectName,
        preset: CreateRoomPreset.privateChat,
        visibility: matrix.Visibility.private,
        creationContent: buildAgentProjectCreationContent(),
        powerLevelContentOverride: const {'events_default': 100},
        initialState: [
          buildAgentProjectStateEvent(
            agentUserId: agentUserId!,
            legacyRoomId: syntheticLegacyRoomId,
          ),
        ],
      );
      standaloneProject =
          client.getRoomById(standaloneProjectId) ??
          Room(id: standaloneProjectId, client: client);
      if (client.getRoomById(standaloneProjectId) == null) {
        await client.waitForRoomInSync(standaloneProjectId, join: true);
      }
      final syncedStandaloneProject = client.getRoomById(standaloneProjectId);
      if (syncedStandaloneProject == null) {
        throw StateError('Standalone agent project did not arrive in sync');
      }
      standaloneProject = syncedStandaloneProject;
      expect(isAgentProjectRoom(syncedStandaloneProject), isTrue);
      expect(
        agentProjectMetadataForRoom(syncedStandaloneProject)?.legacyRoomId,
        syntheticLegacyRoomId,
      );
      expect(
        syncedStandaloneProject.getState(agentProjectStateType)?.content,
        containsPair('legacy_room_id', syntheticLegacyRoomId),
      );
      project = syncedStandaloneProject;
      originalHttpClient = client.httpClient;
      historyRequestRecorder = _ProjectRoomHistoryRequestRecorder(
        inner: originalHttpClient,
        legacyRoomId: syntheticLegacyRoomId,
        projectRoomId: standaloneProjectId,
      );
      client.httpClient = historyRequestRecorder;
      final search = find.descendant(
        of: semanticsIdentifier('mellon.sidebar.search'),
        matching: find.byType(TextField),
      );
      await tester.waitFor(search);
      await tester.enterText(search, projectName);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.waitFor(
        semanticsIdentifier(
          'mellon.sidebar.project.${syncedStandaloneProject.id}',
        ),
      );
      expect(
        semanticsIdentifier(
          'mellon.sidebar.project.${syncedStandaloneProject.id}.load_previous_chats',
        ),
        findsOneWidget,
      );
      final legacyRequestsBefore = AgentProjectRequestDiagnostics.snapshot(
        syntheticLegacyRoomId,
      );
      expect(legacyRequestsBefore.parentTimelineRequests, 0);
      expect(legacyRequestsBefore.threadRootRequests, 0);
      await binding.takeScreenshot('${screenshotPrefix}_01_project_list');
      assertNoFlutterExceptions('project_list_ready');
      assertNoLegacyHistoryRequests('project_list_ready');

      final controllerA = await createTaskFromSidebar(
        syntheticLegacyRoom,
        syncedStandaloneProject,
      );
      final roomA = controllerA.room;
      await sendAndWaitForAgentReply(controllerA, markerA);
      expect(
        controllerA.timeline!.events
            .filterByVisibleInGui(threadId: controllerA.activeThreadId)
            .any((event) => event.body.contains(markerB)),
        isFalse,
      );
      assertNoLegacyHistoryRequests('room_a_reply');
      await binding.takeScreenshot('${screenshotPrefix}_02_room_a_reply');

      await returnToSidebar();
      expect(project, isNotNull);
      final controllerB = await createTaskFromSidebar(
        syntheticLegacyRoom,
        syncedStandaloneProject,
      );
      final roomB = controllerB.room;
      expect(roomB.id, isNot(roomA.id));
      await sendAndWaitForAgentReply(controllerB, markerB);
      expect(
        controllerB.timeline!.events
            .filterByVisibleInGui(threadId: controllerB.activeThreadId)
            .any((event) => event.body.contains(markerA)),
        isFalse,
      );
      assertNoLegacyHistoryRequests('room_b_reply');
      await binding.takeScreenshot('${screenshotPrefix}_03_room_b_reply');

      await returnToSidebar();
      late ChatController reopened;
      for (var attempt = 1; attempt <= 3; attempt++) {
        final roomATile = semanticsIdentifier(
          'mellon.sidebar.conversation.${roomA.id}',
        );
        await tester.waitFor(roomATile, timeout: const Duration(seconds: 30));
        await tester.ensureVisible(roomATile);
        final reopenWatch = Stopwatch()..start();
        await tester.tap(roomATile);
        await waitUntil(
          () => currentChatController()?.room.id == roomA.id,
          timeout: const Duration(seconds: 15),
          reason: 'navigation back to independent room A ($attempt)',
        );
        reopened = currentChatController()!;
        expect(reopened.room.id, roomA.id);
        expect(reopened.activeThreadId, isNull);
        await waitUntil(
          () =>
              (reopened.timeline?.events.any(
                    (event) =>
                        event.senderId == reopened.room.client.userID &&
                        event.body.contains(markerA),
                  ) ??
                  false) &&
              (reopened.timeline?.events.any(
                    (event) =>
                        event.senderId != reopened.room.client.userID &&
                        event.body.trim() == markerA,
                  ) ??
                  false),
          reason: 'room A prompt and exact reply after reopen ($attempt)',
        );
        reopenWatch.stop();
        debugPrint(
          'MELLON_PROJECT_E2E reopen_attempt=$attempt '
          'elapsed_ms=${reopenWatch.elapsedMilliseconds} '
          'legacy_history_requests=0',
        );
        expect(reopenWatch.elapsed, lessThan(const Duration(seconds: 15)));
        expect(
          reopened.timeline!.events
              .filterByVisibleInGui(threadId: reopened.activeThreadId)
              .any((event) => event.body.contains(markerB)),
          isFalse,
        );
        assertNoLegacyHistoryRequests('room_a_reopen_$attempt');
        if (attempt < 3) await returnToSidebar();
      }
      final legacyRequestsAfter = AgentProjectRequestDiagnostics.snapshot(
        syntheticLegacyRoomId,
      );
      expect(
        legacyRequestsAfter.parentTimelineRequests,
        legacyRequestsBefore.parentTimelineRequests,
      );
      expect(
        legacyRequestsAfter.threadRootRequests,
        legacyRequestsBefore.threadRootRequests,
      );

      final craftedRoute = Uri(
        path: '/rooms/${roomA.id}',
        queryParameters: const {'thread': r'$forged-legacy-thread'},
      ).toString();
      tester.element(find.byType(ChatView)).go(craftedRoute);
      await waitUntil(() {
        final chatViews = find.byType(ChatView);
        if (chatViews.evaluate().length != 1) return false;
        final routeState = GoRouterState.of(tester.element(chatViews));
        return currentChatController()?.room.id == roomA.id &&
            currentChatController()?.activeThreadId == null &&
            routeState.uri.queryParameters['thread'] == null;
      }, reason: 'canonical independent-room route after forged thread query');
      final roomScopedController = currentChatController()!;
      expect(roomScopedController.conversationKey, roomA.id);
      final selectableMessage = roomScopedController.timeline!.events
          .firstWhere(
            (event) =>
                event.senderId == roomScopedController.room.client.userID &&
                event.body.contains(markerA),
          );
      roomScopedController.onSelectMessage(selectableMessage);
      await tester.pump();
      expect(
        find.byTooltip(
          L10n.of(tester.element(find.byType(ChatView))).replyInThread,
        ),
        findsNothing,
      );
      roomScopedController.enterThread(selectableMessage.eventId);
      await tester.pump();
      final settledRoomController = currentChatController()!;
      expect(settledRoomController.activeThreadId, isNull);
      expect(settledRoomController.conversationKey, roomA.id);
      expect(
        GoRouterState.of(
          tester.element(find.byType(ChatView)),
        ).uri.queryParameters['thread'],
        isNull,
      );
      if (settledRoomController.selectedEvents.isNotEmpty) {
        settledRoomController.clearSelectedEvents();
      }
      assertNoFlutterExceptions('forged_thread_route');
      assertNoLegacyHistoryRequests('forged_thread_route');
      await binding.takeScreenshot('${screenshotPrefix}_04_room_a_reopened');
      await tester.pump(Duration.zero);
      assertNoLegacyHistoryRequests('final_settled_state');
      testSucceeded = true;
    } finally {
      final cleanupFailures = <String>[];
      final verificationClient = project?.client ?? syntheticLegacyRoom?.client;
      if (verificationClient != null && originalHttpClient != null) {
        verificationClient.httpClient = originalHttpClient;
      }
      for (final conversation in createdRooms.values) {
        final metadata = agentConversationMetadataForRoom(conversation);
        final conversationProject = metadata == null
            ? null
            : conversation.client.getRoomById(metadata.projectRoomId);
        if (conversationProject != null) {
          try {
            await conversationProject.removeSpaceChild(conversation.id);
          } catch (error) {
            cleanupFailures.add('space:${error.runtimeType}');
          }
        }
        try {
          final agentUserId = agentConversationMetadataForRoom(
            conversation,
          )?.agentUserId;
          if (agentUserId != null) {
            final membership = (await conversation.client.getRoomStateWithKey(
              conversation.id,
              EventTypes.RoomMember,
              agentUserId,
            ))['membership'];
            if (membership == Membership.join.name ||
                membership == Membership.invite.name) {
              await conversation.kick(agentUserId);
            }
          }
        } catch (error) {
          cleanupFailures.add('agent:${error.runtimeType}');
        }
        try {
          await conversation.leave();
        } catch (error) {
          cleanupFailures.add('leave:${error.runtimeType}');
        }
        try {
          await conversation.forget();
        } catch (error) {
          cleanupFailures.add('forget:${error.runtimeType}');
        }
      }
      final fixtureProject = standaloneProject;
      if (fixtureProject != null) {
        try {
          await fixtureProject.leave();
        } catch (error) {
          cleanupFailures.add('project_leave:${error.runtimeType}');
        }
        try {
          await fixtureProject.forget();
        } catch (error) {
          cleanupFailures.add('project_forget:${error.runtimeType}');
        }
      }
      final legacyFixture = syntheticLegacyRoom;
      if (legacyFixture != null) {
        try {
          await legacyFixture.leave();
        } catch (error) {
          cleanupFailures.add('legacy_leave:${error.runtimeType}');
        }
        try {
          await legacyFixture.forget();
        } catch (error) {
          cleanupFailures.add('legacy_forget:${error.runtimeType}');
        }
      }
      if (cleanupFailures.isNotEmpty) {
        final summary =
            'Fixture cleanup failed (${cleanupFailures.join(', ')})';
        if (testSucceeded) throw StateError(summary);
        debugPrint('Secondary warning: $summary');
      }
    }
  });
}
