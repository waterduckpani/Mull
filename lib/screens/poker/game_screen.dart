import 'package:flutter/cupertino.dart';

import '../../core/money.dart';
import '../../core/split.dart';
import '../../data/models.dart';
import '../../data/poker.dart';
import '../../data/store.dart';
import '../../ui/icons.dart';
import '../../ui/page.dart';
import '../../ui/sheet.dart';
import '../../ui/tokens.dart';
import '../../ui/widgets.dart';
import '../groups/group_sheets.dart' show showSettleUp;
import 'buy_in_sheet.dart';
import 'count_flow.dart';

/// "Rohan pays you ₹700", "You pay Kabir ₹300".
String paymentLine(MullStore store, Group group, Transfer t) {
  String name(String id, {required bool subject}) {
    final m = group.memberById(id);
    if (m == null) return 'Someone';
    if (m.isYou) return subject ? 'You' : 'you';
    return store.shortName(m);
  }

  final from = name(t.from, subject: true);
  return '$from ${from == 'You' ? 'pay' : 'pays'} ${name(t.to, subject: false)} ${inr(t.amount)}';
}

/// "up ₹700", "down ₹1,000", "even".
String upDown(int net) => switch (net) {
  > 0 => 'up ${inr(net)}',
  < 0 => 'down ${inr(-net)}',
  _ => 'even',
};

/// What the count did with a gap, in one line: "₹100 short, split 3 ways".
String gapLine(PokerGame game, int gapChips, int players) {
  final rupees = (gapChips.abs() * game.buyIn / game.chipsPerBuyIn).round();
  return '${inr(rupees)} ${gapChips < 0 ? 'short' : 'over'}, split $players ways';
}

/// What a game's screens show once the game is gone: deleted on another
/// phone, or the group left. Nothing, and the screen steps back on its own
/// rather than leaving a blank page. Only while it is the screen on top, so a
/// screen already on its way out (deleted from its own menu) pops nothing else.
Widget leaveIfGone(BuildContext context) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!context.mounted) return;
    if (ModalRoute.of(context)?.isCurrent ?? false) Navigator.of(context).maybePop();
  });
  return const SizedBox.shrink();
}

/// One game. Live, it is the table: who is in, a + to rebuy, and the count.
/// Finished, it is the result: who came out where, and who pays whom.
class GameScreen extends StatelessWidget {
  const GameScreen({super.key, required this.groupId, required this.gameId});

  final String groupId;
  final String gameId;

  @override
  Widget build(BuildContext context) {
    final store = context.store;
    final group = store.groupById(groupId);
    final game = group?.gameById(gameId);
    if (group == null || game == null) return leaveIfGone(context);
    return game.live
        ? _ToastsClearTheButton(child: _Live(group: group, game: game))
        : _Finished(group: group, game: game);
  }
}

/// "Rohan bought in ₹500 · Undo" sits above Count chips, not on it, so the
/// next tap at the table is never under a notice.
class _ToastsClearTheButton extends StatefulWidget {
  const _ToastsClearTheButton({required this.child});

  final Widget child;

  @override
  State<_ToastsClearTheButton> createState() => _ToastsClearTheButtonState();
}

class _ToastsClearTheButtonState extends State<_ToastsClearTheButton> {
  late final double _before;

  @override
  void initState() {
    super.initState();
    _before = Toast.raise;
    Toast.raise = 58 + 14;
  }

  @override
  void dispose() {
    Toast.raise = _before;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _Live extends StatelessWidget {
  const _Live({required this.group, required this.game});

  final Group group;
  final PokerGame game;

  @override
  Widget build(BuildContext context) {
    final store = context.store;
    final c = context.c;
    final buyIns = group.buyInsFor(game.id);
    final counted = {for (final x in group.cashOutsFor(game.id)) x.memberId: x.chips};
    final players = store.playersIn(group, game);
    final inPlay = potOf(buyIns);

    return MullPage(
      glow: const GlowSpec(size: 440, top: -160, left: -150, right: null),
      header: const DetailBar(),
      bottom: PillButton(
        'Count chips',
        onTap: players.isEmpty
            ? null
            : () => Navigator.of(context).push(
                CupertinoPageRoute(builder: (_) => CountFlow(groupId: group.id, gameId: game.id)),
              ),
      ),
      children: [
        PageTitle(
          game.name,
          subtitle: '${inr(game.buyIn)} buy-in · ${inr(inPlay)} in',
          padding: const EdgeInsets.fromLTRB(Gutter.text, 22, Gutter.text, 0),
        ),
        const SizedBox(height: 26),
        CardRows(
          children: [
            for (final id in players)
              if (group.memberById(id) case final m?)
                () {
                  final mine = buyIns.where((b) => b.memberId == id && !b.isLoan).toList();
                  final total = mine.fold(0, (s, b) => s + b.amount);
                  final borrowed = buyIns.where((b) => b.memberId == id && b.isLoan).toList();
                  final lent = buyIns.where((b) => b.lenderId == id).fold(0, (s, b) => s + b.amount);
                  final name = store.shortName(m);
                  String lender(String id) => switch (group.memberById(id)) {
                    final m? => store.shortName(m),
                    null => 'a friend',
                  };
                  return _Seat(
                    key: ValueKey(id),
                    title: name,
                    detail: [
                      '${mine.length} ${mine.length == 1 ? 'buy-in' : 'buy-ins'} · ${inr(total)}',
                      for (final b in borrowed) '${inr(b.amount)} from ${lender(b.lenderId!)}',
                      if (lent > 0) 'lent ${inr(lent)}',
                      if (counted[id] case final chips?) 'cashed out ${inr((chips * game.buyIn / game.chipsPerBuyIn).round())}',
                    ].join(' · '),
                    onTap: () => _playerSheet(context, m),
                    trailing: CircleButton(
                      filled: false,
                      semanticLabel: 'Rebuy for $name',
                      onTap: () => logBuyInWithUndo(context, group, game, id),
                      child: MullIcon(MullGlyph.plus, size: 17, color: c.ink, strokeWidth: 1.8),
                    ),
                  );
                }(),
          ],
        ),
        if (group.youAreAdmin || group.seated.any((m) => !players.contains(m.id)))
          Padding(
          padding: const EdgeInsets.fromLTRB(Gutter.text, 8, Gutter.text, 0),
          child: Pressable(
            onTap: () => _addPlayer(context),
            scale: .98,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 14),
              child: Row(
                children: [
                  MullIcon(MullGlyph.plus, size: 16, color: c.ink2, strokeWidth: 1.8),
                  const SizedBox(width: 12),
                  Text('Add player', style: ranade(15, color: c.ink2)),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// One player's buy-ins, another amount, or cashing them out now.
  Future<void> _playerSheet(BuildContext context, Member m) {
    final store = context.readStore;
    return showMullSheet<void>(
      context,
      fitContent: true,
      builder: (sheet) {
        final mine = group.buyInsFor(game.id).where((b) => b.memberId == m.id).toList();
        return _ActionSheet(
          title: store.shortName(m),
          children: [
              SheetAction(
                'Another amount',
                onTap: () {
                  Navigator.of(sheet).pop();
                  showBuyIn(context, group, game, memberId: m.id);
                },
              ),
              if (store.playersIn(group, game).length > 1)
                SheetAction(
                  'Chips from a friend',
                  detail: 'Repaid in the result',
                  onTap: () {
                    Navigator.of(sheet).pop();
                    showLoan(context, group, game, borrower: m.id);
                  },
                ),
              SheetAction(
                'Cash out now',
                detail: 'Count their stack',
                onTap: () {
                  Navigator.of(sheet).pop();
                  showCountOne(context, group, game, m);
                },
              ),
              for (final b in mine)
                SheetAction(
                  b.isLoan
                      ? 'Take off ${inr(b.amount)} from ${switch (group.memberById(b.lenderId!)) {
                          final l? => store.shortName(l),
                          null => 'a friend',
                        }}'
                      : 'Take off ${inr(b.amount)}',
                  destructive: true,
                  onTap: () {
                    Navigator.of(sheet).pop();
                    store.removeBuyIn(group, b);
                    Toast.show(context, 'Took off ${inr(b.amount)}', action: 'Undo', onAction: () => store.restoreBuyIn(group, b));
                  },
                ),
            ],
        );
      },
    );
  }

  /// Somebody sits down: anyone in the group, or a new name.
  Future<void> _addPlayer(BuildContext context) {
    final store = context.readStore;
    final playing = store.playersIn(group, game);
    return showMullSheet<void>(
      context,
      fitContent: true,
      builder: (sheet) => _ActionSheet(
        title: 'Add player',
        children: [
            for (final m in group.seated)
              if (!playing.contains(m.id))
                SheetAction(
                  store.shortName(m),
                  detail: 'buys in ${inr(game.buyIn)}',
                  onTap: () {
                    Navigator.of(sheet).pop();
                    logBuyInWithUndo(context, group, game, m.id);
                  },
                ),
            const SizedBox(height: 8),
            // Someone new sits down. While a game is on, anyone at the table
            // can seat them, as a name with nobody behind it; the server
            // allows exactly that (see 20261130125000_poker_loans.sql).
            _NewName(
              onSubmitted: (typed) {
                final seat = typed.trim().isEmpty ? null : store.addMember(group, typed.trim());
                if (seat == null) return;
                Navigator.of(sheet).pop();
                logBuyInWithUndo(context, group, game, seat.id);
              },
            ),
          ],
      ),
    );
  }
}

/// "Someone new": a name field that owns its controller, so it is disposed
/// with the sheet and not while the sheet is still closing.
class _NewName extends StatefulWidget {
  const _NewName({required this.onSubmitted});

  final ValueChanged<String> onSubmitted;

  @override
  State<_NewName> createState() => _NewNameState();
}

class _NewNameState extends State<_NewName> {
  final _name = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => BigField(
    controller: _name,
    hint: 'Someone new',
    size: 22,
    capitalization: TextCapitalization.words,
    textInputAction: TextInputAction.done,
    onSubmitted: widget.onSubmitted,
  );
}

class _Finished extends StatelessWidget {
  const _Finished({required this.group, required this.game});

  final Group group;
  final PokerGame game;

  @override
  Widget build(BuildContext context) {
    final store = context.store;
    final c = context.c;
    final players = store.playersIn(group, game);
    final net = gameResult(group, game.id);
    final payments = [
      for (final e in group.expensesFor(game.id))
        for (final s in e.shares.entries) Transfer(from: s.key, to: e.payerId, amount: s.value),
    ];
    final inPlay = potOf(group.buyInsFor(game.id));

    return MullPage(
      glow: const GlowSpec(size: 440, top: -160, left: -150, right: null),
      header: DetailBar(
        trailing: store.canManageGame(group, game)
            ? CircleButton(
                filled: false,
                semanticLabel: 'Game options',
                onTap: () => _options(context),
                child: MullIcon(MullGlyph.more, size: 18, color: c.ink2),
              )
            : null,
      ),
      children: [
        PageTitle(
          game.name,
          subtitle: '${inr(inPlay)} in · ${players.length} played',
          padding: const EdgeInsets.fromLTRB(Gutter.text, 22, Gutter.text, 0),
        ),
        if (game.gapSplit != 0)
          Footnote(gapLine(game, game.gapSplit, players.length), padding: const EdgeInsets.fromLTRB(Gutter.text, 14, Gutter.text, 0)),
        const Eyebrow('How it went', size: 10.5, tracking: .18, padding: EdgeInsets.fromLTRB(Gutter.text, 32, Gutter.text, 6)),
        CardRows(
          children: [
            for (final id in players)
              if (group.memberById(id) case final m?)
                _Seat(key: ValueKey(id), title: store.shortName(m), detail: upDown(net[id] ?? 0)),
          ],
        ),
        if (payments.isNotEmpty) ...[
          const Eyebrow('Original game result', size: 10.5, tracking: .18, padding: EdgeInsets.fromLTRB(Gutter.text, 32, Gutter.text, 6)),
          for (final t in payments)
            Padding(
              padding: const EdgeInsets.fromLTRB(Gutter.text, 10, Gutter.text, 0),
              child: Row(
                children: [
                  Expanded(child: Text(paymentLine(store, group, t), style: ranade(15.5, color: c.ink))),
                  // Yours to pay, and still open: settle it at the table rather
                  // than from Overview later. Capped at what is left, since a
                  // payment made since counts.
                  if (group.you?.id == t.from && -group.pairBalanceWithYou(t.to) > 0)
                    InlineButton(
                      'Pay',
                      height: 34,
                      onTap: () {
                        final open = -group.pairBalanceWithYou(t.to);
                        showSettleUp(context, group, Transfer(from: t.from, to: t.to, amount: t.amount < open ? t.amount : open));
                      },
                    ),
                ],
              ),
            ),
          Footnote(
            'These amounts are from the end of the game. Overview includes later payments.',
            padding: const EdgeInsets.fromLTRB(Gutter.text, 22, Gutter.text, 0),
          ),
        ],
      ],
    );
  }

  Future<void> _options(BuildContext context) {
    final store = context.readStore;
    final players = store.playersIn(group, game).toSet();
    final payments = group.settlements.where((s) => players.contains(s.fromId) && players.contains(s.toId) &&
        !s.date.isBefore(game.startedAt)).toList();
    return showMullSheet<void>(
      context,
      fitContent: true,
      builder: (sheet) => _ActionSheet(
        title: game.name,
        children: [
            if (payments.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(
                  'Changing this result takes its debts out. These payments stay in the ledger '
                  'and can leave money owed the other way.',
                  style: MullType.caption(context.c.ink3),
                ),
              ),
              for (final row in payments)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(
                    '${store.shortName(group.memberById(row.fromId) ?? Member(name: 'Someone'))} paid '
                    '${store.shortName(group.memberById(row.toId) ?? Member(name: 'someone'))} ${inr(row.amount)}'
                    '${switch (row.status) {
                      SettlementStatus.pending => ' · not confirmed yet',
                      SettlementStatus.disputed => ' · not received',
                      SettlementStatus.confirmed => '',
                    }}',
                    style: ranade(14.5, color: context.c.ink2),
                  ),
                ),
              const SizedBox(height: 8),
            ],
            SheetAction(
              'Reopen',
              detail: 'Back to counting',
              onTap: () {
                Navigator.of(sheet).pop();
                store.reopenGame(group, game);
              },
            ),
            SheetAction(
              'Delete game',
              destructive: true,
              onTap: () {
                Navigator.of(sheet).pop();
                Navigator.of(context).pop();
                store.deleteGame(group, game);
              },
            ),
          ],
      ),
    );
  }
}

/// A short sheet of actions under a title.
class _ActionSheet extends StatelessWidget {
  const _ActionSheet({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SheetHeader(title),
      Padding(
        padding: const EdgeInsets.fromLTRB(30, 4, 30, 24),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
      ),
    ],
  );
}

/// A name, a line under it, and maybe something to tap on the right.
class _Seat extends StatelessWidget {
  const _Seat({super.key, required this.title, required this.detail, this.trailing, this.onTap});

  final String title;
  final String detail;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Pressable(
      onTap: onTap,
      scale: .99,
      haptic: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(22, 12, 16, 12),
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
            ?trailing,
          ],
        ),
      ),
    );
  }
}
