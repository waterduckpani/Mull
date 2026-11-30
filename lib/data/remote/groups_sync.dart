/// Keeping the shared ledger in step with Supabase.
///
/// Local edits apply immediately and are pushed afterwards, so the app never
/// waits on a network call to feel responsive. What goes up is only what
/// changed — each group keeps a print of every row as the server last had it
/// ([Group.acked]) — and what comes down is folded in around anything that has
/// not gone up yet ([MullStore.replaceGroups]). Last write wins per row: enough
/// for flatmates adding expenses minutes apart, and honestly not enough for two
/// people editing the same expense in the same second.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../models.dart';
import '../poker.dart';
import '../store.dart';
import 'auth_service.dart';
import 'backend.dart';
import 'error_reporter.dart';
import 'live_channel.dart';
import 'receipts.dart';

class GroupsSync {
  GroupsSync(this._store, {required this.owner});

  final String? owner;
  bool _disposed = false;
  SupabaseClient get _client {
    if (!_live) throw StateError('The ledger session changed');
    return Backend.client;
  }

  final MullStore _store;
  Timer? _debounce;
  Timer? _poll;

  /// How often to ask anyway.
  ///
  /// Realtime carries a change in well under a second when it is working, and
  /// it is not always working — a websocket through a phone's radio drops,
  /// reconnects, and says nothing about the events in between. So there is a
  /// poll under it: often while the socket is down, rarely while it is up.
  ///
  /// Every pull fetches every group this account can see, whole. At twenty
  /// seconds regardless, a year of flat expenses was being downloaded three
  /// times a minute for as long as the app was open.
  static const _pollWhileDown = Duration(seconds: 20);
  static const _pollWhileLive = Duration(minutes: 2);

  bool get _live => !_disposed && owner != null && owner == Backend.user?.id;

  // -------------------------------------------------------------- probes

  /// Whether the project has had the 2026-09-19/20 migrations applied —
  /// schedules, one-to-one ledgers, expense notes, group icons and who
  /// administers a group. One flag, because they went up together.
  ///
  /// Probed rather than assumed, because an upsert naming a column that does
  /// not exist fails the *whole* batch. A phone that has updated ahead of the
  /// database would otherwise stop syncing groups entirely.
  ///
  /// Null means "could not tell". The probe used to cache `false` for any
  /// error at all, so opening the app once with no signal decided for the
  /// rest of the session that the database had none of these columns: roles,
  /// icons and schedules stopped syncing, and offsets went up as ordinary
  /// payments. Only an answer from Postgres about the schema is cached now.
  bool? _extended;

  Future<bool?> _hasExtendedSchema() async =>
      _extended ??= await _probe(() => _client.from('recurring_expenses').select('id').limit(1));

  /// Whether the 2026-09-20 settlement migration is in — soft-deleted
  /// settlements and the offset flag. Its own probe, because it went up later.
  bool? _settlementsExtended;

  Future<bool?> _hasSettlementExtras() async =>
      _settlementsExtended ??= await _probe(() => _client.from('settlements').select('is_offset').limit(1));

  /// Whether the 2026-09-27 receipts migration is in: a bill photo on an
  /// expense, and who asked to see it. Left out of every select and upsert
  /// until it is, for the same reason as the others.
  bool? _receipts;

  Future<bool?> _hasReceipts() async =>
      _receipts ??= await _probe(() => _client.from('expenses').select('receipt_path').limit(1));

  /// Whether the 2026-09-29 migration is in: the day of the month a schedule
  /// belongs on, kept apart from the date it is next due.
  bool? _anchor;

  Future<bool?> _hasAnchor() async =>
      _anchor ??= await _probe(() => _client.from('recurring_expenses').select('anchor_day').limit(1));

  /// Whether the 2026-10-26 migration is in: a settled seat taken out of a
  /// group, which stays for its history and is marked removed.
  bool? _removal;

  Future<bool?> _hasRemoval() async =>
      _removal ??= await _probe(() => _client.from('members').select('removed_at').limit(1));

  /// Whether the 2026-11-30 poker migration is in: poker settings on a group,
  /// its games, buy-ins and counts, and the game a result expense came from.
  bool? _poker;

  Future<bool?> _hasPoker() async =>
      _poker == true ? true : _poker = await _probe(() => _client.from('poker_games').select('id').limit(1));

  /// Whether the 2026-11-30 loans migration is in: chips a friend lent, as a
  /// buy-in with a lender. A loan is never sent to a server without it, or it
  /// would land as a plain buy-in and count as money in.
  bool? _loans;

  Future<bool?> _hasLoans() async =>
      _loans == true ? true : _loans = await _probe(() => _client.from('poker_buyins').select('lender_member_id').limit(1));

  /// True if the query works, false if Postgres says the table or column does
  /// not exist, and null for anything else — no signal, an expired token —
  /// which says nothing about the schema and must not be remembered.
  static Future<bool?> _probe(Future<Object?> Function() query) async {
    try {
      await query();
      return true;
    } on PostgrestException catch (e) {
      const missing = {'42P01', '42703', 'PGRST200', 'PGRST204', 'PGRST205'};
      if (missing.contains(e.code)) {
        debugPrint('mull: this project is missing a migration (${e.message}), run `supabase db push`.');
        return false;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------- setup

  /// Points the store's group mutations at this sync.
  void attachTo(MullStore store) {
    store
      ..onGroupChanged = ((group) async {
        schedulePush(group.id);
      })
      ..accountId = (() => Backend.user?.id)
      ..onGroupDeleted = deleteGroup
      ..onLeave = leave
      ..onRemoveMember = removeMember
      // [resume] rather than [pull]: every caller of `pullNow()` — a resume, a
      // pull-to-refresh — is someone asking "is this current?", and a dead
      // socket is the most likely reason it is not.
      ..onPullRequested = resume;
  }

  StreamSubscription<AuthState>? _auth;

  /// Follows the session: pull and subscribe on sign-in, drop it all on sign-out.
  ///
  /// Claiming comes before the pull, and the order is the whole point: a seat
  /// only becomes visible to its owner once `claim_invitations()` has filled
  /// in `user_id`, so pulling first shows a new user an empty screen.
  void start() {
    if (!Backend.isAvailable) return;
    _auth = _client.auth.onAuthStateChange.listen((state) async {
      if (_live && _claimFailed) await claimThenPull();
    });
    if (Backend.isSignedIn) {
      unawaited(claimThenPull());
      listen();
    }
  }

  /// Whether the last claim could not reach the server.
  bool _claimFailed = false;

  /// Runs on every sign-in and every launch, and after a friend request is
  /// accepted — accepting is what lets a seat waiting on your address be
  /// claimed. Claiming a seat that is already yours is a no-op.
  Future<void> claimThenPull() async {
    _claimFailed = await AuthService.claimSeats() == null;
    await pull();
  }

  Future<void> dispose() async {
    _disposed = true;
    await _auth?.cancel();
    _auth = null;
    await stop();
  }

  // ------------------------------------------------------------ exclusion

  /// Pushes and pulls take turns.
  ///
  /// A pull that fetched just before a push landed, and merged just after,
  /// used to hand back the pre-push rows and wipe the tombstones the push had
  /// not finished with. Neither is long, and running them one at a time makes
  /// every merge see a settled picture of what the server has.
  Future<void> _tail = Future.value();

  Future<T> _exclusive<T>(Future<T> Function() task) {
    final result = _tail.then((_) => task());
    _tail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  // ------------------------------------------------------------------- pull

  Future<void>? _pulling;
  bool _again = false;
  bool _lastPullSucceeded = false;

  /// Folds in what the server says this account can see.
  ///
  /// Completes when the pull — and any asked for while it ran — is done, so a
  /// caller can wait for the ledger to be current before acting on it.
  Future<void> pull() {
    if (!_live) return Future.value();
    if (_pulling != null) {
      // Something changed while a pull was in flight. Without a second pass the
      // change is simply missed: the running pull may already have its rows.
      _again = true;
      return _pulling!;
    }
    return _pulling = _pullLoop().whenComplete(() => _pulling = null);
  }

  Future<void> _pullLoop() async {
    var reached = false;
    do {
      _again = false;
      reached = await _exclusive(_pullOnce);
      if (reached) await _retryPending();
    } while (_again);
    // A successful pull means there is signal, so anything still waiting to go
    // up gets another try. This is the offline queue: edits that failed stay
    // marked unsent in [Group.acked] and are retried here until they land.
    _lastPullSucceeded = reached;
    // Only a push that failed is trouble. A pull that failed is a phone
    // between towers, or waking from the background a moment before its
    // network does; it used to put "changes haven't synced" under a group
    // that had synced fine, on a phone that was online, because something
    // was mid-push at the time.
    if (reached && !_store.hasPendingChanges) _store.setSyncTrouble(false);
  }

  /// True if the server answered.
  ///
  /// Two questions, not one. First the list of groups this account can see
  /// and each one's revision, which is a few bytes a group; then the full
  /// contents of only the groups whose revision moved since this phone last
  /// had them. It used to be every group, whole, on every change anyone made
  /// and every two minutes besides, which is a year of flat expenses
  /// downloaded again because somebody added a chai to the Goa trip.
  Future<bool> _pullOnce() async {
    if (!_live) return false;
    // Whose groups these are. A pull still in flight when somebody signs out
    // used to finish after the phone had forgotten the account and write its
    // groups straight back into mull.json, for the next person to sign in on
    // this phone to see. Checked again before anything is written.
    final pulledFor = Backend.user?.id;
    bool stillTheirs() => pulledFor != null && Backend.user?.id == pulledFor;
    final extended = await _hasExtendedSchema();
    final settlementExtras = await _hasSettlementExtras();
    // Not knowing the schema is not knowing what to ask for. The ledger on
    // screen stays as it is until the next try.
    if (extended == null || settlementExtras == null || await _hasReceipts() == null) return false;
    if (extended && await _hasAnchor() == null) return false;
    if (await _hasRemoval() == null) return false;
    final poker = await _hasPoker();
    if (poker == null) return false;
    if (poker && await _hasLoans() == null) return false;
    try {
      final revs = await _revisions();
      if (revs == null) {
        // A project without the revisions migration: fetch everything, the
        // way every pull used to.
        final groups = await _fetch(null, extended: extended, settlementExtras: settlementExtras);
        if (!stillTheirs()) return false;
        _store.replaceGroups(groups, keepLocalSchedules: !extended, keepLocalPoker: !poker);
        return true;
      }

      // A group with no record of what the server has cannot push until a pull
      // fills one in, so it is fetched whatever its revision says. Phones that
      // took a group in whole before [MullStore.replaceGroups] recorded it were
      // left holding exactly that, with nothing that would ever fetch it again.
      bool unrecorded(Group? g) => g != null && g.hasReachedServer && g.acked.isEmpty;
      // Looked up once each, not searched for twice per group listed.
      final held = {for (final g in _store.groups) g.id: g};
      final changed = [
        for (final e in revs.entries)
          if ((held[e.key]?.serverRev != e.value || unrecorded(held[e.key])) &&
              !_store.pendingGroupDeletes.contains(e.key))
            e.key,
      ];
      final groups = <Group>[];
      var complete = true;
      // In batches, so a first sign-in with a hundred groups does not build a
      // URL too long for the gateway.
      for (var i = 0; i < changed.length; i += 40) {
        final batch = changed.sublist(i, i + 40 > changed.length ? changed.length : i + 40);
        if (!_snapshots) {
          groups.addAll(await _fetch(batch, extended: extended, settlementExtras: settlementExtras));
          continue;
        }
        for (final row in await _snapshotsOf(batch)) {
          if (!stillTheirs()) return false;
          try {
            groups.add(_group(row, pulledFor));
          } catch (e) {
            // Leave this group's revision untouched so a later pull retries.
            debugPrint('mull: unreadable ledger ${row['id']} ($e)');
            complete = false;
          }
        }
      }
      // The revision read in the first question, not a newer one. If the group
      // moved again in between, the next pull sees a mismatch and fetches it
      // once more; the other way round it would be missed.
      for (final g in groups) {
        g.serverRev = revs[g.id];
      }
      if (!stillTheirs()) return false;
      for (final group in groups) {
        final rejected = _rejectedOffsets.remove(group.id);
        final held = _store.groupById(group.id);
        if (rejected != null && held != null) {
          held.settlements.removeWhere((s) => s.offset && rejected.contains(s.id) && !held.acked.containsKey('s:${s.id}'));
        }
      }
      _store.replaceGroups(groups, keepLocalSchedules: !extended, keepLocalPoker: !poker, present: revs.keys.toList());
      if (!complete) _store.setSyncTrouble(true);
      return complete;
    } catch (e) {
      // A failed pull leaves what is already on screen alone. Blanking the
      // groups because the train went into a tunnel would be worse than stale.
      debugPrint('mull: pull failed ($e)');
      return false;
    }
  }

  /// Whether the server takes several ids in one call. A server from before
  /// ledger_snapshots() is asked one group at a time, as every pull used to.
  bool _batched = true;

  /// The snapshots of [ids], at most forty, in one request where the server
  /// allows it. A group the caller cannot see is simply not in the answer.
  Future<List<Map<String, dynamic>>> _snapshotsOf(List<String> ids) async {
    if (_batched) {
      try {
        final rows = await _client.rpc('ledger_snapshots', params: {'targets': ids}) as List;
        return [for (final row in rows) row as Map<String, dynamic>];
      } on PostgrestException catch (e) {
        if (e.code != 'PGRST202' && e.code != '42883') rethrow;
        _batched = false;
      }
    }
    final out = <Map<String, dynamic>>[];
    for (final id in ids) {
      final row = await _client.rpc('ledger_snapshot', params: {'target': id});
      if (row != null) out.add(row as Map<String, dynamic>);
    }
    return out;
  }

  /// Every group this account can see, in the server's order, with its
  /// revision. Null on a project that predates revisions.
  bool _revisionsMissing = false;
  bool _snapshots = true;

  Future<Map<String, int>?> _revisions() async {
    if (_revisionsMissing) return null;
    try {
      if (_snapshots) {
        try {
          final rows = await _client.rpc('ledger_revisions') as List;
          return {for (final row in rows) row['group_id'] as String: (row['rev'] as num).toInt()};
        } on PostgrestException catch (e) {
          if (e.code != 'PGRST202' && e.code != '42883') rethrow;
          _snapshots = false;
        }
      }
      final rows = await _client.rpc('my_group_revs');
      return {
        for (final row in rows as List)
          (row as Map)['group_id'] as String: (row['rev'] as num).toInt(),
      };
    } on PostgrestException catch (e) {
      // PGRST202: no such function. Remembered only for that answer; anything
      // else is a failed pull, and the next one asks again.
      if (e.code == 'PGRST202' || e.code == '42883') {
        _revisionsMissing = true;
        return null;
      }
      rethrow;
    }
  }

  /// Groups with everything in them. [ids] null means all of them.
  ///
  /// Deleted rows are filtered out on the server rather than skipped here.
  /// It is less to send, and it is what lets Postgres use the indexes on
  /// group_id, which cover live rows only.
  Future<List<Group>> _fetch(
    List<String>? ids, {
    required bool extended,
    required bool settlementExtras,
  }) async {
    var query = _client
        .from('groups')
        .select('''
          id, name, created_at${extended ? ', kind, icon' : ''}${_poker == true ? ', poker' : ''},
          members ( id, user_id, name, email, phone, upi_id${extended ? ', role' : ''}${_removal == true ? ', removed_at' : ''},
                    account:user_id ( name, upi_id ) ),
          expenses ( id, description, amount, payer_member_id, method, created_at,
                     repeats_monthly, spent_on, deleted_at${extended ? ', recurring_id, note' : ''}${_receipts == true ? ', receipt_path, receipt_requested_by' : ''}${_poker == true ? ', game_id' : ''},
                     expense_shares ( member_id, amount ) )${extended ? ''',
          recurring_expenses ( id, description, amount, payer_member_id, method,
                               frequency, next_due, ends_on, paused, auto_add,
                               last_added_on, created_at, deleted_at${_anchor == true ? ', anchor_day' : ''},
                               recurring_shares ( member_id, amount ) )''' : ''},
          settlements ( id, from_member_id, to_member_id, amount, status,
                        utr, claimed_at, confirmed_at${settlementExtras ? ', is_offset, deleted_at' : ''} )${_poker == true ? ''',
          poker_games ( id, name, started_at, ended_at, buy_in, chips_per_buy_in, chip_set, gap_split,
                        started_by, deleted_at ),
          poker_buyins ( id, game_id, member_id, amount, at, logged_by, deleted_at${_loans == true ? ', lender_member_id' : ''} ),
          poker_cashouts ( id, game_id, member_id, chips, breakdown, at, logged_by, deleted_at )''' : ''}
        ''')
        .isFilter('deleted_at', null)
        .isFilter('expenses.deleted_at', null);
    if (extended) query = query.isFilter('recurring_expenses.deleted_at', null);
    if (settlementExtras) query = query.isFilter('settlements.deleted_at', null);
    if (_poker == true) {
      query = query
          .isFilter('poker_games.deleted_at', null)
          .isFilter('poker_buyins.deleted_at', null)
          .isFilter('poker_cashouts.deleted_at', null);
    }
    // Named outright, so Postgres looks the groups up by key. Asking for
    // "every group" and letting RLS decide made it check every group in the
    // database against this account, one by one.
    if (ids != null) query = query.inFilter('id', ids);

    final rows = await query.order('created_at').order('created_at', referencedTable: 'members', ascending: true)
        .order('id', referencedTable: 'members', ascending: true);
    final me = Backend.user?.id;
    return [for (final row in rows as List) _group(row as Map<String, dynamic>, me)];
  }

  /// Instants come back in UTC. Shown as they are, a payment made at 1am in
  /// Mumbai was dated the day before.
  static DateTime _instant(Object? v) => DateTime.parse(v as String).toLocal();

  /// An enum off the wire, or [fallback] for a value this build does not know.
  ///
  /// `byName` throws on anything new, and one throw fails the whole pull — so
  /// a single row written by a newer build (a new role, a new frequency)
  /// stopped every group on this phone from syncing at all.
  static T _named<T extends Enum>(List<T> values, Object? wire, T fallback) =>
      values.asNameMap()[wire] ?? fallback;

  Group _group(Map<String, dynamic> row, String? myUserId) {
    final members = [
      for (final m in (row['members'] as List? ?? const []))
        () {
          // A seat that belongs to a real account takes that account's name and
          // VPA, and a linked seat takes its VPA from *nowhere else*.
          //
          // Settling up opens a UPI app with the payee prefilled, and a handle
          // typed by the payer is a payment to whoever actually owns it — a
          // typo does not fail, it pays a stranger. The only person who can be
          // trusted to enter a VPA is the one being paid. Falling back to the
          // seat's column when the account had none let any member write their
          // own handle onto someone else's seat.
          final account = m['account'] as Map<String, dynamic>?;
          final typedName = m['name'] as String? ?? '';
          final theirName = account?['name'] as String?;
          final linked = m['user_id'] != null;

          return Member(
            id: m['id'] as String,
            name: (theirName != null && theirName.trim().isNotEmpty) ? theirName : typedName,
            isYou: myUserId != null && m['user_id'] == myUserId,
            upiId: linked ? (account?['upi_id'] as String?) : (m['upi_id'] as String?),
            // Read every field the push writes. A field pulled as null is
            // pushed back as null on the next edit, which erases it for everyone.
            email: m['email'] as String?,
            phone: m['phone'] as String?,
            userId: m['user_id'] as String?,
            role: _named(MemberRole.values, m['role'], MemberRole.member),
            removed: m['removed_at'] != null,
          );
        }(),
    ];

    final expenses = <Expense>[];
    for (final e in (row['expenses'] as List? ?? const [])) {
      if (e['deleted_at'] != null) continue;
      expenses.add(
        Expense(
          id: e['id'] as String,
          description: e['description'] as String? ?? '',
          amount: (e['amount'] as num).toInt(),
          payerId: e['payer_member_id'] as String,
          shares: {
            for (final s in (e['expense_shares'] as List? ?? const []))
              s['member_id'] as String: (s['amount'] as num).toInt(),
          },
          method: _named(SplitMethod.values, e['method'], SplitMethod.equal),
          recurringId: e['recurring_id'] as String?,
          note: e['note'] as String?,
          // Only a key of the shape this app writes; see [Receipts.isKey].
          receipt: Receipts.isKey(e['receipt_path'] as String?) ? e['receipt_path'] as String : null,
          receiptRequestedBy: e['receipt_requested_by'] as String?,
          gameId: e['game_id'] as String?,
          date: DateTime.parse(e['spent_on'] as String),
          createdAt: e['created_at'] == null ? null : _instant(e['created_at']),
        ),
      );
    }

    final recurring = <Recurring>[];
    for (final r in (row['recurring_expenses'] as List? ?? const [])) {
      if (r['deleted_at'] != null) continue;
      recurring.add(
        Recurring(
          id: r['id'] as String,
          description: r['description'] as String? ?? '',
          amount: (r['amount'] as num).toInt(),
          payerId: r['payer_member_id'] as String,
          shares: {
            for (final s in (r['recurring_shares'] as List? ?? const []))
              s['member_id'] as String: (s['amount'] as num).toInt(),
          },
          method: _named(SplitMethod.values, r['method'], SplitMethod.equal),
          frequency: _named(Frequency.values, r['frequency'], Frequency.monthly),
          nextDue: DateTime.parse(r['next_due'] as String),
          endsOn: r['ends_on'] == null ? null : DateTime.parse(r['ends_on'] as String),
          paused: r['paused'] as bool? ?? false,
          autoAdd: r['auto_add'] as bool? ?? false,
          lastAddedOn: r['last_added_on'] == null ? null : DateTime.parse(r['last_added_on'] as String),
          anchorDay: (r['anchor_day'] as num?)?.toInt(),
          createdAt: _instant(r['created_at']),
        ),
      );
    }

    final settlements = <Settlement>[];
    for (final s in (row['settlements'] as List? ?? const [])) {
      if (s['deleted_at'] != null) continue;
      settlements.add(
        Settlement(
          id: s['id'] as String,
          fromId: s['from_member_id'] as String,
          toId: s['to_member_id'] as String,
          amount: (s['amount'] as num).toInt(),
          status: _named(SettlementStatus.values, s['status'], SettlementStatus.pending),
          utr: s['utr'] as String?,
          offset: s['is_offset'] as bool? ?? false,
          date: _instant(s['claimed_at']),
          confirmedAt: s['confirmed_at'] == null ? null : _instant(s['confirmed_at']),
        ),
      );
    }

    List<ChipColour> chips(Object? v) => [
      for (final c in (v as List? ?? const []))
        if (c is Map && c['colour'] is String && c['value'] is num)
          ChipColour(c['colour'] as String, (c['value'] as num).toInt()),
    ];
    final poker = row['poker'] is Map ? PokerSettings.fromJson((row['poker'] as Map).cast()) : null;
    final games = [
      for (final g in (row['poker_games'] as List? ?? const []))
        if (g['deleted_at'] == null)
          PokerGame(
            id: g['id'] as String,
            name: g['name'] as String? ?? 'Poker',
            startedAt: _instant(g['started_at']),
            endedAt: g['ended_at'] == null ? null : _instant(g['ended_at']),
            buyIn: (g['buy_in'] as num).toInt(),
            chipsPerBuyIn: (g['chips_per_buy_in'] as num).toInt(),
            chipSet: chips(g['chip_set']),
            gapSplit: (g['gap_split'] as num?)?.toInt() ?? 0,
            startedBy: g['started_by'] as String? ?? '',
          ),
    ];
    final buyIns = [
      for (final b in (row['poker_buyins'] as List? ?? const []))
        if (b['deleted_at'] == null)
          PokerBuyIn(
            id: b['id'] as String,
            gameId: b['game_id'] as String,
            memberId: b['member_id'] as String,
            amount: (b['amount'] as num).toInt(),
            at: _instant(b['at']),
            loggedBy: b['logged_by'] as String? ?? '',
            lenderId: b['lender_member_id'] as String?,
          ),
    ];
    final cashOuts = [
      for (final c in (row['poker_cashouts'] as List? ?? const []))
        if (c['deleted_at'] == null)
          PokerCashOut(
            gameId: c['game_id'] as String,
            memberId: c['member_id'] as String,
            chips: (c['chips'] as num).toInt(),
            breakdown: (c['breakdown'] as Map?)?.map((k, v) => MapEntry(k as String, (v as num).toInt())),
            at: _instant(c['at']),
            loggedBy: c['logged_by'] as String? ?? '',
          ),
    ];

    return Group(
      id: row['id'] as String,
      name: row['name'] as String? ?? '',
      kind: _named(GroupKind.values, row['kind'], GroupKind.group),
      icon: row['icon'] as String?,
      members: members,
      expenses: expenses,
      settlements: settlements,
      recurring: recurring,
      poker: poker,
      games: games,
      buyIns: buyIns,
      cashOuts: cashOuts,
      createdAt: _instant(row['created_at']),
      // It came from the server, so by definition the server has it.
      syncedAt: DateTime.now(),
    );
  }

  // ------------------------------------------------------------------- push

  final Map<String, Timer> _pushTimers = {};

  /// Pushes a group shortly, once edits to it have stopped coming.
  ///
  /// Typing your name in the profile sheet renames your seat in every group,
  /// and pushed on every keystroke that was a request per group per letter.
  void schedulePush(String groupId) {
    _pushTimers[groupId]?.cancel();
    _pushTimers[groupId] = Timer(const Duration(milliseconds: 350), () {
      _pushTimers.remove(groupId);
      unawaited(push(groupId));
    });
  }

  /// Takes you out of a group on the server.
  ///
  /// Anything still waiting to go up is sent first, so leaving does not
  /// throw away the last thing you added.
  Future<bool> leave(String groupId) async {
    if (!_live) return false;
    if (!await push(groupId) || _store.groupById(groupId)?.hasPendingChanges == true) return false;
    try {
      await _client.rpc('leave_group', params: {'target_group': groupId});
      return true;
    } catch (e) {
      debugPrint('mull: leave_group failed ($e)');
      if (e is PostgrestException) ErrorReporter.report(e, StackTrace.current, context: 'leave_group');
      return false;
    }
  }

  /// Asks the server to take a settled seat out of a group. It checks again
  /// that nothing is open; see `remove_member` in the 2026-10-26 migration.
  /// Pushes first, so the settlement that squared them is there to be seen.
  Future<bool> removeMember(String groupId, String memberId) async {
    if (!_live || await _hasRemoval() != true) return false;
    if (!await push(groupId) || _store.groupById(groupId)?.hasPendingChanges == true) return false;
    try {
      await _client.rpc('remove_member', params: {'target_member': memberId});
      return true;
    } catch (e) {
      debugPrint('mull: remove_member failed ($e)');
      if (e is PostgrestException) ErrorReporter.report(e, StackTrace.current, context: 'remove_member');
      return false;
    }
  }

  /// Sends up what has changed in a group since the server last had it.
  ///
  /// By id, not by object: a pull replaces the group objects, and a push
  /// holding the old one would record what it sent on a copy nobody reads.
  Future<bool> push(String groupId) => _exclusive(() => _pushOnce(groupId));

  /// PostgREST takes the union of keys in a bulk upsert. Mixing an explicit
  /// null with an omitted deleted_at would bring an edited, deleted row back.
  Future<void> _upsertLiveRows(String table, List<Map<String, dynamic>> rows) async {
    for (final explicit in [false, true]) {
      final batch = rows.where((row) => row.containsKey('deleted_at') == explicit).toList();
      if (batch.isNotEmpty) await _client.from(table).upsert(batch);
    }
  }

  Future<bool> _pushOnce(String groupId) async {
    if (!_live) return false;
    final me = Backend.user?.id;
    if (me == null) return false;
    final group = _store.groupById(groupId);
    if (group == null) return false;

    // A group synced by an older Mull, which kept no record of what the server
    // had. Every row would look changed and the push would re-send the lot —
    // the overwrite this whole scheme exists to stop. The next pull fills the
    // record in; until then there is nothing safe to send.
    if (group.hasReachedServer && group.acked.isEmpty) return false;

    final extended = await _hasExtendedSchema();
    final settlementExtras = await _hasSettlementExtras();
    final receipts = await _hasReceipts();
    if (extended == null || settlementExtras == null || receipts == null) return false;
    final anchor = extended ? await _hasAnchor() : false;
    if (anchor == null) return false;
    final poker = await _hasPoker();
    if (poker == null || (!poker && group.poker != null)) return false;
    final loans = poker ? await _hasLoans() : false;
    if (loans == null) return false;

    final printed = group.printed;
    bool dirty(String key) => group.isDirty(key, printed[key]!);
    // Never accepted by the server — new, or brought back by an undo after the
    // delete had already landed. Those say `deleted_at: null` out loud.
    bool fresh(String key) => !group.acked.containsKey(key);

    final sent = <String, String>{};
    // Recorded after each statement rather than at the end, so a failure part
    // way through does not re-send what already landed.
    void landed(Iterable<String> keys) {
      final done = {for (final k in keys) k: printed[k]!};
      sent.addAll(done);
      _store.ackRows(group, done);
    }

    Map<String, dynamic> scheduleRow(Recurring r) => {
          'id': r.id,
          'group_id': group.id,
          'description': r.description,
          'amount': r.amount,
          'payer_member_id': r.payerId,
          'method': r.method.name,
          'frequency': r.frequency.name,
          'next_due': _day(r.nextDue),
          'ends_on': r.endsOn == null ? null : _day(r.endsOn!),
          'paused': r.paused,
          'auto_add': r.autoAdd,
          'last_added_on': r.lastAddedOn == null ? null : _day(r.lastAddedOn!),
          if (anchor) 'anchor_day': r.anchorDay,
          'created_by': me,
          if (fresh('r:${r.id}')) 'deleted_at': null,
        };

    Map<String, dynamic> expenseRow(Expense e) => {
          'id': e.id,
          'group_id': group.id,
          'description': e.description,
          'amount': e.amount,
          'payer_member_id': e.payerId,
          'method': e.method.name,
          // Still sent, and still NOT NULL on the server.
          'repeats_monthly': e.isRecurring,
          'spent_on': _day(e.date),
          'created_by': me,
          if (extended) 'recurring_id': e.recurringId,
          if (extended) 'note': e.note,
          if (receipts) 'receipt_path': e.receipt,
          if (receipts) 'receipt_requested_by': e.receiptRequestedBy,
          if (poker) 'game_id': e.gameId,
          if (fresh('e:${e.id}')) 'deleted_at': null,
        };

    try {
      // Authorship columns are sent, and sending them is *not* the client
      // deciding who wrote what: PostgREST writes an absent column as NULL, and
      // the stamp triggers set the real author on insert and keep it on update.
      // A rename from someone who is not (or is no longer) an admin is refused
      // by guard_group_identity, and statements here run in order, so one
      // refused group row used to stop every expense behind it from syncing.
      // It is not sent; the next pull puts the server's name back.
      if (!group.hasReachedServer || (dirty('g') && group.youAreAdmin)) {
        await _client.from('groups').upsert({
          'id': group.id,
          'name': group.name,
          'created_by': me,
          if (extended) 'kind': group.kind.name,
          if (extended) 'icon': group.icon,
          if (poker) 'poker': group.poker?.toJson(),
          if (fresh('g')) 'deleted_at': null,
        });
        landed(['g']);
        // Deleted on this phone while that statement was on its way. The
        // delete saw a group the server had never heard of and so told it
        // nothing, and the group has just been created there — it would come
        // back on the next pull. Queued behind this push, which stops here.
        if (!group.hasReachedServer && _store.groupById(groupId) == null) {
          _store.queueGroupDelete(groupId);
          unawaited(deleteGroup(groupId));
          return false;
        }
      }

      // `user_id` sent plainly, including when null — guard_member_identity
      // coalesces a null against the existing owner, so silence from a client
      // cannot evict anybody. Your own seat may not carry a userId locally, so
      // `isYou` stands in.
      String? ownerOf(Member m) => m.isYou ? me : m.userId;
      final members = [for (final m in group.members) if (dirty('m:${m.id}')) m];
      if (members.isNotEmpty) {
        final written = await _client.from('members').upsert([
          for (final m in members)
            {
              'id': m.id,
              'group_id': group.id,
              'user_id': ownerOf(m),
              'name': m.name,
              'email': m.email,
              'phone': m.phone,
              // A linked seat has no VPA of its own; the account does.
              'upi_id': ownerOf(m) == null ? m.upiId : null,
              if (extended) 'role': m.role.name,
            },
        ]).select('id');
        if (written.length != members.length) throw StateError('Some seats were not accepted');
        landed([for (final m in members) 'm:${m.id}']);
      }

      // Schedules before the expenses that reference them, or the foreign key
      // on `recurring_id` has nothing to point at.
      final coupled = <String>{};
      for (final r in group.recurring) {
        if (!extended || !dirty('r:${r.id}')) continue;
        final bills = group.expenses.where((e) => e.recurringId == r.id && fresh('e:${e.id}')).toList();
        if (bills.isEmpty) continue;
        await _client.rpc('post_recurring_occurrences', params: {
          'schedule': scheduleRow(r), 'allocation': r.shares,
          'bills': [for (final e in bills) {...expenseRow(e), 'shares': e.shares}],
        });
        coupled.add(r.id);
        landed(['r:${r.id}', for (final e in bills) 'e:${e.id}']);
        group.serverRev = null;
      }
      final schedules = [for (final r in group.recurring) if (!coupled.contains(r.id) && dirty('r:${r.id}')) r];
      if (extended && schedules.isNotEmpty) {
        await _upsertLiveRows('recurring_expenses', [for (final r in schedules) scheduleRow(r)]);
        await _replaceShares('recurring_shares', 'recurring_id', {for (final r in schedules) r.id: r.shares});
        landed([for (final r in schedules) 'r:${r.id}']);
      }

      // Games before the buy-ins, counts and result expenses that point at
      // them. On a server without the poker tables they wait here, unsent.
      final finishes = [
        for (final g in group.games)
          if (!g.live && (dirty('pg:${g.id}') || group.expensesFor(g.id).any((e) => dirty('e:${e.id}')))) g,
      ];
      if (poker) {
        final games = [for (final g in group.games) if (g.live && dirty('pg:${g.id}')) g];
        if (games.isNotEmpty) {
          await _upsertLiveRows('poker_games', [
            for (final g in games)
              {
                'id': g.id,
                'group_id': group.id,
                'name': g.name,
                'started_at': _stamp(g.startedAt),
                'ended_at': g.endedAt == null ? null : _stamp(g.endedAt!),
                'buy_in': g.buyIn,
                'chips_per_buy_in': g.chipsPerBuyIn,
                'chip_set': [for (final c in g.chipSet) c.toJson()],
                'gap_split': g.gapSplit,
                'started_by': g.startedBy,
                if (fresh('pg:${g.id}')) 'deleted_at': null,
              },
          ]);
          landed([for (final g in games) 'pg:${g.id}']);
        }
        // A game started and finished offline needs a parent for its inputs.
        // An existing finish wins even if our previous response was lost.
        for (final g in finishes.where((g) => fresh('pg:${g.id}'))) {
          await _client.from('poker_games').upsert({
            'id': g.id, 'group_id': group.id, 'name': g.name, 'started_at': _stamp(g.startedAt),
            'buy_in': g.buyIn, 'chips_per_buy_in': g.chipsPerBuyIn,
            'chip_set': [for (final c in g.chipSet) c.toJson()], 'started_by': g.startedBy,
          }, ignoreDuplicates: true);
        }
        // A loan waits for a server that knows what one is; sent without its
        // lender it would be money in.
        final buyIns = [for (final b in group.buyIns) if (dirty('pb:${b.id}') && (loans || !b.isLoan)) b];
        if (!loans && group.buyIns.any((b) => b.isLoan && dirty('pb:${b.id}'))) _store.setSyncTrouble(true);
        if (buyIns.isNotEmpty) {
          await _upsertLiveRows('poker_buyins', [
            for (final b in buyIns)
              {
                'id': b.id,
                'group_id': group.id,
                'game_id': b.gameId,
                'member_id': b.memberId,
                'amount': b.amount,
                'at': _stamp(b.at),
                'logged_by': b.loggedBy,
                if (loans) 'lender_member_id': b.lenderId,
                if (fresh('pb:${b.id}')) 'deleted_at': null,
              },
          ]);
          landed([for (final b in buyIns) 'pb:${b.id}']);
        }
        final cashOuts = [for (final c in group.cashOuts) if (dirty('pc:${c.id}')) c];
        if (cashOuts.isNotEmpty) {
          await _upsertLiveRows('poker_cashouts', [
            for (final c in cashOuts)
              {
                'id': c.id,
                'group_id': group.id,
                'game_id': c.gameId,
                'member_id': c.memberId,
                'chips': c.chips,
                'breakdown': c.breakdown,
                'at': _stamp(c.at),
                'logged_by': c.loggedBy,
                // Counted again after a rebuy cleared it: back from the dead.
                if (fresh('pc:${c.id}')) 'deleted_at': null,
              },
          ]);
          landed([for (final c in cashOuts) 'pc:${c.id}']);
        }
      }

      final expenses = [
        for (final e in group.expenses)
          if (dirty('e:${e.id}') && !e.isGameResult) e,
      ];
      if (expenses.isNotEmpty) {
        await _upsertLiveRows('expenses', [for (final e in expenses) expenseRow(e)]);
        await _replaceShares('expense_shares', 'expense_id', {for (final e in expenses) e.id: e.shares});
        landed([for (final e in expenses) 'e:${e.id}']);
      }

      await _applyTombstones(group, extended: extended, settlementExtras: settlementExtras, poker: poker);
      for (final game in finishes) {
        if (game.live || group.gameById(game.id) == null) continue;
        // As the server counts them: a loan is the borrower's stake and the
        // lender's, not money in.
        final stakes = stakesOf(group.buyInsFor(game.id));
        final results = group.expensesFor(game.id);
        final outcome = await _client.rpc('finish_poker_game', params: {
          'target': game.id,
          'finished_at': _stamp(game.endedAt!),
          'expected_stakes': stakes,
          // Players only, as the server counts them: a stray count for a seat
          // with no buy-in is not part of the game.
          'expected_counts': {for (final c in group.cashOutsFor(game.id)) if (stakes.containsKey(c.memberId)) c.memberId: c.chips},
          'split_gap': game.gapSplit != 0,
          'result_ids': {for (final id in stakes.keys) id: stableId('${game.id}|result|$id')},
        });
        if (outcome == 'recount') {
          // Another device changed the inputs. Keep the actual stakes, and
          // return to counting instead of publishing a preview based on old data.
          if (!game.live) {
            group.expenses.removeWhere((e) => e.gameId == game.id);
            game.endedAt = null;
            game.gapSplit = 0;
          }
        } else if (outcome == 'published' || outcome == 'finished') {
          landed(['pg:${game.id}', for (final e in results) 'e:${e.id}']);
        } else {
          throw StateError('Unrecognized poker finish response');
        }
        group.serverRev = null;
        unawaited(pull());
      }
      // After the expenses and the poker finishes, on purpose: a net-off is
      // written in the same commit as the expense (or game result) that opened
      // the debt, and record_offsets() checks it against the open balance the
      // server holds. Sent first, every offset was refused as exceeding a
      // balance that was still on its way.
      //
      // Only the settlements that changed. Re-sending all of them re-sent
      // every stale status this phone held, and the one that was not ours to
      // move took the group's whole sync down with it.
      //
      // A new net-off between two accounts goes up through record_offsets()
      // first, both halves at once; the upsert below then finds its row there.
      // If that call fails, the offset waits for the next push rather than
      // going up on its own, which the server would drop.
      final waiting = <String>{};
      final newOffsets = [
        for (final s in group.settlements)
          if (s.offset && fresh('s:${s.id}') && _betweenAccounts(group, s)) s,
      ];
      if (newOffsets.isNotEmpty) {
        final recorded = await _recordOffsets();
        waiting.addAll([for (final s in newOffsets) if (recorded != null && !recorded.contains(s.id)) s.id]);
        if (waiting.isNotEmpty) _store.setSyncTrouble(true);
      }
      final settlements = [
        for (final s in group.settlements)
          if (dirty('s:${s.id}') && !waiting.contains(s.id)) s,
      ];
      if (settlements.isNotEmpty) {
        await _upsertLiveRows('settlements', [
          for (final s in settlements)
            {
              'id': s.id,
              'group_id': group.id,
              'from_member_id': s.fromId,
              'to_member_id': s.toId,
              'amount': s.amount,
              'status': s.status.name,
              'utr': s.utr,
              if (settlementExtras) 'is_offset': s.offset,
              'claimed_at': _stamp(s.date),
              'claimed_by': me,
              'confirmed_at': s.confirmedAt == null ? null : _stamp(s.confirmedAt!),
              if (settlementExtras && fresh('s:${s.id}')) 'deleted_at': null,
            },
        ]);
        landed([for (final s in settlements) 's:${s.id}']);
      }

      _store.markGroupSynced(group);
      if (!_store.hasPendingChanges) _store.setSyncTrouble(false);
      return true;
    } catch (e) {
      // Loud on purpose, and the rows that did not land stay marked unsent, so
      // the next successful pull tries them again.
      final session = Backend.session;
      debugPrint(
        'mull: PUSH FAILED for "${group.title}" (${sent.length} rows landed first). $e\n'
        'mull:   uid=${Backend.user?.id} hasSession=${session != null} '
        'expired=${session?.isExpired} expiresAt=${session?.expiresAt}',
      );
      // The server refusing something is a bug to hear about, not weather.
      // Until now it only ever reached the console of a phone on a desk.
      if (e is PostgrestException) {
        ErrorReporter.report(e, StackTrace.current, context: 'push (${sent.length} rows landed first)');
      }
      _store.setSyncTrouble(true);
      // Some rows may have landed before it failed, and were acknowledged
      // quietly; this is where the screen hears about them.
      if (sent.isNotEmpty) _store.announceSync();
      return false;
    }
  }

  /// Whether both ends of [s] are accounts rather than placeholder seats.
  /// Your own seat may not carry a userId locally, so `isYou` stands in.
  static bool _betweenAccounts(Group group, Settlement s) {
    bool linked(String id) {
      final m = group.memberById(id);
      return m != null && (m.isYou || m.isLinked);
    }

    return linked(s.fromId) && linked(s.toId);
  }

  /// Null until the server has said whether it has record_offsets().
  bool? _offsetsByCall;

  /// Sends every net-off this phone has written between two accounts and not
  /// yet had accepted, across all groups, and returns the ids the server now
  /// has. Null means every offset may go up as a plain row: a server from
  /// before record_offsets() existed takes them that way.
  ///
  /// All groups, because a net-off is two offsets in two ledgers and the
  /// server only takes them as a set that cancels out: this group's half on
  /// its own is a payment nobody made. Per person, so that one half left on
  /// its own — its partner's group deleted before it synced — waits by itself
  /// instead of holding up every other net-off with it. Halves the server
  /// already has are skipped there, so sending one again is harmless.
  final _rejectedOffsets = <String, Set<String>>{};

  Future<Set<String>?> _recordOffsets() async {
    if (_offsetsByCall == false) return null;
    final byPerson = <String, List<Map<String, Object>>>{};
    final balance = <String, int>{};
    for (final g in _store.groups) {
      if (!g.hasReachedServer && !g.acked.containsKey('g')) continue;
      for (final s in g.settlements) {
        if (!s.offset || g.acked.containsKey('s:${s.id}') || !_betweenAccounts(g, s)) continue;
        final fromYou = g.memberById(s.fromId)?.isYou ?? false;
        final other = g.memberById(fromYou ? s.toId : s.fromId)?.userId;
        if (other == null) continue;
        (byPerson[other] ??= []).add({
          'id': s.id,
          'group_id': g.id,
          'from_member_id': s.fromId,
          'to_member_id': s.toId,
          'amount': s.amount,
          'claimed_at': _stamp(s.date),
        });
        balance[other] = (balance[other] ?? 0) + (fromYou ? s.amount : -s.amount);
      }
    }
    final recorded = <String>{};
    try {
      for (final MapEntry(key: person, value: rows) in byPerson.entries) {
        if (balance[person] != 0) continue;
        // One call per person, never split: each call has to cancel out.
        if (rows.length > 500) continue;
        try {
          await _client.rpc('record_offsets', params: {'offsets': rows});
        } on PostgrestException catch (e) {
          if (e.code != 'P4090') rethrow;
          for (final row in rows) {
            final group = _store.groupById(row['group_id']! as String);
            if (group == null) continue;
            final id = row['id']! as String;
            // The whole operation was rejected. Drop its unsent predictions
            // when the next snapshot can replace them with the real balance.
            (_rejectedOffsets[group.id] ??= {}).add(id);
            group.serverRev = null;
          }
          continue;
        }
        _offsetsByCall = true;
        recorded.addAll(rows.map((r) => r['id']! as String));
      }
    } on PostgrestException catch (e) {
      if (e.code == 'PGRST202' || e.code == '42883') {
        _offsetsByCall = false;
        return null;
      }
      debugPrint('mull: record_offsets refused ($e)');
      ErrorReporter.report(e, StackTrace.current, context: 'record_offsets');
    } catch (e) {
      debugPrint('mull: record_offsets failed ($e)');
    }
    return recorded;
  }

  /// Makes the server's shares for each row exactly what [byParent] says.
  ///
  /// An upsert can add and change shares but never remove one, so taking Dev
  /// out of a dinner left his old share on the server, the next pull put it
  /// back, and the split no longer added up to the bill — for everyone.
  ///
  /// Every row's shares go up in one request and every stale share goes in
  /// one more (split only to keep the URL short), rather than two requests
  /// per row. Each request is a transaction the server bumps the group's
  /// revision for and tells everyone in it about, so a trip's worth of
  /// expenses used to be dozens of "look again"s where two will do.
  Future<void> _replaceShares(String table, String parent, Map<String, Map<String, int>> byParent) async {
    if (byParent.isEmpty) return;
    final rows = [
      for (final MapEntry(key: id, value: shares) in byParent.entries)
        for (final share in shares.entries) {parent: id, 'member_id': share.key, 'amount': share.value},
    ];
    if (rows.isNotEmpty) await _client.from(table).upsert(rows);

    for (final filter in staleShareFilters(parent, byParent)) {
      await _client.from(table).delete().or(filter);
    }
  }

  /// The `or=` filters that match every share on the server that is not in
  /// [byParent], a few rows to each so the URL stays short.
  ///
  /// `not.in.()` with nothing in it would match every share of that row, which
  /// is what the old per-row delete did for a row with no shares; said
  /// plainly here.
  @visibleForTesting
  static List<String> staleShareFilters(String parent, Map<String, Map<String, int>> byParent) => [
    for (final run in chunked([
      for (final MapEntry(key: id, value: shares) in byParent.entries)
        shares.isEmpty
            ? '$parent.eq.$id'
            : 'and($parent.eq.$id,member_id.not.in.(${shares.keys.join(',')}))',
    ], maxLength: 4000))
      run.join(','),
  ];

  /// [clauses] in runs whose joined length stays under [maxLength].
  @visibleForTesting
  static Iterable<List<String>> chunked(List<String> clauses, {required int maxLength}) sync* {
    var run = <String>[];
    var length = 0;
    for (final clause in clauses) {
      if (run.isNotEmpty && length + clause.length + 1 > maxLength) {
        yield run;
        run = [];
        length = 0;
      }
      run.add(clause);
      length += clause.length + 1;
    }
    if (run.isNotEmpty) yield run;
  }

  /// Anything this phone has not managed to send yet: groups with unsent rows
  /// or deletions, and groups deleted outright.
  Future<void> _retryPending() async {
    if (!_live) return;
    for (final id in [..._store.pendingGroupDeletes]) {
      await deleteGroup(id);
    }
    for (final group in [..._store.groups.where((g) => g.hasPendingChanges)]) {
      await push(group.id);
    }
  }

  /// Passes on the deletions this phone made.
  ///
  /// Soft deletes where the table has a `deleted_at`, because a balance that
  /// changes should leave a trace. Members are removed outright — a seat is not
  /// history; the expenses referencing it are. Each kind is tried on its own,
  /// and anything that fails keeps its tombstone for the next push.
  Future<void> _applyTombstones(
    Group group, {
    required bool extended,
    required bool settlementExtras,
    bool poker = false,
  }) async {
    if (group.tombstones.isEmpty) return;
    final done = <Tombstone>[];

    // One request per kind. If it fails, each row is tried on its own, as it
    // always was, so one the server will not take — a seat still referenced,
    // a payment between two other people — never holds the rest back.
    Future<void> attempt(List<Tombstone> ts, Future<void> Function(List<String> ids) call) async {
      if (ts.isEmpty) return;
      try {
        await call([for (final t in ts) t.id]);
        done.addAll(ts);
        return;
      } catch (e) {
        if (ts.length == 1) {
          debugPrint('mull: could not delete ${ts.single.kind.name} ${ts.single.id} ($e)');
          return;
        }
      }
      for (final t in ts) {
        await attempt([t], call);
      }
    }

    // Forty ids to a request, the same batch the pull uses, so a big clear-out
    // never builds a URL too long for the gateway.
    Future<void> each(TombstoneKind kind, Future<void> Function(List<String> ids) call) async {
      final all = [for (final t in group.tombstones) if (t.kind == kind) t];
      for (var i = 0; i < all.length; i += 40) {
        await attempt(all.sublist(i, i + 40 > all.length ? all.length : i + 40), call);
      }
    }

    Future<void> softDelete(String table, List<String> ids) =>
        _client.from(table).update({'deleted_at': _stamp(DateTime.now())}).inFilter('id', ids);

    if (poker) await each(TombstoneKind.pokerGame, (ids) => softDelete('poker_games', ids));
    await each(TombstoneKind.expense, (ids) => softDelete('expenses', ids));
    if (extended) await each(TombstoneKind.recurring, (ids) => softDelete('recurring_expenses', ids));
    if (settlementExtras) await each(TombstoneKind.settlement, (ids) => softDelete('settlements', ids));
    if (poker) {
      await each(TombstoneKind.pokerCashOut, (ids) => softDelete('poker_cashouts', ids));
      await each(TombstoneKind.pokerBuyIn, (ids) => softDelete('poker_buyins', ids));
    }
    await each(TombstoneKind.member, (ids) => _client.from('members').delete().inFilter('id', ids));

    _store.clearTombstones(group, done);
  }

  /// An instant, said in a way Postgres cannot misread.
  ///
  /// `toIso8601String()` on a local time writes no offset, and Postgres reads
  /// a naive timestamp as UTC — so a delete made at 23:00 IST was stored five
  /// and a half hours in the future. Going through UTC puts the `Z` back on.
  static String _stamp(DateTime t) => t.toUtc().toIso8601String();

  /// A `date` column wants a date, not an instant. Sending the ISO timestamp
  /// works until someone in IST adds rent at half past midnight and it lands on
  /// the day before.
  static String _day(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';

  /// Soft delete: a balance that silently changes is a balance nobody trusts.
  ///
  /// Retried until it lands. It used to be tried once, and a delete made with
  /// no signal was forgotten and the group came back on the next pull.
  Future<void> deleteGroup(String groupId) async {
    if (!_live) return;
    await _exclusive(() async {
      if (!_store.pendingGroupDeletes.contains(groupId)) return;
      try {
        await _client.from('groups').update({'deleted_at': _stamp(DateTime.now())}).eq('id', groupId);
        _store.clearGroupDelete(groupId);
      } on PostgrestException catch (e) {
        debugPrint('mull: deleteGroup refused ($e)');
        // A refusal is final — the server has said this account may not. The
        // group comes back on the next pull, which is the truth.
        if (e.code == '42501') _store.clearGroupDelete(groupId);
      } catch (e) {
        debugPrint('mull: deleteGroup failed, will retry ($e)');
      }
    });
  }

  // --------------------------------------------------------------- realtime

  StreamSubscription<String>? _changes;

  /// Pulls when the server says a group changed, and catches up whenever the
  /// socket comes back.
  void listen() {
    if (!_live || _changes != null) return;
    final live = LiveChannel.instance;
    _changes = live.groupChanged.listen((_) => _bump());
    live.connected.addListener(_onConnection);
    live.open();
    _onConnection();
  }

  void _onConnection() {
    if (LiveChannel.instance.connected.value) {
      // Whatever happened while it was down came through nothing.
      _startPolling(_pollWhileLive);
      unawaited(pull());
    } else {
      _startPolling(_pollWhileDown);
    }
  }

  /// The backstop under realtime. Only runs while the app is in the
  /// foreground, because iOS suspends timers the moment it is not.
  void _startPolling(Duration every) {
    _poll?.cancel();
    _poll = Timer.periodic(every, (_) {
      if (_live) unawaited(pull());
    });
  }

  /// A push touches several rows in quick succession — an expense, then its
  /// shares — so coalesce the nudges into a single pull.
  void _bump() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 400), pull);
  }

  /// Brings everything back up after a spell in the background, and answers
  /// "is this current?" for a pull-to-refresh.
  ///
  /// The pull is awaited either way. It used to be skipped when the channel
  /// needed rebuilding, so a caller waiting on fresh data got none — and the
  /// schedules that add themselves ran against a copy that was out of date.
  Future<bool> resume() async {
    if (!_live) return !BackendConfig.isConfigured;
    if (_changes == null) listen();
    LiveChannel.instance.open();
    await pull();
    return _lastPullSucceeded;
  }

  Future<void> stop() async {
    _debounce?.cancel();
    _poll?.cancel();
    _poll = null;
    for (final t in _pushTimers.values) {
      t.cancel();
    }
    _pushTimers.clear();
    await _changes?.cancel();
    _changes = null;
    LiveChannel.instance.connected.removeListener(_onConnection);
  }
}
