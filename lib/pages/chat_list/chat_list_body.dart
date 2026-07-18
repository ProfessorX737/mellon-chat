import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:fluffychat/ai_stream/agent_subchat.dart';
import 'package:fluffychat/ai_stream/agent_project.dart';
import 'package:fluffychat/config/setting_keys.dart';
import 'package:fluffychat/l10n/l10n.dart';
import 'package:fluffychat/pages/chat_list/agent_room_list_item.dart';
import 'package:fluffychat/pages/chat_list/agent_project_list_item.dart';
import 'package:fluffychat/pages/chat_list/chat_list.dart';
import 'package:fluffychat/pages/chat_list/chat_list_item.dart';
import 'package:fluffychat/pages/chat_list/client_chooser_button.dart';
import 'package:fluffychat/pages/chat_list/dummy_chat_list_item.dart';
import 'package:fluffychat/pages/chat_list/search_title.dart';
import 'package:fluffychat/pages/chat_list/space_view.dart';
import 'package:fluffychat/pages/chat_list/status_msg_list.dart';
import 'package:fluffychat/utils/stream_extension.dart';
import 'package:fluffychat/utils/dev_log_sink.dart';
import 'package:fluffychat/widgets/adaptive_dialogs/public_room_dialog.dart';
import 'package:fluffychat/widgets/avatar.dart';
import 'package:fluffychat/widgets/future_loading_dialog.dart';
import '../../config/themes.dart';
import '../../widgets/adaptive_dialogs/user_dialog.dart';
import '../../widgets/matrix.dart';
import 'chat_list_header.dart';

class ChatListViewBody extends StatelessWidget {
  final ChatListController controller;

  const ChatListViewBody(this.controller, {super.key});

  void _openConversation(BuildContext context, Room room) {
    Matrix.of(context).setActiveClient(room.client);
    final query = Uri(
      queryParameters: {
        if (room.client.userID != null) 'client': room.client.userID!,
      },
    ).query;
    context.go('/rooms/${room.id}${query.isEmpty ? '' : '?$query'}');
  }

  Future<void> _createProjectConversation(
    BuildContext context,
    Room project,
  ) async {
    final watch = Stopwatch()..start();
    DevLogSink.subchatRoute('mellon.project_chat.create_start', {
      'project_room_id': project.id,
      'storage_mode': 'independent_room',
      'thread_root_present': false,
    });
    final result = await showFutureLoadingDialog<CreatedAgentConversation>(
      context: context,
      future: () => createAgentProjectConversation(project: project),
    );
    final created = result.result;
    if (created == null || !context.mounted) {
      DevLogSink.subchatRoute('mellon.project_chat.create_error', {
        'project_room_id': project.id,
        'elapsed_ms': watch.elapsedMilliseconds,
        'storage_mode': 'independent_room',
        'thread_root_present': false,
        'error_type': result.error?.runtimeType.toString(),
      });
      return;
    }
    DevLogSink.subchatRoute('mellon.project_chat.create_done', {
      'project_room_id': project.id,
      'conversation_room_id': created.room.id,
      'elapsed_ms': watch.elapsedMilliseconds,
      'storage_mode': 'independent_room',
      'thread_root_present': false,
      'space_linked': created.spaceLinked,
      'agent_joined': created.agentJoined,
    });
    _openConversation(context, created.room);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasNavigationRail =
        FluffyThemes.isColumnMode(context) ||
        AppSettings.displayNavigationRail.value;

    final client = Matrix.of(context).client;
    final activeSpace = controller.activeSpaceId;
    final activeSpaceRoom = activeSpace == null
        ? null
        : client.getRoomById(activeSpace);
    if (activeSpace != null &&
        (activeSpaceRoom == null || !isAgentProjectRoom(activeSpaceRoom))) {
      return SpaceView(
        key: ValueKey(activeSpace),
        spaceId: activeSpace,
        onBack: controller.clearActiveSpace,
        onChatTab: (room) => controller.onChatTap(room),
        activeChat: controller.activeChat,
      );
    }
    final spaces = client.rooms.where((r) => r.isSpace);
    final spaceDelegateCandidates = <String, Room>{};
    for (final space in spaces) {
      for (final spaceChild in space.spaceChildren) {
        final roomId = spaceChild.roomId;
        if (roomId == null) continue;
        spaceDelegateCandidates[roomId] = space;
      }
    }

    final publicRooms = controller.roomSearchResult?.chunk
        .where((room) => room.roomType != 'm.space')
        .toList();
    final publicSpaces = controller.roomSearchResult?.chunk
        .where((room) => room.roomType == 'm.space')
        .toList();
    final userSearchResult = controller.userSearchResult;
    const dummyChatCount = 4;
    final filter = controller.searchController.text.toLowerCase();
    final activeThreadId = GoRouterState.of(
      context,
    ).uri.queryParameters['thread'];
    return StreamBuilder(
      key: ValueKey(client.userID.toString()),
      stream: client.onSync.stream
          .where((s) => s.hasRoomUpdate)
          .rateLimit(const Duration(seconds: 1)),
      builder: (context, _) {
        final projectIndex = controller.agentProjectIndexFor(client);
        final allProjectRoomIds = projectIndex.projectRoomIds;
        final projectRooms = projectIndex.projects;
        final groupedRoomIds = projectIndex.groupedRoomIds;
        final filteredRooms = controller.filteredRooms;
        final rooms = <Room>[
          for (final project in projectRooms)
            if (_projectMatchesActiveFilter(
              projectIndex.groupForProject(project)!,
              controller.activeFilter,
            ))
              project,
          for (final room in filteredRooms)
            if (!groupedRoomIds.contains(room.id) &&
                !allProjectRoomIds.contains(room.id) &&
                !isAgentConversationEncryptionUnavailable(room))
              room,
        ];

        return SafeArea(
          child: CustomScrollView(
            controller: controller.scrollController,
            slivers: [
              ChatListHeader(controller: controller),
              if (!hasNavigationRail && !controller.isSearchMode)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: SizedBox.square(
                        dimension: 48,
                        child: ClientChooserButton(controller),
                      ),
                    ),
                  ),
                ),
              SliverList(
                delegate: SliverChildListDelegate([
                  if (controller.isSearchMode) ...[
                    SearchTitle(
                      title: L10n.of(context).publicRooms,
                      icon: const Icon(Icons.explore_outlined),
                    ),
                    PublicRoomsHorizontalList(publicRooms: publicRooms),
                    SearchTitle(
                      title: L10n.of(context).publicSpaces,
                      icon: const Icon(Icons.workspaces_outlined),
                    ),
                    PublicRoomsHorizontalList(publicRooms: publicSpaces),
                    SearchTitle(
                      title: L10n.of(context).users,
                      icon: const Icon(Icons.group_outlined),
                    ),
                    AnimatedSize(
                      clipBehavior: Clip.hardEdge,
                      duration: FluffyThemes.animationDuration,
                      curve: FluffyThemes.animationCurve,
                      alignment: Alignment.topCenter,
                      child:
                          userSearchResult == null ||
                              userSearchResult.results.isEmpty
                          ? const SizedBox.shrink()
                          : SizedBox(
                              height: 106,
                              child: ListView.builder(
                                scrollDirection: Axis.horizontal,
                                itemCount: userSearchResult.results.length,
                                itemBuilder: (context, i) => _SearchItem(
                                  title:
                                      userSearchResult.results[i].displayName ??
                                      userSearchResult
                                          .results[i]
                                          .userId
                                          .localpart ??
                                      L10n.of(context).unknownDevice,
                                  avatar: userSearchResult.results[i].avatarUrl,
                                  onPressed: () => UserDialog.show(
                                    context: context,
                                    profile: userSearchResult.results[i],
                                  ),
                                ),
                              ),
                            ),
                    ),
                  ],
                  if (!controller.isSearchMode &&
                      AppSettings.showPresences.value)
                    GestureDetector(
                      onLongPress: () => controller.dismissStatusList(),
                      child: StatusMessageList(
                        onStatusEdit: controller.setStatus,
                      ),
                    ),
                  if (client.rooms.isNotEmpty && !controller.isSearchMode)
                    SizedBox(
                      height: 52,
                      child: ListView(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12.0,
                          vertical: 8.0,
                        ),
                        shrinkWrap: true,
                        scrollDirection: Axis.horizontal,
                        children:
                            [
                                  ActiveFilter.allChats,

                                  if (spaceDelegateCandidates.isNotEmpty &&
                                      !AppSettings
                                          .displayNavigationRail
                                          .value &&
                                      !FluffyThemes.isColumnMode(context))
                                    ActiveFilter.spaces,
                                  ActiveFilter.unread,
                                  ActiveFilter.groups,
                                  ActiveFilter.messages,
                                ]
                                .map(
                                  (filter) => Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 4.0,
                                    ),
                                    child: FilterChip(
                                      visualDensity: VisualDensity.compact,
                                      selected:
                                          filter == controller.activeFilter,
                                      onSelected: (_) =>
                                          controller.setActiveFilter(filter),
                                      label: Text(
                                        filter.toLocalizedString(context),
                                      ),
                                    ),
                                  ),
                                )
                                .toList(),
                      ),
                    ),
                  if (client.prevBatch != null &&
                      rooms.isNotEmpty &&
                      !controller.isSearchMode)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
                      child: Row(
                        children: [
                          Text(
                            'Conversations',
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: theme.colorScheme.outline,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const Spacer(),
                          Text(
                            '${rooms.length}',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.outline,
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (controller.isSearchMode)
                    SearchTitle(
                      title: L10n.of(context).chats,
                      icon: const Icon(Icons.forum_outlined),
                    ),
                  if (client.prevBatch != null &&
                      rooms.isEmpty &&
                      !controller.isSearchMode) ...[
                    Column(
                      mainAxisAlignment: .center,
                      children: [
                        Stack(
                          alignment: Alignment.center,
                          children: [
                            const Column(
                              mainAxisSize: .min,
                              children: [
                                DummyChatListItem(opacity: 0.5, animate: false),
                                DummyChatListItem(opacity: 0.3, animate: false),
                              ],
                            ),
                            Icon(
                              CupertinoIcons.chat_bubble_text_fill,
                              size: 128,
                              color: theme.colorScheme.secondary,
                            ),
                          ],
                        ),
                        Padding(
                          padding: const EdgeInsets.all(16.0),
                          child: Text(
                            client.rooms.isEmpty
                                ? L10n.of(context).noChatsFoundHere
                                : L10n.of(context).noMoreChatsFound,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 18,
                              color: theme.colorScheme.secondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ]),
              ),
              if (client.prevBatch == null)
                SliverList(
                  delegate: SliverChildBuilderDelegate(
                    (context, i) => DummyChatListItem(
                      opacity: (dummyChatCount - i) / dummyChatCount,
                      animate: true,
                    ),
                    childCount: dummyChatCount,
                  ),
                ),
              if (client.prevBatch != null)
                SliverList.builder(
                  itemCount: rooms.length,
                  itemBuilder: (BuildContext context, int i) {
                    final room = rooms[i];
                    final space = spaceDelegateCandidates[room.id];
                    final group = projectIndex.groupForProject(room);
                    if (group != null) {
                      return AgentProjectListItem(
                        key: Key('agent_project_list_item_${room.id}'),
                        group: group,
                        activeRoomId: controller.activeChat,
                        activeLegacyThreadId: activeThreadId,
                        filter: filter,
                        visibleConversationRoomIds:
                            controller.activeFilter == ActiveFilter.unread
                            ? group.conversations
                                  .where(
                                    (conversation) =>
                                        !conversation.isLegacyRoom &&
                                        conversation.room.isUnreadOrInvited &&
                                        !archivedAgentConversationIdsForProject(
                                          room,
                                        ).contains(conversation.room.id),
                                  )
                                  .map((conversation) => conversation.room.id)
                                  .toSet()
                            : null,
                        onCreateNew: () => unawaited(
                          _createProjectConversation(context, room),
                        ),
                        onConversationTap: controller.onChatTap,
                        onLegacyRoomTap: (legacyRoom) =>
                            _openConversation(context, legacyRoom),
                        onLegacyThreadTap: (legacyRoom, threadId) {
                          Matrix.of(context).setActiveClient(legacyRoom.client);
                          final query = Uri(
                            queryParameters: {
                              if (legacyRoom.client.userID != null)
                                'client': legacyRoom.client.userID!,
                              'thread': threadId,
                            },
                          ).query;
                          context.go('/rooms/${legacyRoom.id}?$query');
                        },
                        onProjectLongPress: (context) =>
                            controller.chatContextAction(room, context, space),
                        onArchiveConversation: (conversation) async {
                          await archiveAgentConversation(
                            project: room,
                            conversationRoomId: conversation.id,
                          );
                          if (context.mounted &&
                              controller.activeChat == conversation.id) {
                            context.go('/rooms');
                          }
                        },
                      );
                    }
                    if (isAgentConversationRoom(room)) {
                      return ChatListItem(
                        room,
                        space: space,
                        key: Key('chat_list_item_${room.id}'),
                        filter: filter,
                        onTap: () => controller.onChatTap(room),
                        onLongPress: (context) =>
                            controller.chatContextAction(room, context, space),
                        activeChat: controller.activeChat == room.id,
                      );
                    }
                    if (room.membership == Membership.join &&
                        isLikelyAgentRoom(room)) {
                      return AgentRoomListItem(
                        room,
                        space: space,
                        key: Key('agent_chat_list_item_${room.id}'),
                        filter: filter,
                        onLongPress: (context) =>
                            controller.chatContextAction(room, context, space),
                        activeChat: controller.activeChat == room.id,
                        activeThreadId: activeThreadId,
                        onProjectConversationTap: (conversationRoomId) {
                          final conversation = room.client.getRoomById(
                            conversationRoomId,
                          );
                          if (conversation != null) {
                            _openConversation(context, conversation);
                          }
                        },
                        onSubchatTap: (threadId) {
                          Matrix.of(context).setActiveClient(room.client);
                          final query = Uri(
                            queryParameters: {
                              if (room.client.userID != null)
                                'client': room.client.userID!,
                              'thread': threadId,
                            },
                          ).query;
                          context.go('/rooms/${room.id}?$query');
                        },
                      );
                    }
                    return ChatListItem(
                      room,
                      space: space,
                      key: Key('chat_list_item_${room.id}'),
                      filter: filter,
                      onTap: () => controller.onChatTap(room),
                      onLongPress: (context) =>
                          controller.chatContextAction(room, context, space),
                      activeChat: controller.activeChat == room.id,
                    );
                  },
                ),
            ],
          ),
        );
      },
    );
  }

  bool _projectMatchesActiveFilter(
    AgentProjectConversationGroup group,
    ActiveFilter activeFilter,
  ) {
    final archived = archivedAgentConversationIdsForProject(group.project);
    return switch (activeFilter) {
      ActiveFilter.allChats ||
      ActiveFilter.messages ||
      ActiveFilter.spaces => true,
      ActiveFilter.groups => false,
      ActiveFilter.unread => group.conversations.any(
        (conversation) =>
            !conversation.isLegacyRoom &&
            conversation.room.isUnreadOrInvited &&
            !archived.contains(conversation.room.id),
      ),
    };
  }
}

class PublicRoomsHorizontalList extends StatelessWidget {
  const PublicRoomsHorizontalList({super.key, required this.publicRooms});

  final List<PublishedRoomsChunk>? publicRooms;

  @override
  Widget build(BuildContext context) {
    final publicRooms = this.publicRooms;
    return AnimatedSize(
      clipBehavior: Clip.hardEdge,
      duration: FluffyThemes.animationDuration,
      curve: FluffyThemes.animationCurve,
      alignment: Alignment.topCenter,
      child: publicRooms == null || publicRooms.isEmpty
          ? const SizedBox.shrink()
          : SizedBox(
              height: 106,
              child: ListView.builder(
                scrollDirection: Axis.horizontal,
                itemCount: publicRooms.length,
                itemBuilder: (context, i) => _SearchItem(
                  title:
                      publicRooms[i].name ??
                      publicRooms[i].canonicalAlias?.localpart ??
                      L10n.of(context).group,
                  avatar: publicRooms[i].avatarUrl,
                  onPressed: () => showAdaptiveDialog(
                    context: context,
                    builder: (c) => PublicRoomDialog(
                      roomAlias:
                          publicRooms[i].canonicalAlias ??
                          publicRooms[i].roomId,
                      chunk: publicRooms[i],
                    ),
                  ),
                ),
              ),
            ),
    );
  }
}

class _SearchItem extends StatelessWidget {
  final String title;
  final Uri? avatar;
  final void Function() onPressed;

  const _SearchItem({
    required this.title,
    this.avatar,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) => InkWell(
    onTap: onPressed,
    child: SizedBox(
      width: 84,
      child: Column(
        mainAxisSize: .min,
        children: [
          const SizedBox(height: 8),
          Avatar(mxContent: avatar, name: title),
          Padding(
            padding: const EdgeInsets.all(8.0),
            child: Text(
              title,
              maxLines: 2,
              textAlign: TextAlign.center,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ],
      ),
    ),
  );
}
