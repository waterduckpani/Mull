/// The banker's arithmetic for a poker game: chips in against chips counted,
/// rupees for each stack, and who pays whom.
///
/// Pure functions, so the screens and the store ask the same questions and get
/// the same answers, and so every edge (a lost chip, an odd rate, a tie) is
/// pinned by a test rather than by whoever last touched a widget.
library;

import '../core/split.dart';
import 'models.dart';

/// Whether the chips counted match the chips bought.
class ChipCheck {
  const ChipCheck({required this.chipsIn, required this.chipsOut, required this.gapRupees});

  /// What the buy-ins bought, at the game's rate.
  final int chipsIn;

  /// What was counted.
  final int chipsOut;

  /// Positive when there are more chips on the table than anyone paid for,
  /// negative when some went missing.
  int get gapChips => chipsOut - chipsIn;

  final int gapRupees;

  bool get balanced => gapChips == 0;
}

ChipCheck chipCheck(PokerGame game, List<PokerBuyIn> buyIns, List<PokerCashOut> cashOuts) {
  final rupees = buyIns.where((b) => b.gameId == game.id).fold(0, (s, b) => s + b.amount);
  final chipsIn = (rupees * game.chipsPerBuyIn / game.buyIn).round();
  final chipsOut = cashOuts.where((c) => c.gameId == game.id).fold(0, (s, c) => s + c.chips);
  return ChipCheck(
    chipsIn: chipsIn,
    chipsOut: chipsOut,
    gapRupees: ((chipsOut - chipsIn) * game.buyIn / game.chipsPerBuyIn).round(),
  );
}

/// A finished game in rupees: each player's result, and the payments that
/// clear it.
class PokerResult {
  const PokerResult({required this.net, required this.payments, required this.gapChips});

  /// Seat → rupees up (positive) or down (negative). Always sums to zero.
  final Map<String, int> net;
  final List<Transfer> payments;

  /// The gap that was split between the players, 0 if the count added up.
  final int gapChips;
}

/// Works out a game.
///
/// Throws [StateError] when someone who bought in has no count yet, or when
/// the count is off and [splitGap] was not chosen: a result that quietly
/// absorbs a missing ₹200 is the thing this whole feature exists to stop.
///
/// [seatOrder] breaks every tie, so the same game always comes out the same.
PokerResult settleGame(
  PokerGame game,
  List<PokerBuyIn> buyIns,
  List<PokerCashOut> cashOuts, {
  required List<String> seatOrder,
  bool splitGap = false,
}) {
  final ins = buyIns.where((b) => b.gameId == game.id).toList();
  final outs = {for (final c in cashOuts.where((c) => c.gameId == game.id)) c.memberId: c.chips};

  final bought = <String, int>{};
  for (final b in ins) {
    bought.update(b.memberId, (v) => v + b.amount, ifAbsent: () => b.amount);
  }
  final missing = bought.keys.where((p) => !outs.containsKey(p));
  if (missing.isNotEmpty) throw StateError('No count yet for ${missing.join(', ')}');

  final rank = _ranker(seatOrder);
  final players = {...bought.keys, ...outs.keys}.toList()..sort(rank);

  final check = chipCheck(game, ins, cashOuts);
  if (!check.balanced && !splitGap) throw StateError('Chips are ${check.gapChips} off');

  // Spread the gap one chip at a time, the odd ones going to the earliest
  // seats, so nobody is singled out for chips no one can account for.
  final chips = {for (final p in players) p: outs[p] ?? 0};
  if (!check.balanced) {
    final add = -check.gapChips;
    final each = add ~/ players.length;
    final odd = add - each * players.length;
    for (var i = 0; i < players.length; i++) {
      chips[players[i]] = chips[players[i]]! + each + (i < odd.abs() ? odd.sign : 0);
    }
  }

  // To rupees: floor each stack, then hand out what is left by largest
  // remainder, so the cash-outs add up to exactly what was paid in.
  final den = game.chipsPerBuyIn;
  final out = <String, int>{};
  final rem = <String, int>{};
  for (final p in players) {
    final num = chips[p]! * game.buyIn;
    rem[p] = num % den;
    out[p] = (num - rem[p]!) ~/ den;
  }
  final target = bought.values.fold(0, (s, v) => s + v);
  var left = target - out.values.fold(0, (s, v) => s + v);
  final byRemainder = [...players]..sort((a, b) {
    final r = rem[b]!.compareTo(rem[a]!);
    return r != 0 ? r : rank(a, b);
  });
  for (var i = 0; left != 0; i++) {
    if (left > 0) {
      final p = byRemainder[i % byRemainder.length];
      out[p] = out[p]! + 1;
      left--;
    } else {
      final p = byRemainder[byRemainder.length - 1 - i % byRemainder.length];
      out[p] = out[p]! - 1;
      left++;
    }
  }

  final net = {for (final p in players) p: out[p]! - (bought[p] ?? 0)};
  assert(net.values.fold(0, (s, v) => s + v) == 0);
  return PokerResult(net: net, payments: pairUp(net, seatOrder: seatOrder), gapChips: check.gapChips);
}

/// The fewest payments that clear [net]: the biggest loser pays the biggest
/// winner as much as either of them has left, and so on down.
///
/// At most one payment fewer than there are players. This is the one place
/// Mull pairs people who did not owe each other directly; everyone at the
/// table agreed to share the pot, so nobody is surprised by who they pay.
List<Transfer> pairUp(Map<String, int> net, {required List<String> seatOrder}) {
  final rank = _ranker(seatOrder);
  int byAmount(String a, String b, int Function(String) size) {
    final s = size(b).compareTo(size(a));
    return s != 0 ? s : rank(a, b);
  }

  final losers = net.keys.where((p) => net[p]! < 0).toList()..sort((a, b) => byAmount(a, b, (p) => -net[p]!));
  final winners = net.keys.where((p) => net[p]! > 0).toList()..sort((a, b) => byAmount(a, b, (p) => net[p]!));
  final owe = {for (final p in losers) p: -net[p]!};
  final due = {for (final p in winners) p: net[p]!};

  final payments = <Transfer>[];
  var i = 0, j = 0;
  while (i < losers.length && j < winners.length) {
    final from = losers[i], to = winners[j];
    final amount = owe[from]! < due[to]! ? owe[from]! : due[to]!;
    payments.add(Transfer(from: from, to: to, amount: amount));
    owe[from] = owe[from]! - amount;
    due[to] = due[to]! - amount;
    if (owe[from] == 0) i++;
    if (due[to] == 0) j++;
  }
  return payments;
}

const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// "Poker · Fri 28 Nov": what a game is called in the ledger and on notices.
String gameName(DateTime d) => 'Poker · ${_weekdays[d.weekday - 1]} ${d.day} ${_months[d.month - 1]}';

/// Orders seats as [seatOrder] lists them; anyone not in it goes last, by id.
int Function(String, String) _ranker(List<String> seatOrder) {
  final at = {for (var i = 0; i < seatOrder.length; i++) seatOrder[i]: i};
  return (a, b) {
    final x = at[a] ?? seatOrder.length, y = at[b] ?? seatOrder.length;
    return x != y ? x.compareTo(y) : a.compareTo(b);
  };
}
