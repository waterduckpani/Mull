import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/models.dart';
import 'package:mull/data/poker.dart';

/// The banker's arithmetic: what came in, what was counted, who pays whom.
void main() {
  const seats = ['A', 'B', 'C', 'D'];

  PokerGame game({int buyIn = 500, int chips = 500}) => PokerGame(
    id: 'g',
    name: 'Poker',
    startedAt: DateTime(2026, 11, 28),
    buyIn: buyIn,
    chipsPerBuyIn: chips,
    startedBy: 'A',
  );

  List<PokerBuyIn> bought(Map<String, List<int>> by) => [
    for (final MapEntry(key: who, value: amounts) in by.entries)
      for (final a in amounts) PokerBuyIn(gameId: 'g', memberId: who, amount: a, loggedBy: 'A'),
  ];

  List<PokerCashOut> counted(Map<String, int> by) => [
    for (final MapEntry(key: who, value: chips) in by.entries)
      PokerCashOut(gameId: 'g', memberId: who, chips: chips, loggedBy: 'A'),
  ];

  List<String> pays(PokerResult r) => r.payments.map((t) => t.toString()).toList();

  test('two players', () {
    final r = settleGame(game(), bought({'A': [500], 'B': [500]}), counted({'A': 700, 'B': 300}), seatOrder: seats);
    expect(r.net, {'A': 200, 'B': -200});
    expect(pays(r), ['B → A: 200']);
  });

  test('rebuys count', () {
    final r = settleGame(
      game(),
      bought({'A': [500, 500], 'B': [500], 'C': [500]}),
      counted({'A': 0, 'B': 1200, 'C': 800}),
      seatOrder: seats,
    );
    expect(r.net, {'A': -1000, 'B': 700, 'C': 300});
    expect(pays(r), ['A → B: 700', 'A → C: 300']);
  });

  test('one winner', () {
    final r = settleGame(
      game(),
      bought({'A': [500], 'B': [500], 'C': [500], 'D': [500]}),
      counted({'A': 0, 'B': 0, 'C': 0, 'D': 2000}),
      seatOrder: seats,
    );
    expect(pays(r), ['A → D: 500', 'B → D: 500', 'C → D: 500']);
  });

  test('biggest pays biggest', () {
    final t = pairUp({'L1': -600, 'L2': -400, 'W1': 700, 'W2': 300}, seatOrder: ['L1', 'L2', 'W1', 'W2']);
    expect(t.map((x) => x.toString()), ['L1 → W1: 600', 'L2 → W1: 100', 'L2 → W2: 300']);
  });

  test('all even', () {
    final r = settleGame(game(), bought({'A': [500], 'B': [500]}), counted({'A': 500, 'B': 500}), seatOrder: seats);
    expect(r.payments, isEmpty);
    expect(r.net, {'A': 0, 'B': 0});
  });

  test('chip check', () {
    final c = chipCheck(game(), bought({'A': [500], 'B': [500]}), counted({'A': 600, 'B': 300}));
    expect(c.chipsIn, 1000);
    expect(c.chipsOut, 900);
    expect(c.gapChips, -100);
    expect(c.gapRupees, -100);
    expect(c.balanced, isFalse);
  });

  test('a gap refuses to settle', () {
    expect(
      () => settleGame(game(), bought({'A': [500], 'B': [500]}), counted({'A': 600, 'B': 300}), seatOrder: seats),
      throwsStateError,
    );
  });

  test('split the gap, even', () {
    final r = settleGame(
      game(),
      bought({'A': [500], 'B': [500]}),
      counted({'A': 600, 'B': 300}),
      seatOrder: seats,
      splitGap: true,
    );
    expect(r.net, {'A': 150, 'B': -150});
    expect(r.gapChips, -100);
  });

  test('split the gap, odd', () {
    final r = settleGame(
      game(),
      bought({'A': [500], 'B': [500], 'C': [500]}),
      counted({'A': 700, 'B': 400, 'C': 300}),
      seatOrder: seats,
      splitGap: true,
    );
    expect(r.net, {'A': 234, 'B': -67, 'C': -167});
  });

  test('extra chips split too', () {
    final r = settleGame(
      game(),
      bought({'A': [500], 'B': [500]}),
      counted({'A': 560, 'B': 500}),
      seatOrder: seats,
      splitGap: true,
    );
    expect(r.net, {'A': 30, 'B': -30});
  });

  test('fractional rate', () {
    final r = settleGame(
      game(buyIn: 500, chips: 1000),
      bought({'A': [500], 'B': [500]}),
      counted({'A': 1001, 'B': 999}),
      seatOrder: seats,
    );
    expect(r.net, {'A': 1, 'B': -1});
  });

  test('missing count throws', () {
    expect(
      () => settleGame(game(), bought({'A': [500], 'B': [500]}), counted({'A': 1000}), seatOrder: seats),
      throwsStateError,
    );
  });

  test('net always sums to zero', () {
    final rng = Random(7);
    const rates = [(500, 500), (500, 1000), (1000, 100)];
    for (var i = 0; i < 200; i++) {
      final (buyIn, chips) = rates[rng.nextInt(rates.length)];
      final g = game(buyIn: buyIn, chips: chips);
      final players = [for (var p = 0; p < 2 + rng.nextInt(8); p++) 'p$p'];
      final buys = bought({
        for (final p in players) p: [for (var k = 0; k < 1 + rng.nextInt(4); k++) 100 + rng.nextInt(1901)],
      });
      final chipsIn = (buys.fold(0, (s, b) => s + b.amount) * chips / buyIn).round();
      // Deal the chips out at random, then lose or find a few.
      final stacks = {for (final p in players) p: 0};
      for (var c = 0; c < chipsIn; c += 1 + rng.nextInt(50)) {
        final p = players[rng.nextInt(players.length)];
        stacks[p] = stacks[p]! + min(1 + rng.nextInt(50), chipsIn - c);
      }
      final dealt = stacks.values.fold(0, (s, v) => s + v);
      stacks[players.first] = max(0, stacks[players.first]! + chipsIn - dealt + rng.nextInt(41) - 20);
      final r = settleGame(g, buys, counted(stacks), seatOrder: players, splitGap: true);
      expect(r.net.values.fold(0, (s, v) => s + v), 0, reason: 'game $i');
      expect(r.payments.length, lessThanOrEqualTo(players.length - 1), reason: 'game $i');
    }
  });
  test('chips lent at the table are repaid in the result, and are not money in', () {
    // A throws B 200 chips mid-game. B's stack has A's 200 in it and owes
    // them back, so the loan is not money into the pot.
    final rows = [
      ...bought({'A': [500], 'B': [500]}),
      PokerBuyIn(gameId: 'g', memberId: 'B', amount: 200, loggedBy: 'A', lenderId: 'A'),
    ];
    final check = chipCheck(game(), rows, counted({'A': 100, 'B': 900}));
    expect(check.chipsIn, 1000, reason: 'a loan is not money in');
    expect(check.balanced, isTrue);
    expect(stakesOf(rows), {'A': 300, 'B': 700});
    expect(potOf(rows), 1000);
    final r = settleGame(game(), rows, counted({'A': 100, 'B': 900}), seatOrder: seats);
    expect(r.net, {'A': -200, 'B': 200});
    expect(pays(r), ['A → B: 200']);
  });
}
