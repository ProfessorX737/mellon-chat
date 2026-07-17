import 'package:flutter/material.dart';

import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:fluffychat/ai_stream/agent_subchat.dart';
import 'package:fluffychat/ai_stream/ai_stream_model.dart';
import 'package:fluffychat/config/themes.dart';
import 'package:fluffychat/l10n/l10n.dart';
import 'package:fluffychat/pages/chat/chat.dart';
import 'package:fluffychat/utils/date_time_extension.dart';
import 'package:fluffychat/utils/matrix_sdk_extensions/matrix_locals.dart';
import 'package:fluffychat/utils/sync_status_localization.dart';
import 'package:fluffychat/widgets/avatar.dart';
import 'package:fluffychat/widgets/presence_builder.dart';

String _agentStatusLabel(AIStreamStatus? status) => switch (status) {
  AIStreamStatus.queued ||
  AIStreamStatus.thinking ||
  AIStreamStatus.streaming ||
  AIStreamStatus.tool => 'Running',
  AIStreamStatus.needsInput => 'Needs input',
  AIStreamStatus.blocked => 'Blocked',
  AIStreamStatus.failed => 'Failed',
  AIStreamStatus.cancelled => 'Cancelled',
  AIStreamStatus.interrupted => 'Interrupted',
  AIStreamStatus.complete || null => 'Ready',
};

bool _agentStatusIsRunning(AIStreamStatus? status) => switch (status) {
  AIStreamStatus.queued ||
  AIStreamStatus.thinking ||
  AIStreamStatus.streaming ||
  AIStreamStatus.tool => true,
  _ => false,
};

Color _agentStatusColor(BuildContext context, AIStreamStatus? status) =>
    switch (status) {
      AIStreamStatus.queued ||
      AIStreamStatus.thinking ||
      AIStreamStatus.streaming ||
      AIStreamStatus.tool => const Color(0xFF10A37F),
      AIStreamStatus.needsInput => const Color(0xFFB45309),
      AIStreamStatus.blocked ||
      AIStreamStatus.failed ||
      AIStreamStatus.interrupted => Theme.of(context).colorScheme.error,
      AIStreamStatus.cancelled ||
      AIStreamStatus.complete ||
      null => Theme.of(context).colorScheme.outline,
    };

class ChatAppBarTitle extends StatelessWidget {
  final ChatController controller;
  const ChatAppBarTitle(this.controller, {super.key});

  @override
  Widget build(BuildContext context) {
    final room = controller.room;
    final roomName = room.getLocalizedDisplayname(
      MatrixLocals(L10n.of(context)),
    );
    final threadTitle = controller.activeSubchatTitle;
    if (controller.selectedEvents.isNotEmpty) {
      return Text(
        controller.selectedEvents.length.toString(),
        style: TextStyle(
          color: Theme.of(context).colorScheme.onTertiaryContainer,
        ),
      );
    }
    if (isLikelyAgentRoom(room)) {
      final taskTitle = threadTitle == null
          ? roomName
          : isDefaultAgentSubchatTitle(threadTitle)
          ? 'New task'
          : threadTitle;
      return ValueListenableBuilder<AIStreamStatus?>(
        valueListenable: controller.botStatusListenable,
        builder: (context, status, _) {
          final statusLabel = _agentStatusLabel(status);
          final isRunning = _agentStatusIsRunning(status);
          return Semantics(
            identifier: 'mellon.chat.header',
            container: true,
            label: '$taskTitle, $statusLabel',
            child: InkWell(
              hoverColor: Colors.transparent,
              splashColor: Colors.transparent,
              highlightColor: Colors.transparent,
              onTap: controller.isArchived
                  ? null
                  : () => FluffyThemes.isThreeColumnMode(context)
                        ? controller.toggleDisplayChatDetailsColumn()
                        : context.go('/rooms/${room.id}/details'),
              child: Row(
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.onSurface,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      Icons.auto_awesome_rounded,
                      size: 18,
                      color: Theme.of(context).colorScheme.surface,
                    ),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Semantics(
                          identifier: 'mellon.chat.header.title',
                          header: true,
                          child: Text(
                            taskTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(height: 1),
                        Row(
                          children: [
                            Container(
                              width: 6,
                              height: 6,
                              decoration: BoxDecoration(
                                color: isRunning
                                    ? const Color(0xFF10A37F)
                                    : _agentStatusColor(context, status),
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                status != null &&
                                        status != AIStreamStatus.complete
                                    ? statusLabel
                                    : controller.activeThreadId == null
                                    ? 'Agent workspace'
                                    : roomName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Theme.of(context).colorScheme.outline,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );
    }
    return InkWell(
      hoverColor: Colors.transparent,
      splashColor: Colors.transparent,
      highlightColor: Colors.transparent,
      onTap: controller.isArchived
          ? null
          : () => FluffyThemes.isThreeColumnMode(context)
                ? controller.toggleDisplayChatDetailsColumn()
                : context.go('/rooms/${room.id}/details'),
      child: Row(
        children: [
          Hero(
            tag: 'content_banner',
            child: Avatar(mxContent: room.avatar, name: roomName, size: 32),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: .start,
              children: [
                Text(
                  threadTitle ?? roomName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 16),
                ),
                if (controller.activeThreadId != null)
                  Text(
                    roomName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.outline,
                    ),
                  )
                else
                  StreamBuilder(
                    stream: room.client.onSyncStatus.stream,
                    builder: (context, snapshot) {
                      final status =
                          room.client.onSyncStatus.value ??
                          const SyncStatusUpdate(SyncStatus.waitingForResponse);
                      final hide =
                          FluffyThemes.isColumnMode(context) ||
                          (room.client.onSync.value != null &&
                              status.status != SyncStatus.error &&
                              room.client.prevBatch != null);
                      return AnimatedSize(
                        duration: FluffyThemes.animationDuration,
                        child: hide
                            ? PresenceBuilder(
                                userId: room.directChatMatrixID,
                                builder: (context, presence) {
                                  final lastActiveTimestamp =
                                      presence?.lastActiveTimestamp;
                                  final style = TextStyle(
                                    fontSize: 12,
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.outline,
                                  );
                                  if (presence?.currentlyActive == true) {
                                    return Text(
                                      L10n.of(context).currentlyActive,
                                      style: style,
                                    );
                                  }
                                  if (lastActiveTimestamp != null) {
                                    return Text(
                                      L10n.of(context).lastActiveAgo(
                                        lastActiveTimestamp.localizedTimeShort(
                                          context,
                                        ),
                                      ),
                                      style: style,
                                    );
                                  }
                                  return const SizedBox.shrink();
                                },
                              )
                            : Row(
                                children: [
                                  SizedBox.square(
                                    dimension: 10,
                                    child: CircularProgressIndicator.adaptive(
                                      strokeWidth: 1,
                                      value: status.progress,
                                      valueColor: status.error != null
                                          ? AlwaysStoppedAnimation<Color>(
                                              Theme.of(
                                                context,
                                              ).colorScheme.error,
                                            )
                                          : null,
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  Expanded(
                                    child: Text(
                                      status.calcLocalizedString(context),
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: status.error != null
                                            ? Theme.of(
                                                context,
                                              ).colorScheme.error
                                            : null,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                      );
                    },
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
