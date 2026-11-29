import 'package:flutter/material.dart';

import '../../core/dates.dart';
import '../../core/money.dart';
import '../../data/models.dart';
import '../../data/store.dart';
import '../../ui/icons.dart';
import '../../ui/page.dart';
import '../../ui/tokens.dart';
import '../../ui/widgets.dart';
import '../poker/games_tab.dart';
import '../poker/live_game_card.dart';
import 'expense_sheet.dart';
import 'group_sheets.dart';
import 'split_editor.dart';

/// Everything that has happened in a group, in two lists.
///
/// Expenses and settlements are different kinds of fact and get told apart
/// rather than interleaved: one is what things cost, the other is who has paid
/// whom back. Nothing is ever removed for being old.
class LedgerScreen extends StatefulWidget {
  const LedgerScreen({super.key, required this.groupId, this.bottomInset = 0});

  final String groupId;

  /// Room under the content for the group screen's bar.
  final double bottomInset;

  @override
  State<LedgerScreen> createState() => _LedgerScreenState();
}

class _LedgerScreenState extends State<LedgerScreen> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    final store = context.store;
    final group = store.groupById(widget.groupId);
    if (group == null) return const SizedBox.shrink();

    final onExpenses = _tab == 0;
    final settled = store.settledExpenses(group);

    final expenses = oneRowPerGame([...group.expenses]..sort((a, b) => newestFirst(ledgerMoment(a), ledgerMoment(b))));
    final settlements = [...group.settlements]..sort((a, b) => newestFirst(ledgerMoment(a), ledgerMoment(b)));

    return MullPage(
      bottomInset: widget.bottomInset,
      glow: const GlowSpec(size: 430, top: -160, left: -150, right: null),
      header: const DetailBar(),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(Gutter.text, 22, Gutter.text, 0),
          child: Text(group.title, style: MullType.caption(context.c.ink3, size: 12.5)),
        ),
        const PageTitle('Ledger', padding: EdgeInsets.fromLTRB(Gutter.text, 2, Gutter.text, 0)),
        Padding(
          padding: const EdgeInsets.fromLTRB(Gutter.card, 24, Gutter.card, 0),
          child: Segmented(
            labels: const ['Expenses', 'Settlements'],
            index: _tab,
            onChanged: (i) => setState(() => _tab = i),
          ),
        ),
        const SizedBox(height: 28),

        if (onExpenses)
          if (expenses.isEmpty)
            const _Nothing(
              title: 'Nothing spent yet',
              body: 'Add the first expense and it shows up here, with who paid '
                  'and how it was split.',
            )
          else
            ..._byMonth(
              context,
              store,
              [for (final e in expenses) (e.date, e)],
              (item) => ExpenseRow(
                key: ValueKey(item.id as String),
                group: group,
                expense: item as Expense,
                settled: settled.contains(item.id),
              ),
            )
        else if (settlements.isEmpty)
          const _Nothing(
            title: 'Nobody has paid anybody yet',
            body: 'Every payment between the people in this group lands here, '
                'along with who confirmed it.',
          )
        else
          ..._byMonth(
            context,
            store,
            [for (final s in settlements) (s.date, s)],
            (item) => SettlementRow(
              key: ValueKey((item as Settlement).id),
              group: group,
              settlement: item,
            ),
          ),

        if (onExpenses ? expenses.isNotEmpty : settlements.isNotEmpty)
          Footnote(
            onExpenses ? 'Settled items stay here for good.' : 'A claim only clears a balance once it is confirmed.',
            padding: const EdgeInsets.fromLTRB(Gutter.text, 26, Gutter.text, 0),
          ),
      ],
    );
  }
}

/// Groups rows under a month eyebrow, newest month first.
List<Widget> _byMonth(
  BuildContext context,
  MullStore store,
  List<(DateTime, Object)> items,
  Widget Function(dynamic item) row,
) {
  final out = <Widget>[];
  String? month;
  for (final (date, item) in items) {
    final label = monthLabel(date, store.now());
    if (label != month) {
      month = label;
      out.add(
        Eyebrow(
          label,
          size: 10.5,
          tracking: .18,
          padding: EdgeInsets.fromLTRB(Gutter.text, out.isEmpty ? 0 : 30, Gutter.text, 14),
        ),
      );
    }
    out.add(row(item));
  }
  return out;
}

/// One line in the ledger. No card: rows are separated by a hairline, which is
/// the only place in Mull that draws a rule.
class _Row extends StatelessWidget {
  const _Row({
    required this.title,
    required this.caption,
    required this.amount,
    this.dimmed = false,
    this.trailing,
    this.under,
    this.onTap,
    this.onLongPress,
  });

  final String title;
  final String caption;
  final int amount;
  final bool dimmed;

  /// A line under the amount: what part of it was yours.
  final InlineSpan? under;
  final Widget? trailing;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Pressable(
      onTap: onTap,
      onLongPress: onLongPress,
      scale: .99,
      haptic: false,
      semanticLabel: [title, inr(amount), ?under?.toPlainText(), caption].join(', '),
      child: ExcludeSemantics(
        // Settled rows step back through ink weight, not opacity: fading the
        // whole row took its caption under the contrast floor.
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 22),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 18),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  title,
                                  style: ranade(16, color: dimmed ? c.ink2 : c.ink),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              ?trailing,
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            caption,
                            style: MullType.caption(c.ink3, size: 11.5),
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 14),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          inr(amount),
                          style: MullType.listAmount(dimmed ? c.ink2 : c.ink),
                        ),
                        if (under case final under?) ...[
                          const SizedBox(height: 5),
                          Text.rich(under, style: MullType.caption(c.ink3, size: 11.5)),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              const Hairline(),
            ],
          ),
        ),
      ),
    );
  }
}

/// An expense as the ledger shows it: the total, and your part of it.
class ExpenseRow extends StatelessWidget {
  const ExpenseRow({
    super.key,
    required this.group,
    required this.expense,
    required this.settled,
  });

  final Group group;
  final Expense expense;
  final bool settled;

  @override
  Widget build(BuildContext context) {
    // A poker result is a game, not a bill: one row for the night, which
    // opens the game.
    if (expense.gameId case final gameId?) {
      if (group.gameById(gameId) case final game?) return GameRow(group: group, game: game);
    }
    final c = context.c;
    final store = context.store;
    final payer = group.memberById(expense.payerId);
    // The total alone read as if all of it was yours: "₹10,000 · You paid" for
    // a dinner you were 90% of. A share of nothing says so, even when you
    // paid, because the cost was somebody else's.
    final share = expense.shares[group.you?.id] ?? 0;

    final split = describeSplit(group, expense.shares, expense.method, store.shortName);

    return _Row(
      title: expense.description,
      caption: [
        [
          payer == null ? 'someone paid' : '${store.shortName(payer)} paid',
          if (settled) 'settled' else split,
          if (expense.receipt != null) 'bill attached' else if (expense.receiptRequested) 'bill asked for',
          shortDate(expense.date),
        ].join(' · '),
        // The note's first line, where it can be seen without opening
        // anything. The whole of it is one tap away.
        if (expense.note case final note?) note.split('\n').first,
      ].join('\n'),
      amount: expense.amount,
      under: share > 0
          ? TextSpan(
              children: [
                const TextSpan(text: 'your share '),
                TextSpan(text: inr(share), style: TextStyle(color: c.ink2)),
              ],
            )
          : const TextSpan(text: 'not yours'),
      dimmed: settled,
      trailing: expense.isRecurring
          ? Padding(
              padding: const EdgeInsets.only(left: 8),
              child: MullIcon(MullGlyph.repeat, size: 13, color: c.ink3, strokeWidth: 1.7),
            )
          : null,
      onTap: () => showExpenseDetail(context, group, expense),
      onLongPress: () => showExpenseActions(context, group, expense),
    );
  }
}

/// The ledger's rows with a game's results folded into the first of them:
/// a game with three winners wrote three expenses and is one night.
List<T> oneRowPerGame<T>(Iterable<T> rows) {
  final seen = <String>{};
  return [
    for (final row in rows)
      if (row is! Expense || row.gameId == null || seen.add(row.gameId!)) row,
  ];
}

/// A finished poker game in the ledger: its name, how it went for you, and
/// the money it moved.
class GameRow extends StatelessWidget {
  const GameRow({super.key, required this.group, required this.game});

  final Group group;
  final PokerGame game;

  @override
  Widget build(BuildContext context) {
    final results = group.expensesFor(game.id);
    final moved = results.fold(0, (s, e) => s + e.amount);
    return _Row(
      title: game.name,
      caption: '${context.store.playersIn(group, game).length} played · ${shortDate(game.startedAt)}',
      amount: moved,
      under: TextSpan(text: yourResult(group, game, group.you?.id)),
      trailing: Padding(
        padding: const EdgeInsets.only(left: 8),
        child: MullIcon(MullGlyph.chips, size: 13, color: context.c.ink3, strokeWidth: 1.7),
      ),
      onTap: () => openGame(context, group, game),
    );
  }
}

/// A payment between two people, as the ledger shows it.
class SettlementRow extends StatelessWidget {
  const SettlementRow({super.key, required this.group, required this.settlement});

  final Group group;
  final Settlement settlement;

  @override
  Widget build(BuildContext context) {
    final store = context.store;
    final from = group.memberById(settlement.fromId);
    final to = group.memberById(settlement.toId);
    String name(Member? m) => m == null ? 'Someone' : store.shortName(m);

    final me = group.you?.id;
    final yours = settlement.fromId == me || settlement.toId == me;

    return _Row(
      title: switch (null) {
        // An offset is not a payment and must not be dressed as one. Nothing
        // left anybody's account; two debts pointing opposite ways cancelled.
        _ when settlement.offset => '${name(from)} and ${name(to)} netted off',
        _ when settlement.status == SettlementStatus.confirmed => '${name(from)} paid ${name(to)}',
        _ => '${name(from)} says they paid ${name(to)}',
      },
      caption: [
        if (settlement.offset)
          'Cancelled against another ledger'
        else
          switch (settlement.status) {
            SettlementStatus.confirmed => 'Confirmed',
            SettlementStatus.pending => 'Waiting to be confirmed',
            SettlementStatus.disputed => 'Not received',
          },
        if (settlement.utr != null) 'UPI ref ${settlement.utr}',
        shortDate(settlement.date),
      ].join(' · '),
      amount: settlement.amount,
      dimmed: settlement.status == SettlementStatus.confirmed,
      onTap: switch (null) {
        // Waiting on you to say it arrived.
        _ when settlement.status == SettlementStatus.pending && settlement.toId == me => () => showClaimCheck(
          context,
          group,
          settlement,
        ),
        // You disputed it and it has since turned up.
        _ when settlement.status == SettlementStatus.disputed && settlement.toId == me => () => showDisputedSettlement(
          context,
          group,
          settlement,
        ),
        // Your own claim, waiting on them or refused by them.
        _ when settlement.status != SettlementStatus.confirmed && settlement.fromId == me => () => showOwnClaim(
          context,
          group,
          settlement,
        ),
        // Anything else of yours: the only thing left to do is take it off.
        _ when yours => () => confirmRemoveSettlement(context, group, settlement),
        _ => null,
      },
      onLongPress: yours ? () => confirmRemoveSettlement(context, group, settlement) : null,
    );
  }
}

class _Nothing extends StatelessWidget {
  const _Nothing({required this.title, required this.body});

  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Gutter.text, 16, Gutter.text, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: MullType.statement(c.ink, size: 26)),
          const SizedBox(height: 12),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 300),
            child: Text(body, style: MullType.body(c.ink3)),
          ),
        ],
      ),
    );
  }
}
