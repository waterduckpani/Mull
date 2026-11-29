import 'package:flutter/cupertino.dart';

import '../../core/money.dart';
import '../../data/models.dart';
import '../../data/poker.dart';
import '../../data/store.dart';
import '../../ui/icons.dart';
import '../../ui/tokens.dart';
import '../../ui/widgets.dart';
import 'game_screen.dart';
import 'start_game_sheet.dart';

/// Opens a game: the table while it is live, the result once it is not.
Future<void> openGame(BuildContext context, Group group, PokerGame game) => Navigator.of(context).push(
  CupertinoPageRoute(builder: (_) => GameScreen(groupId: group.id, gameId: game.id)),
);

/// A game going on right now, at the top of a poker group's Overview.
class LiveGameCard extends StatelessWidget {
  const LiveGameCard({super.key, required this.group, required this.game, this.lift = Lift.focal});

  final Group group;
  final PokerGame game;
  final Lift lift;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final store = context.store;
    final inPlay = group.buyInsFor(game.id).fold(0, (s, b) => s + b.amount);
    final playing = store.playersIn(group, game).length;
    final line = '${gameLength(store.now().difference(game.startedAt))} · ${inr(inPlay)} in · $playing playing';

    return Pressable(
      onTap: () => openGame(context, group, game),
      scale: .985,
      semanticLabel: 'Game on, $line',
      child: ExcludeSemantics(
        child: Surface(
          lift: lift,
          radius: 28,
          padding: const EdgeInsets.fromLTRB(22, 20, 18, 22),
          child: Row(
            children: [
              MullIcon(MullGlyph.chips, size: 26, color: c.ink, filled: true),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Game on', style: MullType.cardTitle(c.ink, size: 18)),
                    const SizedBox(height: 5),
                    Text(line, style: MullType.caption(c.ink3, size: 12.5)),
                  ],
                ),
              ),
              MullIcon(MullGlyph.chevronRight, size: 18, color: c.ink3),
            ],
          ),
        ),
      ),
    );
  }
}

/// No game on: one card, one button. Everything else waits for the table.
class StartGameCard extends StatelessWidget {
  const StartGameCard({super.key, required this.group});

  final Group group;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Surface(
      lift: Lift.focal,
      radius: 28,
      padding: const EdgeInsets.fromLTRB(22, 20, 22, 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Eyebrow('Game night', size: 10.5, tracking: .18),
          const SizedBox(height: 14),
          Text(
            'Buy-ins go on a tab. Count the chips at the end, and Mull says who pays whom.',
            style: MullType.body(c.ink3),
          ),
          const SizedBox(height: 20),
          InlineButton(
            'Start a game',
            height: 48,
            expand: true,
            onTap: () async {
              final game = await showStartGame(context, group);
              if (game != null && context.mounted) await openGame(context, group, game);
            },
          ),
        ],
      ),
    );
  }
}
