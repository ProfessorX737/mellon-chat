import 'package:flutter/material.dart';

import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:fluffychat/config/themes.dart';
import 'package:fluffychat/l10n/l10n.dart';
import 'package:fluffychat/pages/chat_list/chat_list.dart';
import 'package:fluffychat/utils/sync_status_localization.dart';
import '../../widgets/matrix.dart';

class ChatListHeader extends StatelessWidget implements PreferredSizeWidget {
  final ChatListController controller;
  final bool globalSearch;

  const ChatListHeader({
    super.key,
    required this.controller,
    this.globalSearch = true,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final client = Matrix.of(context).client;

    return SliverAppBar(
      floating: true,
      toolbarHeight: 122,
      pinned: FluffyThemes.isColumnMode(context),
      scrolledUnderElevation: 0,
      backgroundColor: theme.colorScheme.surfaceContainerLow,
      automaticallyImplyLeading: false,
      title: StreamBuilder(
        stream: client.onSyncStatus.stream,
        builder: (context, snapshot) {
          final status =
              client.onSyncStatus.value ??
              const SyncStatusUpdate(SyncStatus.waitingForResponse);
          if (status.status == SyncStatus.error) {
            Logs().w(
              '[DEBUG-SYNC] Sync error! status=${status.status} error=${status.error?.exception} homeserver=${client.homeserver} prevBatch=${client.prevBatch}',
            );
          }
          final hide =
              client.onSync.value != null &&
              status.status != SyncStatus.error &&
              client.prevBatch != null;
          return Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Mellon',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.2,
                      ),
                    ),
                  ),
                  Semantics(
                    identifier: 'mellon.sidebar.new_chat',
                    button: true,
                    child: FilledButton.tonalIcon(
                      onPressed: () => context.go('/rooms/newprivatechat'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 38),
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      icon: const Icon(Icons.add_rounded, size: 18),
                      label: Text(L10n.of(context).newChat),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Semantics(
                identifier: 'mellon.sidebar.search',
                textField: true,
                child: SizedBox(
                  height: 42,
                  child: TextField(
                    controller: controller.searchController,
                    focusNode: controller.searchFocusNode,
                    textInputAction: TextInputAction.search,
                    onChanged: (text) => controller.onSearchEnter(
                      text,
                      globalSearch: globalSearch,
                    ),
                    decoration: InputDecoration(
                      filled: true,
                      fillColor: theme.colorScheme.surfaceContainer,
                      border: OutlineInputBorder(
                        borderSide: BorderSide.none,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderSide: BorderSide(
                          color: theme.colorScheme.outlineVariant,
                        ),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      contentPadding: EdgeInsets.zero,
                      hintText: hide
                          ? L10n.of(context).searchChatsRooms
                          : status.calcLocalizedString(context),
                      hintStyle: TextStyle(
                        color: status.error != null
                            ? Colors.orange
                            : theme.colorScheme.outline,
                        fontWeight: FontWeight.normal,
                        fontSize: 14,
                      ),
                      prefixIcon: hide
                          ? controller.isSearchMode
                                ? IconButton(
                                    tooltip: L10n.of(context).cancel,
                                    icon: const Icon(
                                      Icons.arrow_back_rounded,
                                      size: 19,
                                    ),
                                    onPressed: controller.cancelSearch,
                                  )
                                : IconButton(
                                    tooltip: L10n.of(context).search,
                                    onPressed: controller.startSearch,
                                    icon: const Icon(
                                      Icons.search_rounded,
                                      size: 19,
                                    ),
                                  )
                          : Container(
                              margin: const EdgeInsets.all(12),
                              width: 8,
                              height: 8,
                              child: CircularProgressIndicator.adaptive(
                                strokeWidth: 2,
                                value: status.progress,
                              ),
                            ),
                      suffixIcon: controller.isSearchMode && globalSearch
                          ? controller.isSearching
                                ? const Padding(
                                    padding: EdgeInsets.all(11),
                                    child: SizedBox.square(
                                      dimension: 18,
                                      child: CircularProgressIndicator.adaptive(
                                        strokeWidth: 2,
                                      ),
                                    ),
                                  )
                                : IconButton(
                                    tooltip:
                                        controller.searchServer ??
                                        Matrix.of(
                                          context,
                                        ).client.homeserver!.host,
                                    onPressed: controller.setServer,
                                    icon: const Icon(
                                      Icons.tune_rounded,
                                      size: 18,
                                    ),
                                  )
                          : null,
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Size get preferredSize => const Size.fromHeight(122);
}
