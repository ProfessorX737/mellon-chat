import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import 'models.dart';
import 'state/app_controller.dart';
import 'ui/mellon_theme.dart';
import 'ui/pages.dart';

class MellonApp extends StatefulWidget {
  const MellonApp({
    required this.controller,
    this.initialLocation = '/',
    super.key,
  });

  final AppController controller;
  final String initialLocation;

  @override
  State<MellonApp> createState() => _MellonAppState();
}

class _MellonAppState extends State<MellonApp> {
  late final GoRouter _router;

  NoTransitionPage<void> _page(GoRouterState state, Widget child) =>
      NoTransitionPage<void>(key: state.pageKey, child: child);

  @override
  void initState() {
    super.initState();
    _router = GoRouter(
      initialLocation: widget.initialLocation,
      refreshListenable: widget.controller,
      redirect: (context, state) {
        final controller = widget.controller;
        final location = state.matchedLocation;
        if (location == '/auth/callback' || location == '/callback') {
          return null;
        }
        if (!controller.initialized) {
          return location == '/boot' ? null : '/boot';
        }
        if (!controller.signedIn &&
            controller.syncStatus == SyncStatus.revoked) {
          return location == '/session-revoked' || location == '/sign-in'
              ? null
              : '/session-revoked';
        }
        if (!controller.signedIn) {
          return location == '/sign-in' ? null : '/sign-in';
        }
        if (location == '/sign-in' || location == '/boot') return '/';
        return null;
      },
      routes: [
        GoRoute(
          path: '/boot',
          pageBuilder: (_, state) => _page(state, const BootPage()),
        ),
        GoRoute(
          path: '/session-revoked',
          pageBuilder: (_, state) => _page(state, const RevokedSessionPage()),
        ),
        GoRoute(
          path: '/sign-in',
          pageBuilder: (_, state) =>
              _page(state, SignInPage(controller: widget.controller)),
        ),
        GoRoute(
          path: '/auth/callback',
          pageBuilder: (_, state) => _page(
            state,
            OAuthCallbackPage(
              controller: widget.controller,
              code: state.uri.queryParameters['code'],
              state: state.uri.queryParameters['state'],
              authorizationError: state.uri.queryParameters['error'],
            ),
          ),
        ),
        // Custom-scheme URIs such as mellon-v2://auth/callback expose
        // `/callback` as their path after the OS routes them into Flutter.
        GoRoute(
          path: '/callback',
          pageBuilder: (_, state) => _page(
            state,
            OAuthCallbackPage(
              controller: widget.controller,
              code: state.uri.queryParameters['code'],
              state: state.uri.queryParameters['state'],
              authorizationError: state.uri.queryParameters['error'],
            ),
          ),
        ),
        GoRoute(
          path: '/',
          pageBuilder: (_, state) =>
              _page(state, WorkspacePage(controller: widget.controller)),
        ),
        GoRoute(
          path: '/projects/:projectId/chats/:threadId',
          pageBuilder: (_, state) => _page(
            state,
            WorkspacePage(
              controller: widget.controller,
              projectId: state.pathParameters['projectId'],
              threadId: state.pathParameters['threadId'],
            ),
          ),
        ),
        GoRoute(
          path: '/settings/devices',
          pageBuilder: (_, state) =>
              _page(state, DevicesPage(controller: widget.controller)),
        ),
      ],
    );
    widget.controller.initialize();
  }

  @override
  void dispose() {
    _router.dispose();
    widget.controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp.router(
    title: 'Mellon Chat v2',
    debugShowCheckedModeBanner: false,
    theme: buildMellonTheme(),
    routerConfig: _router,
  );
}
