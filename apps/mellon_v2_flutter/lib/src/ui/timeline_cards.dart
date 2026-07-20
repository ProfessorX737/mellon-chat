import 'package:flutter/material.dart';

import '../models.dart';
import '../state/app_controller.dart';
import 'mellon_theme.dart';

class TimelineCard extends StatelessWidget {
  const TimelineCard({required this.item, required this.controller, super.key});

  final TimelineItem item;
  final AppController controller;

  @override
  Widget build(BuildContext context) => switch (item.kind) {
    ItemKind.userMessage => _MessageCard(item: item, user: true),
    ItemKind.assistantMessage => _MessageCard(item: item, user: false),
    ItemKind.reasoning => _ReasoningCard(item: item),
    ItemKind.plan => _PlanCard(item: item),
    ItemKind.command => _CommandCard(item: item),
    ItemKind.tool => _ToolCard(item: item),
    ItemKind.fileChange => _FileCard(item: item),
    ItemKind.diff => _DiffCard(item: item),
    ItemKind.approval => _ApprovalCard(item: item, controller: controller),
    ItemKind.image => _ArtifactCard(
      item: item,
      image: true,
      controller: controller,
    ),
    ItemKind.artifact => _ArtifactCard(
      item: item,
      image: false,
      controller: controller,
    ),
    ItemKind.error => _ErrorCard(item: item),
  };
}

class _MessageCard extends StatelessWidget {
  const _MessageCard({required this.item, required this.user});

  final TimelineItem item;
  final bool user;

  @override
  Widget build(BuildContext context) => Semantics(
    label: user ? 'Your message' : 'Assistant message',
    child: Align(
      alignment: user ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 700),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        decoration: BoxDecoration(
          color: user ? MellonColors.forest : Colors.white,
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(20),
            topRight: const Radius.circular(20),
            bottomLeft: Radius.circular(user ? 20 : 5),
            bottomRight: Radius.circular(user ? 5 : 20),
          ),
          border: user
              ? null
              : Border.all(color: MellonColors.ink.withValues(alpha: 0.09)),
        ),
        child: SelectableText(
          item.text,
          style: Theme.of(context).textTheme.bodyLarge?.copyWith(
            color: user ? Colors.white : MellonColors.ink,
          ),
        ),
      ),
    ),
  );
}

class _ReasoningCard extends StatelessWidget {
  const _ReasoningCard({required this.item});

  final TimelineItem item;

  @override
  Widget build(BuildContext context) => Semantics(
    label: 'Reasoning summary',
    child: Card(
      color: MellonColors.mint.withValues(alpha: 0.62),
      child: ExpansionTile(
        leading: const Icon(Icons.psychology_alt_outlined),
        title: const Text('Reasoning summary'),
        subtitle: Text(item.text),
        childrenPadding: const EdgeInsets.fromLTRB(18, 0, 18, 16),
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              (item.data['detail'] ??
                      'A concise progress summary is shown while private chain-of-thought remains protected.')
                  .toString(),
            ),
          ),
        ],
      ),
    ),
  );
}

class _PlanCard extends StatelessWidget {
  const _PlanCard({required this.item});

  final TimelineItem item;

  @override
  Widget build(BuildContext context) {
    final steps = (item.data['steps'] as List? ?? const [])
        .map((step) => step.toString())
        .toList();
    final completed = (item.data['completedSteps'] as num?)?.toInt() ?? 0;
    return _LabeledCard(
      icon: Icons.route_outlined,
      label: (item.data['title'] ?? 'Plan').toString(),
      accent: MellonColors.moss,
      child: Column(
        children: [
          for (var index = 0; index < steps.length; index++)
            Padding(
              padding: const EdgeInsets.only(top: 9),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    index < completed
                        ? Icons.check_circle
                        : index == completed
                        ? Icons.adjust
                        : Icons.circle_outlined,
                    size: 19,
                    color: index <= completed
                        ? MellonColors.moss
                        : MellonColors.ink.withValues(alpha: 0.35),
                  ),
                  const SizedBox(width: 10),
                  Expanded(child: Text(steps[index])),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _CommandCard extends StatelessWidget {
  const _CommandCard({required this.item});

  final TimelineItem item;

  @override
  Widget build(BuildContext context) {
    final status = (item.data['status'] ?? 'running').toString();
    return _LabeledCard(
      icon: Icons.terminal,
      label: 'Command · $status',
      accent: MellonColors.ink,
      trailing: _StatusPill(status: status),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _CodeBlock(text: (item.data['command'] ?? '').toString()),
          if ((item.data['output'] ?? '').toString().isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              item.data['output'].toString(),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ],
      ),
    );
  }
}

class _ToolCard extends StatelessWidget {
  const _ToolCard({required this.item});
  final TimelineItem item;

  @override
  Widget build(BuildContext context) => _LabeledCard(
    icon: Icons.build_circle_outlined,
    label: (item.data['name'] ?? 'Tool call').toString(),
    accent: MellonColors.tangerine,
    child: Text(
      (item.data['summary'] ?? item.data['arguments'] ?? 'Tool completed.')
          .toString(),
    ),
  );
}

class _FileCard extends StatelessWidget {
  const _FileCard({required this.item});
  final TimelineItem item;

  @override
  Widget build(BuildContext context) => _LabeledCard(
    icon: Icons.description_outlined,
    label: 'File change',
    accent: MellonColors.moss,
    child: Row(
      children: [
        Expanded(
          child: Text(
            (item.data['path'] ?? 'File').toString(),
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
        Text((item.data['status'] ?? 'modified').toString()),
      ],
    ),
  );
}

class _DiffCard extends StatelessWidget {
  const _DiffCard({required this.item});
  final TimelineItem item;

  @override
  Widget build(BuildContext context) => _LabeledCard(
    icon: Icons.difference_outlined,
    label: (item.data['path'] ?? 'Diff').toString(),
    accent: MellonColors.moss,
    trailing: Text(
      '+${item.data['added'] ?? 0}  −${item.data['removed'] ?? 0}',
      style: const TextStyle(
        color: MellonColors.moss,
        fontWeight: FontWeight.w800,
      ),
    ),
    child: _CodeBlock(text: (item.data['diff'] ?? '').toString()),
  );
}

class _ApprovalCard extends StatelessWidget {
  const _ApprovalCard({required this.item, required this.controller});

  final TimelineItem item;
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final decision = (item.data['decision'] ?? 'pending').toString();
    final pending = decision == 'pending';
    final digest = (item.data['actionDigest'] ?? '').toString();
    return Semantics(
      label: 'Approval request. ${item.data['title']}',
      child: Card(
        key: ValueKey('approval-${item.id}'),
        color: MellonColors.gold.withValues(alpha: 0.24),
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.shield_outlined, color: MellonColors.ink),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      (item.data['title'] ?? 'Approval required').toString(),
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  _StatusPill(status: decision),
                ],
              ),
              const SizedBox(height: 12),
              Text((item.data['detail'] ?? '').toString()),
              const SizedBox(height: 12),
              Wrap(
                spacing: 16,
                runSpacing: 6,
                children: [
                  _Meta(label: 'Host', value: item.data['host']),
                  _Meta(label: 'Expires', value: item.data['expiresAt']),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                'Action digest',
                style: Theme.of(context).textTheme.labelSmall,
              ),
              SelectableText(
                digest,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  color: MellonColors.ink,
                ),
              ),
              if (pending) ...[
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    OutlinedButton(
                      key: ValueKey('deny-${item.id}'),
                      onPressed: () => controller.decideApproval(item, false),
                      child: const Text('Deny'),
                    ),
                    const SizedBox(width: 10),
                    FilledButton.icon(
                      key: ValueKey('accept-${item.id}'),
                      onPressed: () => controller.decideApproval(item, true),
                      icon: const Icon(Icons.check),
                      label: const Text('Approve once'),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _ArtifactCard extends StatelessWidget {
  const _ArtifactCard({
    required this.item,
    required this.image,
    required this.controller,
  });
  final TimelineItem item;
  final bool image;
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final name = (item.data['name'] ?? (image ? 'Generated image' : 'Artifact'))
        .toString();
    return _LabeledCard(
      icon: image ? Icons.image_outlined : Icons.inventory_2_outlined,
      label: image ? 'Image' : 'Artifact',
      accent: MellonColors.tangerine,
      child: Row(
        children: [
          Container(
            width: 54,
            height: 54,
            decoration: BoxDecoration(
              color: MellonColors.tangerine.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(image ? Icons.landscape_outlined : Icons.code_outlined),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name, style: const TextStyle(fontWeight: FontWeight.w800)),
                Text(
                  '${item.data['mimeType'] ?? 'application/octet-stream'} · ${item.data['size'] ?? 0} bytes',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
          TextButton(
            key: ValueKey('open-artifact-${item.id}'),
            onPressed: () => showDialog<void>(
              context: context,
              builder: (context) =>
                  _ArtifactViewerDialog(item: item, controller: controller),
            ),
            child: const Text('Open'),
          ),
        ],
      ),
    );
  }
}

class _ArtifactViewerDialog extends StatefulWidget {
  const _ArtifactViewerDialog({required this.item, required this.controller});
  final TimelineItem item;
  final AppController controller;

  @override
  State<_ArtifactViewerDialog> createState() => _ArtifactViewerDialogState();
}

class _ArtifactViewerDialogState extends State<_ArtifactViewerDialog> {
  late final Future<DownloadedArtifact> _download = widget.controller
      .downloadArtifact(widget.item);

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text((widget.item.data['name'] ?? 'Artifact').toString()),
    content: SizedBox(
      width: 560,
      child: FutureBuilder<DownloadedArtifact>(
        future: _download,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const SizedBox(
              height: 180,
              child: Center(child: CircularProgressIndicator()),
            );
          }
          if (snapshot.hasError) {
            return Semantics(
              liveRegion: true,
              child: Text(
                'The authenticated artifact could not be verified (${snapshot.error.runtimeType}).',
              ),
            );
          }
          final artifact = snapshot.requireData;
          if (artifact.mimeType.startsWith('image/')) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 420),
                  child: Image.memory(
                    artifact.bytes,
                    key: const ValueKey('verified-artifact-image'),
                    fit: BoxFit.contain,
                    semanticLabel: 'Verified generated image ${artifact.name}',
                  ),
                ),
                const SizedBox(height: 12),
                Text('${artifact.mimeType} · ${artifact.bytes.length} bytes'),
              ],
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(Icons.verified_outlined, color: MellonColors.moss),
              const SizedBox(height: 10),
              Text(
                '${artifact.name}\n${artifact.mimeType} · ${artifact.bytes.length} bytes',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 12),
              SelectableText(
                artifact.sha256,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
              const SizedBox(height: 12),
              const Text(
                'Verified bytes are held in this authenticated session. Use the platform share/save action when enabled by the production build.',
              ),
            ],
          );
        },
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Close'),
      ),
    ],
  );
}

class _ErrorCard extends StatelessWidget {
  const _ErrorCard({required this.item});
  final TimelineItem item;

  @override
  Widget build(BuildContext context) => _LabeledCard(
    icon: Icons.error_outline,
    label: 'Task failed',
    accent: MellonColors.danger,
    child: Text(
      item.text.isEmpty ? 'An unexpected error occurred.' : item.text,
    ),
  );
}

class _LabeledCard extends StatelessWidget {
  const _LabeledCard({
    required this.icon,
    required this.label,
    required this.accent,
    required this.child,
    this.trailing,
  });

  final IconData icon;
  final String label;
  final Color accent;
  final Widget child;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    label: label,
    child: Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 20, color: accent),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    label,
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                ),
                ?trailing,
              ],
            ),
            const SizedBox(height: 12),
            child,
          ],
        ),
      ),
    ),
  );
}

class _CodeBlock extends StatelessWidget {
  const _CodeBlock({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(13),
    decoration: BoxDecoration(
      color: MellonColors.ink,
      borderRadius: BorderRadius.circular(12),
    ),
    child: SelectableText(
      text,
      style: const TextStyle(
        color: Color(0xFFE4EEE9),
        fontFamily: 'monospace',
        fontSize: 13,
        height: 1.45,
      ),
    ),
  );
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.status});
  final String status;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
    decoration: BoxDecoration(
      color: MellonColors.ink.withValues(alpha: 0.08),
      borderRadius: BorderRadius.circular(99),
    ),
    child: Text(
      status,
      style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800),
    ),
  );
}

class _Meta extends StatelessWidget {
  const _Meta({required this.label, required this.value});
  final String label;
  final Object? value;

  @override
  Widget build(BuildContext context) => Text.rich(
    TextSpan(
      children: [
        TextSpan(
          text: '$label  ',
          style: const TextStyle(fontWeight: FontWeight.w800),
        ),
        TextSpan(text: (value ?? '—').toString()),
      ],
    ),
    style: Theme.of(context).textTheme.bodySmall,
  );
}
