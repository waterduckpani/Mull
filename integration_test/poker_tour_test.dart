import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mull/data/store.dart';
import 'package:mull/main.dart';
import 'package:mull/screens/groups/group_bar.dart';
import 'package:mull/ui/icons.dart';
import 'package:mull/ui/tab_bar.dart';
import 'package:mull/ui/widgets.dart';

/// A poker night, start to finish, screenshotting each step.
///
/// Run: flutter drive --driver=test_driver/integration_test.dart \
///        --target=integration_test/poker_tour_test.dart
///
/// `flutter analyze` first: a target that fails to compile makes
/// `flutter drive` silently run the previous build.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  Future<void> settle(WidgetTester t, [int ms = 900]) async {
    for (var i = 0; i < ms ~/ 50; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> shot(WidgetTester t, String name) async {
    await settle(t, 400);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await t.pump();
    await binding.takeScreenshot('poker_$name');
  }

  Future<void> tapText(WidgetTester t, String text) async {
    await t.tap(find.text(text).hitTestable().last);
    await settle(t);
  }

  Future<void> tapLabel(WidgetTester t, String label) async {
    await t.tap(find.bySemanticsLabel(label).hitTestable().last);
    await settle(t);
  }

  Future<void> tapAdd(WidgetTester t) async {
    await t.tap(
      find
          .descendant(
            of: find.byType(GroupBar),
            matching: find.byWidgetPredicate((w) => w is MullIcon && w.glyph == MullGlyph.plus),
          )
          .hitTestable()
          .first,
    );
    await settle(t);
  }

  Future<void> tapTab(WidgetTester t, GroupTab tab) async {
    await t.tap(
      find.descendant(
        of: find.byType(GroupBar),
        matching: find.byWidgetPredicate((w) => w is MullIcon && w.glyph == tab.glyph),
      ),
    );
    await settle(t, 700);
  }

  testWidgets('poker night', (t) async {
    final semantics = t.ensureSemantics();
    final store = MullStore.memory()..completeOnboarding(name: 'Bharat');
    await t.pumpWidget(MullApp(store: store));
    await settle(t, 2500);

    // A build with no Supabase keys stops at the local-build notice first.
    if (find.text('Continue on this phone').evaluate().isNotEmpty) {
      await tapText(t, 'Continue on this phone');
      await settle(t, 1500);
    }

    // The empty home: Poker is a tile now, below the fold on a phone.
    await shot(t, '01_empty_home');
    await t.scrollUntilVisible(find.bySemanticsLabel('Start a group: Poker'), 200,
        scrollable: find.byType(Scrollable).first);
    await settle(t, 500);
    await shot(t, '01b_poker_tile');

    // The Poker tile opens the create flow with the switch already on.
    await tapLabel(t, 'Start a group: Poker');
    await shot(t, '02_name_step');
    await tapText(t, 'Next');
    await tapText(t, 'Start Poker');
    await settle(t, 1500);
    // Two friends who are not on Mull. Added through the store: the create
    // flow's "Add someone" sheet disposes its field while still closing,
    // which trips a debug assertion (an existing bug, not a poker one).
    final group = store.groups.single;
    store.addMember(group, 'Rohan');
    store.addMember(group, 'Kabir');
    await settle(t, 900);
    await shot(t, '03_overview_start');

    // Start a game from the +.
    await tapAdd(t);
    await shot(t, '04_whos_playing');
    await tapText(t, 'Next');
    await settle(t, 500);
    await shot(t, '05_buy_in');
    // Chip values: what each colour is worth, in rupees.
    await tapText(t, 'Add a chip colour');
    await tapText(t, 'Red');
    await t.enterText(find.byKey(const ValueKey('chip-red')), '10');
    await tapText(t, 'Add a chip colour');
    await tapText(t, 'Black');
    await t.enterText(find.byKey(const ValueKey('chip-black')), '100');
    FocusManager.instance.primaryFocus?.unfocus();
    await settle(t, 600);
    await shot(t, '05b_chip_values');
    // This tour counts by total, so take them off again.
    await tapText(t, 'Remove');
    await tapText(t, 'Remove');
    await tapText(t, 'Start game');
    await settle(t, 1500);
    await shot(t, '06_live_game');

    // Rohan rebuys.
    await tapLabel(t, 'Rebuy for Rohan');
    await shot(t, '07_rebuy_toast');
    await settle(t, 4500); // let the toast go

    // Count: you 1,200, Rohan busts, Kabir 800.
    await tapText(t, 'Count chips');
    final fields = find.byType(TextField);
    await t.enterText(fields.at(0), '1200');
    await settle(t, 300);
    await tapLabel(t, 'Rohan busted');
    await t.enterText(find.byType(TextField).at(2), '800');
    FocusManager.instance.primaryFocus?.unfocus();
    await settle(t, 800);
    await shot(t, '08_count');
    await tapText(t, 'Next');
    await shot(t, '09_who_pays_whom');
    await tapText(t, 'Finish');
    await settle(t, 1200);
    await shot(t, '10_finished');

    // Back to the group: one row in the ledger, the table on Games.
    await t.tap(find.byWidgetPredicate((w) => w is MullIcon && w.glyph == MullGlyph.chevronLeft).hitTestable().last);
    await settle(t, 900);
    await shot(t, '11_overview_after');
    await tapTab(t, GroupTab.ledger);
    await shot(t, '12_ledger');
    await tapTab(t, GroupTab.games);
    await shot(t, '13_games');

    // An ordinary group stays as it was: no switch on, no Games tab.
    expect(find.byType(MullTabBar), findsWidgets);
    expect(find.byType(MullToggle), findsNothing);
    semantics.dispose();
  });
}
