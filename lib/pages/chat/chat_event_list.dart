import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'package:collection/collection.dart';
import 'package:scroll_to_index/scroll_to_index.dart';

import 'package:fluffychat/ai_stream/agent_subchat.dart';
import 'package:fluffychat/ai_stream/ai_streaming_indicator.dart';
import 'package:fluffychat/config/themes.dart';
import 'package:fluffychat/l10n/l10n.dart';
import 'package:fluffychat/pages/chat/chat.dart';
import 'package:fluffychat/pages/chat/events/message.dart';
import 'package:fluffychat/pages/chat/seen_by_row.dart';
import 'package:fluffychat/pages/chat/typing_indicators.dart';
import 'package:fluffychat/utils/account_config.dart';
import 'package:fluffychat/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';
import 'package:fluffychat/utils/platform_infos.dart';

class ChatEventList extends StatelessWidget {
  final ChatController controller;

  const ChatEventList({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    final timeline = controller.timeline;

    if (timeline == null) {
      return const Center(child: CupertinoActivityIndicator());
    }
    if (controller.showInitialSubchatLoading) {
      return const Center(child: CupertinoActivityIndicator());
    }
    final theme = Theme.of(context);

    final colors = [theme.secondaryBubbleColor, theme.bubbleColor];

    final horizontalPadding = FluffyThemes.isColumnMode(context) ? 8.0 : 0.0;

    final events = timeline.events.filterByVisibleInGui(
      threadId: controller.activeThreadId,
    );
    if (events.isEmpty && controller.activeThreadShouldUseAgentSubchatUi) {
      return _AgentEmptyConversation(
        controller,
        canRefresh: timeline.canRequestFuture,
      );
    }
    final animateInEventIndex = controller.animateInEventIndex;

    // create a map of eventId --> index to greatly improve performance of
    // ListView's findChildIndexCallback
    final thisEventsKeyMap = <String, int>{};
    for (var i = 0; i < events.length; i++) {
      thisEventsKeyMap[events[i].eventId] = i;
    }

    final hasWallpaper =
        controller.room.client.applicationAccountConfig.wallpaperUrl != null;

    return SelectionArea(
      child: ListView.custom(
        padding: EdgeInsets.only(
          top: 16,
          bottom: 8,
          left: horizontalPadding,
          right: horizontalPadding,
        ),
        reverse: true,
        controller: controller.scrollController,
        keyboardDismissBehavior: PlatformInfos.isIOS
            ? ScrollViewKeyboardDismissBehavior.onDrag
            : ScrollViewKeyboardDismissBehavior.manual,
        childrenDelegate: SliverChildBuilderDelegate(
          (BuildContext context, int i) {
            // Footer to display typing indicator and read receipts:
            if (i == 0) {
              if (timeline.canRequestFuture) {
                if (controller.activeThreadId != null) {
                  return Column(
                    mainAxisSize: .min,
                    children: [
                      SeenByRow(controller),
                      _ConversationActivityIndicator(controller),
                      if (events.isEmpty)
                        Center(
                          child: TextButton.icon(
                            onPressed: controller.refreshActiveThread,
                            icon: const Icon(Icons.sync_outlined),
                            label: const Text('Refresh thread'),
                          ),
                        ),
                    ],
                  );
                }
                return Center(
                  child: TextButton.icon(
                    onPressed: timeline.isRequestingFuture
                        ? null
                        : controller.requestFuture,
                    icon: timeline.isRequestingFuture
                        ? CircularProgressIndicator.adaptive(strokeWidth: 2)
                        : const Icon(Icons.arrow_downward_outlined),
                    label: Text(L10n.of(context).loadMore),
                  ),
                );
              }
              return Column(
                mainAxisSize: .min,
                children: [
                  SeenByRow(controller),
                  _ConversationActivityIndicator(controller),
                ],
              );
            }

            // Request history button or progress indicator:
            if (i == events.length + 1) {
              if (controller.activeThreadId != null ||
                  !timeline.canRequestHistory) {
                return const SizedBox.shrink();
              }
              return Center(
                child: TextButton.icon(
                  onPressed:
                      controller.historyRequestInFlight ||
                          timeline.isRequestingHistory
                      ? null
                      : controller.requestHistory,
                  icon:
                      controller.historyRequestInFlight ||
                          timeline.isRequestingHistory
                      ? CircularProgressIndicator.adaptive(strokeWidth: 2)
                      : const Icon(Icons.arrow_upward_outlined),
                  label: Text(L10n.of(context).loadMore),
                ),
              );
            }
            i--;

            // The message at this index:
            final event = events[i];
            final animateIn =
                animateInEventIndex != null &&
                timeline.events.length > animateInEventIndex &&
                event == timeline.events[animateInEventIndex];

            final nextEvent = i + 1 < events.length ? events[i + 1] : null;
            final previousEvent = i > 0 ? events[i - 1] : null;

            // Collapsed state event
            final canExpand =
                event.isCollapsedState &&
                nextEvent?.isCollapsedState == true &&
                previousEvent?.isCollapsedState != true;
            final isCollapsed =
                event.isCollapsedState &&
                previousEvent?.isCollapsedState == true &&
                !controller.expandedEventIds.contains(event.eventId);

            return AutoScrollTag(
              key: ValueKey(event.eventId),
              index: i,
              controller: controller.scrollController,
              child: Message(
                event,
                animateIn: animateIn,
                resetAnimateIn: () {
                  controller.animateInEventIndex = null;
                },
                onSwipe: () => controller.replyAction(replyTo: event),
                onInfoTab: controller.showEventInfo,
                onMention: () => controller.sendController.text +=
                    '${event.senderFromMemoryOrFallback.mention} ',
                highlightMarker:
                    controller.scrollToEventIdMarker == event.eventId,
                onSelect: controller.onSelectMessage,
                scrollToEventId: (String eventId) =>
                    controller.scrollToEventId(eventId),
                longPressSelect: controller.selectedEvents.isNotEmpty,
                selected: controller.selectedEvents.any(
                  (e) => e.eventId == event.eventId,
                ),
                singleSelected:
                    controller.selectedEvents.singleOrNull?.eventId ==
                    event.eventId,
                onEdit: () => controller.editSelectedEventAction(),
                timeline: timeline,
                displayReadMarker:
                    i > 0 && controller.readMarkerEventId == event.eventId,
                nextEvent: nextEvent,
                previousEvent: previousEvent,
                wallpaperMode: hasWallpaper,
                scrollController: controller.scrollController,
                colors: colors,
                isCollapsed: isCollapsed,
                enterThread:
                    controller.activeThreadId == null &&
                        controller.supportsThreads
                    ? controller.enterThread
                    : null,
                onExpand: canExpand
                    ? () => controller.expandEventsFrom(
                        event,
                        !controller.expandedEventIds.contains(event.eventId),
                      )
                    : null,
              ),
            );
          },
          childCount: events.length + 2,
          findChildIndexCallback: (key) =>
              controller.findChildIndexCallback(key, thisEventsKeyMap),
        ),
      ),
    );
  }
}

class _AgentEmptyConversation extends StatelessWidget {
  final ChatController controller;
  final bool canRefresh;

  const _AgentEmptyConversation(this.controller, {required this.canRefresh});

  void _useStarter(String text) {
    controller.sendController
      ..text = text
      ..selection = TextSelection.collapsed(offset: text.length);
    controller.onInputBarChanged(text);
    controller.inputFocus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      identifier: 'mellon.chat.empty_task',
      container: true,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 32, 24, 20),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: Column(
              children: [
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: theme.colorScheme.onSurface,
                    borderRadius: BorderRadius.circular(15),
                  ),
                  child: Icon(
                    Icons.auto_awesome_rounded,
                    color: theme.colorScheme.surface,
                    size: 22,
                  ),
                ),
                const SizedBox(height: 20),
                Text(
                  'What should we work on?',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.4,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Describe an outcome, attach a reference, or choose a starting point.',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.outline,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 24),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    _StarterButton(
                      icon: Icons.route_outlined,
                      label: 'Plan a project',
                      onPressed: () => _useStarter(
                        'Help me turn this idea into a clear step-by-step plan: ',
                      ),
                    ),
                    _StarterButton(
                      icon: Icons.travel_explore_rounded,
                      label: 'Research a topic',
                      onPressed: () => _useStarter(
                        'Research this topic and give me a concise, sourced brief: ',
                      ),
                    ),
                    _StarterButton(
                      icon: Icons.image_outlined,
                      label: 'Create an image',
                      onPressed: () =>
                          _useStarter('Create an image with this direction: '),
                    ),
                  ],
                ),
                if (canRefresh) ...[
                  const SizedBox(height: 16),
                  TextButton.icon(
                    onPressed: controller.refreshActiveThread,
                    icon: const Icon(Icons.sync_outlined, size: 18),
                    label: const Text('Refresh thread'),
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

class _StarterButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onPressed;

  const _StarterButton({
    required this.icon,
    required this.label,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) => OutlinedButton.icon(
    onPressed: onPressed,
    style: OutlinedButton.styleFrom(
      foregroundColor: Theme.of(context).colorScheme.onSurface,
      side: BorderSide(color: Theme.of(context).colorScheme.outlineVariant),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
    ),
    icon: Icon(icon, size: 17),
    label: Text(label),
  );
}

class _ConversationActivityIndicator extends StatelessWidget {
  final ChatController controller;

  const _ConversationActivityIndicator(this.controller);

  @override
  Widget build(BuildContext context) {
    final aiStream = controller.activeAiStreamContent;
    if (aiStream != null) {
      return Container(
        width: double.infinity,
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: FluffyThemes.maxTimelineWidth,
          ),
          child: Align(
            alignment: Alignment.centerLeft,
            child: AIStreamingIndicator(aiStream: aiStream),
          ),
        ),
      );
    }

    if (isLikelyAgentRoom(controller.room)) {
      return const SizedBox.shrink();
    }

    return TypingIndicators(controller);
  }
}
