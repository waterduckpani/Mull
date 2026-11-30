import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/models.dart';

/// The rows a poker group carries, and that they print and travel like the rest.
void main() {
  Group pokerGroup() {
    final a = Member(name: 'A', isYou: true);
    final b = Member(name: 'B');
    final game = PokerGame(
      name: 'Poker · Fri 28 Nov',
      startedAt: DateTime(2026, 11, 28, 21),
      buyIn: 500,
      chipsPerBuyIn: 500,
      chipSet: const [ChipColour('red', 100)],
      startedBy: a.id,
    );
    return Group(
      name: 'Poker',
      poker: PokerSettings(chips: const [ChipColour('red', 100)]),
      members: [a, b],
      games: [game],
      buyIns: [
        PokerBuyIn(gameId: game.id, memberId: a.id, amount: 500, loggedBy: a.id),
        PokerBuyIn(gameId: game.id, memberId: b.id, amount: 500, loggedBy: a.id),
      ],
      cashOuts: [
        PokerCashOut(gameId: game.id, memberId: a.id, chips: 400, breakdown: const {'red': 4}, loggedBy: a.id),
      ],
      expenses: [
        Expense(description: 'Poker · Fri 28 Nov', amount: 100, payerId: b.id, shares: {a.id: 100}, gameId: game.id),
      ],
    );
  }

  test('PokerSettings defaults', () {
    final s = PokerSettings();
    expect(s.buyIn, 500);
    expect(s.chipsPerBuyIn, 500);
    expect(s.chips, isEmpty);
  });

  test('group round-trips through json with poker rows', () {
    final g = pokerGroup();
    final back = Group.fromJson((jsonDecode(jsonEncode(g.toJson())) as Map).cast());
    expect(back.isPoker, isTrue);
    expect(back.poker!.print, g.poker!.print);
    expect(back.printed, g.printed);
    expect(back.games.single.name, 'Poker · Fri 28 Nov');
    expect(back.games.single.live, isTrue);
    expect(back.games.single.chipSet.single.value, 100);
    expect(back.buyIns.length, 2);
    expect(back.cashOuts.single.breakdown, {'red': 4});
    expect(back.expenses.single.gameId, g.games.single.id);
  });

  test('cash-out id is stable per game and seat', () {
    final x = PokerCashOut(gameId: 'g1', memberId: 'm1', chips: 0, loggedBy: 'm1');
    expect(x.id, PokerCashOut.idFor('g1', 'm1'));
    expect(PokerCashOut.idFor('g1', 'm2'), isNot(x.id));
  });

  test('printed covers poker rows', () {
    final g = pokerGroup();
    expect(g.printed.keys, contains('pg:${g.games.single.id}'));
    for (final b in g.buyIns) {
      expect(g.printed.keys, contains('pb:${b.id}'));
    }
    expect(g.printed.keys, contains('pc:${g.cashOuts.single.id}'));
  });

  test('existing rows keep their print', () {
    final g = Group(name: 'Flat', icon: 'home');
    expect(g.groupPrint, ['Flat', 'home'].toString());
    final date = DateTime(2026, 11, 2);
    final e = Expense(description: 'Chai', amount: 60, payerId: 'a', shares: {'a': 30, 'b': 30}, date: date);
    expect(e.syncPrint, [
      'Chai', 60, 'a', [['a', 30], ['b', 30]], 'equal', null, null, '2026-11-02',
    ].toString());
  });

  test('hasPendingChanges sees an unacked buy-in', () {
    final g = pokerGroup()..syncedAt = DateTime(2026);
    g.acked
      ..clear()
      ..addAll(g.printed);
    expect(g.hasPendingChanges, isFalse);
    g.buyIns.add(PokerBuyIn(gameId: g.games.single.id, memberId: g.members.last.id, amount: 500, loggedBy: 'x'));
    expect(g.hasPendingChanges, isTrue);
  });

  test('total leaves out game results', () {
    final g = Group(name: 'Poker', members: [Member(name: 'A', isYou: true), Member(name: 'B')]);
    final [a, b] = g.members;
    g.expenses
      ..add(Expense(description: 'Dinner', amount: 600, payerId: a.id, shares: {a.id: 300, b.id: 300}))
      ..add(Expense(description: 'Poker', amount: 400, payerId: a.id, shares: {b.id: 400}, gameId: 'g'));
    expect(g.total, 600);
  });
  test('a loan travels with its lender, and a plain buy-in keeps the print it was acked with', () {
    final plain = PokerBuyIn(gameId: 'g', memberId: 'b', amount: 500, loggedBy: 'a');
    final loan = PokerBuyIn(gameId: 'g', memberId: 'b', amount: 200, loggedBy: 'a', lenderId: 'a');
    expect(plain.syncPrint, ['g', 'b', 500].toString());
    expect(loan.syncPrint, isNot(plain.syncPrint));
    final back = PokerBuyIn.fromJson(jsonDecode(jsonEncode(loan.toJson())) as Map<String, dynamic>);
    expect(back.lenderId, 'a');
  });
}
