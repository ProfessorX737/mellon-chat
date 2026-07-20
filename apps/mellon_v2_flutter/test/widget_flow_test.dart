import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mellon_v2_flutter/src/api/control_plane_client.dart';
import 'package:mellon_v2_flutter/src/api/fake_api_transport.dart';
import 'package:mellon_v2_flutter/src/app.dart';
import 'package:mellon_v2_flutter/src/security/auth_attempt_store_memory.dart'
    as memory_auth;
import 'package:mellon_v2_flutter/src/security/token_store_memory.dart';
import 'package:mellon_v2_flutter/src/state/app_controller.dart';

void main() {
  Future<(AppController, FakeApiTransport)> pumpApp(
    WidgetTester tester, {
    String initialLocation = '/projects/project-orbit/chats/thread-release',
    bool autoComplete = false,
  }) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final transport = FakeApiTransport(autoCompleteTurns: autoComplete);
    final controller = AppController(
      client: ControlPlaneClient(
        transport: transport,
        baseUri: Uri.parse('https://control.test'),
        tokenStore: PlatformTokenStore(),
        authAttemptStore: memory_auth.PlatformAuthAttemptStore(),
      ),
      syntheticAuthEnabled: true,
      pollInterval: const Duration(days: 1),
    );
    await controller.initialize();
    await controller.signInSynthetic();
    await tester.pumpWidget(
      MellonApp(controller: controller, initialLocation: initialLocation),
    );
    await tester.pumpAndSettle();
    return (controller, transport);
  }

  testWidgets('OAuth callback errors are terminal and never reflect details', (
    tester,
  ) async {
    final transport = FakeApiTransport();
    final authStore = memory_auth.PlatformAuthAttemptStore();
    final client = ControlPlaneClient(
      transport: transport,
      baseUri: Uri.parse('https://control.test'),
      tokenStore: PlatformTokenStore(),
      authAttemptStore: authStore,
    );
    final attempt = await client.beginAuthorization(
      clientId: 'mellon-v2-test',
      redirectUri: Uri.parse('mellon-v2://auth/callback'),
    );
    final controller = AppController(
      client: client,
      syntheticAuthEnabled: true,
      pollInterval: const Duration(days: 1),
    );

    await tester.pumpWidget(
      MellonApp(
        controller: controller,
        initialLocation:
            '/auth/callback?error=access_denied&error_description=private-detail&state=${attempt.state}',
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text('Sign in was cancelled or denied. Please try again.'),
      findsOneWidget,
    );
    expect(find.textContaining('private-detail'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(await authStore.read(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('OAuth error callback with wrong state preserves the attempt', (
    tester,
  ) async {
    final transport = FakeApiTransport();
    final authStore = memory_auth.PlatformAuthAttemptStore();
    final client = ControlPlaneClient(
      transport: transport,
      baseUri: Uri.parse('https://control.test'),
      tokenStore: PlatformTokenStore(),
      authAttemptStore: authStore,
    );
    final attempt = await client.beginAuthorization(
      clientId: 'mellon-v2-test',
      redirectUri: Uri.parse('mellon-v2://auth/callback'),
    );
    final controller = AppController(
      client: client,
      syntheticAuthEnabled: true,
      pollInterval: const Duration(days: 1),
    );

    await tester.pumpWidget(
      MellonApp(
        controller: controller,
        initialLocation:
            '/auth/callback?error=access_denied&error_description=private-detail&state=wrong-state',
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text('The authorization response could not be verified.'),
      findsOneWidget,
    );
    expect(find.textContaining('private-detail'), findsNothing);
    expect((await authStore.read())?.state, attempt.state);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('failed OAuth token exchange stops the callback spinner', (
    tester,
  ) async {
    final transport = FakeApiTransport();
    final authStore = memory_auth.PlatformAuthAttemptStore();
    final client = ControlPlaneClient(
      transport: transport,
      baseUri: Uri.parse('https://control.test'),
      tokenStore: PlatformTokenStore(),
      authAttemptStore: authStore,
    );
    final attempt = await client.beginAuthorization(
      clientId: 'mellon-v2-test',
      redirectUri: Uri.parse('mellon-v2://auth/callback'),
    );
    final controller = AppController(
      client: client,
      syntheticAuthEnabled: true,
      pollInterval: const Duration(days: 1),
    );

    await tester.pumpWidget(
      MellonApp(
        controller: controller,
        initialLocation:
            '/auth/callback?code=invalid-code&state=${attempt.state}',
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text('The authorization response could not be verified.'),
      findsOneWidget,
    );
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(await authStore.read(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'path-routed chats remain visually and authoritatively independent',
    (tester) async {
      final (controller, transport) = await pumpApp(tester);
      expect(find.text('Check the release checklist.'), findsOneWidget);
      expect(find.textContaining('Touch targets'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('nav-thread-accessibility')));
      await tester.pumpAndSettle();

      expect(find.textContaining('Touch targets'), findsOneWidget);
      expect(find.text('Check the release checklist.'), findsNothing);
      expect(
        transport.requests.where(
          (request) => request.path == '/v1/threads/thread-accessibility',
        ),
        hasLength(1),
      );
      expect(controller.itemsByConversation, contains('thread-release'));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'project creation selects a registered workspace and host reassignment is not offered',
    (tester) async {
      final (_, transport) = await pumpApp(tester);
      expect(find.byTooltip('Select host'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('new-project')));
      await tester.pumpAndSettle();
      expect(find.text('Mobile release workspace'), findsOneWidget);
      expect(find.byKey(const ValueKey('workspace-reference')), findsNothing);
      expect(find.byKey(const ValueKey('workspace-label')), findsNothing);

      await tester.enterText(
        find.byKey(const ValueKey('project-name')),
        'Opaque workspace project',
      );
      await tester.tap(find.byKey(const ValueKey('create-project-submit')));
      await tester.pumpAndSettle();

      final projectRequest = transport.requests.lastWhere(
        (request) => request.path == '/v1/projects' && request.method == 'POST',
      );
      expect(projectRequest.body?['workspaceId'], 'workspace-mobile-release');
      expect(projectRequest.body, isNot(contains('workspaceRef')));
      final threadRequest = transport.requests.lastWhere(
        (request) =>
            request.path.endsWith('/threads') && request.method == 'POST',
      );
      expect(threadRequest.body, isNot(contains('hostId')));
      expect(threadRequest.body, isNot(contains('model')));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'terminal and reconnect states never leave a thinking indicator',
    (tester) async {
      final (controller, transport) = await pumpApp(
        tester,
        initialLocation: '/projects/project-orbit/chats/thread-accessibility',
      );
      await tester.enterText(
        find.byKey(const ValueKey('composer')),
        'Run checks',
      );
      await tester.tap(find.byKey(const ValueKey('send-message')));
      await tester.pump();
      expect(find.byKey(const ValueKey('thinking-indicator')), findsOneWidget);

      final turn = controller.activeTurn('thread-accessibility')!;
      transport.setOffline(true);
      await controller.pollNow();
      await tester.pump();
      expect(find.textContaining('Connection lost'), findsOneWidget);
      expect(find.byKey(const ValueKey('thinking-indicator')), findsNothing);

      transport.emitTerminal(turn.id, 'completed');
      transport.setOffline(false);
      await controller.reconnect();
      await tester.pump();
      expect(find.byKey(const ValueKey('thinking-indicator')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'canonical message and file cards stay typed after snapshot reopen',
    (tester) async {
      final (controller, transport) = await pumpApp(
        tester,
        initialLocation: '/projects/project-orbit/chats/thread-accessibility',
      );
      transport.emitCanonicalItem(
        threadId: 'thread-accessibility',
        turnId: 'wire-widget-turn',
        itemId: 'wire-widget-assistant',
        itemType: 'assistantMessage',
        payload: {'text': 'Wire card rendered.'},
        eventKind: 'itemCompleted',
      );
      transport.emitCanonicalItem(
        threadId: 'thread-accessibility',
        turnId: 'wire-widget-turn',
        itemId: 'wire-widget-file',
        itemType: 'fileChange',
        payload: {'path': 'lib/card.dart', 'status': 'completed'},
        eventKind: 'itemCompleted',
      );
      await controller.pollNow();
      await tester.pump();

      expect(find.text('Wire card rendered.'), findsOneWidget);
      expect(find.text('lib/card.dart'), findsOneWidget);
      expect(find.text('Task failed'), findsNothing);

      transport.expireCursorOnce();
      await controller.pollNow();
      await tester.pump();
      expect(find.text('Wire card rendered.'), findsOneWidget);
      expect(find.text('lib/card.dart'), findsOneWidget);
      expect(find.text('Task failed'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('approval and artifact cards expose accessible actions', (
    tester,
  ) async {
    final (_, transport) = await pumpApp(tester);
    final timeline = find.byKey(const ValueKey('timeline-thread-release'));
    final timelineView = tester.widget<ListView>(timeline);
    timelineView.controller!.jumpTo(
      timelineView.controller!.position.maxScrollExtent,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('accept-approval-seed')));
    await tester.pumpAndSettle();
    expect(find.text('accepted'), findsOneWidget);

    timelineView.controller!.jumpTo(
      timelineView.controller!.position.maxScrollExtent,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('open-artifact-seed-artifact')));
    await tester.pumpAndSettle();
    expect(find.text('release-summary.html'), findsWidgets);
    await tester.tap(find.widgetWithText(TextButton, 'Close'));
    await tester.pumpAndSettle();

    timelineView.controller!.jumpTo(
      timelineView.controller!.position.maxScrollExtent,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('open-artifact-seed-image')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('verified-artifact-image')),
      findsOneWidget,
    );
    expect(
      transport.requests.any(
        (request) =>
            request.path == '/v1/artifacts/artifact-image/content' &&
            request.accessToken?.isNotEmpty == true,
      ),
      isTrue,
    );
    expect(
      transport.requests.any((request) => request.path.endsWith('/decisions')),
      isTrue,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('device management pairs and revokes the current device', (
    tester,
  ) async {
    await pumpApp(tester, initialLocation: '/settings/devices');
    await tester.tap(find.byKey(const ValueKey('create-pairing-code')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('pairing-code')), findsOneWidget);

    final currentTile = find.byKey(const ValueKey('device-device-browser'));
    await tester.ensureVisible(currentTile);
    await tester.tap(
      find.descendant(of: currentTile, matching: find.text('Revoke')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Revoke'));
    await tester.pumpAndSettle();
    expect(find.textContaining('can no longer connect'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
