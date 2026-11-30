import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/models.dart';
import 'package:mull/data/poker.dart';
import 'package:mull/data/store.dart';
import 'package:mull/screens/poker/count_flow.dart';
import 'package:mull/screens/poker/game_screen.dart';
import 'package:mull/screens/poker/start_game_sheet.dart';
import 'package:mull/ui/sheet.dart';
import 'package:mull/ui/tokens.dart';
import 'package:mull/ui/widgets.dart';

/// A night at the table: start, rebuy, count, finish.
void main() {
  final navigator = GlobalKey<NavigatorState>();
  late MullStore store;
  late Group g;
  late Member me, rohan, kabir;

  setUp(() {
    store = MullStore.memory()
      ..autoNet = false
      ..clock = (() => DateTime(2026, 11, 28, 21));
    store.completeOnboarding(name: 'Host');
    g = store.addGroup('Poker', ['Rohan', 'Kabir'], poker: PokerSettings());
    [me, rohan, kabir] = g.members;
  });

  Future<void> pump(WidgetTester t, Widget home) async {
    // Roomy: the test font is much wider than the app's.
    await t.binding.setSurfaceSize(const Size(600, 1100));
    await t.pumpWidget(
      StoreScope(
        store: store,
        child: ListenableBuilder(
          listenable: store,
          builder: (_, _) => MaterialApp(navigatorKey: navigator, theme: buildTheme(MullColors.dark), home: home),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> openGame(WidgetTester t, PokerGame game) async {
    await pump(t, const Placeholder());
    navigator.currentState!.push(CupertinoPageRoute(builder: (_) => GameScreen(groupId: g.id, gameId: game.id)));
    await t.pumpAndSettle();
  }

  void flowTest(String description, Future<void> Function(WidgetTester t) body) => testWidgets(description, (t) async {
    final semantics = t.ensureSemantics();
    try {
      await body(t);
    } finally {
      // An undo toast keeps a timer; it goes with the test.
      Toast.hide();
      await t.pump(const Duration(seconds: 6));
      semantics.dispose();
      await t.binding.setSurfaceSize(null);
    }
  });

  Finder countField(Member who) =>
      find.descendant(of: find.byKey(ValueKey('count-${who.id}')), matching: find.byType(TextField));

  Future<void> count(WidgetTester t, Member who, int rupees) async {
    await t.enterText(countField(who), '$rupees');
    await t.pumpAndSettle();
  }

  // A second tap on the same button inside 350ms is read as a double tap and
  // dropped (see Pressable). Next and Finish are the same button slot, so a
  // person's pause between them is part of the test.
  // The guard reads the frame clock, which only moves when a frame is drawn.
  Future<void> pause(WidgetTester t) {
    t.binding.scheduleFrame();
    return t.pump(const Duration(milliseconds: 400));
  }

  Future<void> toCount(WidgetTester t) async {
    await t.tap(find.text('Count chips'));
    await t.pumpAndSettle();
  }

  flowTest('starting picks the players and buys them in', (t) async {
    PokerGame? started;
    await pump(
      t,
      Builder(
        builder: (context) => Center(
          child: TextButton(onPressed: () async => started = await showStartGame(context, g), child: const Text('go')),
        ),
      ),
    );
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    expect(find.text("Who's playing?"), findsOneWidget);
    await t.tap(find.text('Kabir')); // sitting this one out
    await t.pumpAndSettle();
    await t.tap(find.text('Next'));
    await t.pumpAndSettle();
    expect(find.text('Start game'), findsOneWidget);
    await pause(t);
    await t.tap(find.text('Start game'));
    await t.pumpAndSettle();
    expect(started, isNotNull);
    expect(store.playersIn(g, started!), [me.id, rohan.id]);
    expect(g.buyInsFor(started!.id).map((b) => b.amount), [500, 500]);
  });

  flowTest('start → rebuy → count → finish', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id, kabir.id]);
    await openGame(t, game);
    await t.tap(find.bySemanticsLabel('Rebuy for Rohan'));
    await t.pumpAndSettle();
    expect(g.buyInsFor(game.id).where((b) => b.memberId == rohan.id), hasLength(2));
    expect(find.text('2 buy-ins · ₹1,000'), findsOneWidget);

    await toCount(t);
    await count(t, me, 1200);
    await count(t, rohan, 0);
    await count(t, kabir, 800);
    expect(find.text('Stacks add up ✓'), findsOneWidget);
    await t.tap(find.text('Next'));
    await t.pumpAndSettle();
    expect(find.text('Rohan pays you ₹700'), findsOneWidget);
    expect(find.text('Rohan pays Kabir ₹300'), findsOneWidget);
    await pause(t);
    await t.tap(find.text('Finish'));
    await t.pumpAndSettle();

    final expected = settleGame(game, g.buyInsFor(game.id), g.cashOutsFor(game.id),
        seatOrder: [for (final m in g.members) m.id]);
    expect(game.live, isFalse);
    expect(gameResult(g, game.id), {for (final e in expected.net.entries) if (e.value != 0) e.key: e.value});
    expect(find.text('Rohan pays you ₹700'), findsOneWidget, reason: 'the finished game shows its payments');
  });

  flowTest('a gap blocks Finish until it is split', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id, kabir.id]);
    await openGame(t, game);
    await toCount(t);
    await count(t, me, 600);
    await count(t, rohan, 500);
    await count(t, kabir, 300);
    expect(find.text('₹100 missing'), findsOneWidget);
    await t.tap(find.text('Next'));
    await t.pumpAndSettle();
    expect(find.text('Finish'), findsNothing);
    await t.tap(find.text('Split it between everyone'));
    await t.pumpAndSettle();
    expect(find.text('₹100 short, split 3 ways'), findsOneWidget);
    await t.tap(find.text('Finish'));
    await t.pumpAndSettle();
    expect(game.live, isFalse);
    expect(game.gapSplit, -100);
  });

  flowTest('busted is a tap', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id]);
    await openGame(t, game);
    await toCount(t);
    await t.tap(find.bySemanticsLabel('Rohan busted'));
    await t.pumpAndSettle();
    expect(g.cashOutsFor(game.id).single.chips, 0);
  });

  flowTest('counting by colour adds it up', (t) async {
    g.poker!.chips = const [ChipColour('red', 100), ChipColour('blue', 25)];
    final game = store.startGame(g, players: [me.id, rohan.id]);
    await openGame(t, game);
    await toCount(t);
    for (var i = 0; i < 4; i++) {
      await t.tap(find.bySemanticsLabel('More red for Rohan'));
    }
    for (var i = 0; i < 7; i++) {
      await t.tap(find.bySemanticsLabel('More blue for Rohan'));
    }
    await t.pumpAndSettle();
    final counted = g.cashOutsFor(game.id).single;
    expect(counted.chips, 575);
    expect(counted.breakdown, {'red': 4, 'blue': 7});
    expect(find.text('₹575'), findsOneWidget);
  });

  flowTest('cashing out mid-game counts one stack and closes cleanly', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id]);
    await openGame(t, game);
    await t.tap(find.text('Rohan'));
    await t.pumpAndSettle();
    await t.tap(find.text('Cash out now'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).last, '650');
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull, reason: 'the field outlives the closing sheet');
    expect(g.cashOutsFor(game.id).single.chips, 650);
  });

  flowTest('a new player can sit down mid-game', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id]);
    await openGame(t, game);
    await t.tap(find.text('Add player'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).last, 'Neel');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    final neel = g.members.firstWhere((m) => m.name == 'Neel');
    expect(store.playersIn(g, game), contains(neel.id));
  });

  flowTest('a count made on another phone shows up in the field', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id, kabir.id]);
    await openGame(t, game);
    await toCount(t);
    await count(t, rohan, 300);
    // Kabir counted his own stack; a pull brings it here.
    store.countStack(g, game, kabir.id, 777);
    await t.pumpAndSettle();
    expect(t.widget<TextField>(countField(kabir)).controller!.text, '₹777');
    expect(t.widget<TextField>(countField(rohan)).controller!.text, '300', reason: 'still being typed');
  });

  flowTest('a colour count made on another phone shows up too', (t) async {
    g.poker!.chips = const [ChipColour('red', 100)];
    final game = store.startGame(g, players: [me.id, rohan.id]);
    await openGame(t, game);
    await toCount(t);
    store.countStack(g, game, rohan.id, 300, breakdown: {'red': 3});
    await t.pumpAndSettle();
    expect(find.text('₹300'), findsOneWidget);
  });

  flowTest('a game deleted on another phone closes here', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id]);
    await openGame(t, game);
    store.deleteGame(g, game);
    await t.pumpAndSettle();
    expect(find.byType(GameScreen), findsNothing);
    expect(find.byType(Placeholder), findsOneWidget);
  });

  flowTest('and the count screen closes with it', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id]);
    await openGame(t, game);
    await toCount(t);
    store.deleteGame(g, game);
    await t.pumpAndSettle();
    expect(find.text('Count chips'), findsNothing);
    expect(find.byType(Placeholder), findsOneWidget);
  });

  flowTest('deleting a game from its own menu goes back one screen, not two', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id]);
    store.countStack(g, game, me.id, 500);
    store.countStack(g, game, rohan.id, 500);
    store.finishGame(g, game);
    await pump(t, const Placeholder());
    navigator.currentState!.push(CupertinoPageRoute(builder: (_) => const Text('the group')));
    navigator.currentState!.push(CupertinoPageRoute(builder: (_) => GameScreen(groupId: g.id, gameId: game.id)));
    await t.pumpAndSettle();
    await t.tap(find.bySemanticsLabel('Game options'));
    await t.pumpAndSettle();
    await t.tap(find.text('Delete game'));
    await t.pumpAndSettle();
    expect(g.games, isEmpty);
    expect(find.text('the group'), findsOneWidget);
  });

  flowTest("who's playing is a stack of cards, not one block", (t) async {
    await pump(
      t,
      Builder(
        builder: (context) => Center(
          child: TextButton(onPressed: () => showStartGame(context, g), child: const Text('go')),
        ),
      ),
    );
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    final you = t.getRect(find.ancestor(of: find.text('You'), matching: find.byType(SelectionRow)).first);
    final next = t.getRect(find.ancestor(of: find.text('Rohan'), matching: find.byType(SelectionRow)).first);
    expect(next.top - you.bottom, greaterThanOrEqualTo(8));
  });

  flowTest('chip values are set when starting, in rupees, and the game keeps them', (t) async {
    me.role = MemberRole.member; // anyone at the table can start a game
    PokerGame? started;
    await pump(
      t,
      Builder(
        builder: (context) => Center(
          child: TextButton(onPressed: () async => started = await showStartGame(context, g), child: const Text('go')),
        ),
      ),
    );
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    await t.tap(find.text('Next'));
    await t.pumpAndSettle();
    expect(find.textContaining('chips'), findsNothing, reason: 'no chip-count conversion any more');
    await t.tap(find.text('Add a chip colour'));
    await t.pumpAndSettle();
    await t.tap(find.text('Red'));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const ValueKey('chip-red')), '10');
    await t.pumpAndSettle();
    await pause(t);
    await t.tap(find.text('Start game'));
    await t.pumpAndSettle();
    expect(started!.chipSet.map((c) => '$c'), ['red:10']);
    expect(started!.chipsPerBuyIn, started!.buyIn, reason: 'a stack is counted in rupees');
    expect(g.poker!.chips, isEmpty, reason: "a member's chips are for this game; only an admin's become the group's");
  });

  flowTest("the buy-in step can go back to who's playing", (t) async {
    await pump(
      t,
      Builder(
        builder: (context) => Center(
          child: TextButton(onPressed: () => showStartGame(context, g), child: const Text('go')),
        ),
      ),
    );
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    await t.tap(find.text('Next'));
    await t.pumpAndSettle();
    await t.tap(find.bySemanticsLabel("Back to who's playing"));
    await t.pumpAndSettle();
    expect(find.text("Who's playing?"), findsOneWidget);
  });

  flowTest('back from the results goes to the counts, not out', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id]);
    await openGame(t, game);
    await toCount(t);
    await count(t, me, 500);
    await count(t, rohan, 500);
    await t.tap(find.text('Next'));
    await t.pumpAndSettle();
    expect(find.text('Who pays whom'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.byType(CountFlow), findsOneWidget, reason: 'still counting');
    expect(find.text('Who pays whom'), findsNothing);
  });

  flowTest('tapping outside a count puts the keyboard away', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id]);
    await openGame(t, game);
    await toCount(t);
    await t.tap(countField(rohan));
    await t.pumpAndSettle();
    bool typing() => t.widget<TextField>(countField(rohan)).focusNode!.hasFocus;
    expect(typing(), isTrue);
    await t.tapAt(t.getCenter(find.text('Count chips')));
    await t.pumpAndSettle();
    expect(typing(), isFalse);
  });

  flowTest('a rebuy can be undone', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id]);
    await openGame(t, game);
    await t.tap(find.bySemanticsLabel('Rebuy for Rohan'));
    await t.pumpAndSettle();
    await t.tap(find.text('Undo'));
    await t.pumpAndSettle();
    expect(g.buyInsFor(game.id).where((b) => b.memberId == rohan.id), hasLength(1));
  });

  flowTest('only the starter or an admin sees Reopen', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id]);
    store.countStack(g, game, me.id, 500);
    store.countStack(g, game, rohan.id, 500);
    store.finishGame(g, game);
    await openGame(t, game);
    expect(find.bySemanticsLabel('Game options'), findsOneWidget);

    final theirs = PokerGame(name: 'Poker · Thu 27 Nov', startedAt: DateTime(2026, 11, 27), endedAt: DateTime(2026, 11, 27, 23),
        buyIn: 500, chipsPerBuyIn: 500, startedBy: rohan.id);
    g.games.add(theirs);
    me.role = MemberRole.member;
    navigator.currentState!.push(CupertinoPageRoute(builder: (_) => GameScreen(groupId: g.id, gameId: theirs.id)));
    await t.pumpAndSettle();
    expect(find.bySemanticsLabel('Game options').hitTestable(), findsNothing);
  });
  flowTest('chips from a friend are logged from the player row', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id, kabir.id]);
    await openGame(t, game);
    await t.tap(find.text('Rohan'));
    await t.pumpAndSettle();
    await t.tap(find.text('Chips from a friend'));
    await t.pumpAndSettle();
    await t.tap(find.text('Kabir').last);
    await t.enterText(find.byType(TextField).last, '200');
    await t.pumpAndSettle();
    await t.tap(find.text('Log ₹200'));
    await t.pumpAndSettle();
    final loan = g.buyInsFor(game.id).singleWhere((b) => b.lenderId != null);
    expect((loan.memberId, loan.lenderId, loan.amount), (rohan.id, kabir.id, 200));
    expect(find.textContaining('from Kabir'), findsOneWidget);
    expect(find.textContaining('lent ₹200'), findsOneWidget);
  });

  flowTest('anyone can seat a new name while a game is on', (t) async {
    me.role = MemberRole.member;
    final game = store.startGame(g, players: [me.id, rohan.id]);
    await openGame(t, game);
    await t.tap(find.text('Add player'));
    await t.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget, reason: 'the new-name field is there for a non-admin too');
  });

  flowTest('the finish screen lets you pay a winner there and then', (t) async {
    final game = store.startGame(g, players: [me.id, rohan.id]);
    store.countStack(g, game, me.id, 0);
    store.countStack(g, game, rohan.id, 1000);
    store.finishGame(g, game);
    await openGame(t, game);
    expect(find.text('Pay'), findsOneWidget, reason: 'you pay Rohan');
    await t.tap(find.text('Pay'));
    await t.pumpAndSettle();
    expect(find.text('Mark as settled'), findsOneWidget);
  });
}
