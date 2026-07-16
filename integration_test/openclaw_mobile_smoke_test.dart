import 'package:fluffychat/l10n/l10n.dart';
import 'package:fluffychat/pages/chat/chat_view.dart';
import 'package:fluffychat/pages/chat_list/chat_list_body.dart';
import 'package:fluffychat/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:fluffychat/main.dart' as app;
import 'package:shared_preferences/shared_preferences.dart';

import 'extensions/default_flows.dart';
import 'extensions/wait_for.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const marker = String.fromEnvironment(
    'OPENCLAW_PROBE_MARKER',
    defaultValue: 'MELLON_MOBILE_OPENCLAW_OK',
  );
  const screenshotPrefix = String.fromEnvironment(
    'SCREENSHOT_PREFIX',
    defaultValue: 'mobile',
  );
  const targetChat = String.fromEnvironment(
    'TARGET_CHAT',
    defaultValue: 'TARS',
  );

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({
      'chat.fluffy.show_no_google': false,
    });
  });

  testWidgets('load history, send, receive, and reopen target chat', (
    tester,
  ) async {
    Future<void> waitForLatestMarker(Duration timeout) async {
      final end = DateTime.now().add(timeout);
      while (find.text(marker).evaluate().isEmpty) {
        if (DateTime.now().isAfter(end)) {
          throw Exception('Timed out waiting for $marker');
        }
        final jumpToLatest = find.byIcon(Icons.arrow_downward).hitTestable();
        if (jumpToLatest.evaluate().isNotEmpty) {
          await tester.tap(jumpToLatest.last);
        }
        await tester.pump(const Duration(milliseconds: 500));
      }
    }

    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      await binding.convertFlutterSurfaceToImage();
    }
    app.main();
    await tester.ensureAppStartedHomescreen(
      timeout: const Duration(seconds: 60),
    );
    await tester.acceptPushWarning();
    await tester.waitFor(find.byType(ChatListViewBody));
    await tester.waitFor(
      find.text(targetChat),
      timeout: const Duration(seconds: 30),
    );
    await binding.takeScreenshot('${screenshotPrefix}_01_chat_list');

    await tester.tap(find.text(targetChat).first);
    await tester.waitFor(
      find.byType(ChatView),
      timeout: const Duration(seconds: 30),
    );
    await binding.takeScreenshot('${screenshotPrefix}_02_chat_open');

    const unverifiedDeviceWarning = 'One of your devices is not verified';
    if (find.text(unverifiedDeviceWarning).evaluate().isNotEmpty) {
      await tester.tap(find.byIcon(Icons.close).last);
      await tester.pumpAndSettle();
    }

    final chatContext = tester.element(find.byType(ChatView));
    final chatController = tester
        .widget<ChatView>(find.byType(ChatView))
        .controller;
    final visibleEventsBefore = chatController.timeline!.events
        .filterByVisibleInGui(threadId: chatController.activeThreadId)
        .length;
    final loadMoreButton = find.text(L10n.of(chatContext).loadMore);
    await tester.waitFor(loadMoreButton, timeout: const Duration(seconds: 30));
    expect(loadMoreButton, findsOneWidget);
    await tester.tap(loadMoreButton);
    await tester.pump();
    final historyDeadline = DateTime.now().add(const Duration(seconds: 30));
    while (chatController.historyRequestInFlight &&
        DateTime.now().isBefore(historyDeadline)) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(chatController.historyRequestInFlight, isFalse);
    expect(find.byType(ChatView), findsOneWidget);
    final visibleEventsAfter = chatController.timeline!.events
        .filterByVisibleInGui(threadId: chatController.activeThreadId)
        .length;
    expect(
      visibleEventsAfter,
      greaterThan(visibleEventsBefore),
      reason: 'Load more must add at least one visible chat event',
    );
    await binding.takeScreenshot('${screenshotPrefix}_02b_history_loaded');

    final composer = find.byType(TextField).last;
    await tester.enterText(composer, 'Reply exactly $marker');
    await tester.pumpAndSettle();
    await tester.waitFor(find.byIcon(Icons.send_outlined));
    await tester.tap(find.byIcon(Icons.send_outlined));
    await tester.pump();

    await waitForLatestMarker(const Duration(seconds: 120));
    await tester.pumpAndSettle();
    expect(find.text(marker), findsWidgets);
    await binding.takeScreenshot('${screenshotPrefix}_03_reply_received');

    await tester.tap(find.byTooltip('Back').first);
    await tester.waitFor(find.byType(ChatListViewBody));
    await tester.tap(find.text(targetChat).first);
    await tester.waitFor(
      find.byType(ChatView),
      timeout: const Duration(seconds: 30),
    );
    await waitForLatestMarker(const Duration(seconds: 30));
    await binding.takeScreenshot('${screenshotPrefix}_04_reopened');
  });
}
