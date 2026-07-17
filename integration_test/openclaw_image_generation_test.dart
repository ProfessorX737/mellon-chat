import 'dart:developer';

import 'package:fluffychat/ai_stream/mellon_response.dart';
import 'package:fluffychat/pages/chat/chat_view.dart';
import 'package:fluffychat/pages/chat/events/image_bubble.dart';
import 'package:fluffychat/pages/chat_list/chat_list_body.dart';
import 'package:fluffychat/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fluffychat/main.dart' as app;

import 'extensions/default_flows.dart';
import 'extensions/wait_for.dart';

/// Real-agent image-generation probe.
///
/// Supply the existing ignored Matrix account defines through a temporary
/// mode-0600 `--dart-define-from-file`, plus a unique IMAGE_PROBE_MARKER. The
/// test deliberately fails if send, Matrix media arrival, or image rendering
/// is unavailable; it never silently skips those assertions.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const marker = String.fromEnvironment(
    'IMAGE_PROBE_MARKER',
    defaultValue: 'MELLON_IMAGE_E2E',
  );
  const screenshotPrefix = String.fromEnvironment(
    'SCREENSHOT_PREFIX',
    defaultValue: 'image_generation',
  );
  const targetChat = String.fromEnvironment('TARGET_CHAT', defaultValue: 'PhD');
  const timeoutSeconds = int.fromEnvironment(
    'IMAGE_REPLY_TIMEOUT_SECONDS',
    defaultValue: 600,
  );

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({
      'chat.fluffy.show_no_google': false,
    });
  });

  testWidgets('requesting an image produces a new rendered Matrix image', (
    tester,
  ) async {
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

    await tester.tap(find.text(targetChat).first);
    await tester.waitFor(
      find.byType(ChatView),
      timeout: const Duration(seconds: 30),
    );

    const unverifiedDeviceWarning = 'One of your devices is not verified';
    if (find.text(unverifiedDeviceWarning).evaluate().isNotEmpty) {
      await tester.tap(find.byIcon(Icons.close).last);
      await tester.pumpAndSettle();
    }

    final controller = tester
        .widget<ChatView>(find.byType(ChatView))
        .controller;
    final timeline = controller.timeline!;
    final ownUserId = timeline.room.client.userID;
    final beforeImageIds = timeline.events
        .filterByVisibleInGui(threadId: controller.activeThreadId)
        .where(
          (event) =>
              event.messageType == MessageTypes.Image &&
              event.senderId != ownUserId,
        )
        .map((event) => event.eventId)
        .toSet();
    final beforeResponseIds = <String>{};
    for (final event in timeline.events) {
      final meta = directMellonResponseMetaForEvent(event);
      if (meta != null) beforeResponseIds.add(meta.responseId);
    }

    await binding.takeScreenshot('${screenshotPrefix}_01_before_request');

    final prompt =
        'Generate and send a brand-new cute 2D sticker image of a small blue '
        'robot teddy waving hello. Keep it family-friendly and include the '
        'caption token $marker in your reply so this automated test can '
        'correlate the result.';
    final composer = find.byType(TextField).last;
    await tester.enterText(composer, prompt);
    await tester.pumpAndSettle();
    await tester.waitFor(find.byIcon(Icons.send_outlined));
    await tester.tap(find.byIcon(Icons.send_outlined));
    await tester.pump();

    final composerWidget = tester.widget<TextField>(composer);
    expect(
      composerWidget.controller?.text ?? '',
      isEmpty,
      reason: 'The composer must clear after the Matrix send is accepted',
    );
    log(
      'image_request_sent marker=$marker before_images=${beforeImageIds.length}',
      name: 'Mellon Image E2E',
    );
    await binding.takeScreenshot('${screenshotPrefix}_02_request_sent');

    Event? generatedImage;
    final deadline = DateTime.now().add(Duration(seconds: timeoutSeconds));
    while (generatedImage == null && DateTime.now().isBefore(deadline)) {
      final jumpToLatest = find.byIcon(Icons.arrow_downward).hitTestable();
      if (jumpToLatest.evaluate().isNotEmpty) {
        await tester.tap(jumpToLatest.last);
      }
      await tester.pump(const Duration(milliseconds: 500));

      for (final event in timeline.events.filterByVisibleInGui(
        threadId: controller.activeThreadId,
      )) {
        if (event.messageType == MessageTypes.Image &&
            event.senderId != ownUserId &&
            !beforeImageIds.contains(event.eventId)) {
          generatedImage = event;
          break;
        }
      }
    }

    expect(
      generatedImage,
      isNotNull,
      reason:
          'A new bot-authored m.image event must arrive before the timeout. '
          'Inspect mellon.subchat.send_ack, mellon.subchat.agent_media_received, '
          'mellon.media.image_load_error, OpenClaw gateway logs, and Codex proxy '
          'request/artifact lifecycle logs for the same run.',
    );

    final imageEvent = generatedImage!;
    expect(
      imageEvent.content['url'] != null || imageEvent.content['file'] != null,
      isTrue,
      reason: 'The generated image event must contain downloadable media',
    );

    final generatedBubble = find.byWidgetPredicate(
      (widget) =>
          widget is ImageBubble && widget.event.eventId == imageEvent.eventId,
      description: 'new generated image bubble',
    );
    await tester.waitFor(generatedBubble, timeout: const Duration(seconds: 60));
    await tester.waitFor(
      find.descendant(of: generatedBubble, matching: find.byType(Image)),
      timeout: const Duration(seconds: 60),
    );

    Event? latestResponseEvent;
    final completionDeadline = DateTime.now().add(const Duration(seconds: 30));
    while (DateTime.now().isBefore(completionDeadline)) {
      for (final event in timeline.events) {
        if (event.senderId == ownUserId) continue;
        final meta = directMellonResponseMetaForEvent(event);
        if (meta == null || beforeResponseIds.contains(meta.responseId)) {
          continue;
        }
        if (meta.threadRootEventId != null &&
            meta.threadRootEventId != controller.activeThreadId) {
          continue;
        }
        if (latestResponseEvent == null ||
            compareMellonResponseEvents(latestResponseEvent, event) < 0) {
          latestResponseEvent = event;
        }
      }

      final latestMeta = latestResponseEvent == null
          ? null
          : directMellonResponseMetaForEvent(latestResponseEvent);
      if (_terminalResponseStatuses.contains(latestMeta?.status)) break;
      await tester.pump(const Duration(milliseconds: 250));
    }

    final latestResponseMeta = latestResponseEvent == null
        ? null
        : directMellonResponseMetaForEvent(latestResponseEvent);
    log(
      'image_response_terminal_state marker=$marker '
      'response_id=${latestResponseMeta?.responseId} '
      'sequence=${latestResponseMeta?.sequence} '
      'status=${latestResponseMeta?.status}',
      name: 'Mellon Image E2E',
    );
    expect(
      _successfulResponseStatuses.contains(latestResponseMeta?.status),
      isTrue,
      reason:
          'The response that delivered the image must leave streaming/tool '
          'state. Inspect openclaw.matrix.response_snapshot_sent and the '
          'latest mellon.subchat.native_response_summary. A media delivery '
          'path must flush a final complete snapshot before stopping its edit '
          'stream.',
    );

    log(
      'image_reply_rendered marker=$marker event_id=${imageEvent.eventId} '
      'mime=${imageEvent.infoMap['mimetype']} '
      'size=${imageEvent.infoMap['size']}',
      name: 'Mellon Image E2E',
    );
    await binding.takeScreenshot('${screenshotPrefix}_03_image_rendered');
  });
}

const _terminalResponseStatuses = {
  'complete',
  'completed',
  'final',
  'failed',
  'error',
  'cancelled',
};

const _successfulResponseStatuses = {'complete', 'completed', 'final'};
