import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../core/dates.dart';
import '../core/links.dart';
import '../core/money.dart';
import '../core/review_ask.dart';
import '../core/split.dart';
import 'models.dart';
import 'poker.dart';

/// How many reminders one person may send another, and over what.
///
/// Two. One is a favour to both sides; the second is a fair "did you see
/// this?"; the third is nagging, and an app that makes nagging effortless is
/// an app people leave. A rolling day rather than a calendar one, because
/// midnight is not a reset anybody experiences — two at 11pm and two more at
/// 12:05am is four buzzes inside ten minutes and technically within the rules.
///
/// This copy is so the button can say so before it is pressed. The limit that
/// actually holds is counted on the server, where reinstalling does not clear
/// it.
const kNudgesPerDay = 2;
const kNudgeWindow = Duration(hours: 24);

/// Single source of truth. Local-first: everything is persisted to one JSON file.
class MullStore extends ChangeNotifier {
  MullStore._(this._file);

  final File? _file;
  Timer? _saveTimer;

  Profile profile = Profile();

  String? _inviteCode;
  DateTime? _inviteExpires;
  String? get pendingInvite => _inviteExpires?.isAfter(now()) == true ? _inviteCode : null;

  Future<void> rememberInvite(String? code) {
    _inviteCode = code;
    _inviteExpires = code == null ? null : now().add(const Duration(days: 7));
    return flush();
  }
  final List<Group> groups = [];

  /// Injectable for tests.
  DateTime Function() clock = DateTime.now;
  DateTime now() => clock();

  /// The signed-in account's id. Set by the sync; null in tests and in a
  /// build with no backend.
  String? Function()? accountId;

  /// Pushes a changed group to the server. Set once the backend is up; left
  /// null in tests and in a signed-out app, where groups are simply local.
  Future<void> Function(Group group)? onGroupChanged;

  /// Called after a group is deleted, so the server can tombstone it.
  Future<void> Function(String groupId)? onGroupDeleted;

  /// Asks the backend for everything again. Set alongside the push hooks; null
  /// in tests and in a signed-out app, where there is nothing to ask.
  Future<bool> Function()? onPullRequested;

  /// Tells the people a local change actually affects that it happened.
  ///
  /// Only fired by real edits made on this phone. A pull replaces the whole
  /// ledger and must stay silent, or every device would announce everyone
  /// else's work back to them.
  void Function(Notice notice)? onNotice;

  /// Shows Apple's rating card. Set in `main`; null in tests. Only ever called
  /// when [reviewAsk] says the moment is right.
  void Function()? onAskForReview;

  /// When this phone last asked for a rating, and how often. The phone's, not
  /// the account's: like the theme, it survives signing out, because Apple
  /// rations the card per device.
  ReviewAsk reviewAsk = ReviewAsk();

  /// What to call a member *in a sentence somebody else will read*.
  ///
  /// [shortName] answers "You" for your own seat, which is right on every
  /// screen in this app and wrong in every notification it sends: "You says
  /// they sent you ₹500" is what that produces on the other person's phone.
  String _theirNameFor(Member m) {
    final name = (m.isYou ? profile.name : m.name).trim();
    return name.isEmpty ? 'Someone' : name.split(' ').first;
  }

  void _tell(Notice? notice) {
    if (notice == null || notice.to.isEmpty) return;
    onNotice?.call(notice);
  }

  /// The account ids of the people in a group who could actually be told —
  /// a placeholder seat has nobody behind it — minus yourself.
  List<String> _reachable(Group group, Iterable<String> memberIds) {
    final me = group.you?.id;
    final seen = <String>{};
    return [
      for (final id in memberIds)
        if (id != me)
          if (group.memberById(id)?.userId case final user? when seen.add(user)) user,
    ];
  }

  /// Fetches the shared ledger now rather than waiting for a realtime event.
  ///
  /// Realtime is the fast path and not a guarantee — a socket that dropped in
  /// a tunnel reconnects silently and the events that happened meanwhile are
  /// simply gone. Anything that wants to be *sure* the screen is current (a
  /// resume, a pull-to-refresh, a poll) comes through here.
  Future<bool> pullNow() async {
    final pull = onPullRequested;
    return pull == null || await pull();
  }

  /// Local edit first, network afterwards — the UI should never wait on a
  /// round trip to feel like it worked.
  void _commitGroup(Group group) {
    _commit();
    onGroupChanged?.call(group);
  }

  /// Folds what the server sent into what is on this phone.
  ///
  /// The server is the authority on every row this phone has not changed. A
  /// row that *has* been changed here and not yet accepted — its print differs
  /// from [Group.acked] — keeps the local version, and so does a row the
  /// server has never seen. This used to replace everything, which meant an
  /// edit whose push had failed (no signal, a refused policy) was erased by
  /// the next pull, twenty seconds later, from the phone that made it.
  ///
  /// A row the server used to have and no longer returns was deleted by
  /// somebody else and goes, edited here or not: an edit to something that no
  /// longer exists has nowhere to land. A row this phone deleted stays deleted
  /// until its tombstone has been passed on, even if the server still has it.
  ///
  /// [keepLocalSchedules] is for a project that has not had the recurring
  /// migration applied: the server cannot carry schedules, so an answer with
  /// none means "this server does not do schedules", not "they were deleted".
  ///
  /// [present] is every group the server still has for this account, in its
  /// order, when [incoming] is only the ones that changed. A group in
  /// [present] and not in [incoming] is current here and is kept exactly as it
  /// is. Left out, [incoming] is taken to be everything, which is what a full
  /// pull sends.
  void replaceGroups(
    List<Group> incoming, {
    bool keepLocalSchedules = false,
    bool keepLocalPoker = false,
    List<String>? present,
  }) {
    final held = {for (final g in groups) g.id: g};
    final fetched = {for (final g in incoming) g.id: g};
    final order = present ?? [for (final g in incoming) g.id];
    final alive = order.toSet();

    // A group the server has never acknowledged survives a pull it is missing
    // from: the push has not landed yet, or failed. A group it *has* seen and
    // no longer lists was deleted, or you left it.
    final unsynced = [
      for (final g in groups)
        if (!g.hasReachedServer && !alive.contains(g.id)) g,
    ];

    final merged = <Group>[
      for (final id in order)
        if (!pendingGroupDeletes.contains(id))
          if (fetched[id] case final server?)
            held[id] == null
                ? _arrived(server)
                : _merge(held[id]!, server, keepLocalSchedules: keepLocalSchedules, keepLocalPoker: keepLocalPoker)
          else
            ?held[id],
    ];

    final next = [...merged, ...unsynced];
    // Nothing came down and nothing went: the same groups, the same objects,
    // in the same order. Most polls end here, and each one used to rewrite
    // the whole of mull.json. The screen is still told, as it always was,
    // since a poll is also what moves anything that depends on the clock.
    final unchanged = incoming.isEmpty &&
        next.length == groups.length &&
        [for (var i = 0; i < next.length; i++) identical(next[i], groups[i])].every((same) => same);
    groups
      ..clear()
      ..addAll(next);
    if (unchanged) {
      notifyListeners();
      return;
    }
    _commit();
  }

  /// A group this phone is seeing for the first time, exactly as the server
  /// has it — so everything in it counts as sent.
  ///
  /// It used to arrive with no record at all, which the push reads as a group
  /// synced by an older Mull and refuses to send until a pull fills it in. A
  /// pull only fetches a group whose revision moved, so on a group nobody else
  /// touched that pull never came: every expense added to it stayed on the
  /// phone, while the notice about it went out to everyone else.
  Group _arrived(Group server) => server..acked.addAll(server.printed);

  Group _merge(Group local, Group server, {required bool keepLocalSchedules, bool keepLocalPoker = false}) {
    final before = local.acked;
    // A committed finish is authoritative. A phone that finished offline can
    // have a completely different set of winners, including rows the server
    // never saw. Those private predictions must not survive the merge.
    final finished = {
      for (final game in server.games)
        if (!game.live && local.gameById(game.id)?.live == false) game.id,
    };
    if (!keepLocalPoker && finished.isNotEmpty) {
      void preferServer<T>(List<T> ours, List<T> theirs, String prefix,
          TombstoneKind kind, String Function(T) id, String? Function(T) game, String Function(T) print) {
        final rows = theirs.where((r) => finished.contains(game(r))).toList();
        final ids = rows.map(id).toSet();
        ours.removeWhere((r) => finished.contains(game(r)) && !ids.contains(id(r)));
        for (final r in ours.where((r) => finished.contains(game(r)))) {
          before['$prefix:${id(r)}'] = print(r);
        }
        local.tombstones.removeWhere((t) => t.kind == kind && ids.contains(t.id));
      }
      preferServer(local.expenses, server.expenses, 'e', TombstoneKind.expense,
          (e) => e.id, (e) => e.gameId, (e) => e.syncPrint);
      preferServer(local.buyIns, server.buyIns, 'pb', TombstoneKind.pokerBuyIn,
          (b) => b.id, (b) => b.gameId, (b) => b.syncPrint);
      preferServer(local.cashOuts, server.cashOuts, 'pc', TombstoneKind.pokerCashOut,
          (c) => c.id, (c) => c.gameId, (c) => c.syncPrint);
      for (final id in finished) {
        before['pg:$id'] = local.gameById(id)!.syncPrint;
      }
    }
    // A group synced by a version of Mull that kept no record of what the
    // server had. There is nothing to tell a local edit from a stale copy by,
    // so the server wins this once, which is what every pull used to do.
    final legacy = before.isEmpty && local.hasReachedServer;
    final gone = {for (final t in local.tombstones) '${t.kind.name}:${t.id}'};

    List<T> rows<T>(
      String prefix,
      TombstoneKind kind,
      List<T> mine,
      List<T> theirs,
      String Function(T) idOf,
      String Function(T) printOf,
    ) {
      final localById = {for (final r in mine) idOf(r): r};
      final out = <T>[];
      for (final row in theirs) {
        final id = idOf(row);
        if (gone.contains('${kind.name}:$id')) continue;
        final here = localById[id];
        final changedHere = here != null && !legacy && before['$prefix:$id'] != printOf(here);
        // The object already held, when the server's is the same row: an edit
        // sheet opened before this pull writes to that one, and swapping it
        // out sent the edit to a copy nobody reads.
        final same = here != null && jsonEncode(here) == jsonEncode(row);
        out.add(changedHere || same ? here : row);
      }
      final served = {for (final r in theirs) idOf(r)};
      for (final row in mine) {
        final id = idOf(row);
        // Never accepted by the server, so not a deletion: still on its way up.
        if (!served.contains(id) && !before.containsKey('$prefix:$id')) out.add(row);
      }
      return out;
    }

    final members = rows<Member>(
      'm', TombstoneKind.member, local.members, server.members, (m) => m.id, (m) => m.syncPrint,
    );
    // When you last chased someone is this phone's business and has no column
    // anywhere, so it has to survive a pull or every refresh re-arms the nudge.
    for (final member in members) {
      if (member.nudges.isEmpty) {
        member.nudges.addAll(local.memberById(member.id)?.nudges ?? const []);
      }
      // The server's alone to set, so its word holds even over a seat edited
      // here and not yet sent.
      if (server.memberById(member.id) case final theirs?) member.removed = theirs.removed;
    }

    // Only an admin's rename is kept — anyone else's would be refused by the
    // server, and holding it here would hold it forever.
    final groupChangedHere = !legacy && local.youAreAdmin && before['g'] != local.groupPrint;
    final acked = Map.of(server.printed);
    final recurring = keepLocalSchedules && server.recurring.isEmpty
        ? local.recurring
        : rows<Recurring>(
            'r', TombstoneKind.recurring, local.recurring, server.recurring, (r) => r.id, (r) => r.syncPrint,
          );
    if (keepLocalSchedules && server.recurring.isEmpty) {
      for (final e in before.entries) {
        if (e.key.startsWith('r:')) acked[e.key] = e.value;
      }
    }

    final expenses = rows<Expense>(
      'e', TombstoneKind.expense, local.expenses, server.expenses, (e) => e.id, (e) => e.syncPrint,
    );
    final settlements = rows<Settlement>(
      's', TombstoneKind.settlement, local.settlements, server.settlements, (s) => s.id, (s) => s.syncPrint,
    );

    // A live game is on screen for hours and its rows change under it all
    // night, so these never swap objects: a row nobody touched here takes the
    // server's values into the object already held.
    List<T> held<T>(
      String prefix,
      TombstoneKind kind,
      List<T> mine,
      List<T> theirs,
      String Function(T) idOf,
      String Function(T) printOf,
      void Function(T here, T server) take,
    ) {
      final localById = {for (final r in mine) idOf(r): r};
      T adopt(T here, T row) {
        take(here, row);
        return here;
      }

      return [
        for (final row in rows<T>(prefix, kind, mine, theirs, idOf, printOf))
          if (localById[idOf(row)] case final here? when !identical(here, row)) adopt(here, row) else row,
      ];
    }

    final games = keepLocalPoker
        ? local.games
        : held<PokerGame>('pg', TombstoneKind.pokerGame, local.games, server.games, (g) => g.id, (g) => g.syncPrint,
            (here, theirs) => here
              ..name = theirs.name
              ..endedAt = theirs.endedAt
              ..gapSplit = theirs.gapSplit);
    final buyIns = keepLocalPoker
        ? local.buyIns
        : held<PokerBuyIn>('pb', TombstoneKind.pokerBuyIn, local.buyIns, server.buyIns, (b) => b.id,
            (b) => b.syncPrint, (here, theirs) => here.amount = theirs.amount);
    final cashOuts = keepLocalPoker
        ? local.cashOuts
        : held<PokerCashOut>('pc', TombstoneKind.pokerCashOut, local.cashOuts, server.cashOuts, (c) => c.id,
            (c) => c.syncPrint, (here, theirs) => here
              ..chips = theirs.chips
              ..breakdown = theirs.breakdown
              ..at = theirs.at
              ..loggedBy = theirs.loggedBy);
    if (keepLocalPoker) {
      // A server without the poker tables: nothing it says about poker means
      // anything, so what is here stays, as sent as it was.
      for (final e in before.entries) {
        if (e.key.startsWith('pg:') || e.key.startsWith('pb:') || e.key.startsWith('pc:')) acked[e.key] = e.value;
      }
    }

    // Rows naming a seat the server never accepted can never land, and they
    // held a whole group's sync behind them: an older build acked a seat the
    // server had silently dropped (a non-admin adding a name at the table),
    // the seat went on the next pull, and its buy-ins stayed, refused on
    // every push. Here the inputs go with the seat; a result that named it
    // goes too, and its game comes back to counting.
    final seats = {for (final m in members) m.id};
    buyIns.removeWhere((b) => !seats.contains(b.memberId));
    cashOuts.removeWhere((c) => !seats.contains(c.memberId));
    final unseated = {
      for (final e in expenses)
        if (e.gameId != null && (!seats.contains(e.payerId) || e.shares.keys.any((id) => !seats.contains(id))))
          e.gameId!,
    };
    if (unseated.isNotEmpty) {
      expenses.removeWhere((e) => e.gameId != null && unseated.contains(e.gameId));
      for (final g in games) {
        if (unseated.contains(g.id)) {
          g
            ..endedAt = null
            ..gapSplit = 0;
        }
      }
    }

    // Into the group already held, not a new one. A sheet takes the group
    // when it opens and writes to it when you tap Add; a pull in between used
    // to swap in a fresh object, so the expense went onto a copy that was
    // never saved or pushed, while its notice went out to everyone. Each list
    // is worked out above before any of them is touched here.
    void refill<T>(List<T> list, List<T> next) {
      // Schedules kept as they were are this very list; clearing it first
      // would empty both.
      if (identical(list, next)) return;
      list
        ..clear()
        ..addAll(next);
    }

    refill(local.members, members);
    refill(local.expenses, expenses);
    refill(local.settlements, settlements);
    refill(local.recurring, recurring);
    refill(local.games, games);
    refill(local.buyIns, buyIns);
    refill(local.cashOuts, cashOuts);
    local.acked
      ..clear()
      ..addAll(acked);
    return local
      ..name = groupChangedHere ? local.name : server.name
      ..icon = groupChangedHere ? local.icon : server.icon
      ..poker = groupChangedHere || keepLocalPoker ? local.poker : server.poker
      ..syncedAt = server.syncedAt
      ..serverRev = server.serverRev;
  }

  /// Groups deleted on this phone that the server has not yet been told
  /// about. Kept, and persisted, for the same reason as [Group.tombstones]: a
  /// delete made with no signal used to be forgotten, and the next pull
  /// handed the group straight back.
  final Set<String> pendingGroupDeletes = {};

  /// The sync saying a group deleted here reached the server after all — its
  /// first push was already on the way when it was deleted — so the server
  /// has to be told it is gone, or the next pull hands it back.
  void queueGroupDelete(String groupId) {
    if (groupById(groupId) != null) return;
    if (pendingGroupDeletes.add(groupId)) _commit();
  }

  /// The sync saying the server has the deletion.
  void clearGroupDelete(String groupId) {
    if (pendingGroupDeletes.remove(groupId)) _commit();
  }

  /// Records that the server accepted these rows as they were printed.
  ///
  /// Saved, but the screen is not told: a push acknowledges several batches
  /// in a row and each one rebuilt everything on screen. The sync calls
  /// [announceSync] once the push is over, however it ended.
  void ackRows(Group group, Map<String, String> prints) {
    if (prints.isEmpty) return;
    group.acked.addAll(prints);
    _save();
  }

  /// The sync saying a push has finished, so whatever reads what is still
  /// unsent — "some changes haven't synced" — reads it again.
  void announceSync() => notifyListeners();

  /// Set by the sync when a push or pull has failed and cleared once
  /// everything has gone up. Not persisted: it describes this session.
  bool syncTrouble = false;

  void setSyncTrouble(bool value) {
    if (syncTrouble == value) return;
    syncTrouble = value;
    notifyListeners();
  }

  /// Whether anything on this phone has not reached the server yet.
  bool get hasPendingChanges =>
      pendingGroupDeletes.isNotEmpty || groups.any((g) => g.hasPendingChanges);

  /// Notes that the server has taken a copy. Local-only: re-pushing here would
  /// loop, since a push is what got us here.
  void markGroupSynced(Group group) {
    group.syncedAt = now();
    _commit();
  }

  /// Records that a row was deleted here, so the push can say so.
  ///
  /// An upsert cannot express a deletion — it only ever says "this row
  /// exists" — so without this the row lived on server-side and the next pull
  /// handed it straight back, moving everyone's balance with it.
  void _tombstone(Group group, String id, TombstoneKind kind) {
    if (group.tombstones.any((t) => t.id == id && t.kind == kind)) return;
    group.tombstones.add(Tombstone(id: id, kind: kind));
  }

  /// Undo, before the delete has been anywhere. Takes the tombstone back off
  /// rather than letting a push chase a row that is on screen again.
  void _untombstone(Group group, String id, TombstoneKind kind) {
    group.tombstones.removeWhere((t) => t.id == id && t.kind == kind);
  }

  /// The sync saying it has passed these on. Dropping them here is safe: the
  /// row is soft-deleted server-side now, so no pull can bring it back.
  void clearTombstones(Group group, Iterable<Tombstone> applied) {
    if (applied.isEmpty) return;
    final done = {for (final t in applied) '${t.kind.name}:${t.id}'};
    group.tombstones.removeWhere((t) => done.contains('${t.kind.name}:${t.id}'));
    // Quietly, like [ackRows]: [markGroupSynced] follows and tells the screen.
    _save();
  }

  // ---------------------------------------------------------------- lifecycle

  static Future<MullStore> load({String? owner, bool scoped = false}) async =>
      loadFrom(await getApplicationSupportDirectory(), owner: owner, scoped: scoped);

  @visibleForTesting
  static Future<MullStore> loadFrom(Directory root, {String? owner, bool scoped = false}) async {
    final legacy = File('${root.path}/mull.json');
    final dir = scoped ? Directory('${root.path}/accounts/${owner ?? 'signed-out'}') : root;
    await dir.create(recursive: true);
    // Bills cached before per-account folders: a copy of a photo the server
    // still has, in a place nothing reads any more.
    final staleReceipts = Directory('${root.path}/receipts');
    if (scoped && await staleReceipts.exists()) {
      try {
        await staleReceipts.delete(recursive: true);
      } catch (e) {
        debugPrint('mull: could not clear the old receipts cache ($e)');
      }
    }
    final file = File('${dir.path}/mull.json');
    final store = MullStore._(file);
    if (await file.exists()) {
      try {
        store._fromJson(jsonDecode(await file.readAsString()) as Map<String, dynamic>);
      } catch (e) {
        debugPrint('mull: could not read store, starting fresh ($e)');
        await file.copy('${dir.path}/mull.corrupt.${DateTime.now().millisecondsSinceEpoch}.json');
      }
    } else if (scoped && owner != null && await legacy.exists()) {
      // Older files contain no owner tag. A seat linked to the authenticated
      // account is positive evidence. Preserve unidentifiable files for recovery.
      final old = MullStore.memory();
      try {
        final saved = jsonDecode(await legacy.readAsString()) as Map<String, dynamic>;
        old._fromJson(saved);
        final owners = old.groups.map((g) => g.you?.userId).nonNulls.toSet();
        // No owner tag at all means nothing was ever pulled: groups made
        // offline, or none. Signing out used to wipe this file, so whatever is
        // in it belongs to whoever is signing in now.
        if (owners.isEmpty || (owners.length == 1 && owners.single == owner)) {
          store._fromJson(saved);
          await store.flush();
          await legacy.rename('${dir.path}/mull.pre-migration.json');
        }
      } on FormatException catch (e) {
        debugPrint('mull: legacy ledger could not be imported ($e)');
      }
    }
    return store;
  }

  /// In-memory store for tests and previews.
  factory MullStore.memory() => MullStore._(null);

  /// A store saving to [file]. Only for tests; the app goes through [load].
  @visibleForTesting
  factory MullStore.atFile(File file) => MullStore._(file);

  /// Loads a saved file straight in. Only for tests — the real path is [load],
  /// which has a disk read and a corruption fallback wrapped around this.
  @visibleForTesting
  void debugRestore(Map<String, dynamic> saved) => _fromJson(saved);

  /// Reads the file, including one written by a version of Mull that still had
  /// a wishlist in it.
  ///
  /// Wishlist, spends and lists are simply not read: they were always private
  /// to the phone, they are still in the file, and a version that reads them
  /// back has to have somewhere to put them. Groups carry over untouched,
  /// which is the part that was ever shared with anyone.
  void _fromJson(Map<String, dynamic> j) {
    _inviteCode = j['inviteCode'] as String?;
    _inviteExpires = DateTime.tryParse(j['inviteExpires'] as String? ?? '');
    profile = Profile.fromJson((j['profile'] as Map).cast());
    groups
      ..clear()
      ..addAll((j['groups'] as List? ?? []).map((e) => Group.fromJson((e as Map).cast())));
    pendingGroupDeletes
      ..clear()
      ..addAll((j['pendingGroupDeletes'] as List? ?? const []).cast<String>());
    seenOffsets.clear();
    if (j['seenOffsets'] case final List seen) {
      seenOffsets.addAll(seen.cast<String>());
    } else {
      // A file from before net-offs were announced. Everything already in it
      // was netted by hand, by someone who knew.
      seenOffsets.addAll([
        for (final g in groups)
          for (final s in g.settlements)
            if (s.offset) s.id,
      ]);
    }
    _adoptLegacyRepeats(j);
    reviewAsk = ReviewAsk.fromJson((j['reviewAsk'] as Map?)?.cast());
  }

  /// Turns the old `repeatsMonthly` flag into a real schedule.
  ///
  /// The flag marked an expense as "this happens again" and nothing more — the
  /// app had to guess, by description, whether next month's had been added.
  /// Each flagged expense becomes one [Recurring] due a month after it, which
  /// is what the flag was always trying to say.
  void _adoptLegacyRepeats(Map<String, dynamic> j) {
    final saved = (j['groups'] as List? ?? []).cast<Map>();
    for (final raw in saved) {
      final group = groups.where((g) => g.id == raw['id']).firstOrNull;
      if (group == null || group.recurring.isNotEmpty) continue;

      final flagged = <String, Expense>{};
      for (final e in (raw['expenses'] as List? ?? const []).cast<Map>()) {
        if (e['repeatsMonthly'] != true) continue;
        final expense = group.expenses.where((x) => x.id == e['id']).firstOrNull;
        // Only the most recent of a repeated description becomes the schedule;
        // the earlier copies are its history, not three separate rents.
        if (expense == null) continue;
        final key = expense.description.trim().toLowerCase();
        final held = flagged[key];
        if (held == null || expense.date.isAfter(held.date)) flagged[key] = expense;
      }

      for (final expense in flagged.values) {
        final schedule = Recurring(
          description: expense.description,
          amount: expense.amount,
          payerId: expense.payerId,
          shares: Map.of(expense.shares),
          method: expense.method,
          frequency: Frequency.monthly,
          nextDue: addMonths(dayOf(expense.date), 1),
          lastAddedOn: dayOf(expense.date),
        );
        // Catch a schedule up to the present rather than letting it fire once
        // for every month the app was on the old version.
        if (schedule.nextDue.isBefore(dayOf(now()))) schedule.advance(now());
        group.recurring.add(schedule);
        expense.recurringId = schedule.id;
      }
    }
  }

  Map<String, dynamic> toJson() => {
    'version': 2,
    if (pendingInvite != null) 'inviteCode': pendingInvite,
    if (pendingInvite != null) 'inviteExpires': _inviteExpires!.toUtc().toIso8601String(),
    'profile': profile.toJson(),
    'groups': groups.map((e) => e.toJson()).toList(),
    'pendingGroupDeletes': pendingGroupDeletes.toList(),
    'seenOffsets': seenOffsets.toList(),
    'reviewAsk': reviewAsk.toJson(),
  };

  void _commit() {
    // Every change, local or pulled, can open a debt that cancels against
    // another ledger. Netting inside the commit means no screen ever shows
    // the un-netted state for a frame.
    _autoNetOff();
    notifyListeners();
    _save();
  }

  /// Writes to disk shortly, without telling the screen anything changed.
  void _save() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 250), flush);
  }

  /// The write in progress, if any. Saves take turns.
  ///
  /// The debounced save and the one on backgrounding could overlap, and both
  /// write the same `.tmp`: one truncating it while the other renamed it into
  /// place left a half-written `mull.json`, which the next launch reads as
  /// corrupt and starts over from — taking anything unsynced with it.
  Future<void> _writing = Future.value();

  Future<void> flush() {
    _saveTimer?.cancel();
    final file = _file;
    if (file == null) return Future.value();
    // The snapshot is taken when this write's turn comes, so a queued save
    // always writes the newest state rather than the state when it was asked.
    final write = _writing.then((_) => _writeTo(file));
    _writing = write.then<void>((_) {}, onError: (_) {});
    return write;
  }

  Future<void> _writeTo(File file) async {
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(toJson()), flush: true);
    await tmp.rename(file.path);
  }

  /// Re-evaluates time-based state — call on resume.
  ///
  /// Deliberately does *not* run the schedules that add themselves. Whoever
  /// runs those has to say what they created, and only the shell can put a
  /// toast on the screen; doing it here as well meant resume silently
  /// materialised them and the announcement found nothing left to announce.
  void refresh() => _commit();

  // ----------------------------------------------------------------- profile

  void completeOnboarding({required String name}) {
    profile
      ..name = name.trim()
      ..onboarded = true
      // Nothing to catch up on: they are seeing all of it for the first time.
      ..whatsNewSeen = kWhatsNewVersion;
    _renameYourSeats();
    _commit();
  }

  /// Takes what the account already knows and finishes onboarding with it.
  ///
  /// Signing in on a new phone is not signing up. The account has a name and a
  /// UPI ID on it already, so asking for them again is asking a question the
  /// server can answer — and the answer it gets is whatever the person types
  /// the second time, which then overwrites the real one.
  void adoptAccount({required String name, String? upiId}) {
    profile
      ..name = name.trim()
      ..onboarded = true;
    if (upiId != null && upiId.trim().isNotEmpty) profile.upiId = upiId.trim();
    _renameYourSeats();
    _commit();
  }

  void updateProfile(void Function(Profile p) edit) {
    edit(profile);
    _renameYourSeats();
    _commit();
  }

  /// Your seat in every group carries your name, so changing it has to reach
  /// them — otherwise the people you split with keep seeing whatever you were
  /// called the day you made the group.
  void _renameYourSeats() {
    final name = profile.name.trim();
    if (name.isEmpty) return;
    for (final group in groups) {
      final you = group.you;
      if (you == null || you.name == name) continue;
      you.name = name;
      onGroupChanged?.call(group);
    }
  }

  // ------------------------------------------------------------------ groups

  /// [friends] are people with a Mull account, seated with `userId` attached so
  /// their name and UPI ID come from their own profile. [others] are bare names
  /// — placeholders for people who are not on Mull, which still need to work:
  /// you should be able to split tonight's dinner without everyone at the table
  /// installing something first.
  Group addGroup(
    String name,
    List<String> others, {
    List<Member> friends = const [],
    GroupKind kind = GroupKind.group,
    String? icon,
    PokerSettings? poker,
  }) {
    final group = Group(
      name: name.trim(),
      kind: kind,
      icon: icon,
      poker: poker,
      members: [
        // Whoever starts a group runs it. Not a privilege so much as an
        // answer: somebody has to be able to rename it, remove the person who
        // left, and eventually delete it, and "the person who made it" is the
        // only answer that needs no ceremony.
        Member(
          name: profile.name.isEmpty ? 'You' : profile.name,
          isYou: true,
          upiId: profile.upiId,
          role: MemberRole.admin,
        ),
        ...friends,
        for (final n in others)
          if (n.trim().isNotEmpty) Member(name: n.trim()),
      ],
    );
    groups.add(group);
    _commitGroup(group);
    _tell(
      Notice(
        to: _reachable(group, group.members.map((m) => m.id)),
        groupId: group.id,
        kind: NoticeKind.addedToGroup,
        title: '${_theirNameFor(group.you!)} added you to ${group.name}',
        body: '${group.seated.length} people',
      ),
    );
    return group;
  }

  /// The one-to-one ledger with someone, made on first use.
  ///
  /// Not every debt belongs to a trip. You covered their cab; there is no
  /// "group" there and inventing one called "Me and Ritu" is the thing people
  /// hate about split apps. Underneath it is still a two-seat group, so it
  /// settles, syncs and simplifies exactly like the rest.
  Group directWith({
    required String name,
    String? userId,
    String? email,
    String? phone,
    String? upiId,
  }) {
    final existing = groups.where((g) {
      if (!g.isDirect) return false;
      final other = g.counterpart;
      if (other == null) return false;
      if (userId != null && other.userId != null) return other.userId == userId;
      if (email != null && other.email != null) {
        return other.email!.toLowerCase() == email.toLowerCase();
      }
      return false;
    }).firstOrNull;
    if (existing != null) return existing;

    final group = Group(
      name: name.trim(),
      kind: GroupKind.direct,
      members: [
        // Both seats, because a one-to-one ledger has no hierarchy in it.
        // "What I owe Ritu" belongs to the two of you equally, and whoever
        // happened to open it first holding it hostage is not a power the
        // relationship has.
        Member(
          name: profile.name.isEmpty ? 'You' : profile.name,
          isYou: true,
          upiId: profile.upiId,
          role: MemberRole.admin,
        ),
        Member(
          name: name.trim(),
          userId: userId,
          email: email,
          phone: phone,
          upiId: upiId,
          role: MemberRole.admin,
        ),
      ],
    );
    groups.add(group);
    _commitGroup(group);
    return group;
  }

  Group? groupById(String id) => groups.where((g) => g.id == id).firstOrNull;

  /// Real groups — what the home screen lists under GROUPS.
  List<Group> get namedGroups => _ordered(groups.where((g) => !g.isDirect));

  /// One-to-one ledgers, under PEOPLE.
  List<Group> get directLedgers => _ordered(groups.where((g) => g.isDirect));

  /// What you owe first, then what you are owed, then whatever is settled.
  ///
  /// Not newest-first, and not by last activity. The home screen is a list of
  /// things to deal with, and the ₹6,250 you owe on the flat is more of a thing
  /// to deal with than the trip that ended square — even if somebody confirmed
  /// a payment on the trip an hour ago. Settled ledgers stay visible, because
  /// they are still who you split with, but they stop competing for the top.
  ///
  /// Sorted by direction before size, because sorting on the size alone put a
  /// ₹500 debt of yours above a ₹400 someone owes you and then swapped the two
  /// the moment either moved. A list whose rows change places while you are
  /// reading it is a list you stop trusting; money you owe is also the more
  /// urgent half, so it goes on top and stays there.
  ///
  /// Each balance is worked out once before sorting. Asked inside the
  /// comparison, it replayed a group's whole ledger on every comparison.
  List<Group> _ordered(Iterable<Group> of) {
    final list = [...of];
    // Owing anyone outranks being owed, and a group where you are in the middle
    // is not a group you are square in.
    final balance = {
      for (final g in list) g: (g.youOweHere > 0 ? -g.youOweHere : g.owedToYouHere),
    };
    int rank(Group g) => switch (balance[g]!) { < 0 => 0, > 0 => 1, _ => 2 };
    return list..sort((a, b) {
      final byDirection = rank(a).compareTo(rank(b));
      if (byDirection != 0) return byDirection;
      final byAmount = balance[b]!.abs().compareTo(balance[a]!.abs());
      if (byAmount != 0) return byAmount;
      return b.createdAt.compareTo(a.createdAt);
    });
  }

  void updateGroup(Group group) => _commitGroup(group);

  /// Only an admin may delete a group — the server refuses anyone else, and
  /// a delete the server refuses used to vanish here and reappear on the next
  /// pull. Someone who is not an admin leaves instead.
  bool deleteGroup(Group group) {
    if (!group.youAreAdmin) return false;
    groups.removeWhere((g) => g.id == group.id);
    if (group.hasReachedServer) pendingGroupDeletes.add(group.id);
    _commit();
    onGroupDeleted?.call(group.id);
    return true;
  }

  /// Undo. The delete may already have reached the server, so the group's row
  /// is marked unsent, which makes the push say `deleted_at: null` out loud —
  /// an upsert that leaves the column alone would bring it back on this phone
  /// only, and the next pull would take it away again.
  void restoreGroup(Group group) {
    if (groups.any((g) => g.id == group.id)) return;
    pendingGroupDeletes.remove(group.id);
    group.acked.remove('g');
    groups.add(group);
    _commitGroup(group);
  }

  Member? addMember(Group group, String name) {
    if (name.trim().isEmpty) return null;
    final member = Member(name: name.trim());
    group.members.add(member);
    _commitGroup(group);
    return member;
  }

  /// Seats someone you are already friends with.
  ///
  /// The difference from [addMember] is `userId`: the seat arrives already
  /// attached to their account, so there is nothing to claim later and — more
  /// to the point — their UPI ID comes from their own profile rather than being
  /// typed in by you. A VPA entered by the payer is a payment to whoever
  /// happens to own that handle, and a typo pays a stranger successfully.
  Member? addFriendAsMember(
    Group group, {
    required String userId,
    required String name,
    String? email,
    String? upiId,
  }) {
    if (group.members.any((m) => m.userId == userId)) return null;
    final member = Member(name: name.trim(), userId: userId, email: email, upiId: upiId);
    group.members.add(member);
    _commitGroup(group);
    // Being put into a group is the one thing that happens *to* someone rather
    // than in front of them. Without this, the first they know of it is a
    // balance that appeared overnight.
    _tell(
      Notice(
        to: [userId],
        groupId: group.id,
        kind: NoticeKind.addedToGroup,
        title: '${_theirNameFor(group.you ?? member)} added you to ${group.title}',
        body: '${group.seated.length} people',
      ),
    );
    return member;
  }

  /// A seat already here, added by hand, that may be this friend: the same
  /// address, or failing that the same name. Adding them as well used to make
  /// a second seat, with the history and the debts left on the first.
  ({Member seat, bool sure})? seatWaitingFor(Group group, {required String name, String? email}) {
    final open = [
      for (final m in group.seated)
        if (!m.isYou && !m.isLinked) m,
    ];
    final address = email?.trim().toLowerCase();
    if (address != null && address.isNotEmpty) {
      final byEmail = open.where((m) => m.email?.trim().toLowerCase() == address).firstOrNull;
      if (byEmail != null) return (seat: byEmail, sure: true);
    }
    final key = name.trim().toLowerCase();
    final byName = open.where((m) => m.name.trim().toLowerCase() == key && m.email == null).firstOrNull;
    return byName == null ? null : (seat: byName, sure: false);
  }

  /// Gives a hand-added seat to the friend it was for, history and all.
  ///
  /// Only the server can attach a seat to an account, and only when its owner
  /// asks (`claim_invitations`, on their next launch). What this phone can do
  /// is put their address on the seat, which is what that claim looks for.
  void handSeatTo(Group group, Member seat, String email) {
    seat.email = email.trim().toLowerCase();
    _commitGroup(group);
  }

  /// Refuses to remove anyone the ledger still depends on — taking out a
  /// person who is still owed for dinner would silently rewrite what everyone
  /// else owes.
  ///
  /// Two different refusals live here and they are worth telling apart. The
  /// arithmetic one is absolute: nobody, admin or not, may remove a seat with
  /// money still open on it. The other is about authority — taking someone
  /// out of a group is an admin's decision — and it does not apply to leaving,
  /// which is always yours.
  ///
  /// History alone is not a reason any more. It used to be: anyone named in
  /// an old expense could never be removed, so a friend added by name for one
  /// dinner and paid back in full stayed in the group for good. Their seat now
  /// stays behind for the history and drops out of the list; see
  /// [removeMemberEverywhere].
  bool canRemoveMember(Group group, Member member) {
    if (member.isYou || group.isDirect || member.removed) return false;
    if (!group.youAreAdmin) return false;
    return _whyLedgerKeeps(group, member) == null;
  }

  bool _ledgerNeeds(Group group, Member member) {
    final involved = group.expenses.any((e) => e.payerId == member.id || e.shares.containsKey(member.id));
    final settled = group.settlements.any((s) => s.fromId == member.id || s.toId == member.id);
    final scheduled = group.recurring.any((r) => r.payerId == member.id || r.shares.containsKey(member.id));
    return involved || settled || scheduled ||
        group.games.any((g) => g.startedBy == member.id) ||
        group.buyIns.any((b) => b.memberId == member.id) ||
        group.cashOuts.any((c) => c.memberId == member.id);
  }

  /// What in the ledger stops [member] being taken out, in the words to say.
  /// The same checks the server makes in `remove_member`.
  String? _whyLedgerKeeps(Group group, Member member) {
    final live = {for (final g in group.games) if (g.live) g.id};
    if (group.buyIns.any((b) => b.memberId == member.id && live.contains(b.gameId))) {
      return '${shortName(member)} is in a game that is still going. Finish it first.';
    }
    if (!_ledgerNeeds(group, member)) return null;
    final name = shortName(member);
    if (member.isLinked) {
      return '$name is on Mull and has history here, so only they can leave it.';
    }
    if (group.settlements.any(
      (s) => s.status == SettlementStatus.pending && (s.fromId == member.id || s.toId == member.id),
    )) {
      return 'A payment with $name is still waiting to be confirmed. Once it is '
          'sorted you can remove them.';
    }
    if (group.recurring.any((r) => r.payerId == member.id || (r.shares[member.id] ?? 0) > 0)) {
      return '$name is in a repeating expense here. Take them out of it first.';
    }
    // Pair by pair, as the money is counted everywhere else. Square overall
    // can still be owing one person and owed by another.
    final open = group.members.any((other) => other.id != member.id && group.pairBalance(member.id, other.id) != 0);
    if (open) {
      return '$name still has money open here. Settle up first, or removing '
          'them would change what everyone else owes.';
    }
    return null;
  }

  /// Why the app will not remove someone, in the words it should say.
  String? whyMemberStays(Group group, Member member) {
    if (member.isYou || group.isDirect || member.removed) return null;
    if (_whyLedgerKeeps(group, member) case final why?) return why;
    if (!group.youAreAdmin) return 'Only an admin can take someone out of a group.';
    return null;
  }

  /// Deletes a seat nothing refers to. One with history goes through
  /// [removeMemberEverywhere] instead.
  bool removeMember(Group group, Member member) {
    if (!canRemoveMember(group, member) || _ledgerNeeds(group, member)) return false;
    group.members.removeWhere((m) => m.id == member.id);
    _tombstone(group, member.id, TombstoneKind.member);
    _commitGroup(group);
    return true;
  }

  /// Asks the server to mark a settled seat removed. Supplied by the sync,
  /// because only the server may set it; null when signed out, where the
  /// group lives on this phone alone. False if it could not be reached.
  Future<bool> Function(String groupId, String memberId)? onRemoveMember;

  /// Takes someone out of the group. Null when it worked, or what to say.
  ///
  /// A seat nothing refers to is deleted. One with settled history stays in
  /// the expenses it is part of and is marked removed, on the server first,
  /// so every phone drops it from the list at once.
  Future<String?> removeMemberEverywhere(Group group, Member member) async {
    if (whyMemberStays(group, member) case final why?) return why;
    final failed = "Couldn't remove ${shortName(member)}.";
    if (!canRemoveMember(group, member)) return failed;
    if (!_ledgerNeeds(group, member)) return removeMember(group, member) ? null : failed;
    final remove = onRemoveMember;
    if (remove != null && (!group.hasReachedServer || !await remove(group.id, member.id))) {
      return '$failed Check your connection and try again.';
    }
    member.removed = true;
    _commitGroup(group);
    return null;
  }

  // -------------------------------------------------------------------- admin

  /// Why you cannot unfriend someone yet, or null if you can.
  ///
  /// Not while money is open between you, either way, or a payment is waiting
  /// on one of you to confirm it. Unfriending does not clear a debt, it only
  /// makes it awkward to settle. Someone being a nuisance can still be blocked,
  /// which stops them reaching you without pretending the money is gone.
  String? whyYouCannotUnfriend(String userId) {
    final standing = standings.where((s) => s.member.userId == userId).firstOrNull;
    final name = standing == null ? 'them' : shortName(standing.member);
    if (standing != null && !standing.isSquare) {
      return standing.theyOweYou
          ? '$name still owes you ${inr(standing.magnitude)}. Settle up first. '
              'If they are bothering you, you can block them instead.'
          : 'You still owe $name ${inr(standing.magnitude)}. Settle up first. '
              'If they are bothering you, you can block them instead.';
    }
    for (final g in groups) {
      final me = g.you?.id;
      if (me == null) continue;
      for (final s in g.settlements) {
        if (s.status == SettlementStatus.confirmed) continue;
        final other = s.fromId == me ? s.toId : (s.toId == me ? s.fromId : null);
        if (other != null && g.memberById(other)?.userId == userId) {
          return 'A payment between you and $name is still waiting to be '
              'confirmed. Once it is sorted you can remove them.';
        }
      }
    }
    return null;
  }

  /// Hands the group over, or takes it back.
  ///
  /// Refuses to leave a group with nobody running it. That state cannot be
  /// repaired from inside the app: there would be no one who could rename it,
  /// remove the person who moved out, or delete it when the trip is over.
  bool setAdmin(Group group, Member member, bool admin) {
    if (!group.youAreAdmin || group.isDirect) return false;
    if (member.isAdmin == admin) return true;
    if (!admin && group.admins.length < 2) return false;
    member.role = admin ? MemberRole.admin : MemberRole.member;
    _commitGroup(group);
    return true;
  }

  /// Leaving is always yours to do — but not at the cost of the ledger's
  /// arithmetic, and not if it would leave the group unadministered.
  ///
  /// Settled is what matters, not "never took part". It used to refuse anyone
  /// who had ever paid for or shared a bill, which is everyone, so nobody could
  /// leave a group they had actually used. A settled seat stays in the history
  /// under your name and stops being yours; see [leaveGroupEverywhere].
  String? whyYouCannotLeave(Group group) {
    final you = group.you;
    if (you == null) return null;
    if (group.isDirect) return null;
    // Money still open is not a reason to keep someone in a group: that is
    // trapping them, and it never got anybody paid. It stays on the record
    // instead — see [leaveGroupEverywhere]. A payment waiting on *you* is
    // different: only you can answer it, and once you are gone nobody can.
    if (group.settlements.any((s) => s.status == SettlementStatus.pending && s.toId == you.id)) {
      return 'Someone says they paid you here. Confirm it or say it never '
          'arrived first. Nobody else can answer it once you have gone.';
    }
    if (group.buyIns.any((b) => b.memberId == you.id && group.gameById(b.gameId)?.live == true)) {
      return 'Finish the current game before leaving.';
    }
    final othersOnMull = group.members.any((m) => !m.isYou && m.isLinked);
    if (you.isAdmin && group.admins.length < 2 && othersOnMull) {
      return 'You are the only admin. Make someone else one first, so the group '
          'still has somebody who can run it.';
    }
    return null;
  }

  /// Asks the server to take you out of a group. Supplied by the sync: an
  /// empty seat can be deleted from here, but a seat with history has to stay
  /// and only stop being yours, which the member guard only lets the server
  /// do. False if it could not be reached.
  Future<bool> Function(String groupId)? onLeave;

  /// What leaving would leave open, per person: positive means they owe you.
  List<(Member, int)> openOnLeaving(Group group) {
    final me = group.you?.id;
    return [
      for (final t in group.yourTransfers)
        if (group.memberById(t.from == me ? t.to : t.from) case final other?)
          (other, t.from == me ? -t.amount : t.amount),
    ];
  }

  /// Sends a notice and waits for it. Leaving needs this: the server only
  /// takes a notice about a group from someone still in it.
  Future<void> Function(Notice notice)? sendNoticeNow;

  /// Leaves for real, on the server as well as this phone.
  ///
  /// With money still open, everyone it is between is told first — the debt
  /// stays in the group under your name, and nobody should find out from a
  /// balance whose owner has quietly vanished.
  Future<bool> leaveGroupEverywhere(Group group) async {
    // No seat of yours in it: you have already left, and a server from before
    // 2026-10-27 handed the group back to its creator anyway. The server is
    // still asked, because that is what stops it being handed back again.
    if (group.you == null) {
      if (group.hasReachedServer && onLeave != null && !await onLeave!(group.id)) return false;
      groups.removeWhere((g) => g.id == group.id);
      _commit();
      return true;
    }
    if (whyYouCannotLeave(group) != null) return false;
    if (!group.hasReachedServer || onLeave == null) return leaveGroup(group);
    final you = group.you!;
    for (final (other, amount) in openOnLeaving(group)) {
      final to = _reachable(group, [other.id]);
      if (to.isEmpty) continue;
      await sendNoticeNow?.call(
        Notice(
          to: to,
          groupId: group.id,
          kind: NoticeKind.expenseChanged,
          title: amount > 0
              ? '${_theirNameFor(you)} left ${group.title} and still owes you ${inr(amount)}'
              : '${_theirNameFor(you)} left ${group.title}. You still owe them ${inr(-amount)}',
          body: 'It stays in the group under their name. Settle it with them directly.',
          amount: amount.abs(),
        ),
      );
    }
    if (!await onLeave!(group.id)) return false;
    groups.removeWhere((g) => g.id == group.id);
    _commit();
    return true;
  }

  /// Leaves on this phone. The seat is deleted only when nothing refers to
  /// it; a seat with history is the server's to detach.
  bool leaveGroup(Group group) {
    final you = group.you;
    if (you == null || whyYouCannotLeave(group) != null) return false;
    if (!_ledgerNeeds(group, you)) {
      group.members.removeWhere((m) => m.id == you.id);
      // Your seat has to be deleted on the server too, or the group is handed
      // straight back by the next pull and leaving does nothing at all. The
      // push below carries the tombstone while the group is still in hand.
      _tombstone(group, you.id, TombstoneKind.member);
      _commitGroup(group);
    }
    // Gone from this phone as well: without a seat in it there is nothing here
    // to see, and the next pull will not return it.
    groups.removeWhere((g) => g.id == group.id);
    _commit();
    return true;
  }

  /// The mark a group carries in a list. Null means the app draws the default.
  void setGroupIcon(Group group, String? icon) {
    if (!group.youAreAdmin) return;
    group.icon = icon;
    _commitGroup(group);
  }

  void setUpiId(Member member, String? upiId) {
    final value = upiId?.trim();
    member.upiId = value == null || value.isEmpty ? null : value;
    if (member.isYou) profile.upiId = member.upiId;
    final owner = groups.where((g) => g.members.any((m) => m.id == member.id)).firstOrNull;
    if (owner != null) {
      _commitGroup(owner);
    } else {
      _commit();
    }
  }

  void setPhone(Member member, String? phone) {
    final value = phone?.trim();
    member.phone = value == null || value.isEmpty ? null : value;
    final owner = groups.where((g) => g.members.any((m) => m.id == member.id)).firstOrNull;
    if (owner != null) _commitGroup(owner);
  }

  // ---------------------------------------------------------------- expenses

  Expense addExpense(
    Group group, {
    String? id,
    required String description,
    required int amount,
    required String payerId,
    required Map<String, int> shares,
    SplitMethod method = SplitMethod.equal,
    String? recurringId,
    String? note,
    DateTime? date,
  }) {
    final expense = Expense(
      id: id,
      description: description.trim(),
      amount: amount,
      payerId: payerId,
      shares: Map.of(shares),
      method: method,
      recurringId: recurringId,
      note: note?.trim().isEmpty ?? true ? null : note!.trim(),
      date: date ?? now(),
      // Not the date: an expense back-dated to Tuesday was still written down
      // just now, and the ledger orders a day's expenses by this.
      createdAt: now(),
    );
    group.expenses.add(expense);
    _commitGroup(group);
    _tell(_expenseNotice(group, expense));
    return expense;
  }

  /// Everyone whose money this expense moves, and nobody else.
  ///
  /// The parties are the people in the split plus whoever paid — not the
  /// group. Eight flatmates should not each get a buzz because two of them
  /// split a chai, and a member who sat this one out has nothing to check.
  Notice? _expenseNotice(Group group, Expense expense) {
    final payer = group.memberById(expense.payerId);
    final to = _reachable(group, {expense.payerId, ...expense.shares.keys});
    if (to.isEmpty || payer == null) return null;
    // Deliberately impersonal. One notice carries one sentence to several
    // people, so anything phrased as "your share" would be *this* phone's
    // share read out to everybody else. The group screen is one tap away and
    // knows what each person owes.
    // The title names whoever typed it in, like an edit or a delete does. The
    // payer is a different fact: "Sahil added Chai" when Ananya added it and
    // said Sahil paid reads as Sahil having done something he did not.
    final adder = group.you ?? payer;
    final paidBy = payer.id == adder.id ? '' : ' · ${_theirNameFor(payer)} paid';
    return Notice(
      to: to,
      groupId: group.id,
      kind: NoticeKind.expenseAdded,
      title: '${_theirNameFor(adder)} added ${expense.description}',
      body: '${inr(expense.amount)} · ${group.isDirect ? 'with you' : group.title}$paidBy',
      amount: expense.amount,
    );
  }

  /// An edit is a balance change for everyone in the split, so it is
  /// announced like one.
  ///
  /// Adding an expense told people and changing one did not, which meant a
  /// ₹500 dinner could become a ₹5,000 one and the only sign was a number
  /// moving on somebody's home screen. The whole claim-and-confirm design
  /// rests on nothing about the money changing quietly.
  void updateExpense(Group group, Expense expense, {Expense? before}) {
    _commitGroup(group);
    final payer = group.memberById(expense.payerId);
    final to = _reachable(group, {
      expense.payerId,
      ...expense.shares.keys,
      if (before != null) before.payerId,
      if (before != null) ...before.shares.keys,
    });
    if (to.isEmpty || payer == null) return;
    final amountMoved = before != null && before.amount != expense.amount;
    _tell(
      Notice(
        to: to,
        groupId: group.id,
        kind: NoticeKind.expenseChanged,
        title: '${_theirNameFor(group.you ?? payer)} changed ${expense.description}',
        body: amountMoved
            ? '${inr(before.amount)} → ${inr(expense.amount)} · ${group.isDirect ? 'with you' : group.title}'
            : '${inr(expense.amount)} · ${group.isDirect ? 'with you' : group.title}',
        amount: expense.amount,
      ),
    );
  }

  /// Everyone an expense used to involve, told that it is gone.
  Notice? _expenseGoneNotice(Group group, Expense expense) {
    final to = _reachable(group, {expense.payerId, ...expense.shares.keys});
    final payer = group.memberById(expense.payerId);
    if (to.isEmpty || payer == null) return null;
    return Notice(
      to: to,
      groupId: group.id,
      kind: NoticeKind.expenseRemoved,
      title: '${_theirNameFor(group.you ?? payer)} deleted ${expense.description}',
      body: '${inr(expense.amount)} · ${group.isDirect ? 'with you' : group.title}',
      amount: expense.amount,
    );
  }

  // ------------------------------------------------------------------ poker

  /// Starts a game and buys every player in once, because that is what
  /// happens at the table: nobody sits down without chips.
  ///
  /// A stack is counted in rupees: real chips carry face values (red ₹10,
  /// black ₹100), so what a stack is worth is the number that matters, and a
  /// conversion rate was one more thing to set up and get wrong. [chips] are
  /// what each colour is worth, for counting colour by colour.
  ///
  /// [buyIn] and [chips] are this game's, and become the group's for next
  /// time when an admin starts it. Anyone else's stay with their game: the
  /// group's settings are an admin's to change.
  PokerGame startGame(Group group, {required List<String> players, int? buyIn, List<ChipColour>? chips}) {
    final current = group.games.where((g) => g.live).firstOrNull;
    if (current != null) return current;
    final settings = group.poker ?? PokerSettings();
    final stake = buyIn ?? settings.buyIn;
    final chipSet = [for (final c in chips ?? settings.chips) if (c.value > 0) c];
    if (group.youAreAdmin && group.poker != null) {
      settings
        ..buyIn = stake
        ..chipsPerBuyIn = stake
        ..chips = chipSet;
    }
    final me = group.you!.id;
    final at = now();
    final game = PokerGame(
      name: gameName(at),
      startedAt: at,
      buyIn: stake,
      chipsPerBuyIn: stake,
      chipSet: chipSet,
      startedBy: me,
    );
    group.games.add(game);
    for (final p in players) {
      group.buyIns.add(PokerBuyIn(gameId: game.id, memberId: p, amount: game.buyIn, at: at, loggedBy: me));
    }
    _commitGroup(group);
    return game;
  }

  /// A buy-in or a rebuy. Someone who had already been counted is back in
  /// play, so their count goes.
  PokerBuyIn logBuyIn(Group group, PokerGame game, String memberId, {int? amount}) {
    final buyIn = PokerBuyIn(
      gameId: game.id,
      memberId: memberId,
      amount: amount ?? game.buyIn,
      at: now(),
      loggedBy: group.you!.id,
    );
    group.buyIns.add(buyIn);
    _clearCount(group, game, memberId);
    _commitGroup(group);
    return buyIn;
  }

  /// A friend throws someone chips from their own stack. No money changes
  /// hands now; the result repays it. The borrower is back in play, so a
  /// count they had goes.
  PokerBuyIn lendChips(Group group, PokerGame game, {required String from, required String to, required int amount}) {
    final loan = PokerBuyIn(
      gameId: game.id,
      memberId: to,
      amount: amount,
      at: now(),
      loggedBy: group.you!.id,
      lenderId: from,
    );
    group.buyIns.add(loan);
    _clearCount(group, game, to);
    _commitGroup(group);
    return loan;
  }

  void removeBuyIn(Group group, PokerBuyIn buyIn) {
    group.buyIns.removeWhere((b) => b.id == buyIn.id);
    _tombstone(group, buyIn.id, TombstoneKind.pokerBuyIn);
    final game = group.gameById(buyIn.gameId);
    if (game != null && !group.buyIns.any((b) => b.gameId == game.id && b.memberId == buyIn.memberId)) {
      _clearCount(group, game, buyIn.memberId);
    }
    _commitGroup(group);
  }

  void restoreBuyIn(Group group, PokerBuyIn buyIn) {
    if (group.buyIns.any((b) => b.id == buyIn.id)) return;
    group.buyIns.add(buyIn);
    _untombstone(group, buyIn.id, TombstoneKind.pokerBuyIn);
    group.acked.remove('pb:${buyIn.id}');
    _commitGroup(group);
  }

  /// Records a stack. The same seat counted twice is one row, the later count.
  void countStack(Group group, PokerGame game, String memberId, int chips, {Map<String, int>? breakdown}) {
    final me = group.you!.id;
    final id = PokerCashOut.idFor(game.id, memberId);
    final held = group.cashOuts.where((c) => c.id == id).firstOrNull;
    if (held != null) {
      held
        ..chips = chips
        ..breakdown = breakdown
        ..at = now()
        ..loggedBy = me;
    } else {
      group.cashOuts.add(
        PokerCashOut(gameId: game.id, memberId: memberId, chips: chips, breakdown: breakdown, at: now(), loggedBy: me),
      );
      // Counted again after a rebuy cleared it: the row is live once more.
      _untombstone(group, id, TombstoneKind.pokerCashOut);
      group.acked.remove('pc:$id');
    }
    _commitGroup(group);
  }

  void _clearCount(Group group, PokerGame game, String memberId) {
    final id = PokerCashOut.idFor(game.id, memberId);
    if (!group.cashOuts.any((c) => c.id == id)) return;
    group.cashOuts.removeWhere((c) => c.id == id);
    _tombstone(group, id, TombstoneKind.pokerCashOut);
  }

  /// Takes a count back, for a stack typed against the wrong name.
  void clearCount(Group group, PokerGame game, String memberId) {
    _clearCount(group, game, memberId);
    _commitGroup(group);
  }

  /// The seats with chips in this game, in the group's own order.
  List<String> playersIn(Group group, PokerGame game) {
    final bought = {for (final b in group.buyIns) if (b.gameId == game.id) b.memberId};
    return [for (final m in group.members) if (bought.contains(m.id)) m.id];
  }

  /// Ends a game and writes who pays whom into the ledger, as one expense per
  /// winner: paid by them, shared by the people who pay them. Every balance,
  /// reminder and net-off reads that with no code of its own.
  ///
  /// Throws, changing nothing, when a stack is not counted yet or the chips
  /// do not add up and [splitGap] was not chosen.
  List<Expense> finishGame(Group group, PokerGame game, {bool splitGap = false}) {
    if (!game.live) return group.expensesFor(game.id);
    final result = settleGame(
      game,
      group.buyInsFor(game.id),
      group.cashOutsFor(game.id),
      seatOrder: [for (final m in group.members) m.id]..sort(),
      splitGap: splitGap,
    );
    game
      ..endedAt = now()
      ..gapSplit = result.gapChips;
    final byWinner = <String, Map<String, int>>{};
    for (final t in result.payments) {
      byWinner.putIfAbsent(t.to, () => {})[t.from] = t.amount;
    }
    // Any player can finish, so two phones can both finish before either has
    // heard from the other. Ids from the game and the winner make that one
    // set of rows on the server instead of every debt twice, the way a
    // schedule coming due on two phones is one expense.
    String idFor(String winner) => stableId('${game.id}|result|$winner');
    _dropResults(group, game);
    for (final winner in byWinner.keys) {
      _untombstone(group, idFor(winner), TombstoneKind.expense);
      group.acked.remove('e:${idFor(winner)}');
    }
    final posted = [
      for (final MapEntry(key: winner, value: shares) in byWinner.entries)
        Expense(
          id: idFor(winner),
          description: game.name,
          amount: shares.values.fold(0, (s, v) => s + v),
          payerId: winner,
          shares: shares,
          method: SplitMethod.exact,
          gameId: game.id,
          date: game.startedAt,
          createdAt: now(),
        ),
    ];
    group.expenses.addAll(posted);
    _commitGroup(group);
    // One line each, about their own night. No expense notices: three
    // "Rohan added Poker" buzzes say less than "you're down ₹400, pay Kabir".
    if (accountId?.call() != null) return posted; // Shared finishes notify from the committed transaction.
    for (final MapEntry(key: seat, value: net) in result.net.entries) {
      _tell(_gameNotice(group, game, seat, net, result.payments));
    }
    return posted;
  }

  Notice? _gameNotice(Group group, PokerGame game, String seat, int net, List<Transfer> payments) {
    final to = _reachable(group, [seat]);
    if (to.isEmpty) return null;
    String name(String id) => switch (group.memberById(id)) {
      final m? => _theirNameFor(m),
      null => 'Someone',
    };
    final String body;
    if (net > 0) {
      final from = [for (final t in payments) if (t.to == seat) t];
      final rest = [for (final t in from.skip(1)) ', ${name(t.from)} ${inr(t.amount)}'].join();
      body = "You're up ${inr(net)} · ${name(from.first.from)} pays you ${inr(from.first.amount)}$rest";
    } else if (net < 0) {
      final owed = [for (final t in payments) if (t.from == seat) '${name(t.to)} ${inr(t.amount)}'];
      body = "You're down ${inr(-net)} · pay ${owed.join(', ')}";
    } else {
      body = 'You broke even';
    }
    return Notice(
      to: to,
      groupId: group.id,
      kind: NoticeKind.gameFinished,
      title: game.name,
      body: body,
      amount: net.abs(),
    );
  }

  /// Back to counting: the result comes out of the ledger, to be written
  /// again on finishing. Payments already made stay; they are their own rows,
  /// and the balance simply shows them against the new result.
  void reopenGame(Group group, PokerGame game) {
    _dropResults(group, game);
    game
      ..endedAt = null
      ..gapSplit = 0;
    _commitGroup(group);
  }

  void deleteGame(Group group, PokerGame game) {
    _dropResults(group, game);
    for (final b in group.buyInsFor(game.id)) {
      _tombstone(group, b.id, TombstoneKind.pokerBuyIn);
    }
    for (final c in group.cashOutsFor(game.id)) {
      _tombstone(group, c.id, TombstoneKind.pokerCashOut);
    }
    group.buyIns.removeWhere((b) => b.gameId == game.id);
    group.cashOuts.removeWhere((c) => c.gameId == game.id);
    group.games.removeWhere((g) => g.id == game.id);
    _tombstone(group, game.id, TombstoneKind.pokerGame);
    _commitGroup(group);
  }

  void _dropResults(Group group, PokerGame game) {
    for (final e in group.expensesFor(game.id)) {
      _tombstone(group, e.id, TombstoneKind.expense);
    }
    group.expenses.removeWhere((e) => e.gameId == game.id);
  }

  /// Whoever started it, or anyone who runs the group.
  bool canManageGame(Group group, PokerGame game) => group.youAreAdmin || game.startedBy == group.you?.id;

  void removeExpense(Group group, Expense expense) {
    // A game's result changes by reopening the game, never row by row.
    if (expense.isGameResult) return;
    group.expenses.removeWhere((e) => e.id == expense.id);
    _tombstone(group, expense.id, TombstoneKind.expense);
    _commitGroup(group);
    _tell(_expenseGoneNotice(group, expense));
  }

  void restoreExpense(Group group, Expense expense) {
    if (group.expenses.any((e) => e.id == expense.id)) return;
    group.expenses.add(expense);
    _untombstone(group, expense.id, TombstoneKind.expense);
    // Marked unsent, so the push clears `deleted_at` if the delete already
    // landed. See [restoreGroup].
    group.acked.remove('e:${expense.id}');
    _commitGroup(group);
  }

  // ---------------------------------------------------------------- receipts

  /// Whether you can ask to see the bill in Mull: it is not yours, it has a
  /// share of yours in it, whoever paid is on Mull to answer, and there is no
  /// photo on it or request already out.
  bool canRequestReceipt(Group group, Expense expense) =>
      _couldWantBill(group, expense) && _payerOnMull(group, expense) && expense.receiptRequestedBy == null;

  /// Whether to ask for the bill on WhatsApp instead: whoever paid has no
  /// account, so there is no copy of Mull for a request to reach, and nobody
  /// who could put the photo on the expense but you.
  ///
  /// The button used to ask anyway. The request sat on the expense for good
  /// ("It shows up here once they add it") and nobody was ever told.
  bool canAskOffMull(Group group, Expense expense) =>
      _couldWantBill(group, expense) && group.memberById(expense.payerId) != null && !_payerOnMull(group, expense);

  bool _couldWantBill(Group group, Expense expense) {
    final me = group.you?.id;
    return me != null &&
        !expense.isGameResult &&
        expense.payerId != me &&
        (expense.shares[me] ?? 0) > 0 &&
        expense.receipt == null;
  }

  bool _payerOnMull(Group group, Expense expense) => group.memberById(expense.payerId)?.isLinked ?? false;

  /// Whether a request for this bill is out and someone can still answer it.
  /// One made of a payer not on Mull, by an older version, never can.
  bool receiptAwaited(Group group, Expense expense) =>
      expense.receiptRequested && (expense.payerId == group.you?.id || _payerOnMull(group, expense));

  /// Asks whoever paid to attach the bill. Goes to the payer alone: they are
  /// the one holding it.
  void requestReceipt(Group group, Expense expense) => requestReceipts([(group, expense)]);

  /// The open expenses [seats] paid that you could ask the bill for — what a
  /// payment to them is actually for. [seats] maps a group id to their seat
  /// in it. Expenses already settled are left out: nobody is about to pay for
  /// those.
  List<(Group, Expense)> billsToAskFor(Map<String, String> seats) => [
    for (final entry in seats.entries)
      if (groupById(entry.key) case final group?)
        for (final e in _openExpenses(group))
          if (e.payerId == entry.value && canRequestReceipt(group, e)) (group, e),
  ];

  /// The open expenses [seats] paid whose bill you could ask for on WhatsApp,
  /// because whoever paid is not on Mull. See [canAskOffMull].
  List<(Group, Expense)> billsToAskOffMull(Map<String, String> seats) => [
    for (final entry in seats.entries)
      if (groupById(entry.key) case final group?)
        for (final e in _openExpenses(group))
          if (e.payerId == entry.value && canAskOffMull(group, e)) (group, e),
  ];

  /// Open expenses [seats] paid where you have already asked for the bill and
  /// it has not come yet.
  List<(Group, Expense)> billsAskedFor(Map<String, String> seats) => [
    for (final entry in seats.entries)
      if (groupById(entry.key) case final group?)
        for (final e in _openExpenses(group))
          if (e.payerId == entry.value &&
              receiptAwaited(group, e) &&
              e.receiptRequestedBy == group.you?.id)
            (group, e),
  ];

  /// What to send on WhatsApp to ask [name] for these bills.
  String billAskMessage(String name, List<(Group, Expense)> items) {
    final expenses = [for (final (_, e) in items) e];
    final sum = expenses.fold(0, (s, e) => s + e.amount);
    return expenses.length == 1
        ? 'Hey $name, could you send me the bill for ${expenses.single.description} (${inr(sum)})?'
        : 'Hey $name, could you send me the bills for ${_listed(expenses.map((e) => e.description))} '
            '(${inr(sum)} in all)?';
  }

  Iterable<Expense> _openExpenses(Group group) {
    final settled = settledExpenses(group);
    return group.expenses.where((e) => !settled.contains(e.id));
  }

  /// Asks for several bills at once, with one notice per ledger rather than
  /// one per expense: "Sahil asked for 4 bills" is a request, four buzzes in a
  /// row is nagging. Returns how many were asked for.
  int requestReceipts(List<(Group, Expense)> items) {
    final byGroup = <Group, List<Expense>>{};
    for (final (group, expense) in items) {
      if (canRequestReceipt(group, expense)) byGroup.putIfAbsent(group, () => []).add(expense);
    }
    var asked = 0;
    for (final MapEntry(key: group, value: expenses) in byGroup.entries) {
      final me = group.you!;
      for (final e in expenses) {
        e.receiptRequestedBy = me.id;
      }
      _commitGroup(group);
      asked += expenses.length;
      final where = group.isDirect ? 'with you' : group.title;
      // Grouped by payer, since each notice goes to whoever holds the bill.
      final payers = {for (final e in expenses) e.payerId};
      for (final payer in payers) {
        final theirs = expenses.where((e) => e.payerId == payer).toList();
        final sum = theirs.fold(0, (s, e) => s + e.amount);
        _tell(
          Notice(
            to: _reachable(group, {payer}),
            groupId: group.id,
            kind: NoticeKind.receiptRequested,
            title: theirs.length == 1
                ? '${_theirNameFor(me)} asked for the bill for ${theirs.single.description}'
                : '${_theirNameFor(me)} asked for the bills for ${_listed(theirs.map((e) => e.description))}',
            body: '${inr(sum)} · $where',
            amount: sum,
          ),
        );
      }
    }
    return asked;
  }

  /// "Dinner, Cab and 3 more".
  static String _listed(Iterable<String> names) {
    final list = names.toList();
    if (list.length <= 2) return list.join(' and ');
    if (list.length == 3) return '${list[0]}, ${list[1]} and ${list[2]}';
    return '${list[0]}, ${list[1]} and ${list.length - 2} more';
  }

  /// Puts a photo of the bill on an expense, already uploaded under [key].
  ///
  /// Whoever asked for it is told. Nobody else is: a bill turning up on an
  /// expense changes nobody's money.
  void attachReceipt(Group group, Expense expense, String key) {
    final asked = expense.receiptRequestedBy;
    expense
      ..receipt = key
      ..receiptRequestedBy = null;
    _commitGroup(group);
    if (asked == null || asked == group.you?.id) return;
    _tell(
      Notice(
        to: _reachable(group, {asked}),
        groupId: group.id,
        kind: NoticeKind.receiptAdded,
        title: '${_theirNameFor(group.you ?? group.memberById(expense.payerId)!)} added the bill '
            'for ${expense.description}',
        body: '${inr(expense.amount)} · ${group.isDirect ? 'with you' : group.title}',
        amount: expense.amount,
      ),
    );
  }

  void removeReceipt(Group group, Expense expense) {
    expense.receipt = null;
    _commitGroup(group);
  }

  /// Bills people have asked you for, on expenses you paid.
  List<(Group, Expense)> get receiptRequestsForYou => [
    for (final g in groups)
      if (g.you?.id case final me?)
        for (final e in g.expenses)
          if (e.payerId == me && e.receiptRequested) (g, e),
  ];

  // --------------------------------------------------------------- recurring

  Recurring addRecurring(
    Group group, {
    required String description,
    required int amount,
    required String payerId,
    required Map<String, int> shares,
    SplitMethod method = SplitMethod.equal,
    Frequency frequency = Frequency.monthly,
    required DateTime startsOn,
    DateTime? endsOn,
    bool autoAdd = false,
  }) {
    final schedule = Recurring(
      description: description.trim(),
      amount: amount,
      payerId: payerId,
      shares: Map.of(shares),
      method: method,
      frequency: frequency,
      nextDue: dayOf(startsOn),
      anchorDay: startsOn.day,
      endsOn: endsOn == null ? null : dayOf(endsOn),
      autoAdd: autoAdd,
    );
    group.recurring.add(schedule);
    _commitGroup(group);
    return schedule;
  }

  void updateRecurring(Group group, Recurring schedule) => _commitGroup(group);

  void removeRecurring(Group group, Recurring schedule) {
    group.recurring.removeWhere((r) => r.id == schedule.id);
    _tombstone(group, schedule.id, TombstoneKind.recurring);
    // The expenses it already produced are real money that changed hands, so
    // they stay. They simply stop belonging to a schedule.
    for (final e in group.expenses) {
      if (e.recurringId == schedule.id) e.recurringId = null;
    }
    _commitGroup(group);
  }

  void restoreRecurring(Group group, Recurring schedule) {
    if (group.recurring.any((r) => r.id == schedule.id)) return;
    group.recurring.add(schedule);
    _untombstone(group, schedule.id, TombstoneKind.recurring);
    group.acked.remove('r:${schedule.id}');
    _commitGroup(group);
  }

  void setRecurringPaused(Group group, Recurring schedule, bool paused) {
    schedule.paused = paused;
    // Coming back from a pause should not fire off every period that went by
    // while it was off — the point of pausing was that those did not happen.
    if (!paused && schedule.nextDue.isBefore(dayOf(now()))) {
      schedule.nextDue = dayOf(now());
    }
    _commitGroup(group);
  }

  /// Everything owed right now, across every group, soonest first.
  List<(Group, Recurring)> get dueRecurring {
    final t = now();
    final out = [
      for (final g in groups)
        for (final r in g.recurring)
          if (r.isDue(t)) (g, r),
    ];
    out.sort((a, b) => a.$2.nextDue.compareTo(b.$2.nextDue));
    return out;
  }

  /// What is coming but has not landed yet — the next two weeks.
  List<(Group, Recurring)> get upcomingRecurring {
    final t = now();
    final horizon = dayOf(t).add(const Duration(days: 14));
    final out = [
      for (final g in groups)
        for (final r in g.recurring)
          if (r.isActive && !r.isDue(t) && !r.nextDue.isAfter(horizon)) (g, r),
    ];
    out.sort((a, b) => a.$2.nextDue.compareTo(b.$2.nextDue));
    return out;
  }

  /// Turns a due schedule into a real expense and moves it on.
  ///
  /// [amount] and [shares] are overridable because the whole reason this is a
  /// confirmation rather than a cron job is that the rent went up, or Dev was
  /// away this month. What is confirmed is what gets recorded.
  Expense addDue(
    Group group,
    Recurring schedule, {
    int? amount,
    Map<String, int>? shares,
    String? payerId,
    DateTime? date,
  }) {
    final on = dayOf(date ?? schedule.nextDue);
    // The same id on every phone for the same schedule and day. Every member
    // of a flat sees the rent fall due, and a schedule set to add itself does
    // so on each of their phones at once; with random ids that was the rent
    // charged four times. See [stableId].
    final id = stableId('${schedule.id}|${on.year}-${on.month}-${on.day}');
    final already = group.expenses.where((e) => e.id == id).firstOrNull;
    if (already != null) {
      schedule
        ..lastAddedOn = on
        ..advance(now());
      _commitGroup(group);
      return already;
    }
    final expense = addExpense(
      group,
      id: id,
      description: schedule.description,
      amount: amount ?? schedule.amount,
      payerId: payerId ?? schedule.payerId,
      shares: shares ?? schedule.shares,
      method: schedule.method,
      recurringId: schedule.id,
      date: on,
    );
    // A confirmed change is the new normal — next month should not ask about
    // the old rent again.
    if (amount != null) schedule.amount = amount;
    if (shares != null) schedule.shares = Map.of(shares);
    if (payerId != null) schedule.payerId = payerId;
    schedule
      ..lastAddedOn = on
      ..advance(now());
    _commitGroup(group);
    return expense;
  }

  /// "Not this month." Moves the schedule on without recording anything.
  ///
  /// Only a period that is actually owed can be skipped. Skipping one that is
  /// still to come moved the date a period further every time it was tapped.
  void skipDue(Group group, Recurring schedule) {
    if (!schedule.isDue(now())) return;
    schedule.advance(now());
    _commitGroup(group);
  }

  /// Materialises every schedule that was told to add itself.
  ///
  /// Returns what it created so the app can say so. Silence would be the
  /// failure mode that matters here: an expense nobody was told about is one
  /// nobody checked, and it is moving real money between real people.
  List<(Group, Expense)> runAutoRecurring() {
    final made = <(Group, Expense)>[];
    for (final (group, schedule) in dueRecurring) {
      if (!schedule.autoAdd) continue;
      made.add((group, addDue(group, schedule)));
    }
    return made;
  }

  // -------------------------------------------------------------- settle up

  /// Records a payment — as a fact if there is nobody who could dispute it, as
  /// a claim if there is.
  ///
  /// Confirming is the payee's call, so recording money you *received* settles
  /// it outright. Recording money you *sent* leaves it pending until they say
  /// it landed. The exception is a seat nobody has claimed: a placeholder
  /// cannot confirm anything, so waiting on one would leave the debt hanging
  /// forever with no way to clear it.
  Settlement settleUp(
    Group group, {
    required String fromId,
    required String toId,
    required int amount,
    String? utr,
  }) {
    final me = group.you?.id;
    final payee = group.memberById(toId);
    final needsConfirming = me != toId && (payee?.isLinked ?? false);
    final settlement = Settlement(
      fromId: fromId,
      toId: toId,
      amount: amount,
      utr: utr,
      date: now(),
      status: needsConfirming ? SettlementStatus.pending : SettlementStatus.confirmed,
      confirmedAt: needsConfirming ? null : now(),
    );
    group.settlements.add(settlement);
    _commitGroup(group);
    // Money you were owed, recorded by you: the same moment as confirming it.
    if (toId == me) _goodMoment();
    // Settling is between two people even in a group of eight, so this goes to
    // the other end of the payment and stops there. The group does not need to
    // know, and telling it would turn every transfer into a public notice.
    final other = fromId == me ? toId : fromId;
    final mover = group.memberById(fromId);
    if (mover != null) {
      _tell(
        Notice(
          to: _reachable(group, [other]),
          groupId: group.id,
          kind: NoticeKind.settlementClaimed,
          title: needsConfirming
              ? '${_theirNameFor(mover)} says they sent you ${inr(amount)}'
              : '${_theirNameFor(mover)} settled ${inr(amount)}',
          body: needsConfirming
              ? 'Check it landed, then confirm it in ${group.title}'
              : group.title,
          amount: amount,
        ),
      );
    }
    return settlement;
  }

  /// Everything still waiting on somebody, in either direction.
  ///
  /// A disputed claim counts. It used to fall out of every list the moment it
  /// was disputed — not pending, not confirmed — so the payer was told once,
  /// in a notification they could miss, and then it was as if nothing had
  /// happened. A disagreement about money is the last thing an app should be
  /// quiet about.
  List<(Group, Settlement)> get openClaims => [
    for (final g in groups)
      for (final s in g.settlements)
        if (s.status != SettlementStatus.confirmed) (g, s),
  ];

  /// Claims you made that the other person has not answered, and the ones
  /// they have said never arrived. The half of the loop Mull never showed.
  List<(Group, Settlement)> get claimsAwaitingOthers => [
    for (final (g, s) in openClaims)
      if (s.fromId == g.you?.id) (g, s),
  ];

  // ------------------------------------------------- settling with a person

  /// Each ledger you share with someone, and what it is worth between the two
  /// of you. Positive means they owe you there.
  List<(Group, int)> ledgersWith(Standing standing) {
    final out = <(Group, int)>[];
    for (final group in groups) {
      final me = group.you?.id;
      final seat = standing.seats[group.id];
      if (me == null || seat == null) continue;
      final amount = group.pairBalance(me, seat);
      if (amount != 0) out.add((group, amount));
    }
    // Biggest first, so a payment clears whole ledgers rather than leaving a
    // trail of small remainders behind it.
    out.sort((a, b) => b.$2.abs().compareTo(a.$2.abs()));
    return out;
  }

  /// Whether one payment may be spread across this person's ledgers.
  ///
  /// Not when they were matched across groups by name alone. Showing two
  /// seats both called "Kabir" as one person is a guess worth making on
  /// screen; writing a confirmed offset or a payment between them is not,
  /// because if they are two people it moves money between strangers.
  bool canSettleAcross(Standing standing) => !standing.byNameOnly || ledgersWith(standing).length <= 1;

  /// The ledgers that could cancel against each other, with what is really
  /// open in each: the balance less anything already claimed as paid.
  ///
  /// A pending claim is money somebody says has moved. Netting it off as well
  /// would cancel the same rupees twice the moment the claim is confirmed.
  (List<(Group, int)> owed, List<(Group, int)> owing) _nettable(Standing standing) {
    final owed = <(Group, int)>[];
    final owing = <(Group, int)>[];
    for (final (group, balance) in ledgersWith(standing)) {
      final me = group.you!.id;
      final them = standing.seats[group.id]!;
      if (balance > 0) {
        final open = balance - group.claimedBetween(them, me);
        if (open > 0) owed.add((group, open));
      } else {
        final open = -balance - group.claimedBetween(me, them);
        if (open > 0) owing.add((group, open));
      }
    }
    return (owed, owing);
  }

  /// Whether this person has debts pointing both ways that could cancel.
  bool canNetOff(Standing standing) {
    if (standing.byNameOnly) return false;
    final (owed, owing) = _nettable(standing);
    return owed.isNotEmpty && owing.isNotEmpty;
  }

  /// What would cancel if you netted off — the money neither of you has to
  /// send.
  int netOffAmount(Standing standing) {
    final (owed, owing) = _nettable(standing);
    final up = owed.fold(0, (s, l) => s + l.$2);
    final down = owing.fold(0, (s, l) => s + l.$2);
    return up < down ? up : down;
  }

  /// Cancels equal and opposite debts with one person, across ledgers.
  ///
  /// This is the arithmetic everybody does in their head and no split app was
  /// doing for them. You owe Ananya 2,000 on the trip, she owes you 3,000 on
  /// the flat; nobody sends 5,000 in two directions, they send 1,000 once. The
  /// two 2,000s are written into both ledgers as offsets so each one is
  /// honestly square, and what is left is a single real payment.
  ///
  /// Confirmed on the spot, and it is the one place that is right to do so: no
  /// money is claimed to have moved, and neither person's net position changes
  /// by a rupee. There is nothing for the other side to verify.
  ///
  /// [announce] leaves the offsets unseen on this phone, so the home screen
  /// says it happened. Only [_autoNetOff] wants that; somebody who tapped
  /// "Net off" already knows.
  List<Settlement> netOff(Standing standing, {bool announce = false}) {
    if (!canNetOff(standing)) return const [];
    final (owed, owing) = _nettable(standing);
    final written = <Settlement>[];
    var i = 0;
    var j = 0;
    var credit = owed.isEmpty ? 0 : owed.first.$2;
    var debit = owing.isEmpty ? 0 : owing.first.$2;

    while (i < owed.length && j < owing.length) {
      final amount = credit < debit ? credit : debit;
      if (amount > 0) {
        // In the ledger where they owe you, they have effectively paid you.
        written.add(_writeOffset(owed[i].$1, standing, theyPayYou: true, amount: amount));
        // In the ledger where you owe them, you have effectively paid them.
        written.add(_writeOffset(owing[j].$1, standing, theyPayYou: false, amount: amount));
      }
      credit -= amount;
      debit -= amount;
      if (credit == 0) {
        i++;
        if (i < owed.length) credit = owed[i].$2;
      }
      if (debit == 0) {
        j++;
        if (j < owing.length) debit = owing[j].$2;
      }
    }

    if (!announce) seenOffsets.addAll([for (final w in written) w.id]);

    if (written.isNotEmpty) {
      final total = written.fold(0, (s, w) => s + w.amount) ~/ 2;
      _tell(
        Notice(
          to: [?standing.member.userId],
          groupId: null,
          kind: NoticeKind.nettedOff,
          title: '${_theirNameFor(_anySeatOf(standing) ?? standing.member)} netted off '
              '${inr(total)} with you',
          body: 'Debts pointing both ways cancelled. Nothing moved.',
          amount: total,
        ),
      );
    }
    return written;
  }

  // ------------------------------------------------------ automatic netting

  /// Offsets this phone has already told you about, by settlement id.
  ///
  /// Kept per phone, in mull.json: whether you have seen something is not a
  /// fact about the ledger.
  final Set<String> seenOffsets = {};

  /// Set while netting, so the commits it makes do not start it again.
  bool _netting = false;

  /// Off in tests that build debts both ways on purpose and read them back.
  bool autoNet = true;

  /// Whether this phone is the one that nets off with this person.
  ///
  /// Exactly one of the two may, or both phones would write the same offsets
  /// before either had seen the other's, and the debt would be cancelled
  /// twice — leaving each owing the other the amount that was meant to
  /// disappear. The lower account id writes; the other side gets the offsets
  /// in its next pull. A seat with no account behind it has no phone, so it is
  /// yours to do, and so is everything in a Mull with no backend.
  bool _youNetWith(Standing standing) {
    final theirs = standing.member.userId;
    if (theirs == null) return true;
    // The session's account, not your seat's: a seat made on this phone has no
    // account id on it until the group's first pull, and a phone that could
    // not tell who it was used to net off alongside the other one.
    final mine = accountId?.call() ?? groups.map((g) => g.you?.userId).nonNulls.firstOrNull;
    return mine == null || mine.compareTo(theirs) < 0;
  }

  /// Nets off with everyone it can, without being asked.
  ///
  /// This is the point of Mull. Owing someone ₹500 on the trip while they owe
  /// you ₹500 on the flat is nothing owed, and the home screen already said
  /// so — while both groups still showed a debt and asked you to settle it.
  /// Now the groups agree with the home screen, and the home screen says what
  /// happened (see [unseenNetOffs]) until you have read it.
  void _autoNetOff() {
    if (!autoNet || _netting) return;
    _netting = true;
    try {
      for (final standing in standings) {
        if (_youNetWith(standing) && canNetOff(standing)) netOff(standing, announce: true);
      }
    } finally {
      _netting = false;
    }
  }

  /// Net-offs you have not acknowledged, one per person.
  ///
  /// Only recent ones: a phone signing in fresh pulls every offset ever
  /// written, and a month-old one is history, not news.
  List<NetOffNews> get unseenNetOffs {
    final cutoff = now().subtract(const Duration(days: 14));
    final byPerson = <String, NetOffNews>{};
    for (final group in groups) {
      final me = group.you?.id;
      if (me == null) continue;
      for (final s in group.settlements) {
        if (!s.offset || seenOffsets.contains(s.id) || s.date.isBefore(cutoff)) continue;
        if (s.fromId != me && s.toId != me) continue;
        final other = group.memberById(s.fromId == me ? s.toId : s.fromId);
        if (other == null) continue;
        final key = _personKey(other);
        final held = byPerson[key] ??= NetOffNews(member: other);
        held.ids.add(s.id);
        if (!held.groups.contains(group)) held.groups.add(group);
        // Both halves of the pair carry the same amount; one direction is the
        // figure. Counted the way they paid you, falling back to the other way
        // while only one ledger's half has arrived.
        if (s.toId == me) {
          held.towardsYou += s.amount;
        } else {
          held.fromYou += s.amount;
        }
      }
    }
    return byPerson.values.toList();
  }

  /// Says you have read about a net-off. It stays in both ledgers regardless.
  void acknowledgeNetOff(NetOffNews news) {
    seenOffsets.addAll(news.ids);
    _commit();
  }

  /// Your own seat, for a sentence somebody else reads.
  Member? _anySeatOf(Standing standing) =>
      standing.groups.isEmpty ? null : standing.groups.first.you;

  Settlement _writeOffset(
    Group group,
    Standing standing, {
    required bool theyPayYou,
    required int amount,
  }) {
    final me = group.you!.id;
    final them = standing.seats[group.id]!;
    final settlement = Settlement(
      fromId: theyPayYou ? them : me,
      toId: theyPayYou ? me : them,
      amount: amount,
      status: SettlementStatus.confirmed,
      offset: true,
      date: now(),
      confirmedAt: now(),
    );
    group.settlements.add(settlement);
    _commitGroup(group);
    return settlement;
  }

  /// Records a real payment with one person, spread across the ledgers it
  /// clears.
  ///
  /// Nets off first, so the payment only ever has to cover what is genuinely
  /// left. Then it fills the largest ledger, then the next — which is what
  /// makes a part payment behave: 500 against 1,800 clears nothing outright
  /// and leaves one ledger 1,300 short rather than three ledgers all a bit
  /// short.
  List<Settlement> settleAcross(
    Standing standing, {
    required int amount,
    String? utr,
  }) {
    if (amount <= 0 || !canSettleAcross(standing)) return const [];
    netOff(standing);

    // Re-read: netting off has just moved every ledger.
    final ledgers = ledgersWith(standing);
    final theyOwe = standing.amount > 0;
    var left = amount;
    final written = <Settlement>[];

    for (final (group, balance) in ledgers) {
      if (left <= 0) break;
      // Only ledgers pointing the way the money is going.
      if (theyOwe && balance <= 0) continue;
      if (!theyOwe && balance >= 0) continue;
      final me = group.you!.id;
      final them = standing.seats[group.id]!;
      // What is already claimed here is spoken for. Filling it again is paying
      // one ledger twice while another stays open.
      final open = balance.abs() -
          (theyOwe ? group.claimedBetween(them, me) : group.claimedBetween(me, them));
      if (open <= 0) continue;
      final here = open < left ? open : left;
      written.add(
        settleUp(
          group,
          fromId: theyOwe ? them : me,
          toId: theyOwe ? me : them,
          amount: here,
          utr: utr,
        ),
      );
      left -= here;
    }
    return written;
  }

  /// Money said to have moved with this person, not yet confirmed, in the
  /// direction the debt points. Left out of [Standing.amount] on purpose — a
  /// claim is not a payment — but it is not still owed either.
  int claimedWith(Standing standing) {
    var total = 0;
    for (final group in groups) {
      final me = group.you?.id;
      final them = standing.seats[group.id];
      if (me == null || them == null) continue;
      total += standing.theyOweYou ? group.claimedBetween(them, me) : group.claimedBetween(me, them);
    }
    return total;
  }

  /// Money you were owed has just arrived. The only moment Mull asks for a
  /// rating, and [ReviewAsk] decides whether this is the one.
  void _goodMoment() {
    if (!reviewAsk.goodMoment(now())) return;
    _save();
    onAskForReview?.call();
  }

  bool confirmSettlement(Group group, Settlement claim) {
    final settlement = group.settlements.where((s) => s.id == claim.id).firstOrNull;
    if (groupById(group.id) != group || settlement == null || settlement.syncPrint != claim.syncPrint ||
         settlement.status == SettlementStatus.confirmed) {
      return false;
    }
    // Twice is a double tap, or a card still on screen after it was handled.
    // It used to send the payer the same notification each time.
    settlement
      ..status = SettlementStatus.confirmed
      ..confirmedAt = now();
    _commitGroup(group);
    _goodMoment();
    final payer = group.memberById(settlement.fromId);
    if (payer == null) return true;
    _tell(
      Notice(
        to: _reachable(group, [settlement.fromId]),
        groupId: group.id,
        kind: NoticeKind.settlementConfirmed,
        title: '${_theirNameFor(group.you ?? payer)} confirmed your ${inr(settlement.amount)}',
        body: 'That clears it in ${group.title}',
        amount: settlement.amount,
      ),
    );
    return true;
  }

  /// "It turned up after all." Turns a dispute back into an open claim.
  ///
  /// Disputing was a one-way door: the claim stopped being pending, so it
  /// vanished from every list that could have acted on it, and the only way
  /// back was deleting the record entirely. A payment held up for two days and
  /// then found is an ordinary thing and should not cost anybody their
  /// evidence.
  bool reopenSettlement(Group group, Settlement claim) {
    final settlement = group.settlements.where((s) => s.id == claim.id).firstOrNull;
    if (groupById(group.id) != group || settlement == null || settlement.syncPrint != claim.syncPrint ||
         settlement.status != SettlementStatus.disputed) {
      return false;
    }
    settlement.status = SettlementStatus.pending;
    _commitGroup(group);
    return true;
  }

  /// "I never got that." Keeps the record rather than deleting it, so the
  /// disagreement is visible to everyone instead of turning into a silent
  /// balance change.
  bool disputeSettlement(Group group, Settlement claim) {
    final settlement = group.settlements.where((s) => s.id == claim.id).firstOrNull;
    if (groupById(group.id) != group || settlement == null || settlement.syncPrint != claim.syncPrint ||
         settlement.status == SettlementStatus.disputed || settlement.offset) {
      return false;
    }
    settlement
      ..status = SettlementStatus.disputed
      ..confirmedAt = null;
    _commitGroup(group);
    final payer = group.memberById(settlement.fromId);
    if (payer == null) return true;
    // The one notice the app owes somebody more than any other. A disputed
    // payment that nobody is told about is a balance the payer believes is
    // clear and the payee believes is not, and the two of them find out weeks
    // later in an argument.
    _tell(
      Notice(
        to: _reachable(group, [settlement.fromId]),
        groupId: group.id,
        kind: NoticeKind.settlementDisputed,
        title: '${_theirNameFor(group.you ?? payer)} has not seen your ${inr(settlement.amount)}',
        body: 'It is still open in ${group.title}',
        amount: settlement.amount,
      ),
    );
    return true;
  }

  /// Whether *you* may take a payment off the record.
  ///
  /// Only the two people it is between, and once it is confirmed only the one
  /// who paid — taking it back puts the debt on them and nobody else. The
  /// payee who confirmed by mistake asks the payer; a payee deleting money
  /// they had said arrived is how a debt gets paid twice. A payment from a
  /// seat with nobody behind it is the exception, since nobody else could
  /// correct it. The server holds the same line.
  ///
  /// A net-off is never removed by hand. It is one half of a pair written
  /// into two ledgers, taking one half back reopened a debt the other half
  /// had already cancelled, and Mull writes them on its own anyway.
  bool canRemoveSettlement(Group group, Settlement settlement) {
    final me = group.you?.id;
    if (me == null || settlement.offset) return false;
    if (settlement.fromId == me) return true;
    if (settlement.toId != me) return false;
    return !settlement.clearsDebt || !(group.memberById(settlement.fromId)?.isLinked ?? false);
  }

  /// Why the app will not remove it, in the words it should say.
  String? whySettlementStays(Group group, Settlement settlement) {
    if (canRemoveSettlement(group, settlement)) return null;
    final me = group.you?.id;
    if (settlement.offset) {
      return 'Mull nets debts off on its own, in both ledgers at once, so one '
          'side of it cannot be taken back.';
    }
    if (settlement.toId == me) {
      final payer = group.memberById(settlement.fromId);
      final name = payer == null ? 'whoever paid' : shortName(payer);
      return 'You confirmed this, so only $name can take it off the record. '
          'If it never arrived, ask them to.';
    }
    return 'This payment is between two other people. Only they can take it '
        'off the record.';
  }

  bool removeSettlement(Group group, Settlement settlement) {
    if (!canRemoveSettlement(group, settlement)) return false;
    group.settlements.removeWhere((s) => s.id == settlement.id);
    _tombstone(group, settlement.id, TombstoneKind.settlement);
    _commitGroup(group);
    // Removing a confirmed payment puts a debt back. The other end of it finds
    // out now rather than from a balance that moved overnight.
    final you = group.you;
    if (you == null) return true;
    final other = settlement.fromId == you.id ? settlement.toId : settlement.fromId;
    _tell(
      Notice(
        to: _reachable(group, [other]),
        groupId: group.id,
        kind: NoticeKind.settlementRemoved,
        title: '${_theirNameFor(you)} removed a ${inr(settlement.amount)} payment',
        body: settlement.clearsDebt
            ? 'That debt is open again in ${group.title}'
            : group.title,
        amount: settlement.amount,
      ),
    );
    return true;
  }

  void restoreSettlement(Group group, Settlement settlement) {
    if (group.settlements.any((s) => s.id == settlement.id)) return;
    group.settlements.add(settlement);
    _untombstone(group, settlement.id, TombstoneKind.settlement);
    group.acked.remove('s:${settlement.id}');
    _commitGroup(group);
  }

  /// Every claim across every group that is waiting on you.
  List<(Group, Settlement)> get confirmationsForYou => [
    for (final g in groups)
      for (final s in g.awaitingYourConfirmation) (g, s),
  ];

  // --------------------------------------------------------------- reminders

  /// How the same person is recognised across ledgers.
  ///
  /// Unlinked seats remain separate until there is a shared identity.
  String _personKey(Member m) {
    final email = m.email?.trim().toLowerCase();
    if (m.userId != null) return 'user:${m.userId}';
    if (email != null && email.isNotEmpty) return 'email:$email';
    return 'seat:${m.id}';
  }

  /// Where you stand with every person you share a ledger with, netted.
  ///
  /// This is the number the app should have been showing all along. Owing
  /// Ananya 2,000 on the Goa trip while she owes you 3,000 on the flat is one
  /// fact — she owes you 1,000 — and Mull used to report it as two, then chase
  /// her for the larger half.
  ///
  /// Netted on [Group.pairBalance] rather than on the simplified transfers,
  /// because "what do I owe Ananya" has to mean Ananya. Simplification is an
  /// answer to a different question and belongs to the group screen that asks
  /// it.
  List<Standing> get standings {
    final byPerson = <String, Standing>{};
    for (final group in groups) {
      final me = group.you?.id;
      if (me == null) continue;
      for (final other in group.members) {
        if (other.isYou) continue;
        final amount = group.pairBalance(me, other.id);
        // Taken out of the group with nothing left open. Somebody they still
        // split with elsewhere is still listed, from that ledger.
        if (other.removed && amount == 0) continue;
        final key = _personKey(other);
        final held = byPerson[key];
        // Somebody square in this ledger is still somebody you split with, so
        // they keep their seat in the list — but a ledger that contributes
        // nothing is not one worth naming under their name.
        byPerson[key] = Standing(
          member: held?.member ?? other,
          amount: (held?.amount ?? 0) + amount,
          groups: [...?held?.groups, if (amount != 0) group],
          seats: {...?held?.seats, group.id: other.id},
          // The same person holds a separate seat in every group, and each
          // seat carries its own record of being chased. Netting the debt but
          // not the reminders would hand you a fresh allowance per group,
          // which is the same three messages this is meant to prevent.
          //
          // The longest history wins rather than the union of them. Every
          // nudge stamps *all* of that person's seats at the same instant, so
          // the fullest list is the true one — and merging them would depend
          // on two DateTimes written in the same breath comparing equal,
          // which is a coincidence to rely on rather than a rule.
          nudges: _longer(held?.nudges, other.nudges),
          byNameOnly: (held?.byNameOnly ?? true) && other.userId == null &&
              (other.email?.trim().isEmpty ?? true),
        );
      }
    }
    return byPerson.values.toList()
      ..sort((a, b) {
        // You owe, then you are owed, then square — the same order the ledger
        // list uses, so the two halves of the home screen read the same way.
        int rank(Standing s) => switch (s.amount) { < 0 => 0, > 0 => 1, _ => 2 };
        final byDirection = rank(a).compareTo(rank(b));
        if (byDirection != 0) return byDirection;
        final byAmount = b.magnitude.compareTo(a.magnitude);
        if (byAmount != 0) return byAmount;
        return a.member.name.toLowerCase().compareTo(b.member.name.toLowerCase());
      });
  }

  /// Everyone who owes you on balance, biggest first.
  List<Standing> get owedToYou => [
    for (final s in standings)
      if (s.theyOweYou) s,
  ];

  /// Everyone you owe on balance, biggest first. The half of the ledger Mull
  /// never used to show.
  List<Standing> get youOweThem => [
    for (final s in standings)
      if (s.youOwe) s,
  ];

  /// Where you stand with one person, or null if you share no ledger.
  Standing? standingWith(Member member) {
    final key = _personKey(member);
    return standings.where((s) => _personKey(s.member) == key).firstOrNull;
  }

  static List<DateTime> _longer(List<DateTime>? a, List<DateTime> b) =>
      (a?.length ?? 0) >= b.length ? [...?a] : [...b];

  /// How many more times you may chase this person today.
  int nudgesLeft(Standing standing) {
    final cutoff = now().subtract(kNudgeWindow);
    final spent = standing.nudges.where((n) => n.isAfter(cutoff)).length;
    return (kNudgesPerDay - spent).clamp(0, kNudgesPerDay);
  }

  bool canNudge(Standing standing) => standing.theyOweYou && nudgesLeft(standing) > 0;

  /// The message a nudge carries. Short, and it ends with the way to pay.
  ///
  /// Still written as plain sentences rather than as a screenful of fields.
  /// It arrives inside Mull now, but it is the same words either way, and
  /// someone reading "Ananya · ₹500 · Goa" on a lock screen should not have to
  /// open anything to know what is being asked.
  ///
  /// The amount is the netted one, so it can never ask for money you are
  /// holding half of yourself.
  /// The line a WhatsApp message to someone off Mull ends with. Every one of
  /// those messages already says "split on Mull"; this makes the name a link.
  static const offMullLine = 'I keep our splits on Mull: ${MullLinks.fromReminder}';

  /// [message], for someone with no Mull account to read it in.
  String forOffMull(String message) => '$message\n\n$offMullLine';

  String nudgeMessage(Standing standing) {
    final where = standing.groups.length == 1
        ? ' for ${standing.groups.first.title}'
        : ' across ${standing.groups.length} ledgers';
    final upi = profile.upiId;
    return [
      'Hey ${shortName(standing.member)}, ${inr(standing.amount)}$where when you get a chance.',
      if (upi != null) 'My UPI is $upi.',
      'No rush.',
    ].join(' ');
  }

  void markNudged(Standing standing) {
    final at = now();
    final cutoff = at.subtract(kNudgeWindow);
    for (final group in groups) {
      // Their seat in this group, by id rather than by name: the same person
      // is a different seat in every ledger, and matching on what they are
      // called breaks the moment somebody is renamed.
      final seatId = standing.seats[group.id];
      final seat = seatId == null ? null : group.memberById(seatId);
      if (seat == null) continue;
      seat.nudges
        // Anything older than the window can never affect the count again, and
        // keeping it would grow this list forever in a file the app rewrites
        // on every edit.
        ..removeWhere((n) => !n.isAfter(cutoff))
        ..add(at);
    }
    standing.nudges.add(at);
    _commit();
  }

  /// Brings the local count up to what the server just told us it is.
  ///
  /// The two can drift honestly: the allowance is per account, and a reminder
  /// sent from another phone never touched this one's copy. When the server
  /// says the allowance is gone, it is gone — arguing with it only means the
  /// button stays lit over a call that will keep being refused.
  void spendNudges(Standing standing) {
    var guard = 0;
    while (nudgesLeft(standing) > 0 && guard++ <= kNudgesPerDay) {
      markNudged(standing);
    }
  }

  // ---------------------------------------------------------------- readouts

  /// The expenses a later settlement has already cleared.
  ///
  /// There is no "paid" flag on an expense, and there should not be: an expense
  /// is a fact about a bill, not a debt. But there *is* an honest reading of
  /// "settled" available for free. Replay the ledger oldest first, and every
  /// time every balance in the group passes through zero, everything up to
  /// that moment has been paid for. Those rows stay in the ledger and stop
  /// asking for attention.
  Set<String> settledExpenses(Group group) {
    // By day, then by the moment it was written down. An expense only carries
    // a day once it has been through the server, so comparing it to a payment's
    // exact time put everything added on a day before every payment that day.
    final events = <(DateTime, DateTime, Object)>[
      for (final e in group.expenses) (dayOf(e.date), e.createdAt, e),
      for (final s in group.settlements)
        if (s.clearsDebt) (dayOf(s.date.toLocal()), s.date, s),
    ]..sort((a, b) {
        final byDay = a.$1.compareTo(b.$1);
        return byDay != 0 ? byDay : a.$2.compareTo(b.$2);
      });

    final net = <String, int>{};
    final seen = <String>[];
    final settled = <String>{};

    for (final (_, _, event) in events) {
      if (event is Expense) {
        net.update(event.payerId, (v) => v + event.amount, ifAbsent: () => event.amount);
        event.shares.forEach(
          (id, share) => net.update(id, (v) => v - share, ifAbsent: () => -share),
        );
        seen.add(event.id);
      } else if (event is Settlement) {
        net.update(event.fromId, (v) => v + event.amount, ifAbsent: () => event.amount);
        net.update(event.toId, (v) => v - event.amount, ifAbsent: () => -event.amount);
      }
      // Square, and something has happened since the last time it was square.
      if (seen.isNotEmpty && net.values.every((v) => v == 0)) {
        settled.addAll(seen);
        seen.clear();
      }
    }
    return settled;
  }

  /// Everything that happened in the group, newest first.
  List<Object> activity(Group group) =>
      [...group.expenses, ...group.settlements]..sort((a, b) => newestFirst(ledgerMoment(a), ledgerMoment(b)));

  /// Your position across everything at once — the number on the home screen.
  ///
  /// Negative means you owe. Pending claims deliberately do not move it: until
  /// the person owed says the money landed, it has not.
  int get netAcrossAll => groups.fold(0, (s, g) => s + g.yourBalance);

  /// Split out, because "₹3,850 all in" hides the fact that you are owed
  /// ₹12,000 by one person and owe ₹15,850 to another.
  ///
  /// Counted per person rather than per group, so the two halves agree with
  /// the names underneath them. Summing groups would report owing Ananya on
  /// the trip *and* being owed by her on the flat, when netted she is one
  /// number in one direction — and the person reading it cannot reconcile a
  /// total that counts somebody twice.
  int get totalYouOwe => youOweIn(standings);
  int get totalOwedToYou => owedToYouIn(standings);

  /// The same two totals from [standings] a screen already has in hand.
  /// Working out every person's balance is the expensive part, and the home
  /// screen used to do it once per number it showed.
  static int youOweIn(Iterable<Standing> people) => people.fold(0, (s, p) => s + (p.youOwe ? p.magnitude : 0));
  static int owedToYouIn(Iterable<Standing> people) => people.fold(0, (s, p) => s + (p.theyOweYou ? p.amount : 0));

  bool get isAllSquare => groups.every((g) => g.yourBalance == 0);

  String displayName(Member m) => m.isYou ? 'You' : m.name;

  String shortName(Member m) => m.isYou ? 'You' : m.name.split(' ').first;

  /// The group's state as a message you can paste into WhatsApp.
  ///
  /// Plain text on purpose: the people who need to read it may not have Mull,
  /// and an unreadable summary is the same as no summary.
  String groupSummary(Group group) {
    final lines = <String>['${group.title} · split on Mull', ''];
    // Who owes whom as it actually arose, pair by pair. The simplified version
    // told people to pay somebody they never split anything with.
    final pairs = <(Member, Member, int)>[];
    final members = group.members;
    for (var i = 0; i < members.length; i++) {
      for (var j = i + 1; j < members.length; j++) {
        final owedToI = group.pairBalance(members[i].id, members[j].id);
        if (owedToI > 0) pairs.add((members[j], members[i], owedToI));
        if (owedToI < 0) pairs.add((members[i], members[j], -owedToI));
      }
    }
    if (pairs.isEmpty) {
      lines.add('All settled up.');
    } else {
      for (final (from, to, amount) in pairs) {
        lines.add('${shortName(from)} → ${shortName(to)}: ${inr(amount)}');
      }
      final upi = group.you?.upiId ?? profile.upiId;
      if (upi != null && pairs.any((p) => p.$2.isYou)) {
        lines
          ..add('')
          ..add('Pay me at $upi');
      }
    }
    lines
      ..add('')
      ..add('Total spent: ${inr(group.total)}')
      ..add('')
      ..add('See it on Mull: ${MullLinks.fromReminder}');
    return lines.join('\n');
  }

  // ------------------------------------------------------------------ admin

  Future<void> resetAll() async {
    profile = Profile(theme: profile.theme);
    groups.clear();
    pendingGroupDeletes.clear();
    seenOffsets.clear();
    _inviteCode = null;
    _inviteExpires = null;
    _commit();
    await flush();
  }

  /// Signing out. Everything that belonged to the account goes, including
  /// groups the server never saw and the profile — the next person to sign in
  /// on this phone would otherwise inherit your name, and your UPI ID would go
  /// out in *their* reminders. Only the theme is the phone's own.
  Future<void> forgetAccount() async {
    await resetAll();
    final dir = _file?.parent;
    if (dir == null) return;
    await for (final item in dir.list(followLinks: false)) {
      final name = item.uri.pathSegments.where((part) => part.isNotEmpty).last;
      if ((item is Directory && name == 'receipts') ||
          (item is File && (name == 'mull.pre-migration.json' ||
              RegExp(r'^mull\.corrupt\.[0-9]+\.json$').hasMatch(name)))) {
        await item.delete(recursive: item is Directory);
      }
    }
  }

  /// Mirrors the design mockups. Handy for demos, screenshots and the tour.
  ///
  /// Deliberately not three tidy groups of equal shape. Between them they
  /// cover every state a screen has to draw: a claim waiting on you, a
  /// schedule about to come round, a seat belonging to somebody who is not on
  /// Mull, expenses that a later settlement already cleared, and a ledger that
  /// is square and still worth keeping.
  void loadSample() {
    groups.clear();
    profile
      ..name = profile.name.isEmpty ? 'Bharat' : profile.name
      ..onboarded = true
      // A demo is seeing all of it for the first time.
      ..whatsNewSeen = kWhatsNewVersion
      ..upiId ??= 'bharat@okhdfcbank';

    final today = dayOf(now());
    DateTime ago(int days) => today.subtract(Duration(days: days));

    // One account id per person, reused wherever they turn up.
    //
    // These used to be a fresh `newId()` in every group, which made the sample
    // three different Sahils as far as the app was concerned: he showed up
    // three times on the home screen, owing in one row and owed in another,
    // which is the exact thing person-level netting exists to stop. Demo data
    // that cannot exercise the feature is demo data that hides it.
    final accounts = <String, String>{};
    String account(String name) => accounts.putIfAbsent(name, newId);

    // ---- Goa trip: four people, one of them not on Mull, and a claim.
    //
    // The numbers are worked so the group lands exactly where the mockups put
    // it: you ₹2,400 up, Sahil owing ₹800 and Kabir ₹1,600, which is the two
    // payments the settle-up screen offers.
    final goa = Group(name: 'Goa trip', icon: 'beach');
    final you = Member(name: profile.name, isYou: true, upiId: profile.upiId, role: MemberRole.admin);
    final sahil = Member(name: 'Sahil Mehra', upiId: 'sahil@okaxis', userId: account('Sahil Mehra'));
    final ananya = Member(name: 'Ananya Rao', upiId: 'ananya@ybl', userId: account('Ananya Rao'));
    // No userId and no VPA: a placeholder seat, settled in person.
    final kabir = Member(name: 'Kabir');
    goa.members.addAll([you, sahil, ananya, kabir]);
    final goaIds = goa.members.map((m) => m.id).toList();

    // The villa deposit and the three payments that cleared it. Everything up
    // to here is history, and the ledger dims it.
    final deposit = Expense(
      description: 'Deposit for the villa',
      amount: 5300,
      payerId: you.id,
      shares: splitEqually(5300, goaIds),
      date: ago(50),
    );
    goa.expenses.add(deposit);
    for (final payer in [sahil, ananya, kabir]) {
      goa.settlements.add(
        Settlement(
          fromId: payer.id,
          toId: you.id,
          amount: deposit.shares[payer.id]!,
          status: SettlementStatus.confirmed,
          date: ago(48),
          confirmedAt: ago(48),
        ),
      );
    }

    goa.expenses.addAll([
      Expense(
        description: 'Flights',
        amount: 24000,
        payerId: ananya.id,
        shares: splitEqually(24000, goaIds),
        date: ago(7),
      ),
      Expense(
        description: 'Beach shack lunch',
        amount: 1800,
        payerId: sahil.id,
        // Kabir sat this one out, which is why the ledger says three ways.
        shares: splitEqually(1800, [you.id, sahil.id, ananya.id]),
        date: ago(7),
      ),
      Expense(
        description: 'Scooter rentals',
        amount: 4800,
        payerId: ananya.id,
        method: SplitMethod.exact,
        shares: {you.id: 1200, sahil.id: 1200, ananya.id: 1200, kabir.id: 1200},
        date: ago(5),
      ),
      Expense(
        description: 'Dinner at Gunpowder',
        amount: 3200,
        payerId: you.id,
        shares: splitEqually(3200, goaIds),
        date: ago(3),
      ),
    ]);

    // Ananya fronted the flights, so most of the trip has already been paid
    // back to her.
    for (final (payer, amount) in [(you, 7800), (sahil, 6000), (kabir, 6400)]) {
      goa.settlements.add(
        Settlement(
          fromId: payer.id,
          toId: ananya.id,
          amount: amount,
          status: SettlementStatus.confirmed,
          date: ago(4),
          confirmedAt: ago(4),
        ),
      );
    }

    // Sahil says he has sent what is left of his share. Nothing moves until
    // you say it landed.
    goa.settlements.add(
      Settlement(
        fromId: sahil.id,
        toId: you.id,
        amount: 800,
        utr: '429117338201',
        date: ago(1),
      ),
    );

    // ---- Flat: the standing costs, one of them nearly due.
    final flat = Group(name: 'Flat', icon: 'home');
    final youFlat = Member(name: profile.name, isYou: true, upiId: profile.upiId, role: MemberRole.admin);
    final bhavya = Member(name: 'Bhavya Nair', upiId: 'bhavya@okicici', userId: account('Bhavya Nair'));
    final sahilFlat = Member(name: 'Sahil Mehra', upiId: 'sahil@okaxis', userId: account('Sahil Mehra'));
    final dev = Member(name: 'Dev Rao', upiId: 'dev@ybl', userId: account('Dev Rao'));
    flat.members.addAll([youFlat, bhavya, sahilFlat, dev]);
    final flatIds = flat.members.map((m) => m.id).toList();

    final maintenance = Recurring(
      description: 'Flat maintenance',
      amount: 4200,
      payerId: bhavya.id,
      shares: splitEqually(4200, flatIds),
      frequency: Frequency.monthly,
      nextDue: today.add(const Duration(days: 6)),
      lastAddedOn: ago(24),
    );
    final houseHelp = Recurring(
      description: 'House help',
      amount: 3000,
      payerId: youFlat.id,
      shares: splitEqually(3000, flatIds),
      frequency: Frequency.monthly,
      // Due today, so the home screen has something to open.
      nextDue: today,
      lastAddedOn: ago(30),
    );
    flat.recurring.addAll([maintenance, houseHelp]);

    flat.expenses.addAll([
      Expense(
        description: 'Flat maintenance',
        amount: 4200,
        payerId: bhavya.id,
        shares: splitEqually(4200, flatIds),
        recurringId: maintenance.id,
        date: ago(24),
      ),
      Expense(
        description: 'House help',
        amount: 3000,
        payerId: youFlat.id,
        shares: splitEqually(3000, flatIds),
        recurringId: houseHelp.id,
        date: ago(30),
      ),
      Expense(
        description: 'Electricity',
        amount: 5800,
        payerId: dev.id,
        shares: splitEqually(5800, flatIds),
        date: ago(12),
      ),
      Expense(
        description: 'Rent',
        amount: 24000,
        payerId: sahilFlat.id,
        shares: splitEqually(24000, flatIds),
        date: ago(18),
      ),
    ]);

    // ---- Sunday football: square, and still worth keeping.
    final football = Group(name: 'Sunday football', icon: 'football');
    final youBall = Member(name: profile.name, isYou: true, upiId: profile.upiId, role: MemberRole.admin);
    final sahilBall = Member(name: 'Sahil Mehra', upiId: 'sahil@okaxis', userId: account('Sahil Mehra'));
    final devBall = Member(name: 'Dev Rao', upiId: 'dev@ybl', userId: account('Dev Rao'));
    football.members.addAll([youBall, sahilBall, devBall]);
    final ballIds = football.members.map((m) => m.id).toList();
    football.expenses.add(
      Expense(
        description: 'Turf',
        amount: 2400,
        payerId: youBall.id,
        shares: splitEqually(2400, ballIds),
        date: ago(6),
      ),
    );
    for (final payer in [sahilBall, devBall]) {
      football.settlements.add(
        Settlement(
          fromId: payer.id,
          toId: youBall.id,
          amount: 800,
          status: SettlementStatus.confirmed,
          date: ago(5),
          confirmedAt: ago(5),
        ),
      );
    }

    // ---- And one person, with no group around it.
    final ritu = directWith(name: 'Ritu Nair', userId: account('Ritu Nair'), upiId: 'ritu@okicici');
    final youRitu = ritu.you!;
    final herSeat = ritu.counterpart!;
    final cab = Expense(
      description: 'Cab to the airport',
      amount: 900,
      payerId: youRitu.id,
      shares: splitEqually(900, [youRitu.id, herSeat.id]),
      date: ago(11),
    );
    ritu.expenses.add(cab);
    ritu.settlements.add(
      Settlement(
        fromId: herSeat.id,
        toId: youRitu.id,
        amount: 450,
        status: SettlementStatus.confirmed,
        date: ago(10),
        confirmedAt: ago(10),
      ),
    );

    groups.insertAll(0, [football, goa, flat]);
    _commit();
  }
}

/// Something worth telling specific people about.
///
/// Composed here, where the context is — which group, who did it, what it was
/// for — rather than assembled from parts on the way in. The sentence travels
/// with the notice, so a phone running an older build can still show one about
/// a thing it has no template for.
enum NoticeKind {
  expenseAdded,
  expenseChanged,
  expenseRemoved,
  settlementClaimed,
  settlementConfirmed,
  settlementDisputed,
  settlementRemoved,
  nettedOff,
  reminder,
  addedToGroup,
  receiptRequested,
  receiptAdded,

  /// A poker game finished: your result, and who you pay or who pays you.
  gameFinished,
  /// Someone added you with your link. Written by the server.
  friendAdded,

  /// From Mull itself, on a timer: rent due, money owed in a quiet group, a
  /// group nobody has joined. Written by the server (run_nudges), never sent
  /// from a phone.
  nudge,
}

extension NoticeKindWire on NoticeKind {
  /// The enum label Postgres uses. Snake case there, camel here.
  String get wire => switch (this) {
    NoticeKind.expenseAdded => 'expense_added',
    NoticeKind.expenseChanged => 'expense_changed',
    NoticeKind.expenseRemoved => 'expense_removed',
    NoticeKind.settlementClaimed => 'settlement_claimed',
    NoticeKind.settlementConfirmed => 'settlement_confirmed',
    NoticeKind.settlementDisputed => 'settlement_disputed',
    NoticeKind.settlementRemoved => 'settlement_removed',
    NoticeKind.nettedOff => 'netted_off',
    NoticeKind.reminder => 'reminder',
    NoticeKind.addedToGroup => 'added_to_group',
    NoticeKind.receiptRequested => 'receipt_requested',
    NoticeKind.receiptAdded => 'receipt_added',
    NoticeKind.nudge => 'nudge',
    NoticeKind.gameFinished => 'game_finished',
    NoticeKind.friendAdded => 'friend_added',
  };

  static NoticeKind read(String? value) => switch (value) {
    'expense_added' => NoticeKind.expenseAdded,
    'expense_changed' => NoticeKind.expenseChanged,
    'expense_removed' => NoticeKind.expenseRemoved,
    'settlement_claimed' => NoticeKind.settlementClaimed,
    'settlement_confirmed' => NoticeKind.settlementConfirmed,
    'settlement_disputed' => NoticeKind.settlementDisputed,
    'settlement_removed' => NoticeKind.settlementRemoved,
    'netted_off' => NoticeKind.nettedOff,
    'reminder' => NoticeKind.reminder,
    'receipt_requested' => NoticeKind.receiptRequested,
    'receipt_added' => NoticeKind.receiptAdded,
    'nudge' => NoticeKind.nudge,
    'game_finished' => NoticeKind.gameFinished,
    'friend_added' => NoticeKind.friendAdded,
    _ => NoticeKind.addedToGroup,
  };
}

class Notice {
  const Notice({
    required this.to,
    required this.kind,
    required this.title,
    this.body = '',
    this.groupId,
    this.amount,
  });

  /// Account ids, not member ids. A placeholder seat has nobody behind it and
  /// is simply not on this list.
  final List<String> to;

  final NoticeKind kind;
  final String title;
  final String body;
  final String? groupId;
  final int? amount;
}

/// A net-off with one person that you have not been told about yet.
class NetOffNews {
  NetOffNews({required this.member});

  /// One of their seats, for a name.
  final Member member;

  /// The offset settlements, so acknowledging marks exactly these.
  final List<String> ids = [];

  final List<Group> groups = [];
  int towardsYou = 0;
  int fromYou = 0;

  /// What cancelled. Each ledger's half says the same thing from opposite
  /// ends; the larger covers the moment only one half has synced.
  int get amount => towardsYou > fromYou ? towardsYou : fromYou;
}

/// One person and everything they owe you, netted across every ledger.
/// Where you stand with one person, across every ledger you share.
///
/// Signed, and that is the whole point. Mull used to have an `Owing`, which
/// could only ever describe money coming towards you — so the half of the app
/// that mattered when you were the one who owed simply had no object to be
/// built out of, and was never built.
class Standing {
  Standing({
    required this.member,
    required this.amount,
    required this.groups,
    required this.seats,
    List<DateTime>? nudges,
    this.byNameOnly = false,
  }) : nudges = nudges ?? [];

  /// Matched across ledgers by name alone — no account, no email. A guess,
  /// and fine for showing; see [MullStore.canSettleAcross] for what it is not
  /// fine for.
  final bool byNameOnly;

  /// One of their seats, for a name and a UPI ID. Which one is arbitrary —
  /// they are the same person, which is the premise of this class.
  final Member member;

  /// Positive means they owe you; negative means you owe them.
  final int amount;

  /// The ledgers that actually contribute something. A group you are square
  /// in is not part of the story.
  final List<Group> groups;

  /// Their member id in each group, so a nudge can stamp every seat without
  /// matching on a name that might have been changed.
  final Map<String, String> seats;

  /// Every time you have chased them, across all of those ledgers.
  final List<DateTime> nudges;

  bool get theyOweYou => amount > 0;
  bool get youOwe => amount < 0;
  bool get isSquare => amount == 0;

  /// The amount with no sign on it, for a screen that says the direction in
  /// words instead.
  int get magnitude => amount.abs();

  DateTime? get lastNudgedAt => nudges.isEmpty ? null : nudges.last;
}

/// Makes the store reachable from any widget and rebuilds dependents on change.
class StoreScope extends InheritedNotifier<MullStore> {
  const StoreScope({super.key, required MullStore store, required super.child}) : super(notifier: store);

  static MullStore of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<StoreScope>()!.notifier!;

  /// Access without subscribing to rebuilds (for callbacks).
  static MullStore read(BuildContext context) => context.getInheritedWidgetOfExactType<StoreScope>()!.notifier!;
}

extension StoreContext on BuildContext {
  MullStore get store => StoreScope.of(this);
  MullStore get readStore => StoreScope.read(this);
}
