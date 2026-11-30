/// Links and QR codes that add a friend or join a group in one tap.
///
/// Everyone has a link (`www.mullapp.in/i/<code>`), and a link to each group
/// they are in. Opening one shows what it is ([InviteLinks.open]); tapping
/// Add or Join does it ([InviteLinks.accept]). The server holds every rule —
/// see `20261129140000_invite_links.sql` — so this is only the wire.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'auth_service.dart';
import 'backend.dart';
import 'friends_service.dart';

/// A seat already in a group that whoever opens the link may take as theirs:
/// someone added by hand before they were on Mull, or the seat they left.
class OpenSeat {
  const OpenSeat({required this.id, required this.name});
  final String id;
  final String name;
}

/// What a link turned out to be.
sealed class InvitePreview {
  const InvitePreview();
}

/// Reset, made up, from someone who blocked you, or its sharer left the group.
/// One answer for all of them, on purpose.
class InviteGone extends InvitePreview {
  const InviteGone();
}

class InviteSelf extends InvitePreview {
  const InviteSelf();
}

class InviteFriend extends InvitePreview {
  const InviteFriend({required this.name, required this.alreadyFriends});
  final String name;
  final bool alreadyFriends;
}

class InviteGroup extends InvitePreview {
  const InviteGroup({
    required this.groupId,
    required this.group,
    required this.name,
    required this.off,
    required this.member,
    required this.people,
    required this.seats,
  });
  final String groupId;
  final String group;

  /// Who shared it.
  final String name;

  /// An admin has turned the group's links off.
  final bool off;

  /// You are in it already.
  final bool member;
  final List<String> people;
  final List<OpenSeat> seats;
}

/// Something went wrong reaching the server; [message] is for the screen.
class InviteFailed extends InvitePreview {
  const InviteFailed(this.message);
  final String message;
}

/// Your link to a group: [code] is null while an admin has links off.
typedef GroupLink = ({String? code, bool off, bool admin});

class InviteLinks {
  static const host = 'www.mullapp.in';

  static Uri url(String code) => Uri.https(host, '/i/$code');

  /// The code in a Mull link, or null if [uri] is not one. Takes the bare
  /// domain too, and a link pasted with a trailing slash or a query.
  static String? codeIn(Uri uri) {
    final h = uri.host.toLowerCase();
    if (h != host && h != 'mullapp.in') return null;
    final parts = uri.pathSegments.where((p) => p.isNotEmpty).toList();
    if (parts.length != 2 || parts.first != 'i') return null;
    final code = parts[1].toLowerCase();
    return RegExp(r'^[a-z2-9]{10}$').hasMatch(code) ? code : null;
  }

  /// The code a Play install carried in its referrer, as `i=<code>` among
  /// the usual campaign fields. Null for an install that came from anywhere
  /// else. The App Store carries nothing, so iOS asks for a second tap.
  static String? codeInReferrer(String referrer) {
    final raw = Uri.splitQueryString(referrer.trim())['i']?.toLowerCase();
    return raw != null && RegExp(r'^[a-z2-9]{10}$').hasMatch(raw) ? raw : null;
  }

  /// The code this install came from, once: Android hands the Play referrer
  /// over on the first launch and never again. Null everywhere else.
  static Future<String?> fromInstallReferrer() async {
    if (defaultTargetPlatform != TargetPlatform.android) return null;
    try {
      final referrer = await const MethodChannel('mull/referrer').invokeMethod<String>('take');
      return referrer == null ? null : codeInReferrer(referrer);
    } catch (e) {
      debugPrint('mull: install referrer unavailable ($e)');
      return null;
    }
  }

  /// The same, from text someone pasted.
  static String? codeInText(String text) {
    final match = RegExp(r'(?:https?://)?(?:www\.)?mullapp\.in/i/[A-Za-z0-9]+/?', caseSensitive: false).firstMatch(text);
    if (match == null) return null;
    final raw = match.group(0)!;
    return codeIn(Uri.parse(raw.startsWith('http') ? raw : 'https://$raw'));
  }

  static Future<String?> myLink({bool reset = false}) async {
    if (!Backend.isSignedIn) return null;
    try {
      return await Backend.client.rpc(reset ? 'reset_my_invite_link' : 'my_invite_link') as String;
    } catch (e) {
      debugPrint('mull: my link failed ($e)');
      return null;
    }
  }

  static GroupLink _groupLink(dynamic row) {
    final m = row as Map<String, dynamic>;
    return (code: m['code'] as String?, off: m['off'] as bool? ?? false, admin: m['admin'] as bool? ?? false);
  }

  /// Null when it could not be had: offline, or a group the server has not
  /// heard of yet.
  static Future<GroupLink?> groupLink(String groupId) async {
    if (!Backend.isSignedIn) return null;
    try {
      return _groupLink(await Backend.client.rpc('group_invite_link', params: {'target': groupId}));
    } catch (e) {
      debugPrint('mull: group link failed ($e)');
      return null;
    }
  }

  static Future<GroupLink?> setGroupLinks(String groupId, {required bool on}) async {
    try {
      return _groupLink(await Backend.client.rpc('set_group_links', params: {'target': groupId, 'turn_on': on}));
    } catch (e) {
      debugPrint('mull: set group links failed ($e)');
      return null;
    }
  }

  static Future<GroupLink?> resetGroupLinks(String groupId) async {
    try {
      return _groupLink(await Backend.client.rpc('reset_group_links', params: {'target': groupId}));
    } catch (e) {
      debugPrint('mull: reset group links failed ($e)');
      return null;
    }
  }

  static String _failure(Object e) => e is PostgrestException && e.code == '54000'
      ? "That's a lot of links for one day. Try again tomorrow."
      : "Couldn't reach Mull. Check your connection and try again.";

  static Future<InvitePreview> open(String code) async {
    try {
      final m = await Backend.client.rpc('open_invite_link', params: {'link': code}) as Map<String, dynamic>;
      return switch (m['kind']) {
        'self' => const InviteSelf(),
        'friend' => InviteFriend(name: m['name'] as String, alreadyFriends: m['friends'] as bool? ?? false),
        'group' => InviteGroup(
          groupId: m['group_id'] as String,
          group: m['group'] as String,
          name: m['name'] as String,
          off: m['off'] as bool? ?? false,
          member: m['member'] as bool? ?? false,
          people: [for (final p in (m['people'] as List? ?? const [])) p as String],
          seats: [
            for (final s in (m['seats'] as List? ?? const []))
              OpenSeat(id: (s as Map)['id'] as String, name: s['name'] as String),
          ],
        ),
        _ => const InviteGone(),
      };
    } catch (e) {
      debugPrint('mull: open link failed ($e)');
      return InviteFailed(_failure(e));
    }
  }

  /// Does what the link says. Returns null when it worked, else what to say.
  static Future<({String? error, String? groupId})> accept(String code, {String? seatId}) async {
    try {
      final m = await Backend.client.rpc(
        'accept_invite_link',
        params: {'link': code, 'seat': seatId},
      ) as Map<String, dynamic>;
      final kind = m['kind'] as String?;
      FriendsService.changes.value++;
      if (kind == 'friend') await AuthService.claimSeats();
      return switch (kind) {
        'friend' || 'group' => (error: null, groupId: m['group_id'] as String?),
        'off' => (error: 'An admin has turned off links for this group.', groupId: null),
        'self' => (error: 'That is your own link.', groupId: null),
        _ => (error: 'This link no longer works. Ask for a new one.', groupId: null),
      };
    } on PostgrestException catch (e) {
      debugPrint('mull: accept link failed ($e)');
      if (e.code == '23514') return (error: 'Someone just took that seat. Pick another, or join as new.', groupId: null);
      return (error: _failure(e), groupId: null);
    } catch (e) {
      debugPrint('mull: accept link failed ($e)');
      return (error: _failure(e), groupId: null);
    }
  }
}
