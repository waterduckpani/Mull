import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/models.dart';
import 'package:mull/data/store.dart';
import 'package:mull/screens/groups/group_screen.dart';
import 'package:mull/screens/groups/expense_sheet.dart';
import 'package:mull/screens/groups/group_sheets.dart';
import 'package:mull/screens/home/home_tab.dart';
import 'package:mull/screens/poker/chip_settings_sheet.dart';
import 'package:mull/screens/poker/game_screen.dart';
import 'package:mull/ui/sheet.dart';
import 'package:mull/ui/tokens.dart';

/// A game in the ledger is one row, and the chips are the group's to set.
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

  /// You rebuy and bust; Rohan and Kabir split your ₹1,000.
  PokerGame played() {
    final game = store.startGame(g, players: [me.id, rohan.id, kabir.id]);
    store.logBuyIn(g, game, me.id);
    store.countStack(g, game, me.id, 0);
    store.countStack(g, game, rohan.id, 1200);
    store.countStack(g, game, kabir.id, 800);
    store.finishGame(g, game);
    return game;
  }

  Future<void> pump(WidgetTester t, Widget home) async {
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

  void uiTest(String description, Future<void> Function(WidgetTester t) body) => testWidgets(description, (t) async {
    final semantics = t.ensureSemantics();
    try {
      await body(t);
    } finally {
      Toast.hide();
      await t.pump(const Duration(seconds: 6));
      semantics.dispose();
      await t.binding.setSurfaceSize(null);
    }
  });

  Future<void> ledger(WidgetTester t) async {
    await pump(t, const Placeholder());
    navigator.currentState!.push(CupertinoPageRoute(builder: (_) => GroupScreen(groupId: g.id)));
    await t.pumpAndSettle();
    await t.tap(find.bySemanticsLabel(RegExp('^Ledger, tab')));
    await t.pumpAndSettle();
  }

  uiTest('a game with two winners is one ledger row', (t) async {
    final game = played();
    expect(g.expensesFor(game.id), hasLength(2));
    await ledger(t);
    expect(find.text(game.name).hitTestable(), findsOneWidget);
    expect(find.textContaining("you're down ₹1,000").hitTestable(), findsOneWidget);
  });

  uiTest('tapping it opens the game, not an expense', (t) async {
    final game = played();
    await ledger(t);
    await t.tap(find.text(game.name).hitTestable());
    await t.pumpAndSettle();
    expect(find.byType(GameScreen), findsOneWidget);
  });

  uiTest('a game result never opens the expense actions', (t) async {
    final game = played();
    await pump(t, Builder(builder: (context) => Center(
      child: TextButton(onPressed: () => showExpenseActions(context, g, g.expensesFor(game.id).first), child: const Text('go')),
    )));
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    expect(find.text('Delete'), findsNothing);
    expect(find.byType(GameScreen), findsOneWidget);
  });

  uiTest('a game result never opens as an editable expense', (t) async {
    final game = played();
    await pump(t, Builder(builder: (context) => Center(
      child: TextButton(onPressed: () => showExpenseDetail(context, g, g.expensesFor(game.id).first), child: const Text('go')),
    )));
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    expect(find.text('Edit'), findsNothing);
    expect(find.byType(GameScreen), findsOneWidget);
  });

  uiTest("Home's recent list shows a game once, as how it went for you", (t) async {
    final game = played();
    await pump(t, HomeTabPage(onStart: ({String? name, bool poker = false}) async {}));
    expect(find.text(game.name), findsOneWidget);
    expect(find.textContaining("you're down ₹1,000"), findsOneWidget);
    expect(find.textContaining('Rohan paid'), findsNothing);
  });

  uiTest('chip colours are set once and copied into later games', (t) async {
    final before = store.startGame(g, players: [me.id, rohan.id]);
    await pump(t, Builder(builder: (context) => Center(
      child: TextButton(onPressed: () => showChipSettings(context, g), child: const Text('go')),
    )));
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    await t.tap(find.text('Add a chip colour'));
    await t.pumpAndSettle();
    await t.tap(find.text('Red'));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const ValueKey('chip-red')), '100');
    await t.pumpAndSettle();
    expect(g.poker!.chips.map((c) => '$c'), ['red:100']);
    expect(before.chipSet, isEmpty, reason: 'a game already going keeps what it started with');
    store.countStack(g, before, me.id, before.buyIn);
    store.countStack(g, before, rohan.id, before.buyIn);
    store.finishGame(g, before);
    final after = store.startGame(g, players: [me.id, rohan.id]);
    expect(after.chipSet.map((c) => '$c'), ['red:100']);
  });

  uiTest('the edit sheet offers chips only in a poker group', (t) async {
    final flat = store.addGroup('Flat', ['Dev']);
    for (final (group, chips) in [(g, findsOneWidget), (flat, findsNothing)]) {
      await pump(t, Builder(builder: (context) => Center(
        child: TextButton(onPressed: () => showEditGroup(context, group), child: const Text('go')),
      )));
      await t.tap(find.text('go'));
      await t.pumpAndSettle();
      expect(find.text('Chips'), chips, reason: group.name);
    }
  });
}
