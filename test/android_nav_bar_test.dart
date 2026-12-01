import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/store.dart';
import 'package:mull/screens/home/home_shell.dart';
import 'package:mull/ui/page.dart';
import 'package:mull/ui/tab_bar.dart';
import 'package:mull/ui/tokens.dart';
import 'package:mull/ui/widgets.dart';

/// Android's three-button navigation bar is 48dp of opaque bar that content
/// draws under. Whatever is pinned to the bottom has to clear it; the iPhone
/// home indicator (34pt) is left exactly where it was.
void main() {
  const screen = Size(390, 844);

  Future<void> pumpWithInset(WidgetTester t, double inset, Widget Function(BuildContext) home) async {
    await t.binding.setSurfaceSize(screen);
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      StoreScope(
        store: MullStore.memory()..loadSample(),
        child: MaterialApp(
          theme: buildTheme(MullColors.dark),
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(padding: EdgeInsets.only(bottom: inset)),
              child: Builder(builder: home),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  /// The store's debounced save holds a timer; it has to fire before the
  /// framework checks for stragglers.
  void navTest(String description, Future<void> Function(WidgetTester t) body) => testWidgets(description, (t) async {
    try {
      await body(t);
    } finally {
      await t.pump(const Duration(seconds: 1));
    }
  });

  double gapBelow(WidgetTester t, Finder f) => screen.height - t.getBottomRight(f).dy;

  navTest('a pinned button clears a three-button navigation bar', (t) async {
    await pumpWithInset(t, 48, (_) => MullPage(bottom: const PillButton('Next'), children: const [Text('row')]));
    expect(gapBelow(t, find.byType(PillButton)), greaterThanOrEqualTo(48 + 8));
  });

  navTest('and sits where it always did above an iPhone home indicator', (t) async {
    await pumpWithInset(t, 34, (_) => MullPage(bottom: const PillButton('Next'), children: const [Text('row')]));
    expect(gapBelow(t, find.byType(PillButton)), 30);
  });

  navTest('the home tab bar clears it too', (t) async {
    await pumpWithInset(t, 48, (_) => const HomeShell());
    expect(gapBelow(t, find.byType(MullTabBar)), greaterThanOrEqualTo(48 + 8));
  });
}
