import 'dart:async';

import 'package:flutter/material.dart';

import 'package:matrix/matrix.dart';

import 'package:fluffychat/ai_stream/agent_project.dart';
import 'package:fluffychat/ai_stream/agent_subchat.dart';
import 'package:fluffychat/config/app_config.dart';
import 'package:fluffychat/pages/chat_list/chat_list_item.dart';
import 'package:fluffychat/utils/date_time_extension.dart';
import 'package:fluffychat/utils/dev_log_sink.dart';
import 'package:fluffychat/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';
import 'package:fluffychat/widgets/adaptive_dialogs/show_text_input_dialog.dart';
import 'package:fluffychat/widgets/agent_subchat_icon.dart';
import 'package:fluffychat/widgets/future_loading_dialog.dart';

typedef AgentProjectLegacyThreadTap =
    void Function(Room legacyRoom, String threadRootEventId);
typedef AgentProjectLegacyRoomTap = void Function(Room legacyRoom);
typedef AgentProjectConversationArchive = FutureOr<void> Function(Room room);

/// Sidebar row for a real agent-project `m.space` and its independent rooms.
///
/// This widget only reads already-synced room state. It never hydrates a
/// timeline, space hierarchy, or thread list during initialization/build. Old
/// thread roots are fetched only after the user selects "Load previous chats".
class AgentProjectListItem extends StatefulWidget {
  final AgentProjectConversationGroup group;
  final String? activeRoomId;
  final String? activeLegacyThreadId;
  final String? filter;
  final Set<String>? visibleConversationRoomIds;
  final VoidCallback onCreateNew;
  final ValueChanged<Room> onConversationTap;
  final AgentProjectLegacyRoomTap onLegacyRoomTap;
  final AgentProjectLegacyThreadTap onLegacyThreadTap;
  final void Function(BuildContext context)? onProjectLongPress;
  final AgentProjectConversationArchive onArchiveConversation;

  const AgentProjectListItem({
    super.key,
    required this.group,
    required this.onCreateNew,
    required this.onConversationTap,
    required this.onLegacyRoomTap,
    required this.onLegacyThreadTap,
    required this.onArchiveConversation,
    this.onProjectLongPress,
    this.activeRoomId,
    this.activeLegacyThreadId,
    this.filter,
    this.visibleConversationRoomIds,
  });

  Room get project => group.project;

  @override
  State<AgentProjectListItem> createState() => _AgentProjectListItemState();
}

class _AgentProjectListItemState extends State<AgentProjectListItem> {
  bool _loadingPreviousChats = false;
  int _legacyLoadGeneration = 0;
  String? _loadedLegacyRoomId;
  String? _legacyLoadError;
  List<AgentSubchat> _serverLegacySubchats = const [];

  @override
  void didUpdateWidget(covariant AgentProjectListItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldLegacyRoomId = _legacyRoomIdFor(oldWidget.group);
    final nextLegacyRoomId = _legacyRoomIdFor(widget.group);
    if (oldWidget.project.id != widget.project.id ||
        oldLegacyRoomId != nextLegacyRoomId) {
      _legacyLoadGeneration++;
      _loadingPreviousChats = false;
      _loadedLegacyRoomId = null;
      _legacyLoadError = null;
      _serverLegacySubchats = const [];
    }
  }

  String? _legacyRoomIdFor(AgentProjectConversationGroup group) => group
      .conversations
      .where((conversation) => conversation.isLegacyRoom)
      .firstOrNull
      ?.room
      .id;

  Future<void> _loadPreviousChats(Room legacyRoom) async {
    if (_loadingPreviousChats) return;
    final generation = ++_legacyLoadGeneration;
    final watch = Stopwatch()..start();
    setState(() {
      _loadingPreviousChats = true;
      _legacyLoadError = null;
    });
    DevLogSink.subchatTiming('mellon.agent_project.legacy_load_start', {
      'project_room_id': widget.project.id,
      'legacy_room_id': legacyRoom.id,
      'trigger': 'user',
    });

    try {
      final previousChats = await fetchServerAgentSubchats(
        legacyRoom,
        archivedThreadRootEventIds: archivedAgentSubchatIdsForRoom(legacyRoom),
      );
      if (!mounted || generation != _legacyLoadGeneration) return;
      setState(() {
        _loadedLegacyRoomId = legacyRoom.id;
        _serverLegacySubchats = previousChats;
        _loadingPreviousChats = false;
      });
      DevLogSink.subchatTiming('mellon.agent_project.legacy_load_done', {
        'project_room_id': widget.project.id,
        'legacy_room_id': legacyRoom.id,
        'elapsed_ms': watch.elapsedMilliseconds,
        'conversation_count': previousChats.length,
      });
    } catch (error) {
      DevLogSink.subchatTiming('mellon.agent_project.legacy_load_error', {
        'project_room_id': widget.project.id,
        'legacy_room_id': legacyRoom.id,
        'elapsed_ms': watch.elapsedMilliseconds,
        'error_type': error.runtimeType.toString(),
      });
      if (!mounted || generation != _legacyLoadGeneration) return;
      setState(() {
        _loadingPreviousChats = false;
        _legacyLoadError = 'Could not load previous chats. Try again.';
      });
    }
  }

  Future<void> _renameConversation(Room room) async {
    final currentName = room.getLocalizedDisplayname();
    final input = await showTextInputDialog(
      context: context,
      title: 'Rename chat',
      initialText: currentName,
      labelText: 'Name',
      okLabel: 'Rename',
      maxLength: 80,
      validator: (value) => value.trim().isEmpty ? 'Enter a chat name' : null,
    );
    final name = input?.trim();
    if (name == null ||
        name.isEmpty ||
        name == currentName.trim() ||
        !mounted) {
      return;
    }

    final result = await showFutureLoadingDialog<void>(
      context: context,
      future: () => room.setName(name),
    );
    if (result.error != null) {
      DevLogSink.event('mellon.agent_project.rename_error', {
        'project_room_id': widget.project.id,
        'conversation_room_id': room.id,
        'error_type': result.error.runtimeType.toString(),
      });
    }
  }

  Future<void> _archiveConversation(Room room) async {
    final confirmed = await showOkCancelAlertDialog(
      context: context,
      title: 'Archive chat?',
      message: 'This hides the chat from the project. Its messages are kept.',
      okLabel: 'Archive',
      cancelLabel: 'Cancel',
    );
    if (confirmed != OkCancelResult.ok || !mounted) return;

    final result = await showFutureLoadingDialog<void>(
      context: context,
      future: () async => widget.onArchiveConversation(room),
    );
    if (result.error != null) {
      DevLogSink.event('mellon.agent_project.archive_error', {
        'project_room_id': widget.project.id,
        'conversation_room_id': room.id,
        'error_type': result.error.runtimeType.toString(),
      });
    } else if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final group = widget.group;

    final legacyConversation = group.conversations
        .where((conversation) => conversation.isLegacyRoom)
        .firstOrNull;
    final legacyRoom = legacyConversation?.room;
    final archivedConversationIds = archivedAgentConversationIdsForProject(
      widget.project,
    );
    final independentRooms =
        group.conversations
            .where((conversation) => !conversation.isLegacyRoom)
            .map((conversation) => conversation.room)
            .where((room) => !archivedConversationIds.contains(room.id))
            .where(
              (room) =>
                  widget.visibleConversationRoomIds?.contains(room.id) ?? true,
            )
            .toList()
          ..sort(
            (a, b) =>
                b.latestEventReceivedTime.compareTo(a.latestEventReceivedTime),
          );

    final archivedLegacyIds = legacyRoom == null
        ? const <String>{}
        : archivedAgentSubchatIdsForRoom(legacyRoom);
    var legacySubchats = legacyRoom == null
        ? const <AgentSubchat>[]
        : mergeAgentSubchats(
            room: legacyRoom,
            serverSubchats: _loadedLegacyRoomId == legacyRoom.id
                ? _serverLegacySubchats
                : const [],
            archivedThreadRootEventIds: archivedLegacyIds,
          );
    final legacyVisible =
        legacyRoom != null &&
        (widget.visibleConversationRoomIds?.contains(legacyRoom.id) ?? true);
    if (!legacyVisible) legacySubchats = const [];

    final query = widget.filter?.trim().toLowerCase() ?? '';
    final projectMatches =
        query.isEmpty ||
        widget.project.getLocalizedDisplayname().toLowerCase().contains(query);
    final visibleRooms = query.isEmpty || projectMatches
        ? independentRooms
        : independentRooms.where((room) => _roomMatches(room, query)).toList();
    final showLegacyRoom =
        legacyRoom != null &&
        legacyVisible &&
        (query.isEmpty ||
            projectMatches ||
            'previous chat'.contains(query) ||
            _roomMatches(legacyRoom, query));
    if (query.isNotEmpty && !projectMatches) {
      legacySubchats = legacySubchats
          .where(
            (subchat) =>
                subchat.title.toLowerCase().contains(query) ||
                subchat.preview.toLowerCase().contains(query),
          )
          .toList();
      if (visibleRooms.isEmpty && legacySubchats.isEmpty && !showLegacyRoom) {
        return const SizedBox.shrink();
      }
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          identifier: 'mellon.sidebar.project.${widget.project.id}',
          container: true,
          explicitChildNodes: true,
          child: ChatListItem(
            widget.project,
            onTap: independentRooms.isEmpty
                ? widget.onCreateNew
                : () => widget.onConversationTap(independentRooms.first),
            onLongPress: widget.onProjectLongPress,
            trailing: _NewTaskButton(
              projectRoomId: widget.project.id,
              onPressed: widget.onCreateNew,
            ),
            separateTrailingSemantics: true,
          ),
        ),
        for (final room in visibleRooms)
          _ProjectChildTile(
            semanticsIdentifier: 'mellon.sidebar.conversation.${room.id}',
            title: room.getLocalizedDisplayname(),
            preview: room.lastEvent?.body.trim() ?? 'New chat',
            updatedAt: room.latestEventReceivedTime,
            active: widget.activeRoomId == room.id,
            icon: Icons.chat_bubble_outline_rounded,
            onTap: () => widget.onConversationTap(room),
            menu: _ConversationMenu(
              onRename: room.canSendEvent(EventTypes.RoomName)
                  ? () => _renameConversation(room)
                  : null,
              onArchive: () => _archiveConversation(room),
              semanticsIdentifier:
                  'mellon.sidebar.conversation.${room.id}.options',
            ),
          ),
        if (showLegacyRoom)
          _ProjectChildTile(
            semanticsIdentifier:
                'mellon.sidebar.previous_chat.${legacyRoom.id}',
            title: 'Previous chat',
            preview: legacyRoom.lastEvent?.body.trim() ?? 'Earlier messages',
            updatedAt: legacyRoom.latestEventReceivedTime,
            active:
                widget.activeRoomId == legacyRoom.id &&
                widget.activeLegacyThreadId == null,
            icon: Icons.history_rounded,
            onTap: () => widget.onLegacyRoomTap(legacyRoom),
          ),
        if (legacyRoom != null && legacyVisible)
          for (final subchat in legacySubchats)
            _ProjectChildTile(
              semanticsIdentifier:
                  'mellon.sidebar.legacy_conversation.${subchat.threadRootEventId}',
              title: subchat.title,
              preview: subchat.preview,
              updatedAt: subchat.updatedAt,
              active:
                  widget.activeRoomId == legacyRoom.id &&
                  widget.activeLegacyThreadId == subchat.threadRootEventId,
              icon: Icons.history_rounded,
              onTap: () => widget.onLegacyThreadTap(
                legacyRoom,
                subchat.threadRootEventId,
              ),
              suffix: subchat.replyCount > 0
                  ? subchat.replyCount.toString()
                  : null,
            ),
        if (legacyRoom != null && legacyVisible)
          _LoadPreviousChatsButton(
            projectRoomId: widget.project.id,
            loading: _loadingPreviousChats,
            loaded: _loadedLegacyRoomId == legacyRoom.id,
            error: _legacyLoadError,
            onPressed: () => _loadPreviousChats(legacyRoom),
          ),
      ],
    );
  }

  bool _roomMatches(Room room, String query) {
    final name = room.getLocalizedDisplayname().toLowerCase();
    final preview = room.lastEvent?.body.trim().toLowerCase() ?? '';
    return name.contains(query) || preview.contains(query);
  }
}

class _NewTaskButton extends StatelessWidget {
  final String projectRoomId;
  final VoidCallback onPressed;

  const _NewTaskButton({required this.projectRoomId, required this.onPressed});

  @override
  Widget build(BuildContext context) => Semantics(
    identifier: 'mellon.sidebar.project.$projectRoomId.new_task',
    container: true,
    excludeSemantics: true,
    button: true,
    enabled: true,
    label: 'New task',
    onTap: onPressed,
    child: IconButton(
      tooltip: 'New task',
      iconSize: 18,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
      onPressed: onPressed,
      icon: const AgentSubchatIcon(),
    ),
  );
}

class _ProjectChildTile extends StatelessWidget {
  final String semanticsIdentifier;
  final String title;
  final String preview;
  final DateTime updatedAt;
  final bool active;
  final IconData icon;
  final VoidCallback onTap;
  final Widget? menu;
  final String? suffix;

  const _ProjectChildTile({
    required this.semanticsIdentifier,
    required this.title,
    required this.preview,
    required this.updatedAt,
    required this.active,
    required this.icon,
    required this.onTap,
    this.menu,
    this.suffix,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final previewColor = active
        ? theme.colorScheme.onSecondaryContainer
        : theme.colorScheme.outline;
    return Semantics(
      identifier: semanticsIdentifier,
      container: true,
      explicitChildNodes: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
        child: Material(
          borderRadius: BorderRadius.circular(AppConfig.borderRadius),
          clipBehavior: Clip.hardEdge,
          color: active ? theme.colorScheme.surfaceContainer : null,
          child: Row(
            children: [
              Expanded(
                child: Semantics(
                  selected: active,
                  button: true,
                  enabled: true,
                  label: title,
                  onTap: onTap,
                  excludeSemantics: true,
                  child: ListTile(
                    dense: true,
                    visualDensity: const VisualDensity(vertical: -1),
                    contentPadding: const EdgeInsets.only(left: 12, right: 4),
                    onTap: onTap,
                    leading: Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        color: active
                            ? theme.colorScheme.surface
                            : theme.colorScheme.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Icon(icon, size: 15, color: previewColor),
                    ),
                    title: Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: active
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          updatedAt.localizedTimeShort(context),
                          style: TextStyle(fontSize: 11, color: previewColor),
                        ),
                      ],
                    ),
                    subtitle: Text(
                      [
                        preview.isEmpty ? 'New chat' : preview,
                        if (suffix != null) suffix!,
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: previewColor),
                    ),
                  ),
                ),
              ),
              if (menu != null) menu!,
            ],
          ),
        ),
      ),
    );
  }
}

class _ConversationMenu extends StatelessWidget {
  final VoidCallback? onRename;
  final VoidCallback onArchive;
  final String semanticsIdentifier;

  const _ConversationMenu({
    required this.onRename,
    required this.onArchive,
    required this.semanticsIdentifier,
  });

  @override
  Widget build(BuildContext context) => Semantics(
    identifier: semanticsIdentifier,
    container: true,
    explicitChildNodes: true,
    child: MenuAnchor(
      menuChildren: [
        MenuItemButton(
          leadingIcon: const Icon(Icons.edit_outlined),
          onPressed: onRename,
          child: const Text('Rename'),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.archive_outlined),
          onPressed: onArchive,
          child: const Text('Archive'),
        ),
      ],
      builder: (context, controller, child) => SizedBox.square(
        dimension: 44,
        child: IconButton(
          tooltip: 'Chat options',
          padding: EdgeInsets.zero,
          icon: const Icon(Icons.more_vert, size: 20),
          onPressed: controller.isOpen ? controller.close : controller.open,
        ),
      ),
    ),
  );
}

class _LoadPreviousChatsButton extends StatelessWidget {
  final String projectRoomId;
  final bool loading;
  final bool loaded;
  final String? error;
  final VoidCallback onPressed;

  const _LoadPreviousChatsButton({
    required this.projectRoomId,
    required this.loading,
    required this.loaded,
    required this.error,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 4, 12, 6),
    child: Semantics(
      identifier: 'mellon.sidebar.project.$projectRoomId.load_previous_chats',
      button: true,
      enabled: !loading,
      label: loaded ? 'Refresh previous chats' : 'Load previous chats',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextButton.icon(
            onPressed: loading ? null : onPressed,
            icon: loading
                ? const SizedBox.square(
                    dimension: 14,
                    child: CircularProgressIndicator(strokeWidth: 1.7),
                  )
                : const Icon(Icons.history_rounded, size: 18),
            label: Text(
              loading
                  ? 'Loading previous chats…'
                  : loaded
                  ? 'Refresh previous chats'
                  : 'Load previous chats',
            ),
          ),
          if (error != null)
            Text(
              error!,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Theme.of(context).colorScheme.error,
                fontSize: 12,
              ),
            ),
        ],
      ),
    ),
  );
}
