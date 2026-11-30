import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mull/core/split.dart';
import 'package:mull/data/store.dart';
import 'package:mull/screens/groups/expense_sheet.dart';
import 'package:mull/ui/tokens.dart';

/// A sheet that closes itself and then opens the next thing has to use a
/// context that outlives it. With animations off (an Android developer
/// setting, and a common battery one) the sheet is gone before the next
/// thing is asked for.
void main() {
  testWidgets('Edit from an expense still opens with animations off', (t) async {
    t.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
    t.binding.handleAccessibilityFeaturesChanged();
    final store = MullStore.memory()..completeOnboarding(name: 'Bharat');
    final group = store.addGroup('Flat', ['Dev']);
    final me = group.you!.id;
    final expense = store.addExpense(
      group,
      description: 'Groceries',
      amount: 600,
      payerId: me,
      shares: splitEqually(600, [me, group.members.last.id]),
    );
    await t.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => t.binding.setSurfaceSize(null));
    late BuildContext host;
    await t.pumpWidget(
      StoreScope(
        store: store,
        child: MaterialApp(
          theme: buildTheme(MullColors.dark),
          home: Builder(
            builder: (context) {
              host = context;
              return const Scaffold();
            },
          ),
        ),
      ),
    );
    showExpenseDetail(host, group, expense);
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('Edit'));
    await t.pumpAndSettle();
    await t.tap(find.text('Edit'));
    // Frame by frame, as a phone draws: the sheet is torn down within a frame
    // or two, well before the 160ms the next sheet waits for it.
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 40));
      expect(t.takeException(), isNull, reason: 'no crash while the sheet leaves');
    }
    await t.pumpAndSettle();
    expect(find.text('Save'), findsOneWidget, reason: 'the edit sheet opened');
  });
}
