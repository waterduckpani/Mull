import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:in_app_review/in_app_review.dart';

import '../core/links.dart';
import '../core/upi.dart';
import '../data/remote/auth_service.dart';
import '../data/remote/backend.dart';
import '../data/store.dart';
import '../ui/icons.dart';
import '../ui/sheet.dart';
import '../ui/tokens.dart';
import '../ui/page.dart';
import '../ui/widgets.dart';
import 'home/home_tab.dart' show showHowItWorks;
import 'upi_picker.dart';

/// A yes-or-no sheet for something that cannot be taken back.
Future<bool> _confirm(
  BuildContext context, {
  required String title,
  required String body,
  required String action,
}) async {
  final ok = await showMullSheet<bool>(
    context,
    fitContent: true,
    builder: (sheet) => Padding(
      padding: const EdgeInsets.fromLTRB(30, 30, 30, 26),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: excon(28, tracking: -.02, color: sheet.c.ink)),
          const SizedBox(height: 10),
          Text(body, style: ranade(14, height: 1.6, color: sheet.c.ink3)),
          const SizedBox(height: 24),
          PillButton(action, onTap: () => Navigator.of(sheet).pop(true)),
          const SizedBox(height: 8),
          SecondaryButton('Cancel', onTap: () => Navigator.of(sheet).pop(false)),
        ],
      ),
    ),
  );
  return ok == true;
}

/// Whether groups are shared with anyone, and the way in or out.
class _AccountRow extends StatefulWidget {
  const _AccountRow();

  @override
  State<_AccountRow> createState() => _AccountRowState();
}

class _AccountRowState extends State<_AccountRow> {
  @override
  Widget build(BuildContext context) {
    final c = context.c;

    if (!BackendConfig.isConfigured) {
      return Text(
        'This build has no server behind it, so groups stay on this phone.',
        style: ranade(13, height: 1.6, color: c.ink3),
      );
    }

    // Signing in is the gate, so by the time anyone reaches this sheet there is
    // an account. A null email here means the session went away underneath us.
    final email = Backend.user?.email ?? 'Not signed in';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Signed in as $email', style: ranade(13, height: 1.6, color: c.ink2)),
        const SizedBox(height: 4),
        Text('Your groups follow the account, not this phone.', style: ranade(11.5, color: c.ink3)),
        const SizedBox(height: 12),
        SecondaryButton(
          'Sign out',
          onTap: () async {
            final store = context.readStore;
            // Everything local goes with the account, so anything that has not
            // reached the server yet goes with it. Say so first.
            if (store.hasPendingChanges &&
                !await _confirm(
                  context,
                  title: 'Not everything has synced',
                  body: 'Some changes on this phone have not reached the server yet. '
                      'Signing out now loses them. Connect first to keep them.',
                  action: 'Sign out anyway',
                )) {
              return;
            }
            await AuthService.signOut();
            // Groups and the profile belong to the account, not the phone.
            // Leaving them behind showed the next person to sign in a ledger
            // that was not theirs, under your name and with your UPI ID in
            // their reminders.
            // No pop: this is a tab now, not a sheet. Popping took the home
            // screen off with it, and the app went blank while the sign-in
            // screen faded in. The root swaps the whole app out by itself.
            await store.forgetAccount();
          },
        ),
        const SizedBox(height: 8),
        SecondaryButton(
          'Delete account',
          onTap: () async {
            final store = context.readStore;
            if (!await _confirm(
              context,
              title: 'Delete your account?',
              body: 'Your account, friends and inbox are deleted. The groups you were '
                  'in keep their history for everyone else, under your name, with '
                  'no way left to reach or pay you. This cannot be undone.',
              action: 'Delete my account',
            )) {
              return;
            }
            final result = await AuthService.deleteAccount();
            if (!result.isOk) {
              if (context.mounted) Toast.show(context, result.error!);
              return;
            }
            HapticFeedback.heavyImpact();
            await store.forgetAccount();
          },
        ),
        const SizedBox(height: 18),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            for (final (label, page) in [
              ('Privacy', MullLinks.privacy),
              ('Terms', MullLinks.terms),
              ('Help', MullLinks.support),
            ])
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => MullLinks.open(page),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: Text(label, style: ranade(12.5, color: c.ink3)),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

/// The You tab: your name, how you get paid and how you pay, and the
/// account. It was a sheet behind your initial in the corner of the home
/// screen; it is a tab of its own now, and Friends moved to People.
class YouTabPage extends StatefulWidget {
  const YouTabPage({super.key, this.bottomInset = 0});

  /// Room under the content for the bar.
  final double bottomInset;

  @override
  State<YouTabPage> createState() => _YouTabPageState();
}

class _YouTabPageState extends State<YouTabPage> {
  late final _name = TextEditingController(text: context.readStore.profile.name);

  /// The server copy of your name, saved once typing stops. It never used to
  /// be saved from here at all, and the pull takes your seat's name from the
  /// account — so a rename snapped back within twenty seconds and nobody else
  /// ever saw it.
  Timer? _saveName;
  final _owner = Backend.user?.id;

  /// Focus on the name field, so leaving it empty can put the name back.
  final _nameFocus = FocusNode();

  /// Whether the field has been emptied. Your name is never actually cleared:
  /// it goes next to your share of every bill and into every reminder you
  /// send, and an empty one sent people " is waiting on ₹500".
  bool _nameEmpty = false;

  @override
  void initState() {
    super.initState();
    _nameFocus.addListener(() {
      if (_nameFocus.hasFocus || _name.text.trim().isNotEmpty) return;
      // Walked away from an empty field: the last good name comes back.
      _name.text = context.readStore.profile.name;
      setState(() => _nameEmpty = false);
    });
  }

  void _nameChanged(String value) {
    final name = value.trim();
    _saveName?.cancel();
    if (name.isEmpty) {
      if (!_nameEmpty) setState(() => _nameEmpty = true);
      return;
    }
    if (_nameEmpty) setState(() => _nameEmpty = false);
    context.readStore.updateProfile((p) => p.name = name);
    _saveName = Timer(const Duration(milliseconds: 700), () {
      if (_owner == Backend.user?.id) unawaited(AuthService.saveProfile(name: name));
    });
  }

  @override
  void dispose() {
    _nameFocus.dispose();
    // Closing the sheet mid-word still saves the word.
    if (_saveName?.isActive ?? false) {
      _saveName!.cancel();
      final name = _name.text.trim();
      if (name.isNotEmpty && _owner == Backend.user?.id) unawaited(AuthService.saveProfile(name: name));
    }
    _name.dispose();
    super.dispose();
  }

  /// Your own VPA — the one that goes into the summaries you send people.
  Future<void> _editUpi() async {
    final store = context.readStore;
    final controller = TextEditingController(text: store.profile.upiId ?? '');
    final saved = await showMullSheet<String>(
      context,
      height: 420,
      // People pay you at whatever is saved here, and a handle with a typo in
      // it either fails in their UPI app or pays somebody else.
      builder: (sheet) => ListenableBuilder(
        listenable: controller,
        builder: (sheet, _) {
          final typed = controller.text.trim();
          final looksRight = typed.isEmpty || isUpiId(typed);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SheetHeader('Your UPI ID'),
              Padding(
                padding: const EdgeInsets.fromLTRB(30, 12, 30, 0),
                child: BigField(
                  controller: controller,
                  autofocus: true,
                  size: 22,
                  hint: 'name@bank',
                  help: Text(
                    looksRight
                        ? 'Goes into the summaries you send, so people can pay you back.'
                        : "That doesn't look like a UPI ID. They usually read name@bank.",
                  ),
                ),
              ),
              const Spacer(),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 30),
                child: PillButton(
                  'Save',
                  onTap: looksRight ? () => Navigator.of(sheet).pop(controller.text) : null,
                ),
              ),
            ],
          );
        },
      ),
    );
    // After the sheet has finished leaving: it rebuilds against the controller
    // on its way out, and disposing it now threw on every Save.
    Future.delayed(const Duration(milliseconds: 600), controller.dispose);
    if (saved == null || !mounted) return;
    final value = saved.trim();
    final account = Backend.user?.id;
    if (account != null && !await AuthService.saveProfile(upiId: value)) {
      if (mounted) Toast.show(context, "Couldn't save the UPI ID. Please try again.");
      return;
    }
    if (account == Backend.user?.id) store.updateProfile((p) => p.upiId = value.isEmpty ? null : value);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final store = context.store;
    final p = store.profile;

    return MullPage(
      bottomInset: widget.bottomInset,
      glow: const GlowSpec(size: 420, top: -160, right: -150),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(30, 22, 30, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Eyebrow('You', size: 10.5, tracking: .18),
              const SizedBox(height: 6),
                BigField(
                  controller: _name,
                  focusNode: _nameFocus,
                  hint: 'Your name',
                  capitalization: TextCapitalization.words,
                  onChanged: _nameChanged,
                  help: Text(
                    switch (store.profile.name.trim()) {
                      _ when !_nameEmpty => 'The name people see next to your share of a bill.',
                      '' => 'You need a name. It goes next to your share of every bill.',
                      final kept => 'You need a name. Leave this empty and $kept stays.',
                    },
                  ),
                ),
                const SizedBox(height: 28),
                Stacked(
                  gap: 8,
                  children: [
                    FieldRow(
                      label: 'Your UPI ID',
                      value: p.upiId ?? 'Not set',
                      onTap: _editUpi,
                      trailing: MullIcon(
                        MullGlyph.chevronRight,
                        size: 14,
                        color: c.ink2,
                        strokeWidth: 1.8,
                      ),
                    ),
                    FieldRow(
                      label: 'Pay with',
                      value: UpiApp.byKey(p.payWith)?.label ?? 'Ask me',
                      onTap: () => chooseUpiApp(context, ask: true),
                      trailing: MullIcon(
                        MullGlyph.chevronRight,
                        size: 14,
                        color: c.ink2,
                        strokeWidth: 1.8,
                      ),
                    ),
                    FieldRow(
                      label: 'How it works',
                      value: 'A minute',
                      onTap: () => showHowItWorks(context),
                      trailing: MullIcon(
                        MullGlyph.chevronRight,
                        size: 14,
                        color: c.ink2,
                        strokeWidth: 1.8,
                      ),
                    ),
                    // Always here, for anyone who wants to leave a rating
                    // without waiting for Mull to ask.
                    FieldRow(
                      label: 'Rate Mull',
                      value: 'It helps friends find it',
                      onTap: () => InAppReview.instance.openStoreListing(appStoreId: '6814438714'),
                      trailing: MullIcon(
                        MullGlyph.chevronRight,
                        size: 14,
                        color: c.ink2,
                        strokeWidth: 1.8,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 30),
                const Eyebrow('Groups', size: 10.5, tracking: .18),
                const SizedBox(height: 12),
                const _AccountRow(),
                if (Backend.isSignedIn) ...[
                  const SizedBox(height: 30),
                  const Eyebrow('Reminders', size: 10.5, tracking: .18),
                  const SizedBox(height: 12),
                  const _NudgesCard(),
                ],
                const SizedBox(height: 30),
                const Eyebrow('Appearance', size: 10.5, tracking: .18),
                const SizedBox(height: 12),
                Segmented(
                  labels: const ['System', 'Light', 'Dark'],
                  index: switch (p.theme) {
                    ThemeMode.system => 0,
                    ThemeMode.light => 1,
                    ThemeMode.dark => 2,
                  },
                  onChanged: (i) => store.updateProfile((p) => p.theme = ThemeMode.values[[0, 1, 2][i]]),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// The one switch for everything Mull says on its own: rent coming due, money
/// owed in a group that has gone quiet, and a few getting-started tips in the
/// first weeks. Notifications caused by people (an expense, a payment, a
/// reminder from a friend) are not affected; iOS Settings covers those.
///
/// App Store guideline 4.5.4 wants a way to opt out inside the app; this is
/// it. The same setting stops the emails sent to people without notifications.
class _NudgesCard extends StatefulWidget {
  const _NudgesCard();

  @override
  State<_NudgesCard> createState() => _NudgesCardState();
}

class _NudgesCardState extends State<_NudgesCard> {
  /// On until the server says otherwise: that is the default it holds too.
  bool _on = true;
  bool _saving = false;
  bool _edited = false;

  @override
  void initState() {
    super.initState();
    AuthService.fetchNudges().then((on) {
      if (on != null && mounted && !_edited) setState(() => _on = on);
    });
  }

  Future<void> _set(bool on) async {
    HapticFeedback.selectionClick();
    if (_saving) return;
    _edited = true;
    setState(() {
      _saving = true;
      _on = on;
    });
    final saved = await AuthService.saveNudges(on);
    if (!mounted) return;
    setState(() => _saving = false);
    if (saved) return;
    if (!mounted) return;
    setState(() => _on = !on);
    Toast.show(context, "Couldn't save that. Check your connection and try again.");
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Container(
      padding: const EdgeInsets.fromLTRB(22, 18, 18, 20),
      decoration: BoxDecoration(color: c.quiet, borderRadius: BorderRadius.circular(22)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Reminders from Mull', style: MullType.cardTitle(c.ink, size: 16)),
                const SizedBox(height: 5),
                Text(
                  'Rent coming due, money you are owed, and a few tips while you set up. '
                  'One a day at most, in the evening.',
                  style: MullType.caption(c.ink3),
                ),
              ],
            ),
          ),
          const SizedBox(width: 16),
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: MullToggle(value: _on, onChanged: _set, semanticLabel: 'Reminders from Mull'),
          ),
        ],
      ),
    );
  }
}
