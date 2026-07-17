import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

class EmptyPage extends StatelessWidget {
  const EmptyPage({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      // Add invisible appbar to make status bar on Android tablets bright.
      appBar: AppBar(
        automaticallyImplyLeading: false,
        elevation: 0,
        backgroundColor: Colors.transparent,
      ),
      extendBodyBehindAppBar: true,
      body: Semantics(
        identifier: 'mellon.workspace.empty',
        container: true,
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(32),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 620),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    width: 52,
                    height: 52,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.onSurface,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    padding: const EdgeInsets.all(11),
                    child: Image.asset(
                      'assets/logo_transparent.png',
                      color: theme.colorScheme.surface,
                      filterQuality: FilterQuality.medium,
                    ),
                  ),
                  const SizedBox(height: 24),
                  Text(
                    'What can Mellon help you work on?',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.5,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'Start a focused task, attach context, and keep every result in one conversation.',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyLarge?.copyWith(
                      color: theme.colorScheme.outline,
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 28),
                  Semantics(
                    identifier: 'mellon.workspace.new_conversation',
                    button: true,
                    child: FilledButton.icon(
                      onPressed: () => context.go('/rooms/newprivatechat'),
                      icon: const Icon(Icons.add_rounded, size: 19),
                      label: const Text('Start a new conversation'),
                    ),
                  ),
                  const SizedBox(height: 32),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 10,
                    runSpacing: 10,
                    children: const [
                      _CapabilityChip(
                        icon: Icons.attach_file_rounded,
                        label: 'Files & images',
                      ),
                      _CapabilityChip(
                        icon: Icons.checklist_rounded,
                        label: 'Long-running tasks',
                      ),
                      _CapabilityChip(
                        icon: Icons.terminal_rounded,
                        label: 'Tools & progress',
                      ),
                    ],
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

class _CapabilityChip extends StatelessWidget {
  final IconData icon;
  final String label;

  const _CapabilityChip({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 17, color: theme.colorScheme.outline),
          const SizedBox(width: 7),
          Text(label, style: theme.textTheme.bodySmall),
        ],
      ),
    );
  }
}
