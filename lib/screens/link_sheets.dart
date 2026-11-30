/// Links and QR codes, both ends.
///
/// Sending: [showMyLinkSheet] (become my friend) and [showGroupLinkSheet]
/// (join this group, and become my friend). Each is a QR code to hold up and
/// a link to send. Receiving: [showInviteSheet], which shows what a link is
/// before anything happens, and does it on one tap.
///
/// No scanner in the app on purpose: the link is a real web address, so the
/// phone's own camera (or Google Lens) opens Mull straight from the code.
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../data/models.dart';
import '../data/remote/invite_links.dart';
import '../data/store.dart';
import '../ui/sheet.dart';
import '../ui/tokens.dart';
import '../ui/widgets.dart';
import 'friends_sheet.dart' show showAddByEmailSheet;

String _first(String name) {
  final f = name.trim().split(RegExp(r'\s+')).first;
  return f.isEmpty ? 'them' : f;
}

Future<void> _share(String text) async {
  HapticFeedback.lightImpact();
  try {
    await SharePlus.instance.share(ShareParams(text: text));
  } catch (_) {
    // No share sheet (tests, a simulator without a host).
  }
}

void _copy(BuildContext context, String url) {
  Clipboard.setData(ClipboardData(text: url));
  HapticFeedback.selectionClick();
  Toast.show(context, 'Link copied');
}

/// The code itself: dark on white whatever the theme, because that is what
/// every camera reads first time, with a caption under it.
class _QrCard extends StatelessWidget {
  const _QrCard({required this.data, required this.caption});

  /// Null while loading, or when there is no link to show.
  final String? data;
  final String caption;

  @override
  Widget build(BuildContext context) {
    const size = 196.0;
    return Center(
      child: Container(
        padding: const EdgeInsets.fromLTRB(18, 18, 18, 14),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(26)),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox.square(
              dimension: size,
              child: data == null
                  ? const Center(child: SizedBox.square(dimension: 22, child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF1A1A1A))))
                  : QrImageView(
                      data: data!,
                      size: size,
                      padding: EdgeInsets.zero,
                      backgroundColor: Colors.white,
                      eyeStyle: const QrEyeStyle(eyeShape: QrEyeShape.square, color: Color(0xFF111111)),
                      dataModuleStyle: const QrDataModuleStyle(dataModuleShape: QrDataModuleShape.square, color: Color(0xFF111111)),
                      semanticsLabel: 'QR code for $caption',
                    ),
            ),
            const SizedBox(height: 10),
            Text(caption, style: ranade(13, color: const Color(0xFF333333)), maxLines: 1, overflow: TextOverflow.ellipsis),
          ],
        ),
      ),
    );
  }
}

/// A text button that asks twice, for things that break links already sent.
class _TwoTap extends StatefulWidget {
  const _TwoTap({required this.label, required this.confirm, required this.onConfirmed});
  final String label;
  final String confirm;
  final Future<void> Function() onConfirmed;

  @override
  State<_TwoTap> createState() => _TwoTapState();
}

class _TwoTapState extends State<_TwoTap> {
  bool _armed = false;
  bool _busy = false;
  Timer? _disarm;

  @override
  void dispose() {
    _disarm?.cancel();
    super.dispose();
  }

  Future<void> _tap() async {
    if (_busy) return;
    if (!_armed) {
      HapticFeedback.selectionClick();
      setState(() => _armed = true);
      _disarm = Timer(const Duration(seconds: 4), () {
        if (mounted) setState(() => _armed = false);
      });
      return;
    }
    _disarm?.cancel();
    setState(() => _busy = true);
    await widget.onConfirmed();
    if (mounted) {
      setState(() {
        _busy = false;
        _armed = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Pressable(
      onTap: _tap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text(
          _busy ? 'Working…' : (_armed ? widget.confirm : widget.label),
          textAlign: TextAlign.center,
          style: ranade(13, color: _armed ? c.ink : c.ink3, decoration: TextDecoration.underline),
        ),
      ),
    );
  }
}

// ------------------------------------------------------------------ my link

Future<void> showMyLinkSheet(BuildContext context) =>
    showMullSheet<void>(context, height: 680, builder: (_) => const _MyLinkSheet());

class _MyLinkSheet extends StatefulWidget {
  const _MyLinkSheet();

  @override
  State<_MyLinkSheet> createState() => _MyLinkSheetState();
}

class _MyLinkSheetState extends State<_MyLinkSheet> {
  String? _code;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool reset = false}) async {
    setState(() => _failed = false);
    final code = await InviteLinks.myLink(reset: reset);
    if (!mounted) return;
    setState(() {
      _code = code ?? _code;
      _failed = code == null;
    });
    if (reset && code != null) Toast.show(context, 'New link made. The old one no longer works.');
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final name = context.store.profile.name.trim();
    final url = _code == null ? null : InviteLinks.url(_code!).toString();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SheetHeader('Your link'),
        // The code and its note scroll; the buttons stay put. On a small
        // phone the two do not both fit.
        Expanded(
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 14),
                if (_failed && _code == null)
                  _Unavailable(onRetry: _load)
                else
                  _QrCard(data: url, caption: name.isEmpty ? 'Add me on Mull' : '$name on Mull'),
                Padding(
                  padding: const EdgeInsets.fromLTRB(30, 20, 30, 8),
                  child: Text(
                    'Anyone who scans this or opens your link can add you as a friend '
                    'in one tap. Their phone camera is enough to scan it.',
                    style: ranade(14, height: 1.6, color: c.ink3),
                  ),
                ),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
          child: PillButton(
            'Share link',
            onTap: url == null ? null : () => _share('Add me on Mull so we can split bills: $url'),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
          child: SecondaryButton('Copy link', onTap: url == null ? null : () => _copy(context, url)),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
          child: Pressable(
            onTap: () => showAddByEmailSheet(context),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                'Add by email instead',
                textAlign: TextAlign.center,
                style: ranade(13, color: c.ink2, decoration: TextDecoration.underline),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 22),
          child: _TwoTap(
            label: 'Reset link',
            confirm: 'Tap again: your old link will stop working',
            onConfirmed: () => _load(reset: true),
          ),
        ),
      ],
    );
  }
}

class _Unavailable extends StatelessWidget {
  const _Unavailable({required this.onRetry, this.message});
  final VoidCallback onRetry;
  final String? message;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Padding(
      padding: const EdgeInsets.fromLTRB(30, 30, 30, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            message ?? "Couldn't get a link. Check your connection.",
            style: MullType.body(c.ink),
          ),
          const SizedBox(height: 14),
          InlineButton('Try again', filled: false, onTap: onRetry),
        ],
      ),
    );
  }
}

// --------------------------------------------------------------- group link

Future<void> showGroupLinkSheet(BuildContext context, Group group) =>
    showMullSheet<void>(context, height: 680, builder: (_) => _GroupLinkSheet(group: group));

class _GroupLinkSheet extends StatefulWidget {
  const _GroupLinkSheet({required this.group});
  final Group group;

  @override
  State<_GroupLinkSheet> createState() => _GroupLinkSheetState();
}

class _GroupLinkSheetState extends State<_GroupLinkSheet> {
  GroupLink? _link;
  bool _failed = false;
  bool _switching = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _failed = false);
    final link = await InviteLinks.groupLink(widget.group.id);
    if (!mounted) return;
    setState(() {
      _link = link ?? _link;
      _failed = link == null;
    });
  }

  Future<void> _turn(bool on) async {
    setState(() => _switching = true);
    final link = await InviteLinks.setGroupLinks(widget.group.id, on: on);
    if (!mounted) return;
    setState(() {
      _switching = false;
      _link = link ?? _link;
    });
    if (link == null) Toast.show(context, "Couldn't change that. Check your connection.");
  }

  Future<void> _reset() async {
    final link = await InviteLinks.resetGroupLinks(widget.group.id);
    if (!mounted) return;
    if (link == null) return Toast.show(context, "Couldn't reset. Check your connection.");
    setState(() => _link = link);
    Toast.show(context, "Done. Everyone's old links to this group stop working.");
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final group = widget.group;
    final link = _link;
    final url = link?.code == null ? null : InviteLinks.url(link!.code!).toString();
    final off = link?.off ?? false;

    final Widget code;
    if (_failed && link == null) {
      code = _Unavailable(
        onRetry: _load,
        message: "Couldn't get a link. If this group is brand new, give it a moment to reach Mull, and check your connection.",
      );
    } else if (off) {
      code = Padding(
        padding: const EdgeInsets.fromLTRB(30, 30, 30, 0),
        child: Text(
          link!.admin
              ? 'Links to this group are off, so nobody can join with one.'
              : 'An admin has turned off links to this group.',
          style: MullType.body(c.ink),
        ),
      );
    } else {
      code = _QrCard(data: url, caption: group.title);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SheetHeader('Invite with a link'),
        Expanded(
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 14),
                code,
                if (!off)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(30, 20, 30, 0),
                    child: Text(
                      'Scanning this or opening the link puts them in ${group.title} and '
                      'makes you friends. Anyone already in here by name can take their '
                      'own seat.',
                      style: ranade(14, height: 1.6, color: c.ink3),
                    ),
                  ),
                if (link?.admin ?? false)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(30, 18, 24, 0),
                    child: Row(
                      children: [
                        Expanded(child: Text('Joining with a link', style: ranade(15, color: c.ink))),
                        MullToggle(
                          value: !off,
                          semanticLabel: 'Joining with a link',
                          onChanged: _switching ? (_) {} : _turn,
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
        if (!off) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
            child: PillButton(
              'Share link',
              onTap: url == null ? null : () => _share('Join "${group.title}" on Mull so we can split: $url'),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
            child: SecondaryButton('Copy link', onTap: url == null ? null : () => _copy(context, url)),
          ),
        ],
        if ((link?.admin ?? false) && !off)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 6, 20, 0),
            child: _TwoTap(
              label: "Reset everyone's links",
              confirm: 'Tap again: every link to this group will stop working',
              onConfirmed: _reset,
            ),
          ),
        const SizedBox(height: 22),
      ],
    );
  }
}

// ---------------------------------------------------------------- receiving

/// What someone sees when a Mull link opens the app.
Future<void> showInviteSheet(BuildContext context, String code) =>
    showMullSheet<void>(context, height: 620, builder: (_) => _InviteSheet(code: code));

class _InviteSheet extends StatefulWidget {
  const _InviteSheet({required this.code});
  final String code;

  @override
  State<_InviteSheet> createState() => _InviteSheetState();
}

class _InviteSheetState extends State<_InviteSheet> {
  InvitePreview? _preview;
  bool _busy = false;
  String? _error;

  /// The seat picked in a group that has some waiting. [_newHere] when the
  /// person says none of them is theirs. Nothing picked yet means the button
  /// waits: guessing "new" for the real Rahul would make a second Rahul.
  static const _newHere = '';
  String? _seat;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _preview = null;
      _error = null;
    });
    final preview = await InviteLinks.open(widget.code);
    if (mounted) setState(() => _preview = preview);
  }

  Future<void> _accept() async {
    final preview = _preview;
    setState(() {
      _busy = true;
      _error = null;
    });
    final seat = _seat == null || _seat == _newHere ? null : _seat;
    final result = await InviteLinks.accept(widget.code, seatId: seat);
    if (!mounted) return;
    if (result.error != null) {
      HapticFeedback.heavyImpact();
      if (seat != null) {
        _seat = null;
        await _load();
        if (!mounted) return;
      }
      setState(() {
        _busy = false;
        _error = result.error;
      });
      return;
    }
    HapticFeedback.mediumImpact();
    final store = context.readStore;
    final overlay = Overlay.of(context, rootOverlay: true);
    unawaited(store.pullNow());
    Navigator.of(context).pop();
    final message = switch (preview) {
      InviteFriend(:final name) => 'You and ${_first(name)} are friends now',
      InviteGroup(:final group) => "You're in $group",
      _ => 'Done',
    };
    Toast.showOn(overlay, message);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final preview = _preview;

    String header = 'Invite';
    String title = '';
    String body = '';
    String? cta;
    VoidCallback? onCta;
    Widget? extra;

    switch (preview) {
      case null:
        break;
      case InviteFailed(:final message):
        title = 'Not right now.';
        body = message;
        cta = 'Try again';
        onCta = _load;
      case InviteGone():
        title = 'This link no longer works.';
        body = 'It may have been reset. Ask whoever sent it for a new one.';
        cta = 'Done';
        onCta = () => Navigator.of(context).pop();
      case InviteSelf():
        title = "That's your own link.";
        body = 'Send it to the people you split with. When they open it, you are connected.';
        cta = 'Done';
        onCta = () => Navigator.of(context).pop();
      case InviteFriend(:final name, :final alreadyFriends):
        header = 'Add a friend';
        if (alreadyFriends) {
          title = 'You and ${_first(name)} are already friends.';
          cta = 'Done';
          onCta = () => Navigator.of(context).pop();
        } else {
          title = 'Add $name on Mull?';
          body = 'You will be friends straight away, so you can put each other in groups and settle up in one tap.';
          cta = 'Add ${_first(name)}';
          onCta = _accept;
        }
      case InviteGroup(:final group, :final name, :final off, :final member, :final people, :final seats):
        header = 'Join a group';
        if (member) {
          title = "You're already in $group.";
          cta = 'Done';
          onCta = () => Navigator.of(context).pop();
        } else if (off) {
          title = 'Links to $group are off.';
          body = 'An admin has turned them off. Ask ${_first(name)} to add you instead.';
          cta = 'Done';
          onCta = () => Navigator.of(context).pop();
        } else {
          title = 'Join $group?';
          body = '${_first(name)} invited you. You will be friends with ${_first(name)} too.'
              '${people.isEmpty ? '' : '\n\nIn it: ${people.join(', ')}.'}';
          cta = 'Join $group';
          onCta = seats.isNotEmpty && _seat == null ? null : _accept;
          if (seats.isNotEmpty) {
            extra = Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(30, 22, 30, 6),
                  child: Eyebrow('Are you one of these?', size: 10.5, tracking: .16),
                ),
                for (final s in seats)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    child: SelectionRow(
                      label: s.name,
                      detail: 'Their history becomes yours',
                      selected: _seat == s.id,
                      onTap: () => setState(() => _seat = s.id),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: SelectionRow(
                    label: "No, I'm new here",
                    selected: _seat == _newHere,
                    onTap: () => setState(() => _seat = _newHere),
                  ),
                ),
              ],
            );
          }
        }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetHeader(header),
        Expanded(
          child: preview == null
              ? Center(child: SizedBox.square(dimension: 22, child: CircularProgressIndicator(strokeWidth: 2, color: c.ink2)))
              : SingleChildScrollView(
                  physics: const BouncingScrollPhysics(),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(30, 18, 30, 0),
                        child: Text(title, style: MullType.statement(c.ink, size: 30)),
                      ),
                      if (body.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(30, 14, 30, 0),
                          child: Text(body, style: ranade(14, height: 1.6, color: c.ink3)),
                        ),
                      ?extra,
                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(30, 16, 30, 0),
                          child: Text(_error!, style: ranade(13, height: 1.5, color: c.ink)),
                        ),
                    ],
                  ),
                ),
        ),
        if (cta != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 30),
            child: PillButton(cta, busy: _busy, onTap: _busy ? null : onCta),
          ),
      ],
    );
  }
}
