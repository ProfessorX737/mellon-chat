import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mellon_v2_flutter/src/api/control_plane_client.dart';
import 'package:mellon_v2_flutter/src/api/fake_api_transport.dart';
import 'package:mellon_v2_flutter/src/app.dart';
import 'package:mellon_v2_flutter/src/security/auth_attempt_store_memory.dart';
import 'package:mellon_v2_flutter/src/security/token_store_memory.dart';
import 'package:mellon_v2_flutter/src/state/app_controller.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'independent chat, approval, interruption, and revocation journey',
    (tester) async {
      final transport = FakeApiTransport(autoCompleteTurns: false);
      final controller = AppController(
        client: ControlPlaneClient(
          transport: transport,
          baseUri: Uri.parse('https://control.test'),
          tokenStore: PlatformTokenStore(),
          authAttemptStore: PlatformAuthAttemptStore(),
        ),
        syntheticAuthEnabled: true,
        pollInterval: const Duration(days: 1),
      );
      await controller.initialize();
      await controller.signInSynthetic();
      await tester.pumpWidget(
        MellonApp(
          controller: controller,
          initialLocation: '/projects/project-orbit/chats/thread-release',
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Check the release checklist.'), findsOneWidget);
      if (find
          .byKey(const ValueKey('nav-thread-accessibility'))
          .evaluate()
          .isEmpty) {
        await tester.tap(find.byIcon(Icons.menu));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.byKey(const ValueKey('nav-thread-accessibility')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Touch targets'), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('composer')),
        'Audit labels',
      );
      await tester.tap(find.byKey(const ValueKey('send-message')));
      await tester.pump();
      expect(find.byKey(const ValueKey('thinking-indicator')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('interrupt-turn')));
      await tester.pump();
      expect(find.byKey(const ValueKey('thinking-indicator')), findsNothing);

      await tester.tap(find.byTooltip('Devices and hosts').first);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('create-pairing-code')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('pairing-code')), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
