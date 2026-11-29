import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/models.dart';
import 'package:mull/data/poker.dart';
import 'package:mull/data/store.dart';
import 'package:mull/screens/groups/group_screen.dart';
import 'package:mull/ui/tokens.dart';

/// A poker group's own shape: a Games tab instead of Recurring, a live game
/// on Overview, and the all-time table.
void main() {
  final navigator = GlobalKey<NavigatorState>();
  late MullStore store;

  setUp(() {
    store = MullStore.memory()
      ..autoNet = false
      ..clock = (() => DateTime(2026, 11, 28, 21));
    store.completeOnboarding(name: 'Host');
  });

  Future<void> open(WidgetTester t, Group group) async {
    await t.binding.setSurfaceSize(const Size(430, 932));
    await t.pumpWidget(
      StoreScope(
        store: store,
        child: ListenableBuilder(
          listenable: store,
          builder: (_, _) => MaterialApp(
            navigatorKey: navigator,
            theme: buildTheme(MullColors.dark),
            home: const Placeholder(),
          ),
        ),
      ),
    );
    navigator.currentState!.push(CupertinoPageRoute(builder: (_) => GroupScreen(groupId: group.id)));
    await t.pumpAndSettle();
  }

  void screenTest(String description, Future<void> Function(WidgetTester t) body) =>
      testWidgets(description, (t) async {
        final semantics = t.ensureSemantics();
        try {
          await body(t);
        } finally {
          semantics.dispose();
          await t.binding.setSurfaceSize(null);
        }
      });

  Finder tab(String name) => find.bySemanticsLabel(RegExp('^$name, tab'));

  Group table() => store.addGroup('Poker', ['Rohan', 'Kabir'], poker: PokerSettings());

  screenTest('a poker group has Games where Recurring was', (t) async {
    await open(t, table());
    expect(tab('Games'), findsOneWidget);
    expect(tab('Recurring'), findsNothing);
  });

  screenTest('an ordinary group is unchanged', (t) async {
    await open(t, store.addGroup('Flat', ['Dev']));
    expect(tab('Recurring'), findsOneWidget);
    expect(tab('Games'), findsNothing);
  });

  screenTest('with no game on, Overview offers to start one', (t) async {
    await open(t, table());
    expect(find.text('Start a game').hitTestable(), findsOneWidget);
    expect(find.textContaining('first expense'), findsNothing);
  });

  screenTest('a live game shows on Overview', (t) async {
    final g = table();
    store.startGame(g, players: [for (final m in g.members) m.id]);
    store.clock = () => DateTime(2026, 11, 28, 23, 10);
    await open(t, g);
    expect(find.text('Game on').hitTestable(), findsOneWidget);
    expect(find.text('2h 10m · ₹1,500 in · 3 playing'), findsOneWidget);
    expect(find.text('Start a game'), findsNothing);
  });

  screenTest('the Games tab adds up every finished game', (t) async {
    final g = table();
    final [me, rohan, kabir] = g.members;
    // Game one: Rohan takes ₹300 off Kabir.
    var game = store.startGame(g, players: [rohan.id, kabir.id]);
    store.countStack(g, game, rohan.id, 800);
    store.countStack(g, game, kabir.id, 200);
    store.finishGame(g, game);
    // Game two: you take ₹100 off Rohan.
    game = store.startGame(g, players: [me.id, rohan.id]);
    store.countStack(g, game, me.id, 600);
    store.countStack(g, game, rohan.id, 400);
    store.finishGame(g, game);

    expect(allTime(g).map((r) => (r.seat, r.net, r.games)), [
      (rohan.id, 200, 2),
      (me.id, 100, 1),
      (kabir.id, -300, 1),
    ]);

    await open(t, g);
    await t.tap(tab('Games'));
    await t.pumpAndSettle();
    expect(find.text('ALL TIME').hitTestable(), findsOneWidget);
    expect(find.text('up ₹200 · 2 games'), findsOneWidget);
    expect(find.text('down ₹300 · 1 game'), findsOneWidget);
    expect(find.text("you're up ₹100"), findsOneWidget);
    expect(find.text("you didn't play"), findsOneWidget);
  });
}
