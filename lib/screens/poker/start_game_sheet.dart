import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/money.dart';
import '../../data/models.dart';
import '../../data/store.dart';
import '../../ui/icons.dart';
import '../../ui/sheet.dart';
import '../../ui/tokens.dart';
import '../../ui/widgets.dart';

/// Starts a game in two steps: who's playing, then what a buy-in costs.
/// Starting buys everyone in once. Returns the game, or null if closed.
Future<PokerGame?> showStartGame(BuildContext context, Group group) =>
    showMullSheet<PokerGame>(context, height: 640, builder: (_) => _StartSheet(group: group));

class _StartSheet extends StatefulWidget {
  const _StartSheet({required this.group});

  final Group group;

  @override
  State<_StartSheet> createState() => _StartSheetState();
}

class _StartSheetState extends State<_StartSheet> {
  late final Set<String> _playing = {for (final m in widget.group.seated) m.id};
  late final _buyIn = AmountController(widget.group.poker?.buyIn ?? 500);
  late final _chips = TextEditingController(text: '${widget.group.poker?.chipsPerBuyIn ?? 500}');
  bool _rate = false;

  @override
  void dispose() {
    _buyIn.dispose();
    _chips.dispose();
    super.dispose();
  }

  int? get _chipCount => int.tryParse(_chips.text.trim().replaceAll(',', ''));

  bool get _canStart => (_buyIn.amount ?? 0) > 0 && (_chipCount ?? 0) > 0 && _playing.isNotEmpty;

  void _start() {
    final store = context.readStore;
    final game = store.startGame(
      widget.group,
      // In the group's own order, whatever order they were ticked in.
      players: [for (final m in widget.group.members) if (_playing.contains(m.id)) m.id],
      buyIn: _buyIn.amount,
      chipsPerBuyIn: _chipCount,
    );
    HapticFeedback.mediumImpact();
    Navigator.of(context).pop(game);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final store = context.store;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetHeader(_rate ? 'New game · 2 of 2' : 'New game · 1 of 2'),
        Expanded(
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(30, 12, 30, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: _rate
                  ? [
                      Text('What does a buy-in get?', style: excon(28, tracking: -.02, color: c.ink)),
                      const SizedBox(height: 26),
                      BigField(
                        controller: _buyIn,
                        numeric: true,
                        hint: '₹500',
                        trailing: Text('buys', style: ranade(11.5, color: c.ink3)),
                        onChanged: (_) => setState(() {}),
                      ),
                      const SizedBox(height: 18),
                      BigField(
                        controller: _chips,
                        numeric: true,
                        hint: '500',
                        trailing: Text('chips', style: ranade(11.5, color: c.ink3)),
                        onChanged: (_) => setState(() {}),
                        help: const Text('Everyone in now buys in once. Rebuys are one tap at the table.'),
                      ),
                    ]
                  : [
                      Text("Who's playing?", style: excon(28, tracking: -.02, color: c.ink)),
                      const SizedBox(height: 18),
                      for (final m in widget.group.seated)
                        SelectionRow(
                          label: store.shortName(m),
                          selected: _playing.contains(m.id),
                          onTap: () => setState(() => _playing.contains(m.id) ? _playing.remove(m.id) : _playing.add(m.id)),
                        ),
                    ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
          child: _rate
              ? PillButton('Start game', onTap: _canStart ? _start : null)
              : PillButton(
                  'Next',
                  glyph: MullGlyph.chevronRight,
                  glyphTrailing: true,
                  onTap: _playing.isEmpty ? null : () => setState(() => _rate = true),
                ),
        ),
      ],
    );
  }
}

/// A rupee amount as the start sheet shows it.
String rate(PokerGame game) => '${inr(game.buyIn)} buys ${game.chipsPerBuyIn} chips';
