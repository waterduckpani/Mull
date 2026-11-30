import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/models.dart';
import 'package:mull/data/remote/friends_service.dart';
import 'package:mull/data/store.dart';
import 'package:mull/screens/home/home_shell.dart';
import 'package:mull/screens/home/needs_you.dart';
import 'package:mull/ui/tokens.dart';

/// The Home tab: the number, what needs you, and what just happened.
void main() {
  final pages = GlobalKey<NavigatorState>();

  Future<void> pumpShell(WidgetTester t, MullStore store) async {
    await t.binding.setSurfaceSize(const Size(390, 844));
    await t.pumpWidget(
      StoreScope(
        store: store,
        child: ListenableBuilder(
          listenable: store,
          builder: (_, _) => MaterialApp(
            theme: buildTheme(MullColors.dark),
            home: Navigator(
              key: pages,
              onGenerateRoute: (settings) => CupertinoPageRoute(builder: (_) => const HomeShell(), settings: settings),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  void homeTest(String description, Future<void> Function(WidgetTester t) body) => testWidgets(description, (t) async {
    try {
      await body(t);
      await t.pump(const Duration(seconds: 1));
    } finally {
      await t.binding.setSurfaceSize(null);
    }
  });

  homeTest('the number comes first', (t) async {
    await pumpShell(t, MullStore.memory()..loadSample());
    expect(find.text('You owe, all in').hitTestable(), findsOneWidget);
    expect(find.text('₹6,050').hitTestable(), findsOneWidget);
  });

  homeTest('everything waiting on you is one stack', (t) async {
    await pumpShell(t, MullStore.memory()..loadSample());
    expect(find.textContaining('NEEDS YOU · ').hitTestable(), findsOneWidget);
    expect(find.byType(NeedsYouStack), findsOneWidget);
  });

  testWidgets('a long stack shows one card until it is opened', (t) async {
    await t.pumpWidget(
      MaterialApp(
        theme: buildTheme(MullColors.dark),
        home: Scaffold(
          body: SingleChildScrollView(
            child: StoreScope(
              store: MullStore.memory(),
              child: NeedsYouStack(cards: [for (var i = 0; i < 10; i++) SizedBox(height: 80, child: Text('card $i'))]),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('card 0').hitTestable(), findsOneWidget);
    expect(find.text('card 1').hitTestable(), findsNothing);
    await t.tap(find.byType(NeedsYouStack));
    await t.pumpAndSettle();
    for (var i = 0; i < 6; i++) {
      expect(find.text('card $i').hitTestable(), findsOneWidget, reason: 'card $i, once opened');
    }
  });

  homeTest('recent shows the last five things across every group', (t) async {
    final store = MullStore.memory()..loadSample();
    await pumpShell(t, store);
    await t.drag(find.byType(Scrollable).first, const Offset(0, -500));
    await t.pumpAndSettle();
    expect(find.text('RECENT'), findsOneWidget);
    expect(
      find.byWidgetPredicate((w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('recent-')),
      findsNWidgets(5),
    );
  });

  homeTest('who owes you is on Home, not three taps away', (t) async {
    final store = MullStore.memory()..completeOnboarding(name: 'Bharat');
    final goa = store.addGroup('Goa', ['Vivan']);
    store.addExpense(goa,
        description: 'Villa', amount: 1000, payerId: goa.you!.id,
        shares: {goa.you!.id: 500, goa.members[1].id: 500});
    await pumpShell(t, store);
    expect(find.text('WHO OWES WHO'), findsOneWidget);
    final line = find.byKey(ValueKey('owes-${goa.members[1].id}'));
    expect(find.descendant(of: line, matching: find.text('Vivan')).hitTestable(), findsOneWidget);
    expect(find.descendant(of: line, matching: find.textContaining('Owes you · Goa')), findsOneWidget);
    expect(find.descendant(of: line, matching: find.text('₹500')), findsOneWidget);
    expect(find.descendant(of: line, matching: find.text('Nudge')), findsOneWidget);
  });

  homeTest('past four people, the rest are on People', (t) async {
    final store = MullStore.memory()..completeOnboarding(name: 'Bharat');
    final trip = store.addGroup('Trip', ['A', 'B', 'C', 'D', 'E']);
    store.addExpense(trip,
        description: 'Fuel', amount: 600, payerId: trip.you!.id,
        shares: {for (final m in trip.members) m.id: 100});
    await pumpShell(t, store);
    expect(
      find.byWidgetPredicate((w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('owes-')),
      findsNWidgets(4),
    );
    await t.tap(find.text('1 more on People'));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('home-tab-people')).hitTestable(), findsOneWidget);
  });

  homeTest('nobody owing anybody leaves the card out', (t) async {
    final store = MullStore.memory()..completeOnboarding(name: 'Bharat');
    store.addGroup('Goa', ['Vivan']);
    await pumpShell(t, store);
    expect(find.text('WHO OWES WHO'), findsNothing);
  });

  homeTest('"see who" goes to People', (t) async {
    await pumpShell(t, MullStore.memory()..loadSample());
    await t.tap(find.textContaining('owed to you · see who'));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('home-tab-people')).hitTestable(), findsOneWidget);
  });

  homeTest('with nothing yet, home asks what you are splitting', (t) async {
    await pumpShell(t, MullStore.memory()..completeOnboarding(name: 'Bharat'));
    expect(find.text('What are we\nsplitting first?'), findsOneWidget);
    expect(find.text('Start a group'), findsNothing, reason: 'the tiles and the + start one');
  });

  homeTest('a friend request\'s See goes to People, where Accept is', (t) async {
    FriendsService.debugFriends = const [
      Friend(friendshipId: 'f1', state: FriendState.incoming, userId: 'kabir', name: 'Kabir'),
    ];
    addTearDown(() => FriendsService.debugFriends = null);
    await pumpShell(t, MullStore.memory()..loadSample());
    expect(find.text('Kabir wants to split with you'), findsOneWidget);
    await t.tap(find.text('See'));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('home-tab-people')).hitTestable(), findsOneWidget);
    expect(find.text('Accept').hitTestable(), findsOneWidget);
  });
  homeTest('the sync notice names the group and offers a retry', (t) async {
    var pulls = 0;
    final store = MullStore.memory()..loadSample();
    store.onPullRequested = () async {
      pulls++;
      return true;
    };
    // Everything has been up once; then an edit in Goa fails to go.
    for (final g in store.groups) {
      store.ackRows(g, g.printed);
      store.markGroupSynced(g);
    }
    final goa = store.groups.firstWhere((g) => g.name == 'Goa trip');
    goa.expenses.first.amount += 1;
    store.setSyncTrouble(true);
    await pumpShell(t, store);
    final notice = find.textContaining("Goa trip hasn't synced yet");
    await t.scrollUntilVisible(notice, 300, scrollable: find.byType(Scrollable).first);
    expect(notice, findsOneWidget);
    expect(find.textContaining('Tap to retry'), findsOneWidget);
    await t.tap(notice);
    await t.pump();
    expect(pulls, 1);
  });

  homeTest("what changed is said once to someone who was here before", (t) async {
    final store = MullStore.memory()..loadSample();
    // A file from before there was a "what's new".
    store.profile.whatsNewSeen = null;
    await pumpShell(t, store);
    final card = find.text("What's new in Mull");
    await t.scrollUntilVisible(card, 300, scrollable: find.byType(Scrollable).first);
    expect(card, findsOneWidget);
    for (var i = 0; i < 6 && find.text('Got it').hitTestable().evaluate().isEmpty; i++) {
      await t.drag(find.byType(Scrollable).first, const Offset(0, -300));
      await t.pumpAndSettle();
    }
    await t.tap(find.text('Got it'));
    await t.pumpAndSettle();
    expect(find.text("What's new in Mull"), findsNothing);
    expect(store.profile.whatsNewSeen, kWhatsNewVersion);
  });

  homeTest('someone who signs up now has nothing to catch up on', (t) async {
    final store = MullStore.memory()..completeOnboarding(name: 'New');
    store.loadSample();
    expect(store.profile.whatsNewSeen, kWhatsNewVersion);
    await pumpShell(t, store);
    expect(find.text("What's new in Mull"), findsNothing);
  });
}
