import 'package:flutter/widgets.dart';

import '../../core/money.dart';
import '../../data/models.dart';
import '../../data/poker.dart';
import '../../data/store.dart';
import '../../ui/icons.dart';
import '../../ui/page.dart';
import '../../ui/tokens.dart';
import '../../ui/widgets.dart';
import 'live_game_card.dart';

/// A poker group's games: anything on now, the all-time table, then every
/// finished game, newest first.
class GamesTab extends StatelessWidget {
  const GamesTab({super.key, required this.groupId, this.bottomInset = 0});

  final String groupId;
  final double bottomInset;

  @override
  Widget build(BuildContext context) {
    final store = context.store;
    final c = context.c;
    final group = store.groupById(groupId);
    if (group == null) return const SizedBox.shrink();

    final live = group.games.where((g) => g.live).toList();
    final played = group.games.where((g) => !g.live).toList()..sort((a, b) => b.startedAt.compareTo(a.startedAt));
    final table = allTime(group);
    final me = group.you?.id;

    return MullPage(
      bottomInset: bottomInset,
      glow: const GlowSpec(size: 430, top: -160, right: -150),
      onRefresh: store.pullNow,
      header: const DetailBar(),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(Gutter.text, 22, Gutter.text, 0),
          child: Text(group.title, style: MullType.caption(c.ink3, size: 12.5)),
        ),
        PageTitle(
          'Games',
          body: played.isEmpty && live.isEmpty
              ? 'Every game you finish lands here, with who is up and who is down over all of them.'
              : null,
          padding: const EdgeInsets.fromLTRB(Gutter.text, 2, Gutter.text, 0),
        ),

        if (live.isNotEmpty)
          Stacked(
            padding: const EdgeInsets.fromLTRB(Gutter.card, 30, Gutter.card, 0),
            children: [for (final g in live) LiveGameCard(key: ValueKey(g.id), group: group, game: g)],
          ),

        if (table.isNotEmpty) ...[
          const Eyebrow('All time', size: 10.5, tracking: .18, padding: EdgeInsets.fromLTRB(Gutter.text, 36, Gutter.text, 6)),
          CardRows(
            children: [
              for (final r in table)
                _Line(
                  title: switch (group.memberById(r.seat)) {
                    final m? => store.shortName(m),
                    null => 'Someone',
                  },
                  detail: '${_upDown(r.net)} · ${r.games} ${r.games == 1 ? 'game' : 'games'}',
                ),
            ],
          ),
        ],

        if (played.isNotEmpty) ...[
          const Eyebrow('Played', size: 10.5, tracking: .18, padding: EdgeInsets.fromLTRB(Gutter.text, 36, Gutter.text, 6)),
          CardRows(
            children: [
              for (final g in played)
                _Line(
                  key: ValueKey(g.id),
                  title: g.name,
                  detail: yourResult(group, g, me),
                  onTap: () => openGame(context, group, g),
                ),
            ],
          ),
        ],
      ],
    );
  }
}

String _upDown(int net) => switch (net) {
  > 0 => 'up ${inr(net)}',
  < 0 => 'down ${inr(-net)}',
  _ => 'even',
};

/// How a finished game went for you, in the words a ledger row uses.
String yourResult(Group group, PokerGame game, String? me) {
  if (me == null || !group.buyIns.any((b) => b.gameId == game.id && b.memberId == me)) return "you didn't play";
  final net = gameResult(group, game.id)[me] ?? 0;
  return net == 0 ? 'you broke even' : "you're ${_upDown(net)}";
}

class _Line extends StatelessWidget {
  const _Line({super.key, required this.title, required this.detail, this.onTap});

  final String title;
  final String detail;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Pressable(
      onTap: onTap,
      scale: .99,
      haptic: false,
      semanticLabel: '$title, $detail',
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 16),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: ranade(16, color: c.ink), maxLines: 1, overflow: TextOverflow.ellipsis),
                    const SizedBox(height: 4),
                    Text(detail, style: MullType.caption(c.ink3, size: 12.5)),
                  ],
                ),
              ),
              if (onTap != null) MullIcon(MullGlyph.chevronRight, size: 16, color: c.ink3),
            ],
          ),
        ),
      ),
    );
  }
}
