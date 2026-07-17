import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';

import 'package:fluffychat/config/themes.dart';

class TwoColumnLayout extends StatelessWidget {
  final Widget mainView;
  final Widget sideView;

  const TwoColumnLayout({
    super.key,
    required this.mainView,
    required this.sideView,
  });
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return ScaffoldMessenger(
      child: Scaffold(
        body: Row(
          // Paint the routed side view first and lay it out on the right. A
          // ModalRoute includes BlockSemantics, which otherwise suppresses the
          // sidebar painted before it even though both panes stay visible.
          // Sort keys retain the expected sidebar-first reading order.
          textDirection: TextDirection.rtl,
          children: [
            Expanded(
              child: Semantics(
                sortKey: const OrdinalSortKey(1),
                child: ClipRRect(child: sideView),
              ),
            ),
            Container(width: 1.0, color: theme.dividerColor),
            Semantics(
              sortKey: const OrdinalSortKey(0),
              child: Container(
                clipBehavior: Clip.antiAlias,
                decoration: const BoxDecoration(),
                width: FluffyThemes.columnWidth + FluffyThemes.navRailWidth,
                child: mainView,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
