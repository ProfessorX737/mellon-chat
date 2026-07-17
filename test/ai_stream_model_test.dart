import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fluffychat/ai_stream/ai_stream_model.dart';
import 'package:fluffychat/ai_stream/collapsible_tool_output.dart';

void main() {
  group('AI stream lifecycle', () {
    test('parses active and attention states explicitly', () {
      expect(
        AIStreamContent.fromJson({'status': 'queued'}).isStreaming,
        isTrue,
      );
      expect(
        AIStreamContent.fromJson({'status': 'thinking'}).isStreaming,
        isTrue,
      );

      final needsInput = AIStreamContent.fromJson({'status': 'needs_input'});
      expect(needsInput.needsAttention, isTrue);
      expect(needsInput.isStreaming, isFalse);
      expect(needsInput.toJson()['status'], 'needs_input');
    });

    test('parses every supported terminal outcome without false activity', () {
      for (final status in ['complete', 'failed', 'cancelled', 'interrupted']) {
        final content = AIStreamContent.fromJson({'status': status});
        expect(content.isStreaming, isFalse, reason: status);
        expect(content.isTerminal, isTrue, reason: status);
      }
    });

    test('unknown statuses are interrupted rather than false success', () {
      final content = AIStreamContent.fromJson({
        'status': 'future_status_the_client_does_not_understand',
      });

      expect(content.status, AIStreamStatus.interrupted);
      expect(content.isFailure, isTrue);
      expect(content.isStreaming, isFalse);
    });

    test('malformed non-string status fails closed without throwing', () {
      final content = AIStreamContent.fromJson({'status': 42});

      expect(content.status, AIStreamStatus.interrupted);
      expect(content.isFailure, isTrue);
      expect(content.isStreaming, isFalse);
    });

    test('accepts common upstream aliases', () {
      expect(
        AIStreamContent.fromJson({'status': 'completed'}).status,
        AIStreamStatus.complete,
      );
      expect(
        AIStreamContent.fromJson({'status': 'error'}).status,
        AIStreamStatus.failed,
      );
      expect(
        AIStreamContent.fromJson({'status': 'canceled'}).status,
        AIStreamStatus.cancelled,
      );
      expect(
        AIStreamContent.fromJson({'status': 'final'}).status,
        AIStreamStatus.complete,
      );
    });

    test('orders lifecycle snapshots without resurrecting active work', () {
      expect(
        aiStreamStatusOrderingRank('thinking'),
        lessThan(aiStreamStatusOrderingRank('streaming')),
      );
      expect(
        aiStreamStatusOrderingRank('streaming'),
        lessThan(aiStreamStatusOrderingRank('tool')),
      );
      for (final status in [
        'needs_input',
        'blocked',
        'complete',
        'failed',
        'cancelled',
        'interrupted',
        'future_status',
      ]) {
        expect(
          aiStreamStatusOrderingRank(status),
          greaterThan(aiStreamStatusOrderingRank('streaming')),
          reason: status,
        );
      }
    });

    test('round-trips every canonical status', () {
      for (final status in AIStreamStatus.values) {
        expect(
          AIStreamStatus.fromString(status.toJson()),
          status,
          reason: status.name,
        );
      }
    });

    test('distinguishes attention states from finished outcomes', () {
      final needsInput = AIStreamContent.fromJson({'status': 'needs_input'});
      expect(needsInput.needsAttention, isTrue);
      expect(needsInput.isFailure, isFalse);
      expect(needsInput.isTerminal, isFalse);

      final blocked = AIStreamContent.fromJson({'status': 'blocked'});
      expect(blocked.needsAttention, isTrue);
      expect(blocked.isFailure, isTrue);
      expect(blocked.isTerminal, isFalse);
    });

    test('keeps missing legacy status compatible with completed messages', () {
      final content = AIStreamContent.fromJson({});

      expect(content.status, AIStreamStatus.complete);
      expect(content.isTerminal, isTrue);
    });
  });

  group('tool display privacy', () {
    test('sanitizes common macOS, Unix, and Windows home prefixes', () {
      const original =
          r'cat /Users/xavier/private/a.txt; ls /home/anita/work; '
          r'cat /var/home/fedora/code; cat /root/.ssh/config; '
          r'type C:\Users\Anita\Pictures\bear.png; '
          r'type D:/Users/Bob/Documents/report.txt';

      expect(
        sanitizeToolDisplayText(original),
        r'cat ~/private/a.txt; ls ~/work; cat ~/code; cat ~/.ssh/config; '
        r'type ~\Pictures\bear.png; type ~/Documents/report.txt',
      );
    });

    test(
      'sanitizes completed and pending shell descriptions only for display',
      () {
        const description = 'Process /Users/xavier/Private/input.png';
        const command = r'python C:\Users\Xavier\Private\render.py';

        final describedTool = CompletedTool(
          name: 'Bash',
          args: const {'description': description, 'command': command},
        );
        final commandTool = CompletedTool(
          name: 'Shell',
          args: const {'command': command},
        );

        expect(describedTool.shortDescription, 'Process ~/Private/input.png');
        expect(describedTool.activeDescription, 'Process ~/Private/input.png');
        expect(commandTool.shortDescription, r'Ran python ~\Private\render.py');
        expect(
          commandTool.activeDescription,
          r'Running python ~\Private\render.py',
        );
        expect(describedTool.args!['description'], description);
        expect(commandTool.toJson()['args'], {'command': command});
      },
    );

    testWidgets(
      'expanded output is sanitized while Copy retains the original',
      (tester) async {
        const originalOutput =
            'Created /Users/xavier/Private/generated-bear.png';
        String? copiedText;
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.setData') {
            copiedText =
                (call.arguments as Map<Object?, Object?>)['text'] as String?;
          }
          return null;
        });
        addTearDown(
          () =>
              messenger.setMockMethodCallHandler(SystemChannels.platform, null),
        );

        final tool = CompletedTool(
          name: 'Bash',
          args: const {'description': 'Generate image'},
          output: originalOutput,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: CollapsibleToolOutput(tool: tool)),
          ),
        );

        await tester.tap(find.text('Generate image'));
        await tester.pumpAndSettle();

        final displayed = tester.widget<SelectableText>(
          find.byType(SelectableText),
        );
        expect(displayed.data, 'Created ~/Private/generated-bear.png');

        await tester.tap(find.byTooltip('Copy output'));
        await tester.pump();
        expect(copiedText, originalOutput);
      },
    );
  });
}
