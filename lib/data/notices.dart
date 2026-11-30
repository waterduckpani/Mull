/// Your inbox: what other people have told you.
///
/// Kept apart from [MullStore] on purpose. The store is the ledger, it is
/// written to disk on every edit, and it is the thing the app is *about*.
/// Notices are account state, they live on the server, and nothing is lost by
/// holding them only in memory — a fresh launch asks for them again.
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'remote/backend.dart';
import 'remote/live_channel.dart';
import 'remote/push_service.dart';
import 'remote/notices_service.dart';
import 'store.dart';

class NoticesInbox extends ChangeNotifier {
  final List<Notified> _all = [];
  StreamSubscription<AuthState>? _auth;
  StreamSubscription<Map<String, dynamic>>? _live;
  bool _loading = false;

  List<Notified> get all => List.unmodifiable(_all);
  int get unread => _all.where((n) => n.unread).length;
  bool get isLoading => _loading && _all.isEmpty;

  /// Raised for a notice that arrived while the app was open, so the shell can
  /// put it on screen. Only live arrivals: replaying the whole inbox as
  /// banners on every launch would be unusable.
  final ValueNotifier<Notified?> arrived = ValueNotifier(null);

  /// Sends what a local edit generated. Wired to the store's [MullStore.onNotice].
  void attachTo(MullStore store) => store
    ..onNotice = ((notice) => unawaited(NoticesService.send(notice)))
    ..sendNoticeNow = NoticesService.send;

  void start() {
    if (!Backend.isAvailable) return;
    final channel = LiveChannel.instance;
    // Only this account's notices ever reach its topic, so there is nothing
    // to filter here: the server sends a notice to its recipient and no one
    // else can join.
    _live = channel.notices.listen(_onNotice);
    // The icon's badge is the unread count, kept here so it is right the
    // moment the inbox is opened, not at the next push.
    addListener(_syncBadge);
    channel.connected.addListener(_onConnection);
    _auth = Backend.client.auth.onAuthStateChange.listen((state) async {
      final user = state.session?.user.id;
      if (user == _loadedFor) return;
      _generation++;
      _loadedFor = user;
      _loading = false;
      _all.clear();
      _readHere.clear();
      arrived.value = null;
      notifyListeners();
      if (user != null) {
        await refresh();
      }
    });
    if (Backend.isSignedIn) {
      _loadedFor = Backend.user?.id;
      unawaited(refresh());
    }
  }

  /// The account whose inbox was last loaded.
  String? _loadedFor;
  int _generation = 0;
  int _request = 0;
  bool _current(int generation) => generation == _generation && Backend.user?.id == _loadedFor;

  void _onNotice(Map<String, dynamic> row) {
    final Notified notice;
    try {
      notice = Notified.fromRow(row);
    } catch (e) {
      debugPrint('mull: unreadable notice ($e)');
      return;
    }
    if (_all.any((n) => n.id == notice.id)) return;
    _all.insert(0, notice);
    arrived.value = notice;
    notifyListeners();
  }

  int? _badge;

  void _syncBadge() {
    if (_badge == unread) return;
    _badge = unread;
    unawaited(PushService.setBadge(unread));
  }

  /// Whatever landed while the socket was down came through nothing.
  void _onConnection() {
    if (LiveChannel.instance.connected.value) unawaited(refresh());
  }

  Future<void> refresh() async {
    if (!Backend.isSignedIn) return;
    final generation = _generation;
    final request = ++_request;
    _loading = true;
    final fetched = await NoticesService.list();
    if (!_current(generation) || request != _request) return;
    _loading = false;
    // No answer is not an empty inbox. Keep what is here.
    if (fetched == null) {
      notifyListeners();
      return;
    }
    _all
      ..clear()
      ..addAll(keepReadHere(fetched, _readHere));
    notifyListeners();
  }

  /// Notices this phone has marked read, until the server says so too.
  ///
  /// Opening the inbox marks everything read and asks for a fresh copy at the
  /// same moment, and the copy often came back before the mark had landed —
  /// stale, every notice unread, and it replaced the list. The dot came back,
  /// and the bell took a second tap to clear.
  final Map<String, DateTime> _readHere = {};

  /// [fetched], with anything read on this phone shown read even if the
  /// server has not caught up.
  @visibleForTesting
  static List<Notified> keepReadHere(List<Notified> fetched, Map<String, DateTime> readHere) => [
    for (final n in fetched)
      if (n.unread && readHere[n.id] != null) n.markedRead(readHere[n.id]!) else n,
  ];

  /// The inbox was opened: everything in it is seen, including whatever the
  /// fresh fetch brings in, and the notifications sitting in the phone's
  /// notification centre go too — they are the same things, already read.
  Future<void> opened() async {
    unawaited(PushService.clearDelivered());
    final generation = _generation;
    await refresh();
    if (_current(generation)) await markAllRead();
  }

  /// Marks what is on screen as seen — both here and on the server, so the
  /// badge does not come back on the next pull or on the other device.
  Future<void> markAllRead() async {
    final fresh = [for (final n in _all) if (n.unread) n.id];
    // Plus any earlier mark that never reached the server.
    final ids = {...fresh, ..._readHere.keys}.toList();
    if (_all.isEmpty) return;
    final generation = _generation;
    final cutoff = _all.map((n) => n.at).reduce((a, b) => a.isAfter(b) ? a : b);
    final at = DateTime.now();
    for (final id in fresh) {
      _readHere[id] = at;
    }
    for (var i = 0; i < _all.length; i++) {
      if (_all[i].unread) _all[i] = _all[i].markedRead(at);
    }
    notifyListeners();
    // Kept in [_readHere] if this fails, so the next open sends it again.
    if (await NoticesService.markRead(cutoff) && _current(generation)) {
      for (final id in ids) {
        _readHere.remove(id);
      }
    }
  }

  @override
  void dispose() {
    _generation++;
    unawaited(_auth?.cancel());
    unawaited(_live?.cancel());
    LiveChannel.instance.connected.removeListener(_onConnection);
    arrived.dispose();
    super.dispose();
  }
}

/// Makes the inbox reachable from any widget, the way [StoreScope] does the
/// ledger.
class NoticesScope extends InheritedNotifier<NoticesInbox> {
  const NoticesScope({super.key, required NoticesInbox inbox, required super.child})
    : super(notifier: inbox);

  static NoticesInbox? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<NoticesScope>()?.notifier;

  static NoticesInbox? read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<NoticesScope>()?.notifier;
}

extension NoticesContext on BuildContext {
  /// Null in tests and previews that do not wrap a scope — every caller has to
  /// cope with an app that simply has no inbox.
  NoticesInbox? get notices => NoticesScope.of(this);
  NoticesInbox? get readNotices => NoticesScope.read(this);
}
