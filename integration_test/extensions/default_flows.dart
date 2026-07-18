import 'dart:developer';

import 'package:fluffychat/pages/chat_list/chat_list_body.dart';
import 'package:fluffychat/pages/intro/intro_page.dart';
import 'package:fluffychat/pages/login/login_view.dart';
import 'package:fluffychat/pages/sign_in/sign_in_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../users.dart';
import 'wait_for.dart';

extension DefaultFlowExtensions on WidgetTester {
  Future<void> login() async {
    final tester = this;

    await tester.pump();

    await tester.waitFor(find.byType(IntroPage));
    await tester.tap(find.text('Sign in'));
    await tester.waitFor(find.byType(SignInPage));

    final homeserverInput = find.byWidgetPredicate(
      (widget) => widget is TextField && !widget.readOnly,
      description: 'editable homeserver field',
    );
    await tester.waitFor(homeserverInput);
    expect(homeserverInput, findsOneWidget);
    await tester.enterText(homeserverInput, homeserver);
    await tester.pump();
    await tester.waitFor(find.text(homeserver));
    await tester.tap(find.text(homeserver).first);
    await tester.waitFor(find.text('Continue').hitTestable());
    await tester.tap(find.text('Continue').hitTestable());
    await tester.waitFor(find.byType(LoginView));

    final inputs = find.byType(TextField);

    await tester.enterText(inputs.first, Users.user1.name);
    await tester.enterText(inputs.last, Users.user1.password);
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);

    try {
      // pumpAndSettle does not work in here as setState is called
      // asynchronously
      await tester.waitFor(
        find.byType(LinearProgressIndicator),
        timeout: const Duration(milliseconds: 1500),
      );
    } catch (_) {
      // in case the input action does not work on the desired platform
      if (find.text('Login').evaluate().isNotEmpty) {
        await tester.tap(find.text('Login'));
      }
    }

    // A fresh test device may route through encrypted chat backup before the
    // room list is mounted. Close it and confirm Skip when it appears.
    final loginEnd = DateTime.now().add(const Duration(seconds: 60));
    while (find.byType(ChatListViewBody).evaluate().isEmpty) {
      if (DateTime.now().isAfter(loginEnd)) {
        throw Exception('Timed out waiting for chat list after login');
      }
      if (find.byType(CloseButton).evaluate().isNotEmpty) {
        await tester.tap(find.byType(CloseButton).first);
        await tester.pump(const Duration(milliseconds: 200));
      }
      final skip = find.maybeUppercaseText('Skip');
      if (skip.evaluate().isNotEmpty) {
        await tester.tap(skip);
        await tester.pump(const Duration(milliseconds: 200));
      }
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  /// ensure PushProvider check passes
  Future<void> acceptPushWarning() async {
    final tester = this;

    final matcher = find.maybeUppercaseText('Do not show again');

    try {
      await tester.waitFor(matcher, timeout: const Duration(seconds: 5));

      // the FCM push error dialog to be handled...
      await tester.tap(matcher);
      await tester.pump(const Duration(milliseconds: 200));
    } catch (_) {}
  }

  Future<void> ensureLoggedOut() async {
    final tester = this;
    await tester.pumpAndSettle();
    if (find.byType(ChatListViewBody).evaluate().isNotEmpty) {
      await tester.tap(find.byTooltip('Show menu'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Account'),
        500,
        scrollable: find.descendant(
          of: find.byKey(const Key('SettingsListViewContent')),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Logout'));
      await tester.pumpAndSettle();
      await tester.tap(find.maybeUppercaseText('Yes'));
      await tester.pumpAndSettle();
    }
  }

  Future<void> ensureAppStartedHomescreen({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final tester = this;
    await tester.pump();

    final homeserverPickerFinder = find.byType(IntroPage);
    final chatListFinder = find.byType(ChatListViewBody);

    final end = DateTime.now().add(timeout);

    log(
      'Waiting for HomeserverPicker or ChatListViewBody...',
      name: 'Test Runner',
    );
    do {
      if (DateTime.now().isAfter(end)) {
        throw Exception(
          'Timed out waiting for HomeserverPicker or ChatListViewBody',
        );
      }

      await pump(const Duration(milliseconds: 100));
    } while (homeserverPickerFinder.evaluate().isEmpty &&
        chatListFinder.evaluate().isEmpty);

    if (homeserverPickerFinder.evaluate().isNotEmpty) {
      log('Found HomeserverPicker, performing login.', name: 'Test Runner');
      await tester.login();
    } else {
      log('Found ChatListViewBody, skipping login.', name: 'Test Runner');
    }

    await tester.acceptPushWarning();
  }
}
