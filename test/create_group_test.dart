import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/models.dart';
import 'package:mull/data/store.dart';
import 'package:mull/screens/groups/create_group_flow.dart';
import 'package:mull/ui/group_icons.dart';
import 'package:mull/ui/tokens.dart';
import 'package:mull/ui/widgets.dart';

/// Naming a group: one field, and one switch that makes it a poker group.
void main() {
  late MullStore store;
  Group? made;

  Future<void> open(WidgetTester t, {String? name, bool poker = false}) async {
    // Wider than a phone: the test font is far wider than Ranade, and the
    // people step's "add someone" row overflows in it. Not what is tested here.
    await t.binding.setSurfaceSize(const Size(640, 900));
    store = MullStore.memory()..completeOnboarding(name: 'Bharat');
    made = null;
    await t.pumpWidget(
      StoreScope(
        store: store,
        child: MaterialApp(
          theme: buildTheme(MullColors.dark),
          home: Builder(
            builder: (context) => Center(
              child: TextButton(
                onPressed: () async => made = await showCreateGroup(context, name: name, poker: poker),
                child: const Text('go'),
              ),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
  }

  Finder pokerSwitch() => find.byWidgetPredicate((w) => w is MullToggle && w.semanticLabel == 'Poker group');

  Future<void> finish(WidgetTester t) async {
    await t.tap(find.text('Next'));
    await t.pumpAndSettle();
    await t.tap(find.textContaining('Start '));
    await t.pumpAndSettle();
  }

  testWidgets('the name step has no preset chips and one poker switch, off', (t) async {
    await open(t);
    expect(find.byType(ChipButton), findsNothing);
    for (final preset in ['Flat', 'Dinner', 'Weekend', 'Trip']) {
      expect(find.text(preset), findsNothing, reason: preset);
    }
    expect(pokerSwitch(), findsOneWidget);
    expect(t.widget<MullToggle>(pokerSwitch()).value, isFalse);
    expect(find.text('Buy-ins, chip counts and who pays whom'), findsOneWidget);
    await t.binding.setSurfaceSize(null);
  });

  testWidgets('switched on, the group is a poker group', (t) async {
    await open(t);
    await t.enterText(find.byType(TextField).first, 'Friday game');
    await t.tap(pokerSwitch());
    await t.pumpAndSettle();
    await finish(t);
    expect(made, isNotNull);
    expect(made!.isPoker, isTrue);
    expect(made!.poker!.buyIn, 500);
    await t.binding.setSurfaceSize(null);
  });

  testWidgets('left off, it is an ordinary group', (t) async {
    await open(t);
    await t.enterText(find.byType(TextField).first, 'Flat');
    await t.pumpAndSettle();
    await finish(t);
    expect(made!.isPoker, isFalse);
    await t.binding.setSurfaceSize(null);
  });

  testWidgets('started from the Poker tile, the switch is already on', (t) async {
    await open(t, name: 'Poker', poker: true);
    expect(t.widget<MullToggle>(pokerSwitch()).value, isTrue);
    await t.binding.setSurfaceSize(null);
  });

  testWidgets('adding someone not on Mull closes the sheet cleanly', (t) async {
    await open(t);
    await t.enterText(find.byType(TextField).first, 'Flat');
    await t.pumpAndSettle();
    await t.tap(find.text('Next'));
    await t.pumpAndSettle();
    await t.tap(find.bySemanticsLabel('Add someone not on Mull'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).last, 'Dev');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull, reason: 'the field outlives the closing sheet');
    expect(find.text('Dev'), findsWidgets);
    await t.binding.setSurfaceSize(null);
  });

  test('a group called Poker gets the cards', () {
    expect(suggestGroupIcon('Poker'), 'cards');
    expect(suggestGroupIcon('Teen patti night'), 'cards');
  });

}
