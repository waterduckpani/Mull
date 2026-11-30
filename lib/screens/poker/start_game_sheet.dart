import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../data/models.dart';
import '../../data/store.dart';
import '../../ui/icons.dart';
import '../../ui/page.dart';
import '../../ui/sheet.dart';
import '../../ui/tokens.dart';
import '../../ui/widgets.dart';
import 'chip_settings_sheet.dart';

/// Starts a game in two steps: who's playing, then the buy-in and what the
/// chips are worth. Starting buys everyone in once. Returns the game, or null
/// if closed.
Future<PokerGame?> showStartGame(BuildContext context, Group group) =>
    showMullSheet<PokerGame>(context, height: 700, builder: (_) => _StartSheet(group: group));

class _StartSheet extends StatefulWidget {
  const _StartSheet({required this.group});

  final Group group;

  @override
  State<_StartSheet> createState() => _StartSheetState();
}

class _StartSheetState extends State<_StartSheet> {
  late final Set<String> _playing = {for (final m in widget.group.seated) m.id};
  late final _buyIn = AmountController(widget.group.poker?.buyIn ?? 500);
  late List<ChipColour> _chips = [...?widget.group.poker?.chips];
  bool _second = false;

  @override
  void dispose() {
    _buyIn.dispose();
    super.dispose();
  }

  bool get _canStart => (_buyIn.amount ?? 0) > 0 && _playing.isNotEmpty;

  void _start() {
    final game = context.readStore.startGame(
      widget.group,
      // In the group's own order, whatever order they were ticked in.
      players: [for (final m in widget.group.members) if (_playing.contains(m.id)) m.id],
      buyIn: _buyIn.amount,
      chips: _chips,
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
        SheetHeader(
          _second ? 'New game · 2 of 2' : 'New game · 1 of 2',
          action: _second
              ? CircleButton(
                  filled: false,
                  semanticLabel: "Back to who's playing",
                  onTap: () => setState(() => _second = false),
                  child: MullIcon(MullGlyph.chevronLeft, size: 17, color: c.ink2, strokeWidth: 1.8),
                )
              : null,
        ),
        Expanded(
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: const EdgeInsets.fromLTRB(0, 12, 0, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: _second
                  ? [
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 30),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text("What's the buy-in?", style: excon(28, tracking: -.02, color: c.ink)),
                            const SizedBox(height: 26),
                            BigField(
                              controller: _buyIn,
                              numeric: true,
                              hint: '₹500',
                              trailing: Text('each', style: ranade(11.5, color: c.ink3)),
                              onChanged: (_) => setState(() {}),
                              help: const Text('Everyone in now buys in once. Rebuys are one tap at the table.'),
                            ),
                            const SizedBox(height: 30),
                            ChipValues(chips: _chips, onChanged: (chips) => setState(() => _chips = chips)),
                          ],
                        ),
                      ),
                    ]
                  : [
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 30),
                        child: Text("Who's playing?", style: excon(28, tracking: -.02, color: c.ink)),
                      ),
                      const SizedBox(height: 18),
                      Stacked(
                        gap: 8,
                        padding: const EdgeInsets.symmetric(horizontal: Gutter.card),
                        children: [
                          for (final m in widget.group.seated)
                            SelectionRow(
                              key: ValueKey(m.id),
                              label: store.shortName(m),
                              detail: m.isYou || m.isLinked ? null : 'Not on Mull',
                              selected: _playing.contains(m.id),
                              onTap: () =>
                                  setState(() => _playing.contains(m.id) ? _playing.remove(m.id) : _playing.add(m.id)),
                            ),
                        ],
                      ),
                    ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
          child: _second
              ? PillButton('Start game', onTap: _canStart ? _start : null)
              : PillButton(
                  _playing.length < 2 ? 'Pick at least two' : 'Next',
                  glyph: MullGlyph.chevronRight,
                  glyphTrailing: true,
                  onTap: _playing.length < 2 ? null : () => setState(() => _second = true),
                ),
        ),
      ],
    );
  }
}
