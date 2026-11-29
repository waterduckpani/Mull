import 'package:flutter/material.dart';

import '../../data/models.dart';
import '../../ui/icons.dart';
import '../../ui/tab_bar.dart';

/// The places inside a group. A group shows four of them; see [tabsFor].
enum GroupTab {
  overview('Overview', MullGlyph.overview),
  ledger('Ledger', MullGlyph.ledger),
  recurring('Recurring', MullGlyph.repeat),
  games('Games', MullGlyph.chips),
  people('People', MullGlyph.groups);

  const GroupTab(this.label, this.glyph);

  final String label;
  final MullGlyph glyph;

  /// What an ordinary group shows, in the order the bar shows it.
  static const ordinary = [overview, ledger, recurring, people];

  /// A poker group: its games where the schedules would be. Nobody's poker
  /// night needs rent reminders.
  static const poker = [overview, ledger, games, people];
}

/// The tabs [group]'s bar shows.
List<GroupTab> tabsFor(Group group) => group.isPoker ? GroupTab.poker : GroupTab.ordinary;

/// The bar under every tab of a group: [MullTabBar] with the group's tabs.
class GroupBar extends StatelessWidget {
  const GroupBar({
    super.key,
    required this.current,
    required this.onSelect,
    required this.onAdd,
    this.addEnabled = true,
    this.tabs = GroupTab.ordinary,
  });

  final GroupTab current;
  final ValueChanged<GroupTab> onSelect;
  final VoidCallback onAdd;
  final List<GroupTab> tabs;

  /// False while you are alone in the group: an expense split with nobody
  /// moves no money, so the + says so instead of opening the form.
  final bool addEnabled;

  static const double height = MullTabBar.height;

  @override
  Widget build(BuildContext context) => MullTabBar(
    items: [for (final tab in tabs) TabItem(tab.label, tab.glyph)],
    current: tabs.indexOf(current).clamp(0, tabs.length - 1),
    onSelect: (i) => onSelect(tabs[i]),
    onAdd: onAdd,
    addEnabled: addEnabled,
  );
}
