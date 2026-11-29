import 'package:flutter_test/flutter_test.dart';
import 'package:mull/core/review_ask.dart';
import 'package:mull/data/models.dart';
import 'package:mull/data/store.dart';

void main() {
  final day0 = DateTime(2026, 12, 1, 10);
  DateTime later(int days) => day0.add(Duration(days: days));

  group('ReviewAsk', () {
    test('never on the first days, however good they are', () {
      final ask = ReviewAsk()..seen(day0);
      expect(ask.goodMoment(later(0)), isFalse);
      expect(ask.goodMoment(later(1)), isFalse);
      expect(ask.goodMoment(later(2)), isFalse);
      expect(ask.asks, 0);
    });

    test('asks on the second good moment once settled in, then rests', () {
      final ask = ReviewAsk()..seen(day0);
      expect(ask.goodMoment(later(4)), isFalse, reason: 'one moment is not enough');
      expect(ask.goodMoment(later(5)), isTrue);
      expect(ask.goodMoment(later(5)), isFalse, reason: 'a second confirm a second later');
      expect(ask.goodMoment(later(6)), isFalse);
      expect(ask.goodMoment(later(60)), isFalse, reason: 'four months between asks');
      expect(ask.goodMoment(later(130)), isTrue);
    });

    test('stops for good after three asks', () {
      final ask = ReviewAsk()..seen(day0);
      var shown = 0;
      for (var d = 4; d < 2000; d += 10) {
        if (ask.goodMoment(later(d))) shown++;
      }
      expect(shown, ReviewAsk.maxAsks);
    });

    test('survives a save and a reload', () {
      final ask = ReviewAsk()..seen(day0);
      ask.goodMoment(later(4));
      ask.goodMoment(later(5));
      final back = ReviewAsk.fromJson(ask.toJson());
      expect(back.asks, 1);
      expect(back.lastAsked, later(5));
      expect(back.firstSeen, day0);
      expect(ReviewAsk.fromJson(null).asks, 0, reason: 'a file from before this existed');
    });
  });

  group('the store asks at the right moment', () {
    late MullStore store;
    late Group g;
    late Member sahil;
    var asked = 0;
    var clock = day0;

    setUp(() {
      asked = 0;
      clock = day0;
      store = MullStore.memory()
        ..clock = (() => clock)
        ..onAskForReview = () => asked++;
      store.completeOnboarding(name: 'Bharat');
      g = store.addGroup('Flat', ['Sahil']);
      sahil = g.members.firstWhere((m) => m.name == 'Sahil')..userId = 'u-sahil';
      store.reviewAsk.seen(day0);
    });

    test('money you received counts; money you sent does not', () {
      clock = later(4);
      store.settleUp(g, fromId: sahil.id, toId: g.you!.id, amount: 500);
      store.settleUp(g, fromId: g.you!.id, toId: sahil.id, amount: 200);
      expect(asked, 0);
      clock = later(5);
      final claim = Settlement(fromId: sahil.id, toId: g.you!.id, amount: 300, status: SettlementStatus.pending);
      g.settlements.add(claim);
      store.confirmSettlement(g, claim);
      expect(asked, 1);
      expect(store.toJson()['reviewAsk']['asks'], 1);
    });
  });

  group('messages to people off Mull carry a tracked link', () {
    test('the group summary and a WhatsApp reminder end with the Mull link', () {
      final s = MullStore.memory()..completeOnboarding(name: 'Bharat');
      final g = s.addGroup('Goa', ['Sahil']);
      expect(s.groupSummary(g), endsWith('ct=reminder&mt=8'));
      expect(s.forOffMull('Hey Sahil'), startsWith('Hey Sahil\n\nI keep our splits on Mull: https://apps.apple.com/'));
    });
  });
}
