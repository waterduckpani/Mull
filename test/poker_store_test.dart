import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/models.dart';
import 'package:mull/data/poker.dart';
import 'package:mull/data/store.dart';

/// Running a game from the store: start, buy in, count, finish, take it back.
void main() {
  late MullStore store;
  late List<Notice> sent;

  setUp(() {
    sent = [];
    store = MullStore.memory()
      ..autoNet = false
      ..clock = (() => DateTime(2026, 11, 28, 21))
      ..onNotice = sent.add;
    store.completeOnboarding(name: 'Host');
  });

  /// You run the table; A, B and C play. Everyone is on Mull.
  (Group, Member, Member, Member) table() {
    final g = store.addGroup('Poker', ['A', 'B', 'C'], poker: PokerSettings());
    final [_, a, b, c] = g.members;
    a.userId = 'ua';
    b.userId = 'ub';
    c.userId = 'uc';
    sent.clear();
    return (g, a, b, c);
  }

  /// The rebuys game: A buys in twice and busts, B ends on 1200, C on 800.
  PokerGame played(Group g, Member a, Member b, Member c) {
    final game = store.startGame(g, players: [a.id, b.id, c.id]);
    store.logBuyIn(g, game, a.id);
    store.countStack(g, game, a.id, 0);
    store.countStack(g, game, b.id, 1200);
    store.countStack(g, game, c.id, 800);
    return game;
  }

  test('a poker group starts with defaults', () {
    final g = store.addGroup('Poker', ['Rohan', 'Kabir'], poker: PokerSettings());
    expect(g.isPoker, isTrue);
    expect(g.poker!.buyIn, 500);
    expect(store.addGroup('Flat', ['Rohan']).isPoker, isFalse);
  });

  test('starting buys everyone in once', () {
    final (g, a, b, c) = table();
    final game = store.startGame(g, players: [a.id, b.id, c.id]);
    expect(g.buyInsFor(game.id).map((x) => x.amount), [500, 500, 500]);
    expect(game.live, isTrue);
    expect(game.name, startsWith('Poker · '));
    expect(game.name, endsWith('28 Nov'));
    expect(game.startedBy, g.you!.id);
    expect(store.playersIn(g, game), [a.id, b.id, c.id]);
  });

  test('a stack is counted in rupees, and chip values come with the game', () {
    final (g, a, b, c) = table();
    final game = store.startGame(g, players: [a.id, b.id], buyIn: 1000, chips: const [ChipColour('black', 100)]);
    expect(game.buyIn, 1000);
    expect(game.chipsPerBuyIn, 1000, reason: 'one unit counted is one rupee');
    expect(game.chipSet.map((x) => '$x'), ['black:100']);
    expect(g.poker!.chips.map((x) => '$x'), ['black:100'], reason: 'an admin starting it sets the group default');
    expect(g.poker!.buyIn, 1000);
  });

  test("a member's chip values are for their game only", () {
    final (g, a, b, c) = table();
    g.you!.role = MemberRole.member;
    final game = store.startGame(g, players: [a.id, b.id], chips: const [ChipColour('red', 5)]);
    expect(game.chipSet.map((x) => '$x'), ['red:5']);
    expect(g.poker!.chips, isEmpty);
  });

  test('a buy-in after a count clears it', () {
    final (g, a, b, c) = table();
    final game = store.startGame(g, players: [a.id, b.id]);
    store.countStack(g, game, a.id, 0);
    expect(g.cashOutsFor(game.id).map((x) => x.memberId), [a.id]);
    store.logBuyIn(g, game, a.id);
    expect(g.cashOutsFor(game.id), isEmpty);
  });

  test('counting the same stack twice keeps one count', () {
    final (g, a, b, c) = table();
    final game = store.startGame(g, players: [a.id, b.id]);
    store.countStack(g, game, a.id, 300);
    store.countStack(g, game, a.id, 450, breakdown: {'red': 4, 'blue': 2});
    expect(g.cashOutsFor(game.id).single.chips, 450);
    expect(g.cashOutsFor(game.id).single.breakdown, {'red': 4, 'blue': 2});
  });

  test('finishing posts one expense per winner', () {
    final (g, a, b, c) = table();
    final game = played(g, a, b, c);
    final posted = store.finishGame(g, game);
    expect(game.live, isFalse);
    expect(posted.map((e) => e.payerId), [b.id, c.id]);
    expect(posted.map((e) => e.shares), [
      {a.id: 700},
      {a.id: 300},
    ]);
    expect(posted.every((e) => e.gameId == game.id && e.description == game.name), isTrue);
    expect(g.pairBalance(b.id, a.id), 700);
    expect(g.total, 0);
  });

  test('finishing sends game notices, not expense notices', () {
    final (g, a, b, c) = table();
    store.finishGame(g, played(g, a, b, c));
    expect(sent.map((n) => n.kind).toSet(), {NoticeKind.gameFinished});
    final byUser = {for (final n in sent) n.to.single: n.body};
    expect(byUser['ua'], "You're down ₹1,000 · pay B ₹700, C ₹300");
    expect(byUser['ub'], "You're up ₹700 · A pays you ₹700");
    expect(byUser['uc'], "You're up ₹300 · A pays you ₹300");
  });

  test('a gap stops finishing unless it is split', () {
    final (g, a, b, c) = table();
    final game = store.startGame(g, players: [a.id, b.id]);
    store.countStack(g, game, a.id, 600);
    store.countStack(g, game, b.id, 300);
    expect(() => store.finishGame(g, game), throwsStateError);
    expect(game.live, isTrue);
    store.finishGame(g, game, splitGap: true);
    expect(game.gapSplit, -100);
    expect(g.pairBalance(a.id, b.id), 150);
  });

  test('reopen keeps payments already made', () {
    final (g, a, b, c) = table();
    final game = played(g, a, b, c);
    store.finishGame(g, game);
    g.settlements.add(Settlement(fromId: a.id, toId: b.id, amount: 200, status: SettlementStatus.confirmed));
    store.reopenGame(g, game);
    expect(game.live, isTrue);
    expect(g.expensesFor(game.id), isEmpty);
    expect(g.tombstones.where((t) => t.kind == TombstoneKind.expense).length, 2);
    expect(g.settlements, hasLength(1));
    expect(g.pairBalance(b.id, a.id), -200);
  });

  test('two phones finishing the same game write the same rows', () {
    final (g, a, b, c) = table();
    final game = played(g, a, b, c);
    final first = store.finishGame(g, game);
    // Every phone derives the same ids from the game and the winner, so a
    // second Finish lands on the first instead of doubling every debt.
    expect(first.map((e) => e.id), [
      stableId('${game.id}|result|${b.id}'),
      stableId('${game.id}|result|${c.id}'),
    ]);
    store.reopenGame(g, game);
    final again = store.finishGame(g, game);
    expect(again.map((e) => e.id), first.map((e) => e.id));
    expect(g.expensesFor(game.id), hasLength(2));
    expect(g.tombstones.where((t) => t.kind == TombstoneKind.expense), isEmpty,
        reason: 'refinishing brings the rows back rather than leaving them marked deleted');
    expect(g.pairBalance(b.id, a.id), 700);
  });

  test('finishing twice on one phone does not double anything', () {
    final (g, a, b, c) = table();
    final game = played(g, a, b, c);
    store.finishGame(g, game);
    store.finishGame(g, game);
    expect(g.expensesFor(game.id), hasLength(2));
    expect(g.pairBalance(b.id, a.id), 700);
  });

  test('delete takes everything with it', () {
    final (g, a, b, c) = table();
    final game = played(g, a, b, c);
    store.finishGame(g, game);
    store.deleteGame(g, game);
    expect(g.games, isEmpty);
    expect(g.buyIns, isEmpty);
    expect(g.cashOuts, isEmpty);
    expect(g.expenses, isEmpty);
    expect(g.tombstones.map((t) => t.kind).toSet(), {
      TombstoneKind.pokerGame,
      TombstoneKind.pokerBuyIn,
      TombstoneKind.pokerCashOut,
      TombstoneKind.expense,
    });
  });

  test('game results cannot be removed as expenses', () {
    final (g, a, b, c) = table();
    final game = played(g, a, b, c);
    final posted = store.finishGame(g, game);
    store.removeExpense(g, posted.first);
    expect(g.expensesFor(game.id), hasLength(2));
  });

  test('a seat in a live game cannot be removed', () {
    final g = store.addGroup('Poker', ['Guest', 'B'], poker: PokerSettings());
    final [_, guest, b] = g.members;
    final game = store.startGame(g, players: [guest.id, b.id]);
    expect(store.canRemoveMember(g, guest), isFalse);
    store.removeBuyIn(g, g.buyInsFor(game.id).firstWhere((x) => x.memberId == guest.id));
    expect(store.canRemoveMember(g, guest), isTrue);
  });

  test('only the starter or an admin manages a game', () {
    final (g, a, b, c) = table();
    final game = store.startGame(g, players: [a.id, b.id]);
    expect(store.canManageGame(g, game), isTrue);
    g.you!.role = MemberRole.member;
    expect(store.canManageGame(g, game), isTrue, reason: 'still the starter');
    final theirs = PokerGame(name: 'x', startedAt: DateTime(2026), buyIn: 500, chipsPerBuyIn: 500, startedBy: a.id);
    g.games.add(theirs);
    expect(store.canManageGame(g, theirs), isFalse);
  });

  test('receipt asks skip game results', () {
    final g = store.addGroup('Poker', ['B'], poker: PokerSettings());
    final [me, b] = g.members;
    b.userId = 'ub';
    final result = Expense(description: 'Poker', amount: 400, payerId: b.id, shares: {me.id: 400}, gameId: 'g');
    g.expenses.add(result);
    expect(store.canRequestReceipt(g, result), isFalse);
  });

  test('notice kind travels', () {
    expect(NoticeKind.gameFinished.wire, 'game_finished');
    expect(NoticeKindWire.read('game_finished'), NoticeKind.gameFinished);
  });
  test('a loan at the table moves chips between two players, not money into the pot', () {
    final (g, a, b, _) = table();
    final game = store.startGame(g, players: [a.id, b.id]);
    final loan = store.lendChips(g, game, from: a.id, to: b.id, amount: 200);
    expect(loan.lenderId, a.id);
    expect(stakesOf(g.buyInsFor(game.id)), {a.id: 300, b.id: 700});
    expect(potOf(g.buyInsFor(game.id)), 1000);
    expect(store.playersIn(g, game), [a.id, b.id]);
  });
}
