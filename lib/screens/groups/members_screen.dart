/// Who is in a group, and who runs it.
///
/// This did not exist. Membership lived as a row of chips at the bottom of a
/// settings sheet, every seat looked identical, and the only honest answer to
/// "who added Kabir?" was "somebody did". Four people splitting real money
/// need a name against the decisions and a list they can point at.
///
/// Two roles and no more. Everything about the *ledger* — adding an expense,
/// settling up, confirming a payment — stays open to everyone, because that is
/// what being in a group is. Being an admin is about the group itself: its
/// name, its icon, who is in it, and whether it still exists.
library;

import 'package:flutter/material.dart';

import '../../core/money.dart';
import '../../data/models.dart';
import '../../data/store.dart';
import '../../ui/icons.dart';
import '../../ui/page.dart';
import '../../ui/sheet.dart';
import '../../ui/tokens.dart';
import '../../ui/widgets.dart';
import '../../data/remote/backend.dart';
import '../friends_sheet.dart';
import '../link_sheets.dart';
import 'create_group_flow.dart' show showAddSomeoneSheet;
import 'group_sheets.dart';

class GroupMembersScreen extends StatelessWidget {
  const GroupMembersScreen({super.key, required this.groupId, this.bottomInset = 0});

  final String groupId;

  /// Room under the content for the group screen's bar.
  final double bottomInset;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final store = context.store;
    final group = store.groupById(groupId);
    if (group == null) return const SizedBox.shrink();

    final youAreAdmin = group.youAreAdmin;
    final admins = group.admins.length;
    // Your own seat carries no account id locally — it is built from the
    // profile, which has none — so asking `isLinked` about yourself says no
    // and the header confidently reported you as not on Mull.
    final people = group.seated;
    final onMull = people.where((m) => m.isYou || m.isLinked).length;

    Future<void> addByHand() async {
      final name = await showAddSomeoneSheet(context);
      if (name == null || !context.mounted) return;
      store.addMember(group, name);
    }

    // One pop: this tab lives inside the group's own screen, and that is
    // what closes once the group is no longer on this phone.
    Future<void> leave() async {
      final nav = Navigator.of(context);
      if (await confirmLeaveGroup(context, group)) nav.pop();
    }

    Future<void> delete() async {
      final nav = Navigator.of(context);
      if (await confirmDeleteGroup(context, group)) nav.pop();
    }

    return MullPage(
      bottomInset: bottomInset,
      glow: const GlowSpec(size: 420, top: -160, right: -150),
      onRefresh: store.pullNow,
      header: const DetailBar(),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(Gutter.text, 22, Gutter.text, 0),
          child: Text(group.title, style: MullType.caption(c.ink3, size: 12.5)),
        ),
        PageTitle(
          group.isDirect ? 'Just you two' : 'People',
          subtitle: group.isDirect
              ? null
              : [
                  '${people.length} ${people.length == 1 ? 'person' : 'people'}',
                  '$admins ${admins == 1 ? 'admin' : 'admins'}',
                  if (onMull < people.length) '${people.length - onMull} not on Mull',
                ].join(' · '),
          padding: const EdgeInsets.fromLTRB(Gutter.text, 2, Gutter.text, 0),
        ),

        const SizedBox(height: 30),

        Stacked(
          gap: 8,
          padding: const EdgeInsets.symmetric(horizontal: Gutter.card),
          children: [
            for (final m in _ordered(group))
              _MemberRow(
                key: ValueKey(m.id),
                group: group,
                member: m,
                youAreAdmin: youAreAdmin,
              ),
          ],
        ),

        // Anyone in the group can invite with a link; an admin can turn the
        // links off or reset them from the same sheet.
        if (!group.isDirect && Backend.isSignedIn)
          Padding(
            padding: const EdgeInsets.fromLTRB(Gutter.card, 22, Gutter.card, 0),
            child: PillButton('Invite with a link or QR', onTap: () => showGroupLinkSheet(context, group)),
          ),
        if (youAreAdmin && !group.isDirect) ...[
          Padding(
            padding: EdgeInsets.fromLTRB(Gutter.card, Backend.isSignedIn ? 8 : 22, Gutter.card, 0),
            child: SecondaryButton(
              'Add people',
              glyph: MullGlyph.plus,
              onTap: () => addPeopleFromFriends(context, group),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(Gutter.text, 22, Gutter.text, 0),
            child: Pressable(
              onTap: addByHand,
              scale: .99,
              child: Row(
                children: [
                  MullIcon(MullGlyph.plus, size: 16, color: c.ink2, strokeWidth: 1.8),
                  const SizedBox(width: 12),
                  Flexible(child: Text('Add someone not on Mull', style: ranade(15, color: c.ink2))),
                ],
              ),
            ),
          ),
        ],

        Padding(
          padding: const EdgeInsets.fromLTRB(Gutter.text, 26, Gutter.text, 0),
          child: Text(
            group.isDirect
                ? 'A one-to-one ledger belongs to both of you. Either of you can '
                      'rename or delete it.'
                : youAreAdmin
                ? 'Admins rename the group, change its icon, add and remove '
                      'people, and delete it. Everyone can invite, add expenses and settle up.'
                : 'Everyone here can invite, add expenses and settle up. Renaming '
                      'the group and removing people is an admin’s job.',
            style: MullType.caption(c.ink3),
          ),
        ),

        // At the foot, where nobody taps them on the way to something else.
        // Everyone can leave a group; only an admin can delete one. A
        // one-to-one ledger is deleted, not left.
        const SizedBox(height: 26),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Gutter.card),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!group.isDirect || !youAreAdmin) SecondaryButton('Leave group', onTap: leave),
              if (youAreAdmin) ...[
                if (!group.isDirect) const SizedBox(height: 8),
                SecondaryButton(group.isDirect ? 'Delete this ledger' : 'Delete group', onTap: delete),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// Picks friends to add to [group], handing over a seat already kept for
/// someone by name when it is the same person. The People tab and the
/// Overview's "Who's in?" card both start here.
Future<void> addPeopleFromFriends(BuildContext context, Group group) async {
final store = context.readStore;
    final picked = await showFriendPicker(
      context,
      alreadyIn: {
        for (final m in group.members)
          if (m.userId != null) m.userId!,
      },
    );
    if (picked == null) return;
    for (final friend in picked) {
      final email = friend.email;
      final waiting = email == null ? null : store.seatWaitingFor(group, name: friend.label, email: email);
      if (waiting != null && context.mounted) {
        final theirs = waiting.sure ? true : await _isTheSamePerson(context, group, waiting.seat, friend.label);
        if (theirs == null) continue;
        if (theirs) {
          store.handSeatTo(group, waiting.seat, email!);
          if (context.mounted) {
            Toast.show(context, '${friend.label} gets ${store.shortName(waiting.seat)}\'s seat next time they open Mull');
          }
          continue;
        }
      }
      store.addFriendAsMember(
        group,
        userId: friend.userId!,
        name: friend.label,
        email: friend.email,
        upiId: friend.upiId,
      );
    }
  }

/// You first, then admins, then everyone else alphabetically. A list whose
/// order changes every time somebody pays for something is a list nobody can
/// find anyone in.
List<Member> _ordered(Group group) {
  final members = group.seated;
  members.sort((a, b) {
    if (a.isYou != b.isYou) return a.isYou ? -1 : 1;
    if (a.isAdmin != b.isAdmin) return a.isAdmin ? -1 : 1;
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  });
  return members;
}

class _MemberRow extends StatelessWidget {
  const _MemberRow({
    super.key,
    required this.group,
    required this.member,
    required this.youAreAdmin,
  });

  final Group group;
  final Member member;
  final bool youAreAdmin;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final store = context.store;
    // What they owe *you* here, not what they owe the group.
    //
    // "Sahil is owed ₹1,600" was the group's number against a name, which
    // almost everyone read as being about them and you. It can point the
    // opposite way to the truth: Sahil can be owed by the group while owing
    // you directly, and the screen said so with a straight face.
    // Your own row says what you owe here, which outranks what you are owed;
    // the two are never netted, because they are owed to different people.
    final balance = member.isYou
        ? (group.youOweHere > 0 ? -group.youOweHere : group.owedToYouHere)
        : group.pairBalanceWithYou(member.id);

    final standing = switch (null) {
      _ when !member.isYou && !member.isLinked => 'Not on Mull yet',
      _ when member.isAdmin => 'Admin',
      _ => 'Member',
    };

    return Pressable(
      onTap: () => showMemberSheet(context, group, member),
      scale: .985,
      child: Container(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
        decoration: surfaceOf(c, Lift.card, radius: BorderRadius.circular(24)),
        child: Row(
          children: [
            // Initials rather than a photo. There are no avatars anywhere in
            // Mull and adding one here would mean an upload, a crop and a
            // bucket for something read at 15 pixels.
            Container(
              width: 40,
              height: 40,
              alignment: Alignment.center,
              decoration: surfaceOf(c, Lift.low, radius: BorderRadius.circular(20)),
              child: Text(member.initials, style: ranade(13.5, color: c.ink2)),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          store.displayName(member),
                          style: MullType.cardTitle(c.ink, size: 16.5),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (member.isAdmin && !group.isDirect) ...[
                        const SizedBox(width: 8),
                        const _RoleTag('Admin'),
                      ],
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    [
                      if (group.isDirect || !member.isAdmin) standing,
                      if (!member.isYou && member.isLinked && member.upiId == null) 'no UPI ID yet',
                      if (!member.isYou && !member.isLinked && member.email != null) member.email!,
                    ].where((s) => s.isNotEmpty).join(' · '),
                    style: MullType.caption(c.ink3, size: 11.5),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            if (balance != 0)
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    member.isYou
                        ? (balance > 0 ? 'you get back' : 'you owe')
                        : (balance > 0 ? 'owes you' : 'you owe them'),
                    style: MullType.caption(c.ink3, size: 11),
                  ),
                  const SizedBox(height: 1),
                  Text(inr(balance.abs()), style: MullType.listAmount(c.ink)),
                ],
              )
            else
              Text('square', style: MullType.caption(c.ink3, size: 11.5)),
          ],
        ),
      ),
    );
  }
}

/// The word "Admin" against a name, in the only way this design allows: a
/// quiet pill, no colour.
class _RoleTag extends StatelessWidget {
  const _RoleTag(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(color: c.quiet, borderRadius: BorderRadius.circular(9)),
      child: Text(label.toUpperCase(), style: eyebrow(c.ink2, size: 9, tracking: .14)),
    );
  }
}

/// Asks whether a friend being added is the person a hand-added seat was for.
/// Null if the sheet was dismissed, which adds nobody.
Future<bool?> _isTheSamePerson(BuildContext context, Group group, Member seat, String friend) {
  final name = context.readStore.shortName(seat);
  return showMullSheet<bool>(
    context,
    fitContent: true,
    builder: (sheet) => Padding(
      padding: const EdgeInsets.fromLTRB(30, 30, 30, 26),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Is $friend the $name already here?', style: excon(28, tracking: -.02, color: sheet.c.ink)),
          const SizedBox(height: 10),
          Text(
            'If so, $name\'s seat becomes theirs, with everything already in it, '
            'the next time they open Mull. Adding them again would split their '
            'history across two people.',
            style: ranade(14, height: 1.6, color: sheet.c.ink3),
          ),
          const SizedBox(height: 24),
          PillButton('Yes, give them the seat', onTap: () => Navigator.of(sheet).pop(true)),
          const SizedBox(height: 8),
          SecondaryButton('No, someone else', onTap: () => Navigator.of(sheet).pop(false)),
        ],
      ),
    ),
  );
}
