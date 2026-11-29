/// When Mull may ask for an App Store rating.
///
/// The ask itself is Apple's own rating card (SKStoreReviewController, via
/// `in_app_review`): a small sheet with stars that closes with one tap. App
/// Store guideline 5.6.1 rules out a home-made "Enjoying Mull?" dialog in
/// front of it, so this class only decides *when*, and errs on the side of
/// never. Apple also rations the card to three showings a year and may skip
/// any call, so a `true` here is permission, not a guarantee.
///
/// The moment is a payment you were owed being confirmed by you: money has
/// just arrived and the ledger has just got simpler. Never a first session,
/// never twice close together, never more than [maxAsks] times in all.
library;

class ReviewAsk {
  ReviewAsk({this.firstSeen, this.goodMoments = 0, this.lastAsked, this.asks = 0});

  /// The first time this phone's store saw the ask logic. Old installs start
  /// counting from the update, which is fine: they have to wait a few days too.
  DateTime? firstSeen;

  /// Payments you confirmed receiving since the last ask.
  int goodMoments;

  DateTime? lastAsked;
  int asks;

  static const settleIn = Duration(days: 3);
  static const between = Duration(days: 120);
  static const momentsNeeded = 2;
  static const maxAsks = 3;

  /// Records a good moment and answers whether to show the card now. When it
  /// answers yes it also books the ask, so a second confirm a second later
  /// does not ask again.
  bool goodMoment(DateTime now) {
    firstSeen ??= now;
    goodMoments++;
    if (!_mayAsk(now)) return false;
    lastAsked = now;
    asks++;
    goodMoments = 0;
    return true;
  }

  /// Starts the settle-in clock without counting anything.
  void seen(DateTime now) => firstSeen ??= now;

  bool _mayAsk(DateTime now) {
    if (asks >= maxAsks) return false;
    if (goodMoments < momentsNeeded) return false;
    final first = firstSeen;
    if (first == null || now.difference(first) < settleIn) return false;
    final last = lastAsked;
    if (last != null && now.difference(last) < between) return false;
    return true;
  }

  Map<String, dynamic> toJson() => {
    if (firstSeen != null) 'firstSeen': firstSeen!.toIso8601String(),
    'goodMoments': goodMoments,
    if (lastAsked != null) 'lastAsked': lastAsked!.toIso8601String(),
    'asks': asks,
  };

  factory ReviewAsk.fromJson(Map<String, dynamic>? j) {
    if (j == null) return ReviewAsk();
    DateTime? at(Object? v) => v is String ? DateTime.tryParse(v) : null;
    return ReviewAsk(
      firstSeen: at(j['firstSeen']),
      goodMoments: (j['goodMoments'] as num?)?.toInt() ?? 0,
      lastAsked: at(j['lastAsked']),
      asks: (j['asks'] as num?)?.toInt() ?? 0,
    );
  }
}
