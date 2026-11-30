import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/models.dart';
import 'package:mull/data/poker.dart';
import 'package:mull/data/store.dart';
import 'package:mull/screens/poker/count_flow.dart';
import 'package:mull/ui/tokens.dart';

void main() {
  late MullStore store;
  late Group group;
  late Member host, guest, third;

  setUp(() {
    store = MullStore.memory()..autoNet = false;
    store.completeOnboarding(name: 'Host');
    group = store.addGroup('Table', ['Guest', 'Third'], poker: PokerSettings());
    [host, guest, third] = group.members;
  });

  test('a committed finish replaces an incompatible offline preview', () {
    final game = store.startGame(group, players: [host.id, guest.id]);
    final other = MullStore.memory()..autoNet = false;
    final copy = Group.fromJson(jsonDecode(jsonEncode(group)) as Map<String, dynamic>);
    other.groups.add(copy);
    store.countStack(group, game, host.id, 1000);
    store.countStack(group, game, guest.id, 0);
    store.finishGame(group, game);
    final second = copy.gameById(game.id)!;
    other.countStack(copy, second, host.id, 0);
    other.countStack(copy, second, guest.id, 1000);
    other.finishGame(copy, second);
    store.replaceGroups([copy]);
    expect(group.expensesFor(game.id).single.payerId, guest.id);
    expect(group.pairBalance(host.id, guest.id), -500);
    expect(group.cashOutsFor(game.id).firstWhere((c) => c.memberId == guest.id).chips, 1000);
  });

  test('gap split respects a busted stack', () {
    final game = store.startGame(group, players: [host.id, guest.id]);
    store.countStack(group, game, host.id, 0);
    store.countStack(group, game, guest.id, 1200);
    final result = settleGame(game, group.buyIns, group.cashOuts, seatOrder: [host.id, guest.id], splitGap: true);
    expect(result.net[host.id], -500);
    expect(result.payments.single.amount, 500);
  });

  test('removing the final buy-in removes their count from the pot', () {
    final game = store.startGame(group, players: [host.id, guest.id, third.id]);
    store.countStack(group, game, host.id, 1000);
    final onlyBuyIn = group.buyIns.singleWhere((b) => b.memberId == host.id);
    store.removeBuyIn(group, onlyBuyIn);
    store.countStack(group, game, guest.id, 0);
    store.countStack(group, game, third.id, 0);
    final result = settleGame(game, group.buyIns, group.cashOuts,
        seatOrder: [host.id, guest.id, third.id], splitGap: true);
    expect(store.playersIn(group, game), [guest.id, third.id]);
    expect(result.net.containsKey(host.id), isFalse);
  });

  test('a signed-in ordinary player resumes an existing live game', () {
    group.you!.role = MemberRole.member;
    store.startGame(group, players: [host.id, guest.id]);
    store.startGame(group, players: [host.id, guest.id]);
    expect(group.games.where((g) => g.live), hasLength(1));
  });

  testWidgets('a rebuy during the results preview returns to counting', (tester) async {
    final game = store.startGame(group, players: [host.id, guest.id]);
    store.countStack(group, game, host.id, 0);
    store.countStack(group, game, guest.id, 1000);
    await tester.binding.setSurfaceSize(const Size(600, 1100));
    await tester.pumpWidget(StoreScope(store: store, child: MaterialApp(
      theme: buildTheme(MullColors.dark), home: CountFlow(groupId: group.id, gameId: game.id),
    )));
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    expect(find.text('Who pays whom'), findsOneWidget);
    store.logBuyIn(group, game, host.id);
    store.countStack(group, game, guest.id, 1500);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Count chips'), findsOneWidget);
    await store.flush();
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('cash-out set as a total stays visible when the game has chip colours', (tester) async {
    final game = store.startGame(group, players: [host.id, guest.id], chips: [const ChipColour('red', 100)]);
    store.countStack(group, game, host.id, 800);
    await tester.binding.setSurfaceSize(const Size(600, 1100));
    await tester.pumpWidget(StoreScope(store: store, child: MaterialApp(
      theme: buildTheme(MullColors.dark), home: CountFlow(groupId: group.id, gameId: game.id),
    )));
    expect(find.text('1 of 2 counted'), findsOneWidget);
    expect(find.text('₹800'), findsOneWidget);
    await store.flush();
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('results preview closes after a remote finish', (tester) async {
    final game = store.startGame(group, players: [host.id, guest.id]);
    store.countStack(group, game, host.id, 0);
    store.countStack(group, game, guest.id, 1000);
    await tester.binding.setSurfaceSize(const Size(600, 1100));
    await tester.pumpWidget(StoreScope(store: store, child: MaterialApp(
      theme: buildTheme(MullColors.dark), home: CountFlow(groupId: group.id, gameId: game.id),
    )));
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    game.endedAt = DateTime.now();
    store.announceSync();
    await tester.pumpAndSettle();
    expect(find.text('Finish'), findsNothing);
    await store.flush();
    await tester.binding.setSurfaceSize(null);
  });
  testWidgets('a prefilled stack can be edited one character at a time', (tester) async {
    final game = store.startGame(group, players: [host.id, guest.id]);
    store.countStack(group, game, host.id, 1200);
    await tester.binding.setSurfaceSize(const Size(600, 1100));
    await tester.pumpWidget(StoreScope(store: store, child: MaterialApp(
      theme: buildTheme(MullColors.dark), home: CountFlow(groupId: group.id, gameId: game.id),
    )));
    final field = find.byKey(ValueKey('count-${host.id}'));
    await tester.tap(field);
    await tester.pump();
    // A backspace on "₹1,200" must show "₹1,20", not snap back to the old count.
    await tester.enterText(field, '₹1,20');
    await tester.pump();
    final box = tester.widget<TextField>(find.descendant(of: field, matching: find.byType(TextField)));
    expect(box.controller!.text, '₹1,20');
    await tester.enterText(field, '₹1,250');
    await tester.pump();
    expect(group.cashOutsFor(game.id).singleWhere((c) => c.memberId == host.id).chips, 1250);
    await store.flush();
    await tester.binding.setSurfaceSize(null);
  });
}
