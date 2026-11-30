import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/money.dart';
import '../../data/models.dart';
import '../../data/store.dart';
import '../../ui/icons.dart';
import '../../ui/sheet.dart';
import '../../ui/tokens.dart';
import '../../ui/widgets.dart';

/// Logs a buy-in and says so, with a way to take it back: a rebuy at the
/// table is one tap, and so is fixing the wrong one.
void logBuyInWithUndo(BuildContext context, Group group, PokerGame game, String memberId, {int? amount}) {
  final store = context.readStore;
  final previous = group.cashOutsFor(game.id).where((c) => c.memberId == memberId).firstOrNull;
  final buyIn = store.logBuyIn(group, game, memberId, amount: amount);
  final who = group.memberById(memberId);
  Toast.show(
    context,
    '${who == null ? 'Someone' : store.shortName(who)} bought in ${inr(buyIn.amount)}',
    action: 'Undo',
    onAction: () {
      if (store.groupById(group.id) != group || group.gameById(game.id)?.live != true) return;
      final stakes = group.buyInsFor(game.id).where((b) => b.memberId == memberId);
      if (!stakes.any((b) => b.id == buyIn.id)) return;
      final restore = previous != null && stakes.length > 1 &&
          !stakes.any((b) => b.id != buyIn.id && !b.at.isBefore(buyIn.at)) &&
          !group.cashOutsFor(game.id).any((c) => c.memberId == memberId);
      store.removeBuyIn(group, buyIn);
      if (restore) store.countStack(group, game, memberId, previous.chips, breakdown: previous.breakdown);
    },
  );
}

/// A buy-in for anyone at the table, at the usual amount or another.
Future<void> showBuyIn(BuildContext context, Group group, PokerGame game, {String? memberId}) =>
    showMullSheet<void>(context, fitContent: true, builder: (_) => _BuyInSheet(group: group, game: game, memberId: memberId));

class _BuyInSheet extends StatefulWidget {
  const _BuyInSheet({required this.group, required this.game, this.memberId});

  final Group group;
  final PokerGame game;
  final String? memberId;

  @override
  State<_BuyInSheet> createState() => _BuyInSheetState();
}

class _BuyInSheetState extends State<_BuyInSheet> {
  late String? _who = widget.memberId;
  late final _amount = AmountController(widget.game.buyIn);

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final store = context.store;
    final c = context.c;
    final playing = store.playersIn(widget.group, widget.game);
    // Who is at the table first, then anyone else in the group who sits down.
    final seats = [
      for (final id in playing) ?widget.group.memberById(id),
      for (final m in widget.group.seated)
        if (!playing.contains(m.id)) m,
    ];
    final amount = _amount.amount;

    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SheetHeader('Buy-in'),
          Padding(
            padding: const EdgeInsets.fromLTRB(30, 12, 30, 0),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final m in seats)
                  ChipButton(store.shortName(m), selected: _who == m.id, onTap: () => setState(() => _who = m.id)),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(30, 24, 30, 24),
            child: BigField(
              controller: _amount,
              numeric: true,
              hint: inr(widget.game.buyIn),
              onChanged: (_) => setState(() {}),
              trailing: Text('on the tab', style: ranade(11.5, color: c.ink3)),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: PillButton(
              amount == null ? 'Log it' : 'Log ${inr(amount)}',
              onTap: _who == null || amount == null || amount <= 0
                  ? null
                  : () {
                      logBuyInWithUndo(context, widget.group, widget.game, _who!, amount: amount);
                      Navigator.of(context).pop();
                    },
            ),
          ),
        ],
      ),
    );
  }
}


/// A friend throws someone chips from their own stack. Pick who, say how
/// much, and it is on the table; the result repays it at the end.
Future<void> showLoan(BuildContext context, Group group, PokerGame game, {required String borrower}) =>
    showMullSheet<void>(context, fitContent: true, builder: (_) => _LoanSheet(group: group, game: game, borrower: borrower));

class _LoanSheet extends StatefulWidget {
  const _LoanSheet({required this.group, required this.game, required this.borrower});

  final Group group;
  final PokerGame game;
  final String borrower;

  @override
  State<_LoanSheet> createState() => _LoanSheetState();
}

class _LoanSheetState extends State<_LoanSheet> {
  String? _from;
  final _amount = AmountController();

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final store = context.store;
    final c = context.c;
    final borrower = widget.group.memberById(widget.borrower);
    final lenders = [
      for (final id in store.playersIn(widget.group, widget.game))
        if (id != widget.borrower) ?widget.group.memberById(id),
    ];
    final amount = _amount.amount;

    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetHeader('Chips for ${borrower == null ? 'them' : store.shortName(borrower)}'),
          Padding(
            padding: const EdgeInsets.fromLTRB(30, 4, 30, 0),
            child: Text('From whose stack?', style: MullType.caption(c.ink3)),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(30, 10, 30, 0),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final m in lenders)
                  ChipButton(store.shortName(m), selected: _from == m.id, onTap: () => setState(() => _from = m.id)),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(30, 24, 30, 24),
            child: BigField(
              controller: _amount,
              numeric: true,
              hint: '₹',
              onChanged: (_) => setState(() {}),
              trailing: Text('worth of chips', style: ranade(11.5, color: c.ink3)),
              help: const Text('Nothing is paid now. Whoever lent them gets it back in the result.'),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: PillButton(
              amount == null ? 'Log it' : 'Log ${inr(amount)}',
              glyph: MullGlyph.chips,
              onTap: _from == null || amount == null || amount <= 0
                  ? null
                  : () {
                      final from = widget.group.memberById(_from!);
                      final loan = store.lendChips(widget.group, widget.game, from: _from!, to: widget.borrower, amount: amount);
                      HapticFeedback.mediumImpact();
                      Navigator.of(context).pop();
                      Toast.show(
                        context,
                        '${from == null ? 'A friend' : store.shortName(from)} lent '
                        '${borrower == null ? 'them' : store.shortName(borrower)} ${inr(loan.amount)}',
                        action: 'Undo',
                        onAction: () => store.removeBuyIn(widget.group, loan),
                      );
                    },
            ),
          ),
        ],
      ),
    );
  }
}
