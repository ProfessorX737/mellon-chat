import 'package:cross_file/cross_file.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fluffychat/config/setting_keys.dart';
import 'package:fluffychat/l10n/l10n.dart';
import 'package:fluffychat/pages/chat/input_bar.dart';
import 'package:fluffychat/pages/chat/send_file_dialog.dart';
import 'package:fluffychat/widgets/adaptive_dialogs/adaptive_dialog_action.dart';

import 'utils/test_client.dart';

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  testWidgets('keyboard-inserted media preserves the active thread', (
    tester,
  ) async {
    final client = (await tester.runAsync(
      () => prepareTestClient(loggedIn: true),
    ))!;
    final room = _RecordingRoom(id: '!agent:example.invalid', client: client);

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: InputBar(
            room: room,
            controller: TextEditingController(),
            focusNode: FocusNode(),
            decoration: const InputDecoration(),
            keyboardType: TextInputType.multiline,
            autofocus: false,
            onSubmitted: (_) {},
            onChanged: (_) {},
            suggestionEmojis: const [],
            threadRootEventId: r'$root',
            threadLastEventId: r'$last',
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));

    final editable = tester.widget<EditableText>(find.byType(EditableText));
    editable.contentInsertionConfiguration!.onContentInserted(
      KeyboardInsertedContent(
        mimeType: 'text/plain',
        uri: 'content://verification/notes.txt',
        data: Uint8List.fromList([1, 2, 3]),
      ),
    );
    await tester.pump();

    expect(room.calls, hasLength(1));
    expect(room.calls.single.threadRootEventId, r'$root');
    expect(room.calls.single.threadLastEventId, r'$last');
    expect(room.calls.single.file.name, 'notes.txt');
  });

  testWidgets('keyboard-inserted media failure shows localized feedback', (
    tester,
  ) async {
    final client = (await tester.runAsync(
      () => prepareTestClient(loggedIn: true),
    ))!;
    final room = _RecordingRoom(
      id: '!agent:example.invalid',
      client: client,
      failEverySend: true,
    );

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: InputBar(
            room: room,
            controller: TextEditingController(),
            focusNode: FocusNode(),
            decoration: const InputDecoration(),
            keyboardType: TextInputType.multiline,
            autofocus: false,
            onSubmitted: (_) {},
            onChanged: (_) {},
            suggestionEmojis: const [],
            threadRootEventId: r'$root',
            threadLastEventId: r'$last',
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));

    final context = tester.element(find.byType(InputBar));
    final errorMessage = L10n.of(context).oopsSomethingWentWrong;
    final editable = tester.widget<EditableText>(find.byType(EditableText));
    editable.contentInsertionConfiguration!.onContentInserted(
      KeyboardInsertedContent(
        mimeType: 'image/png',
        uri: 'content://verification/private.png',
        data: Uint8List.fromList([1, 2, 3]),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(room.calls, hasLength(1));
    expect(room.calls.single.threadRootEventId, r'$root');
    expect(room.calls.single.threadLastEventId, r'$last');
    expect(find.text(errorMessage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('rate-limit retry keeps file delivery in the active thread', (
    tester,
  ) async {
    final client = (await tester.runAsync(
      () => prepareTestClient(loggedIn: true),
    ))!;
    final room = _RecordingRoom(
      id: '!agent:example.invalid',
      client: client,
      rateLimitFirstSend: true,
    );

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (outerContext) => FilledButton(
              onPressed: () => showDialog<void>(
                context: outerContext,
                builder: (context) => SendFileDialog(
                  room: room,
                  files: [
                    XFile.fromData(
                      Uint8List.fromList([1, 2, 3]),
                      name: 'notes.txt',
                      mimeType: 'text/plain',
                    ),
                  ],
                  outerContext: outerContext,
                  threadRootEventId: r'$root',
                  threadLastEventId: r'$last',
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byType(SendFileDialog), findsOneWidget);
    final sendLabel = L10n.of(tester.element(find.byType(SendFileDialog))).send;
    final sendAction = tester
        .widgetList<AdaptiveDialogAction>(find.byType(AdaptiveDialogAction))
        .singleWhere((action) => (action.child as Text).data == sendLabel);

    await tester.runAsync(() async {
      final result = (sendAction.onPressed as dynamic)();
      expect(result, isA<Future<void>>());
      await (result as Future<void>);
    });
    await tester.pump();
    expect(tester.takeException(), isNull);

    expect(room.calls, hasLength(2));
    for (final call in room.calls) {
      expect(call.threadRootEventId, r'$root');
      expect(call.threadLastEventId, r'$last');
    }
  });
}

class _FileSendCall {
  final MatrixFile file;
  final String? threadRootEventId;
  final String? threadLastEventId;

  const _FileSendCall({
    required this.file,
    required this.threadRootEventId,
    required this.threadLastEventId,
  });
}

class _RecordingRoom extends Room {
  final bool rateLimitFirstSend;
  final bool failEverySend;
  final List<_FileSendCall> calls = [];

  _RecordingRoom({
    required super.id,
    required super.client,
    this.rateLimitFirstSend = false,
    this.failEverySend = false,
  });

  @override
  Future<String?> sendFileEvent(
    MatrixFile file, {
    String? txid,
    Event? inReplyTo,
    String? editEventId,
    int? shrinkImageMaxDimension,
    MatrixImageFile? thumbnail,
    Map<String, dynamic>? extraContent,
    String? threadRootEventId,
    String? threadLastEventId,
    bool displayPendingEvent = true,
  }) async {
    calls.add(
      _FileSendCall(
        file: file,
        threadRootEventId: threadRootEventId,
        threadLastEventId: threadLastEventId,
      ),
    );
    if (rateLimitFirstSend && calls.length == 1) {
      throw MatrixException.fromJson({
        'errcode': 'M_LIMIT_EXCEEDED',
        'error': 'Retry the synthetic request',
        'retry_after_ms': 0,
      });
    }
    if (failEverySend) {
      throw StateError('Synthetic upload failure');
    }
    return r'$sent';
  }
}
