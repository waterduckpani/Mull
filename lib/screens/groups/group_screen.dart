import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../poker/game_screen.dart' show leaveIfGone;

import '../../data/store.dart';
import '../../ui/page.dart';
import '../../ui/sheet.dart';
import '../../ui/tokens.dart';
import '../poker/buy_in_sheet.dart';
import '../poker/games_tab.dart';
import '../poker/live_game_card.dart';
import '../poker/start_game_sheet.dart';
import 'group_bar.dart';
import 'group_sheets.dart';
import 'ledger_screen.dart';
import 'members_screen.dart';
import 'overview_tab.dart';
import 'recurring_screen.dart';

/// A group: four tabs under one bar.
///
/// Each tab is a page of its own, with its own scroll position, and all four
/// stay built while you are in the group, so going to the ledger and back
/// does not lose your place. The bar sits over them and never moves: it is
/// not part of any tab, so switching does not redraw it in a new spot.
class GroupScreen extends StatefulWidget {
  const GroupScreen({super.key, required this.groupId, this.initialTab = GroupTab.overview});

  final String groupId;
  final GroupTab initialTab;

  @override
  State<GroupScreen> createState() => _GroupScreenState();
}

class _GroupScreenState extends State<GroupScreen> {
  late GroupTab _tab = widget.initialTab;

  late final double _raiseBefore;

  @override
  void initState() {
    super.initState();
    // Notices sit above the bar while it is on screen, not on top of the +.
    // What was there before comes back after: the home screen has a bar too.
    _raiseBefore = Toast.raise;
    Toast.raise = GroupBar.height + 12;
  }

  @override
  void dispose() {
    Toast.raise = _raiseBefore;
    super.dispose();
  }

  void _select(GroupTab tab) => setState(() => _tab = tab);

  @override
  Widget build(BuildContext context) {
    final store = context.store;
    final c = context.c;
    final group = store.groupById(widget.groupId);
    if (group == null) return leaveIfGone(context);

    final barBottom = ShellMetrics.ctaBottom(context);
    // Android's Back goes to Overview before it leaves, the way a tabbed app
    // does there. iOS has no Back, only the swipe, and blocking the swipe on
    // three tabs out of four would make it feel broken.
    // The device's own platform, not the theme's: the theme is iOS everywhere.
    final android = defaultTargetPlatform == TargetPlatform.android;

    final tabs = tabsFor(group);
    final live = group.games.where((g) => g.live).toList();

    return PopScope(
      canPop: _tab == GroupTab.overview || !android,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _select(GroupTab.overview);
      },
      child: Stack(
        children: [
          IndexedStack(
            index: tabs.contains(_tab) ? tabs.indexOf(_tab) : 0,
            sizing: StackFit.expand,
            children: [
              for (final tab in tabs)
                switch (tab) {
                  GroupTab.overview => OverviewTab(groupId: group.id, onSelectTab: _select, bottomInset: GroupBar.height),
                  GroupTab.ledger => LedgerScreen(groupId: group.id, bottomInset: GroupBar.height),
                  GroupTab.recurring => RecurringScreen(groupId: group.id, bottomInset: GroupBar.height),
                  GroupTab.games => GamesTab(groupId: group.id, bottomInset: GroupBar.height),
                  GroupTab.people => GroupMembersScreen(groupId: group.id, bottomInset: GroupBar.height),
                },
            ],
          ),
          // What scrolls under the bar fades into the page rather than
          // running into its edge.
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: barBottom + GroupBar.height / 2 + 44,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [c.screen.withValues(alpha: 0), c.screen, c.screen],
                    stops: const [0, .55, 1],
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: barBottom,
            child: GroupBar(
              current: _tab,
              tabs: tabs,
              onSelect: _select,
              addEnabled: group.seated.length >= 2,
              // In a poker group the + is the table's: a buy-in while a game
              // is on, a new game when none is.
              onAdd: () => switch ((group.isPoker, live)) {
                (true, [final game, ...]) => showBuyIn(context, group, game),
                (true, []) => showStartGame(context, group).then((game) {
                  if (game != null && context.mounted) openGame(context, group, game);
                }),
                _ => showAddExpense(context, group),
              },
            ),
          ),
        ],
      ),
    );
  }
}
