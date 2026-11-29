import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/notices.dart';
import 'package:mull/data/remote/notices_service.dart';
import 'package:mull/data/store.dart';

Notified notice(String id, {DateTime? readAt}) =>
    Notified(id: id, kind: NoticeKind.values.first, title: id, body: '', at: DateTime(2026, 11, 29), readAt: readAt);

void main() {
  test('a stale fetch does not bring back the dot for notices read here', () {
    final readHere = {'a': DateTime(2026, 11, 29, 10)};
    // The server has not caught up: it still says both are unread.
    final merged = NoticesInbox.keepReadHere([notice('a'), notice('b')], readHere);
    expect(merged.firstWhere((n) => n.id == 'a').unread, isFalse);
    expect(merged.firstWhere((n) => n.id == 'b').unread, isTrue, reason: 'new ones still count');
  });

  test('what the server already marked read stays read', () {
    final at = DateTime(2026, 11, 28);
    final merged = NoticesInbox.keepReadHere([notice('a', readAt: at)], const {});
    expect(merged.single.readAt, at);
  });
}
