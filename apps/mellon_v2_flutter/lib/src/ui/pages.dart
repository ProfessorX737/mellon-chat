import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart' as cupertino;
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../models.dart';
import '../state/app_controller.dart';
import 'auth_navigation.dart';
import 'mellon_theme.dart';
import 'timeline_cards.dart';

class BootPage extends StatelessWidget {
  const BootPage({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: Semantics(
        label: 'Loading Mellon',
        child: const CircularProgressIndicator(),
      ),
    ),
  );
}

class RevokedSessionPage extends StatelessWidget {
  const RevokedSessionPage({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.phonelink_erase,
                    size: 48,
                    color: Theme.of(context).colorScheme.error,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'This device was revoked',
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    'Its credentials were removed and it can no longer connect. Sign in again only if this device should be enrolled.',
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 20),
                  FilledButton(
                    onPressed: () => context.go('/sign-in'),
                    child: const Text('Return to sign in'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class OAuthCallbackPage extends StatefulWidget {
  const OAuthCallbackPage({
    required this.controller,
    required this.code,
    required this.state,
    required this.authorizationError,
    super.key,
  });

  final AppController controller;
  final String? code;
  final String? state;
  final String? authorizationError;

  @override
  State<OAuthCallbackPage> createState() => _OAuthCallbackPageState();
}

class _OAuthCallbackPageState extends State<OAuthCallbackPage> {
  String? _error;

  @override
  void initState() {
    super.initState();
    Future<void>(() async {
      if (widget.authorizationError != null) {
        try {
          await widget.controller.client.cancelAuthorizationCallback(
            widget.state,
          );
          if (mounted) {
            setState(
              () =>
                  _error = 'Sign in was cancelled or denied. Please try again.',
            );
          }
        } on Object {
          if (mounted) {
            setState(
              () =>
                  _error = 'The authorization response could not be verified.',
            );
          }
        }
        return;
      }
      final code = widget.code;
      final state = widget.state;
      if (code == null || code.isEmpty || state == null || state.isEmpty) {
        if (mounted) {
          setState(() => _error = 'The authorization response is incomplete.');
        }
        return;
      }
      try {
        await widget.controller.completeAuthorization(code, state: state);
        if (!mounted) return;
        if (widget.controller.signedIn) {
          context.go('/');
        } else {
          try {
            await widget.controller.client.cancelAuthorizationCallback(state);
          } on Object {
            // Preserve an unrelated pending attempt when state validation
            // failed inside the controller.
          }
          if (!mounted) return;
          setState(
            () => _error = 'The authorization response could not be verified.',
          );
        }
      } on Object {
        try {
          await widget.controller.client.cancelAuthorizationCallback(state);
        } on Object {
          // A callback with missing or mismatched state must not cancel the
          // legitimate authorization attempt that is still in progress.
        }
        if (mounted) {
          setState(
            () => _error = 'The authorization response could not be verified.',
          );
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_error == null) ...[
              const CircularProgressIndicator(),
              const SizedBox(height: 18),
              const Text('Verifying secure sign in…'),
            ] else ...[
              const Icon(Icons.error_outline, size: 42),
              const SizedBox(height: 14),
              Text(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 14),
              OutlinedButton(
                onPressed: () => context.go('/sign-in'),
                child: const Text('Return to sign in'),
              ),
            ],
          ],
        ),
      ),
    ),
  );
}

class SignInPage extends StatefulWidget {
  const SignInPage({required this.controller, super.key});
  final AppController controller;

  @override
  State<SignInPage> createState() => _SignInPageState();
}

class _SignInPageState extends State<SignInPage> {
  final _codeController = TextEditingController();
  String? _authorizationState;
  bool _awaitingCode = false;

  @override
  void dispose() {
    _codeController.dispose();
    super.dispose();
  }

  Future<void> _beginSignIn([String? syntheticAccount]) async {
    if (syntheticAccount != null && widget.controller.fakeApiEnabled) {
      await widget.controller.signInSynthetic(account: syntheticAccount);
      return;
    }
    final attempt = await widget.controller.beginAuthorization(
      syntheticAccount: syntheticAccount,
    );
    final launched = await navigateToAuthorization(attempt.authorizationUri);
    if (!mounted) return;
    setState(() {
      _authorizationState = attempt.state;
      _awaitingCode = true;
    });
    if (!launched) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not open the identity provider.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.controller,
    builder: (context, _) => _build(context),
  );

  Widget _build(BuildContext context) {
    final controller = widget.controller;
    return Scaffold(
      body: Stack(
        children: [
          const Positioned.fill(child: _SignInBackdrop()),
          SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Card(
                    color: MellonColors.paper.withValues(alpha: 0.94),
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const _BrandMark(dark: true),
                          if (controller.syntheticAuthEnabled ||
                              controller.fakeApiEnabled) ...[
                            const SizedBox(height: 14),
                            TestModeBadge(
                              fakeApi: controller.fakeApiEnabled,
                              syntheticAuth: controller.syntheticAuthEnabled,
                            ),
                          ],
                          const SizedBox(height: 24),
                          Text(
                            'Your work,\nwithin reach.',
                            style: Theme.of(context).textTheme.displaySmall,
                          ),
                          const SizedBox(height: 14),
                          Text(
                            'Securely guide your coding agents from web or mobile, with clear approvals and durable progress.',
                            style: Theme.of(context).textTheme.bodyLarge,
                          ),
                          const SizedBox(height: 22),
                          if (!_awaitingCode)
                            SizedBox(
                              width: double.infinity,
                              child: FilledButton.icon(
                                key: const ValueKey('oidc-sign-in'),
                                onPressed: controller.loading
                                    ? null
                                    : () => _beginSignIn(
                                        controller.syntheticAuthEnabled
                                            ? 'controller'
                                            : null,
                                      ),
                                icon: const Icon(Icons.lock_open_outlined),
                                label: Text(
                                  controller.syntheticAuthEnabled
                                      ? 'Continue as Controller'
                                      : 'Continue securely',
                                ),
                              ),
                            )
                          else ...[
                            TextField(
                              key: const ValueKey('authorization-code'),
                              controller: _codeController,
                              autocorrect: false,
                              enableSuggestions: false,
                              textCapitalization: TextCapitalization.none,
                              decoration: const InputDecoration(
                                labelText: 'Authorization code',
                                hintText: 'Paste the returned one-time code',
                              ),
                            ),
                            const SizedBox(height: 12),
                            SizedBox(
                              width: double.infinity,
                              child: FilledButton(
                                onPressed:
                                    controller.loading ||
                                        _authorizationState == null
                                    ? null
                                    : () => controller.completeAuthorization(
                                        _codeController.text,
                                        state: _authorizationState,
                                      ),
                                child: const Text('Finish sign in'),
                              ),
                            ),
                          ],
                          if (controller.syntheticAuthEnabled) ...[
                            const Padding(
                              padding: EdgeInsets.symmetric(vertical: 16),
                              child: Row(
                                children: [
                                  Expanded(child: Divider()),
                                  Padding(
                                    padding: EdgeInsets.symmetric(
                                      horizontal: 10,
                                    ),
                                    child: Text('TEST BUILD'),
                                  ),
                                  Expanded(child: Divider()),
                                ],
                              ),
                            ),
                            SizedBox(
                              width: double.infinity,
                              child: OutlinedButton.icon(
                                key: const ValueKey('synthetic-sign-in'),
                                onPressed: controller.loading
                                    ? null
                                    : () => _beginSignIn('controller'),
                                icon: const Icon(Icons.science_outlined),
                                label: const Text('Controller test account'),
                              ),
                            ),
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                Expanded(
                                  child: TextButton(
                                    onPressed: controller.loading
                                        ? null
                                        : () => _beginSignIn('admin'),
                                    child: const Text('Admin'),
                                  ),
                                ),
                                Expanded(
                                  child: TextButton(
                                    onPressed: controller.loading
                                        ? null
                                        : () => _beginSignIn('anita'),
                                    child: const Text('Anita · viewer'),
                                  ),
                                ),
                              ],
                            ),
                          ],
                          if (controller.errorMessage != null) ...[
                            const SizedBox(height: 16),
                            Text(
                              controller.errorMessage!,
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.error,
                              ),
                            ),
                          ],
                          if (controller.loading) ...[
                            const SizedBox(height: 16),
                            const LinearProgressIndicator(),
                          ],
                          const SizedBox(height: 18),
                          Text(
                            'Authorization uses a one-time PKCE challenge. This app never receives host or model-provider credentials.',
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(
                                  color: MellonColors.ink.withValues(
                                    alpha: 0.68,
                                  ),
                                ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SignInBackdrop extends StatelessWidget {
  const _SignInBackdrop();

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: const BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFF0D2C26), Color(0xFF315E4D), Color(0xFFD57A43)],
      ),
    ),
    child: CustomPaint(painter: _OrbPainter()),
  );
}

class _OrbPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = Colors.white.withValues(alpha: 0.055);
    canvas.drawCircle(Offset(size.width * .12, size.height * .22), 160, paint);
    canvas.drawCircle(Offset(size.width * .85, size.height * .72), 260, paint);
    canvas.drawCircle(Offset(size.width * .72, size.height * .08), 90, paint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class WorkspacePage extends StatelessWidget {
  const WorkspacePage({
    required this.controller,
    this.projectId,
    this.threadId,
    super.key,
  });

  final AppController controller;
  final String? projectId;
  final String? threadId;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: controller,
    builder: (context, _) => _build(context),
  );

  Widget _build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 880;
    final sidebar = ProjectSidebar(
      controller: controller,
      selectedProjectId: projectId,
      selectedThreadId: threadId,
      closeAfterNavigation: !wide,
    );
    final body =
        threadId == null ||
            projectId == null ||
            controller.conversation(threadId!) == null
        ? WorkspaceOverview(controller: controller)
        : ConversationPage(
            key: ValueKey(threadId),
            controller: controller,
            projectId: projectId!,
            threadId: threadId!,
          );

    return Scaffold(
      drawer: wide ? null : Drawer(width: 290, child: sidebar),
      appBar: wide
          ? null
          : AppBar(
              title: const _BrandMark(dark: true),
              actions: [
                IconButton(
                  tooltip: 'Devices and hosts',
                  onPressed: () => context.go('/settings/devices'),
                  icon: const Icon(Icons.devices_outlined),
                ),
              ],
            ),
      body: Column(
        children: [
          TestModeBanner(controller: controller),
          SyncBanner(controller: controller),
          Expanded(
            child: Row(
              children: [
                if (wide) SizedBox(width: 260, child: sidebar),
                if (wide) const VerticalDivider(width: 1),
                Expanded(child: body),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class ProjectSidebar extends StatelessWidget {
  const ProjectSidebar({
    required this.controller,
    required this.selectedProjectId,
    required this.selectedThreadId,
    required this.closeAfterNavigation,
    super.key,
  });

  final AppController controller;
  final String? selectedProjectId;
  final String? selectedThreadId;
  final bool closeAfterNavigation;

  void _go(BuildContext context, String path) {
    if (closeAfterNavigation) Navigator.pop(context);
    context.go(path);
  }

  Future<void> _renameConversation(
    BuildContext context,
    Conversation conversation,
  ) async {
    final field = TextEditingController(text: conversation.title);
    field.selection = TextSelection(
      baseOffset: 0,
      extentOffset: field.text.length,
    );
    final title = await cupertino.showCupertinoDialog<String>(
      context: context,
      builder: (dialogContext) => cupertino.CupertinoAlertDialog(
        title: const Text('Rename conversation'),
        content: Padding(
          padding: const EdgeInsets.only(top: 12),
          child: cupertino.CupertinoTextField(
            key: const ValueKey('rename-conversation-field'),
            controller: field,
            autofocus: true,
            maxLength: 200,
            onSubmitted: (value) => Navigator.pop(dialogContext, value),
          ),
        ),
        actions: [
          cupertino.CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          cupertino.CupertinoDialogAction(
            key: const ValueKey('rename-conversation-confirm'),
            isDefaultAction: true,
            onPressed: () => Navigator.pop(dialogContext, field.text),
            child: const Text('Rename'),
          ),
        ],
      ),
    );
    field.dispose();
    if (title == null || !context.mounted) return;
    await controller.renameConversation(conversation.id, title);
  }

  Future<void> _deleteConversation(
    BuildContext context,
    Conversation conversation,
  ) async {
    final confirmed = await cupertino.showCupertinoDialog<bool>(
      context: context,
      builder: (dialogContext) => cupertino.CupertinoAlertDialog(
        title: const Text('Delete conversation permanently?'),
        content: Text(
          '“${conversation.title}” and all of its messages and files will be deleted. This can’t be undone.',
        ),
        actions: [
          cupertino.CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          cupertino.CupertinoDialogAction(
            key: const ValueKey('delete-conversation-confirm'),
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Delete permanently'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final deleted = await controller.deleteConversation(conversation.id);
    if (deleted && context.mounted && conversation.id == selectedThreadId) {
      _go(context, '/');
    } else if (!deleted && context.mounted) {
      await cupertino.showCupertinoDialog<void>(
        context: context,
        builder: (dialogContext) => cupertino.CupertinoAlertDialog(
          title: const Text('Conversation wasn’t deleted'),
          content: Text(controller.errorMessage ?? 'Please try again.'),
          actions: [
            cupertino.CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('OK'),
            ),
          ],
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: MellonColors.canvas,
    child: SafeArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
            child: Row(
              children: [
                const Expanded(child: _BrandMark(dark: true)),
                IconButton(
                  tooltip: 'Devices and hosts',
                  onPressed: () => _go(context, '/settings/devices'),
                  icon: const Icon(Icons.tune),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 2, 10, 8),
            child: FilledButton.tonalIcon(
              key: const ValueKey('new-project'),
              onPressed: () async {
                final project = await showDialog<Project>(
                  context: context,
                  builder: (_) => CreateProjectDialog(controller: controller),
                );
                if (project == null || !context.mounted) return;
                final thread = await controller.createConversation(project.id);
                if (thread != null && context.mounted) {
                  _go(context, '/projects/${project.id}/chats/${thread.id}');
                }
              },
              icon: const Icon(Icons.create_new_folder_outlined),
              label: const Text('New project'),
            ),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.fromLTRB(8, 2, 8, 12),
              itemCount: controller.projects.length,
              itemBuilder: (context, index) {
                final project = controller.projects[index];
                final conversations = controller.conversationsFor(project.id);
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(8, 5, 2, 3),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                project.name.toUpperCase(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.labelSmall
                                    ?.copyWith(
                                      fontWeight: FontWeight.w900,
                                      letterSpacing: 0.8,
                                      color: MellonColors.ink.withValues(
                                        alpha: 0.62,
                                      ),
                                    ),
                              ),
                            ),
                            IconButton(
                              key: ValueKey('new-chat-${project.id}'),
                              tooltip: 'New conversation in ${project.name}',
                              visualDensity: VisualDensity.compact,
                              onPressed: () async {
                                final created = await controller
                                    .createConversation(project.id);
                                if (created != null && context.mounted) {
                                  _go(
                                    context,
                                    '/projects/${project.id}/chats/${created.id}',
                                  );
                                }
                              },
                              icon: const Icon(Icons.add, size: 18),
                            ),
                          ],
                        ),
                      ),
                      for (final conversation in conversations)
                        _ConversationNavTile(
                          conversation: conversation,
                          selected: conversation.id == selectedThreadId,
                          onTap: () => _go(
                            context,
                            '/projects/${project.id}/chats/${conversation.id}',
                          ),
                          onArchive: () =>
                              controller.archiveConversation(conversation.id),
                          onRename: () =>
                              _renameConversation(context, conversation),
                          onDelete: () =>
                              _deleteConversation(context, conversation),
                        ),
                      if (conversations.isEmpty)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(9, 3, 8, 6),
                          child: Text(
                            'No active conversations',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(8),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.56),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 16,
                    backgroundColor: MellonColors.forest,
                    foregroundColor: Colors.white,
                    child: Text(controller.currentUser?.initial ?? 'M'),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          controller.currentUser?.displayName ?? 'Mellon user',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          controller.currentUser?.roleLabel ?? 'Viewer',
                          style: const TextStyle(fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  Container(
                    width: 9,
                    height: 9,
                    decoration: const BoxDecoration(
                      color: Color(0xFF36A56B),
                      shape: BoxShape.circle,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class CreateProjectDialog extends StatefulWidget {
  const CreateProjectDialog({required this.controller, super.key});
  final AppController controller;

  @override
  State<CreateProjectDialog> createState() => _CreateProjectDialogState();
}

typedef _ProjectFolderSelection = ({String hostId, String workspaceId});

class _CreateProjectDialogState extends State<CreateProjectDialog> {
  final _formKey = GlobalKey<FormState>();
  final _name = TextEditingController();
  _ProjectFolderSelection? _folder;
  bool _loadingFolders = false;
  bool _saving = false;
  String? _error;

  List<({MellonHost host, RegisteredWorkspace workspace})> get _folderOptions =>
      [
        for (final host in widget.controller.hosts)
          if (!host.revoked && host.state != PresenceState.revoked)
            for (final workspace in widget.controller.workspacesForHost(
              host.id,
            ))
              (host: host, workspace: workspace),
      ];

  ({MellonHost host, RegisteredWorkspace workspace})? get _selectedFolder {
    for (final option in _folderOptions) {
      if (option.host.id == _folder?.hostId &&
          option.workspace.id == _folder?.workspaceId) {
        return option;
      }
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _selectFirstFolder();
    _refreshFolders();
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _selectFirstFolder() {
    final options = _folderOptions;
    _folder = options.isEmpty
        ? null
        : (
            hostId: options.first.host.id,
            workspaceId: options.first.workspace.id,
          );
  }

  Future<void> _refreshFolders() async {
    setState(() {
      _loadingFolders = true;
      _error = null;
    });
    try {
      await Future.wait([
        for (final host in widget.controller.hosts)
          if (!host.revoked && host.state != PresenceState.revoked)
            widget.controller.refreshHostWorkspaces(host.id),
      ]);
      if (!mounted) return;
      final options = _folderOptions;
      final selectedStillExists = options.any(
        (option) =>
            option.host.id == _folder?.hostId &&
            option.workspace.id == _folder?.workspaceId,
      );
      setState(() {
        _loadingFolders = false;
        if (!selectedStillExists) _selectFirstFolder();
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _loadingFolders = false;
        _error = 'Project folders could not be loaded.';
      });
    }
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate() || _folder == null) {
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final project = await widget.controller.createProject(
      name: _name.text,
      hostId: _folder!.hostId,
      workspaceId: _folder!.workspaceId,
    );
    if (!mounted) return;
    if (project == null) {
      setState(() {
        _saving = false;
        _error =
            widget.controller.errorMessage ?? 'Project could not be created.';
      });
      return;
    }
    Navigator.pop(context, project);
  }

  Future<void> _explainFolderSetup() => cupertino.showCupertinoDialog<void>(
    context: context,
    builder: (dialogContext) => cupertino.CupertinoAlertDialog(
      title: const Text('Add another project folder'),
      content: const Text(
        'For security, folders are approved on the computer that runs Codex. Add the folder to that execution host, then return here and choose Refresh folders. Local paths are never sent to the web app.',
      ),
      actions: [
        cupertino.CupertinoDialogAction(
          isDefaultAction: true,
          onPressed: () => Navigator.pop(dialogContext),
          child: const Text('Got it'),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Create project'),
    content: SizedBox(
      width: 460,
      child: Form(
        key: _formKey,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextFormField(
              key: const ValueKey('project-name'),
              controller: _name,
              autofocus: true,
              decoration: const InputDecoration(labelText: 'Project name'),
              validator: (value) => (value ?? '').trim().length < 2
                  ? 'Enter a project name.'
                  : null,
            ),
            const SizedBox(height: 12),
            _CupertinoMenuButton<_ProjectFolderSelection>(
              key: const ValueKey('project-workspace'),
              tooltip: 'Choose project folder',
              enabled: !_loadingFolders && _folderOptions.isNotEmpty,
              entries: [
                for (final option in _folderOptions)
                  _CupertinoMenuEntry(
                    value: (
                      hostId: option.host.id,
                      workspaceId: option.workspace.id,
                    ),
                    label: '${option.workspace.label} · ${option.host.name}',
                    icon: cupertino.CupertinoIcons.folder,
                    selected:
                        option.host.id == _folder?.hostId &&
                        option.workspace.id == _folder?.workspaceId,
                  ),
              ],
              onSelected: (value) => setState(() => _folder = value),
              child: Opacity(
                opacity: _loadingFolders ? 0.55 : 1,
                child: Container(
                  constraints: const BoxConstraints(minHeight: 50),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 13,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: MellonColors.canvas,
                    border: Border.all(
                      color: MellonColors.ink.withValues(alpha: 0.13),
                    ),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Row(
                    children: [
                      const Icon(cupertino.CupertinoIcons.folder, size: 18),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Project folder',
                              style: TextStyle(fontSize: 11),
                            ),
                            Text(
                              _selectedFolder == null
                                  ? 'No approved folders'
                                  : '${_selectedFolder!.workspace.label} · ${_selectedFolder!.host.name}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const Icon(
                        cupertino.CupertinoIcons.chevron_down,
                        size: 14,
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                _loadingFolders
                    ? 'Refreshing project folders…'
                    : '${_folderOptions.length} approved ${_folderOptions.length == 1 ? 'folder' : 'folders'}. Codex runs on the computer that owns the selected folder.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            Wrap(
              spacing: 18,
              runSpacing: 0,
              children: [
                cupertino.CupertinoButton(
                  key: const ValueKey('refresh-project-folders'),
                  padding: EdgeInsets.zero,
                  onPressed: _loadingFolders ? null : _refreshFolders,
                  child: const Text('Refresh folders'),
                ),
                cupertino.CupertinoButton(
                  key: const ValueKey('add-project-folder-help'),
                  padding: EdgeInsets.zero,
                  onPressed: _explainFolderSetup,
                  child: const Text('Add another folder…'),
                ),
              ],
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: _saving ? null : () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        key: const ValueKey('create-project-submit'),
        onPressed: _saving ? null : _submit,
        child: _saving
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Text('Create project'),
      ),
    ],
  );
}

class _ConversationNavTile extends StatelessWidget {
  const _ConversationNavTile({
    required this.conversation,
    required this.selected,
    required this.onTap,
    required this.onArchive,
    required this.onRename,
    required this.onDelete,
  });

  final Conversation conversation;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onArchive;
  final VoidCallback onRename;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) => Semantics(
    selected: selected,
    button: true,
    label: 'Conversation ${conversation.title}',
    child: Container(
      key: ValueKey('nav-${conversation.id}'),
      margin: const EdgeInsets.only(bottom: 2),
      decoration: BoxDecoration(
        color: selected ? Colors.white.withValues(alpha: 0.86) : null,
        borderRadius: BorderRadius.circular(8),
        border: selected
            ? Border.all(color: MellonColors.ink.withValues(alpha: 0.08))
            : null,
      ),
      child: ListTile(
        minTileHeight: 40,
        onTap: onTap,
        leading: Icon(
          Icons.chat_bubble_outline,
          size: 17,
          color: selected ? MellonColors.forest : MellonColors.ink,
        ),
        title: Text(
          conversation.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 13.5,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
        trailing: _CupertinoMenuButton<String>(
          key: ValueKey('conversation-actions-${conversation.id}'),
          tooltip: 'Conversation actions',
          onSelected: (value) {
            switch (value) {
              case 'rename':
                onRename();
              case 'archive':
                onArchive();
              case 'delete':
                onDelete();
            }
          },
          entries: const [
            _CupertinoMenuEntry(
              value: 'rename',
              label: 'Rename',
              icon: cupertino.CupertinoIcons.pencil,
            ),
            _CupertinoMenuEntry(
              value: 'archive',
              label: 'Archive',
              icon: cupertino.CupertinoIcons.archivebox,
            ),
            _CupertinoMenuEntry(
              value: 'delete',
              label: 'Delete permanently',
              icon: cupertino.CupertinoIcons.delete,
              destructive: true,
            ),
          ],
          child: const SizedBox.square(
            dimension: 32,
            child: Center(
              child: Icon(cupertino.CupertinoIcons.ellipsis, size: 18),
            ),
          ),
        ),
      ),
    ),
  );
}

class WorkspaceOverview extends StatelessWidget {
  const WorkspaceOverview({required this.controller, super.key});
  final AppController controller;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: Column(
          children: [
            Container(
              width: 56,
              height: 56,
              decoration: const BoxDecoration(
                color: MellonColors.mint,
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.spa_outlined, size: 26),
            ),
            const SizedBox(height: 16),
            Text(
              'Choose a conversation',
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: 8),
            const Text(
              'Each conversation is an independent work session with its own history, model, and execution boundary.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              alignment: WrapAlignment.center,
              children: [
                for (final project in controller.projects)
                  FilledButton.tonalIcon(
                    onPressed: () async {
                      final created = await controller.createConversation(
                        project.id,
                      );
                      if (created != null && context.mounted) {
                        context.go(
                          '/projects/${project.id}/chats/${created.id}',
                        );
                      }
                    },
                    icon: const Icon(Icons.add),
                    label: Text('New in ${project.name}'),
                  ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}

class ConversationPage extends StatefulWidget {
  const ConversationPage({
    required this.controller,
    required this.projectId,
    required this.threadId,
    super.key,
  });

  final AppController controller;
  final String projectId;
  final String threadId;

  @override
  State<ConversationPage> createState() => _ConversationPageState();
}

class _ConversationPageState extends State<ConversationPage> {
  final _composer = TextEditingController();
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    widget.controller.openConversation(widget.threadId);
  }

  @override
  void didUpdateWidget(covariant ConversationPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.threadId != widget.threadId) {
      _composer.clear();
      widget.controller.openConversation(widget.threadId);
    }
  }

  @override
  void dispose() {
    _composer.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _pickAttachment() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        allowMultiple: false,
        withData: true,
        type: FileType.custom,
        allowedExtensions: const [
          'png',
          'jpg',
          'jpeg',
          'webp',
          'pdf',
          'txt',
          'md',
          'json',
        ],
      );
      if (result == null || result.files.isEmpty) return;
      final file = result.files.single;
      final bytes = file.bytes;
      if (bytes == null) {
        throw StateError('The selected file could not be read.');
      }
      final mimeType = AppController.attachmentMimeType(file.extension);
      if (mimeType == null) {
        throw StateError('This attachment type is not supported.');
      }
      await widget.controller.uploadAttachment(
        threadId: widget.threadId,
        name: file.name,
        mimeType: mimeType,
        bytes: Uint8List.fromList(bytes),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Attachment failed: ${error.runtimeType}')),
      );
    }
  }

  Future<void> _submit() async {
    final value = _composer.text.trim();
    if (value.isEmpty) return;
    _composer.clear();
    final Future<void> submission;
    if (widget.controller.isThinking(widget.threadId)) {
      submission = widget.controller.steer(widget.threadId, value);
    } else {
      submission = widget.controller.sendPrompt(widget.threadId, value);
    }
    _scrollToBottom();
    await submission;
    _scrollToBottom();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final conversation = controller.conversation(widget.threadId);
    if (conversation == null) {
      return const Center(child: Text('Conversation not found'));
    }
    final items = controller.itemsByConversation[widget.threadId];
    final visibleItems = items
        ?.where((item) => item.kind != ItemKind.reasoning)
        .toList(growable: false);
    final thinking = controller.isThinking(widget.threadId);
    final pending = controller.pendingAttachments[widget.threadId] ?? const [];
    return Column(
      children: [
        _ConversationHeader(controller: controller, conversation: conversation),
        const Divider(height: 1),
        Expanded(
          child: visibleItems == null
              ? const Center(child: CircularProgressIndicator())
              : visibleItems.isEmpty
              ? _EmptyConversation(title: conversation.title)
              : ListView.separated(
                  key: ValueKey('timeline-${widget.threadId}'),
                  controller: _scroll,
                  padding: const EdgeInsets.fromLTRB(20, 18, 20, 12),
                  itemCount: visibleItems.length + (thinking ? 1 : 0),
                  separatorBuilder: (_, _) => const SizedBox(height: 10),
                  itemBuilder: (context, index) {
                    if (index == visibleItems.length) {
                      return Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 780),
                          child: const _ThinkingIndicator(),
                        ),
                      );
                    }
                    return Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 780),
                        child: TimelineCard(
                          key: ValueKey(visibleItems[index].id),
                          item: visibleItems[index],
                          controller: controller,
                        ),
                      ),
                    );
                  },
                ),
        ),
        _Composer(
          controller: controller,
          threadId: widget.threadId,
          textController: _composer,
          thinking: thinking,
          pending: pending,
          onAttach: _pickAttachment,
          onSubmit: _submit,
        ),
      ],
    );
  }
}

class _ConversationHeader extends StatelessWidget {
  const _ConversationHeader({
    required this.controller,
    required this.conversation,
  });

  final AppController controller;
  final Conversation conversation;

  @override
  Widget build(BuildContext context) {
    final host = controller.host(conversation.hostId);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 9),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  conversation.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 1),
                Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: host?.state == PresenceState.online
                            ? const Color(0xFF36A56B)
                            : Colors.grey,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        '${host?.name ?? 'No host'} · ${host?.state.name ?? 'offline'}',
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

@immutable
class _CupertinoMenuEntry<T> {
  const _CupertinoMenuEntry({
    required this.value,
    required this.label,
    this.icon,
    this.selected = false,
    this.destructive = false,
  });

  final T value;
  final String label;
  final IconData? icon;
  final bool selected;
  final bool destructive;
}

class _CupertinoMenuButton<T> extends StatefulWidget {
  const _CupertinoMenuButton({
    required this.tooltip,
    required this.entries,
    required this.onSelected,
    required this.child,
    this.enabled = true,
    super.key,
  });

  final String tooltip;
  final List<_CupertinoMenuEntry<T>> entries;
  final ValueChanged<T> onSelected;
  final Widget child;
  final bool enabled;

  @override
  State<_CupertinoMenuButton<T>> createState() =>
      _CupertinoMenuButtonState<T>();
}

class _CupertinoMenuButtonState<T> extends State<_CupertinoMenuButton<T>> {
  final _anchorKey = GlobalKey();
  OverlayEntry? _overlayEntry;

  void _closeMenu() {
    _overlayEntry?.remove();
    _overlayEntry = null;
  }

  void _toggleMenu() {
    if (!widget.enabled || widget.entries.isEmpty) return;
    if (_overlayEntry != null) {
      _closeMenu();
      return;
    }
    final anchor = _anchorKey.currentContext?.findRenderObject() as RenderBox?;
    final overlay = Overlay.of(context);
    final overlayBox = overlay.context.findRenderObject() as RenderBox?;
    if (anchor == null || overlayBox == null) return;
    final origin = overlayBox.globalToLocal(anchor.localToGlobal(Offset.zero));
    final anchorSize = anchor.size;
    final viewport = overlayBox.size;
    final menuWidth = anchorSize.width.clamp(210.0, 320.0);
    final menuHeight = widget.entries.length * 44.0 + 12;
    final left = (origin.dx + anchorSize.width - menuWidth).clamp(
      8.0,
      viewport.width - menuWidth - 8.0,
    );
    final below = origin.dy + anchorSize.height + 5;
    final top = below + menuHeight <= viewport.height - 8
        ? below
        : (origin.dy - menuHeight - 5).clamp(8.0, viewport.height - 8.0);
    _overlayEntry = OverlayEntry(
      builder: (overlayContext) => Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _closeMenu,
              child: const ColoredBox(color: Colors.transparent),
            ),
          ),
          Positioned(
            left: left,
            top: top,
            width: menuWidth,
            child: Material(
              type: MaterialType.transparency,
              child: Container(
                padding: const EdgeInsets.symmetric(vertical: 6),
                decoration: BoxDecoration(
                  color: const Color(0xFFF9F9F9),
                  borderRadius: BorderRadius.circular(13),
                  border: Border.all(
                    color: MellonColors.ink.withValues(alpha: 0.12),
                  ),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x24000000),
                      blurRadius: 24,
                      offset: Offset(0, 10),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final entry in widget.entries)
                      SizedBox(
                        height: 44,
                        width: double.infinity,
                        child: cupertino.CupertinoButton(
                          key: ValueKey('menu-${entry.label}'),
                          padding: const EdgeInsets.symmetric(horizontal: 13),
                          alignment: Alignment.centerLeft,
                          borderRadius: BorderRadius.zero,
                          onPressed: () {
                            _closeMenu();
                            widget.onSelected(entry.value);
                          },
                          child: Row(
                            children: [
                              if (entry.icon != null) ...[
                                Icon(
                                  entry.icon,
                                  size: 17,
                                  color: entry.destructive
                                      ? cupertino.CupertinoColors.systemRed
                                      : MellonColors.ink,
                                ),
                                const SizedBox(width: 10),
                              ],
                              Expanded(
                                child: Text(
                                  entry.label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: entry.destructive
                                        ? cupertino.CupertinoColors.systemRed
                                        : MellonColors.ink,
                                    fontSize: 14,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                              if (entry.selected)
                                const Icon(
                                  cupertino.CupertinoIcons.check_mark,
                                  size: 15,
                                  color: MellonColors.forest,
                                ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
    overlay.insert(_overlayEntry!);
  }

  @override
  void dispose() {
    _closeMenu();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    enabled: widget.enabled,
    label: widget.tooltip,
    child: Tooltip(
      message: widget.tooltip,
      child: GestureDetector(
        key: _anchorKey,
        behavior: HitTestBehavior.opaque,
        onTap: widget.enabled ? _toggleMenu : null,
        child: widget.child,
      ),
    ),
  );
}

class _CompactSelector extends StatelessWidget {
  const _CompactSelector({
    required this.tooltip,
    required this.icon,
    required this.value,
    required this.values,
    required this.onChanged,
    this.labels = const {},
    this.enabled = true,
    super.key,
  });
  final String tooltip;
  final IconData icon;
  final String value;
  final List<String> values;
  final Map<String, String> labels;
  final ValueChanged<String> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) => _CupertinoMenuButton<String>(
    tooltip: tooltip,
    enabled: enabled,
    onSelected: onChanged,
    entries: [
      for (final option in values)
        _CupertinoMenuEntry(
          value: option,
          label: labels[option] ?? option,
          selected: option == value,
        ),
    ],
    child: Opacity(
      opacity: enabled ? 1 : 0.45,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: '$tooltip. ${labels[value] ?? value}',
        child: Container(
          constraints: const BoxConstraints(minWidth: 40, minHeight: 36),
          padding: const EdgeInsets.symmetric(horizontal: 9),
          decoration: BoxDecoration(
            color: MellonColors.canvas,
            borderRadius: BorderRadius.circular(9),
          ),
          child: Row(
            children: [
              Icon(icon, size: 17),
              const SizedBox(width: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 118),
                child: Text(
                  labels[value] ?? value,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const Icon(cupertino.CupertinoIcons.chevron_down, size: 12),
            ],
          ),
        ),
      ),
    ),
  );
}

class _EmptyConversation extends StatelessWidget {
  const _EmptyConversation({required this.title});
  final String title;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.waving_hand_outlined, size: 32),
            const SizedBox(height: 14),
            Text(
              'Start “$title”',
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: 8),
            const Text(
              'Describe an outcome, attach a file, or ask the agent to inspect the selected workspace.',
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    ),
  );
}

class _ThinkingIndicator extends StatelessWidget {
  const _ThinkingIndicator();

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    label: 'Agent is working',
    child: Align(
      alignment: Alignment.centerLeft,
      child: Container(
        key: const ValueKey('thinking-indicator'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: MellonColors.mint,
          borderRadius: BorderRadius.circular(10),
        ),
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: 8),
            Text(
              'Working on it…',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
    ),
  );
}

class _Composer extends StatelessWidget {
  const _Composer({
    required this.controller,
    required this.threadId,
    required this.textController,
    required this.thinking,
    required this.pending,
    required this.onAttach,
    required this.onSubmit,
  });

  final AppController controller;
  final String threadId;
  final TextEditingController textController;
  final bool thinking;
  final List<AttachmentManifest> pending;
  final VoidCallback onAttach;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    final unavailable = controller.syncStatus != SyncStatus.connected;
    final conversation = controller.conversation(threadId);
    return Material(
      color: MellonColors.paper,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          6,
          16,
          14 + MediaQuery.paddingOf(context).bottom,
        ),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 780),
            child: DecoratedBox(
              key: const ValueKey('composer-surface'),
              decoration: BoxDecoration(
                color: const Color(0xFFF4F4F4),
                borderRadius: BorderRadius.circular(22),
                border: Border.all(
                  color: MellonColors.ink.withValues(alpha: 0.08),
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.06),
                    blurRadius: 16,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (pending.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 9, 12, 0),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Wrap(
                          spacing: 7,
                          runSpacing: 5,
                          children: [
                            for (final attachment in pending)
                              InputChip(
                                avatar: Icon(
                                  attachment.mimeType.startsWith('image/')
                                      ? Icons.image_outlined
                                      : Icons.attach_file,
                                  size: 17,
                                ),
                                label: Text(attachment.name),
                                onDeleted: () =>
                                    controller.removePendingAttachment(
                                      threadId,
                                      attachment.id,
                                    ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 6, 14, 0),
                    child: TextField(
                      key: const ValueKey('composer'),
                      controller: textController,
                      enabled: !unavailable,
                      minLines: 1,
                      maxLines: 6,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => onSubmit(),
                      decoration: InputDecoration(
                        filled: false,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        contentPadding: const EdgeInsets.symmetric(vertical: 8),
                        hintText: unavailable
                            ? 'Reconnect to continue'
                            : thinking
                            ? 'Steer the active turn…'
                            : 'Message the agent…',
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 0, 5, 4),
                    child: Row(
                      key: const ValueKey('composer-toolbar'),
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        IconButton(
                          key: const ValueKey('attachment-picker'),
                          tooltip: 'Attach image or file',
                          onPressed: unavailable ? null : onAttach,
                          icon: const Icon(Icons.add, size: 21),
                        ),
                        _CompactSelector(
                          key: const ValueKey('composer-model-selector'),
                          tooltip: 'Select model',
                          icon: Icons.auto_awesome_outlined,
                          value: conversation?.model ?? '',
                          values: AppController.availableModels,
                          labels: const {'': 'Codex default'},
                          enabled: !unavailable && conversation != null,
                          onChanged: (value) =>
                              controller.setConversationModel(threadId, value),
                        ),
                        const Spacer(),
                        if (thinking)
                          IconButton(
                            key: const ValueKey('interrupt-turn'),
                            tooltip: 'Interrupt turn',
                            onPressed: () => controller.interrupt(threadId),
                            icon: const Icon(Icons.stop_rounded, size: 19),
                          ),
                        IconButton.filled(
                          key: const ValueKey('send-message'),
                          tooltip: thinking
                              ? 'Send steering message'
                              : 'Send message',
                          onPressed: unavailable ? null : onSubmit,
                          icon: Icon(
                            thinking ? Icons.turn_right : Icons.arrow_upward,
                            size: 19,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class TestModeBadge extends StatelessWidget {
  const TestModeBadge({
    required this.fakeApi,
    required this.syntheticAuth,
    super.key,
  });

  final bool fakeApi;
  final bool syntheticAuth;

  @override
  Widget build(BuildContext context) => Semantics(
    label: fakeApi
        ? 'Non-production fake API enabled'
        : 'Non-production synthetic identity enabled',
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: MellonColors.gold.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(99),
        border: Border.all(color: MellonColors.ink.withValues(alpha: 0.16)),
      ),
      child: Text(
        fakeApi ? 'TEST BACKEND' : 'SYNTHETIC IDENTITY',
        style: const TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w900,
          letterSpacing: .7,
        ),
      ),
    ),
  );
}

class TestModeBanner extends StatelessWidget {
  const TestModeBanner({required this.controller, super.key});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    if (!controller.fakeApiEnabled && !controller.syntheticAuthEnabled) {
      return const SizedBox.shrink();
    }
    return ColoredBox(
      color: MellonColors.gold.withValues(alpha: 0.36),
      child: SizedBox(
        width: double.infinity,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          child: Center(
            child: TestModeBadge(
              fakeApi: controller.fakeApiEnabled,
              syntheticAuth: controller.syntheticAuthEnabled,
            ),
          ),
        ),
      ),
    );
  }
}

class SyncBanner extends StatelessWidget {
  const SyncBanner({required this.controller, super.key});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    if (controller.syncStatus == SyncStatus.connected) {
      return const SizedBox.shrink();
    }
    final revoked = controller.syncStatus == SyncStatus.revoked;
    final reconnecting = controller.syncStatus == SyncStatus.reconnecting;
    return Material(
      color: revoked
          ? Theme.of(context).colorScheme.errorContainer
          : MellonColors.gold.withValues(alpha: 0.65),
      child: Semantics(
        liveRegion: true,
        label: revoked
            ? 'This device is revoked'
            : reconnecting
            ? 'Reconnecting'
            : 'Offline',
        child: SizedBox(
          width: double.infinity,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  revoked ? Icons.phonelink_erase : Icons.cloud_off,
                  size: 18,
                ),
                const SizedBox(width: 9),
                Flexible(
                  child: Text(
                    revoked
                        ? 'This device was revoked and can no longer connect.'
                        : reconnecting
                        ? 'Reconnecting and reconciling agent state…'
                        : 'Connection lost. Your confirmed work remains safe.',
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
                if (!revoked) ...[
                  const SizedBox(width: 10),
                  TextButton(
                    key: const ValueKey('reconnect'),
                    onPressed: reconnecting ? null : controller.reconnect,
                    child: const Text('Reconnect'),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class DevicesPage extends StatelessWidget {
  const DevicesPage({required this.controller, super.key});
  final AppController controller;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: controller,
    builder: (context, _) => _build(context),
  );

  Widget _build(BuildContext context) {
    final content = ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Row(
          children: [
            IconButton(
              tooltip: 'Back to conversations',
              onPressed: () => context.go('/'),
              icon: const Icon(Icons.arrow_back),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Devices & hosts',
                style: Theme.of(context).textTheme.headlineSmall,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          'Every browser, phone, and execution host is enrolled independently. Revoke anything you do not recognize.',
          style: Theme.of(context).textTheme.bodyLarge,
        ),
        const SizedBox(height: 24),
        Card(
          color: MellonColors.mint.withValues(alpha: 0.58),
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              runAlignment: WrapAlignment.center,
              spacing: 18,
              runSpacing: 12,
              children: [
                SizedBox(
                  width: 430,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Pair another device',
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        'Codes are account-bound, single-use, and expire shortly.',
                      ),
                    ],
                  ),
                ),
                if (controller.pairingCode == null)
                  FilledButton.icon(
                    key: const ValueKey('create-pairing-code'),
                    onPressed: controller.createPairingCode,
                    icon: const Icon(Icons.qr_code_2),
                    label: const Text('Create pairing code'),
                  )
                else
                  Semantics(
                    label: 'Pairing code ${controller.pairingCode}',
                    child: SelectableText(
                      controller.pairingCode!,
                      key: const ValueKey('pairing-code'),
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 22,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 1.4,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 28),
        Text('Devices', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 10),
        for (final device in controller.devices)
          Padding(
            padding: const EdgeInsets.only(bottom: 9),
            child: _ManagementTile(
              key: ValueKey('device-${device.id}'),
              icon: device.platform == 'Web'
                  ? Icons.language
                  : Icons.phone_iphone,
              title: device.name,
              subtitle:
                  '${device.platform} · ${device.role}${device.current ? ' · this device' : ''}',
              status: device.revoked ? 'Revoked' : 'Active',
              revoked: device.revoked,
              onRevoke: () => _confirm(
                context,
                title: 'Revoke ${device.name}?',
                body: device.current
                    ? 'This browser will immediately lose access and must be enrolled again.'
                    : 'This device will immediately lose access.',
                action: () => controller.revokeDevice(device),
              ),
            ),
          ),
        const SizedBox(height: 24),
        Text('Execution hosts', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 10),
        for (final host in controller.hosts)
          Padding(
            padding: const EdgeInsets.only(bottom: 9),
            child: _ManagementTile(
              key: ValueKey('host-${host.id}'),
              icon: Icons.dns_outlined,
              title: host.name,
              subtitle:
                  '${host.platform} · last seen ${_relativeTime(host.lastSeen)}',
              status: host.revoked ? 'Revoked' : host.state.name,
              revoked: host.revoked,
              onRevoke: () => _confirm(
                context,
                title: 'Revoke ${host.name}?',
                body:
                    'Projects assigned to this host cannot start work until another host is selected.',
                action: () => controller.revokeHost(host),
              ),
            ),
          ),
        const SizedBox(height: 40),
      ],
    );
    return Scaffold(
      body: Column(
        children: [
          TestModeBanner(controller: controller),
          SyncBanner(controller: controller),
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 940),
                child: content,
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _relativeTime(DateTime time) {
    final difference = DateTime.now().difference(time);
    if (difference.inMinutes < 2) return 'just now';
    if (difference.inHours < 1) return '${difference.inMinutes}m ago';
    if (difference.inDays < 1) return '${difference.inHours}h ago';
    return '${difference.inDays}d ago';
  }

  Future<void> _confirm(
    BuildContext context, {
    required String title,
    required String body,
    required Future<void> Function() action,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: MellonColors.danger),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Revoke'),
          ),
        ],
      ),
    );
    if (confirmed == true) await action();
  }
}

class _ManagementTile extends StatelessWidget {
  const _ManagementTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.status,
    required this.revoked,
    required this.onRevoke,
    super.key,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String status;
  final bool revoked;
  final VoidCallback onRevoke;

  @override
  Widget build(BuildContext context) => Card(
    child: ListTile(
      minTileHeight: 74,
      leading: CircleAvatar(
        backgroundColor: MellonColors.canvas,
        child: Icon(icon, color: MellonColors.ink),
      ),
      title: Text(title, style: const TextStyle(fontWeight: FontWeight.w800)),
      subtitle: Text(subtitle),
      trailing: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        children: [
          Text(
            status,
            style: TextStyle(
              color: revoked ? MellonColors.danger : MellonColors.moss,
              fontWeight: FontWeight.w800,
            ),
          ),
          if (!revoked)
            TextButton(onPressed: onRevoke, child: const Text('Revoke')),
        ],
      ),
    ),
  );
}

class _BrandMark extends StatelessWidget {
  const _BrandMark({required this.dark});
  final bool dark;

  @override
  Widget build(BuildContext context) => Semantics(
    label: 'Mellon Chat',
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            color: dark ? MellonColors.forest : Colors.white,
            borderRadius: BorderRadius.circular(11),
          ),
          child: Icon(
            Icons.spa,
            size: 20,
            color: dark ? Colors.white : MellonColors.forest,
          ),
        ),
        const SizedBox(width: 10),
        Text(
          'MELLON',
          style: TextStyle(
            color: dark ? MellonColors.ink : Colors.white,
            fontSize: 17,
            letterSpacing: 2,
            fontWeight: FontWeight.w900,
          ),
        ),
      ],
    ),
  );
}
