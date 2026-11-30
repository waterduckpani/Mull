import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:in_app_review/in_app_review.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show AuthState;

import 'data/remote/auth_service.dart';
import 'data/remote/backend.dart';
import 'data/remote/error_reporter.dart';
import 'data/remote/groups_sync.dart';
import 'data/remote/invite_links.dart';
import 'data/remote/live_channel.dart';
import 'data/remote/push_service.dart';
import 'data/notices.dart';
import 'data/store.dart';
import 'screens/onboarding_flow.dart';
import 'screens/app_shell.dart';
import 'screens/link_sheets.dart' show showInviteSheet;
import 'screens/not_configured_screen.dart';
import 'ui/tokens.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);

  // The local store opens first and never waits on the network. A build with
  // no project wired up, or a phone with no signal, is a working Mull.
  final store = await MullStore.load();
  // `flutter run --dart-define=MULL_SAMPLE=true` starts with the mockup data.
  if (const bool.fromEnvironment('MULL_SAMPLE') && store.groups.isEmpty) store.loadSample();

  // Starts the few days Mull waits before it may ever ask for a rating.
  store.reviewAsk.seen(DateTime.now());
  store.onAskForReview = () {
    // After the confirm sheet has gone, so Apple's card lands on a calm screen
    // rather than on top of a closing sheet.
    Future.delayed(const Duration(milliseconds: 1400), () async {
      try {
        final review = InAppReview.instance;
        if (await review.isAvailable()) await review.requestReview();
      } catch (_) {
        // No store on this device (simulator, sideload). Nothing to ask.
      }
    });
  };

  await Backend.init();
  ErrorReporter.install();
  LiveChannel.instance.start();
  PushService.start();
  final sync = GroupsSync(store)
    ..attachTo(store)
    ..start();
  final notices = NoticesInbox()
    ..attachTo(store)
    ..start();

  runApp(MullApp(store: store, sync: sync, notices: notices));
}

class MullApp extends StatelessWidget {
  const MullApp({super.key, required this.store, this.sync, this.notices});

  final MullStore store;
  final GroupsSync? sync;
  final NoticesInbox? notices;

  @override
  Widget build(BuildContext context) {
    final app = StoreScope(
      store: store,
      child: _ThemeFollower(
        store: store,
        builder: (context, mode) => MaterialApp(
          title: 'Mull',
          debugShowCheckedModeBanner: false,
          themeMode: mode,
          theme: _lightTheme,
          darkTheme: _darkTheme,
          builder: (context, child) {
            final mq = MediaQuery.of(context);
            final dark = Theme.of(context).brightness == Brightness.dark;
            return AnnotatedRegion<SystemUiOverlayStyle>(
              value: dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
              child: MediaQuery(
                // Respect Dynamic Type, within what the layout can hold. The
                // ceiling was 1.25, which quietly ignored the larger text sizes
                // the people who most need them turn on.
                data: mq.copyWith(textScaler: mq.textScaler.clamp(minScaleFactor: .9, maxScaleFactor: 1.5)),
                child: child!,
              ),
            );
          },
          home: const _Root(),
        ),
      ),
    );

    // Outside StoreScope rather than inside it: the inbox has to survive the
    // theme rebuilding, and nothing in it depends on the ledger.
    final inbox = notices;
    return inbox == null ? app : NoticesScope(inbox: inbox, child: app);
  }
}

/// Built once. They are the same every time, and building them — twice, on
/// every change to the ledger — was the costliest thing a small edit did.
final _lightTheme = buildTheme(MullColors.light);
final _darkTheme = buildTheme(MullColors.dark);

/// Rebuilds the app around it when the theme setting changes, and only then.
///
/// It used to rebuild on every change to the store, which is every edit and
/// every row a sync acknowledges. Everything below that needs the ledger
/// listens to it through [StoreScope] already.
class _ThemeFollower extends StatefulWidget {
  const _ThemeFollower({required this.store, required this.builder});

  final MullStore store;
  final Widget Function(BuildContext context, ThemeMode mode) builder;

  @override
  State<_ThemeFollower> createState() => _ThemeFollowerState();
}

class _ThemeFollowerState extends State<_ThemeFollower> {
  late ThemeMode _mode = widget.store.profile.theme;

  @override
  void initState() {
    super.initState();
    widget.store.addListener(_follow);
  }

  @override
  void didUpdateWidget(_ThemeFollower old) {
    super.didUpdateWidget(old);
    if (old.store != widget.store) {
      old.store.removeListener(_follow);
      widget.store.addListener(_follow);
      _follow();
    }
  }

  void _follow() {
    final mode = widget.store.profile.theme;
    if (mode != _mode) setState(() => _mode = mode);
  }

  @override
  void dispose() {
    widget.store.removeListener(_follow);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _mode);
}

/// Sign in, then onboarding, then the app.
///
/// The gate is deliberate: groups are the point of Mull and they need an
/// account, so an install that has never signed in has nothing to show that is
/// worth showing. Once there *is* a session it is restored from disk at launch,
/// so a phone with no signal opens straight into the app — the gate only stops
/// someone who has never connected at all.
class _Root extends StatefulWidget {
  const _Root();

  @override
  State<_Root> createState() => _RootState();
}

class _RootState extends State<_Root> {
  StreamSubscription<AuthState>? _auth;
  StreamSubscription<Uri>? _links;

  /// A Mull link (www.mullapp.in/i/…) that opened the app, waiting for there
  /// to be someone signed in and set up to show it to. Someone who installs
  /// from a link signs up first; the link is still here when they finish.
  String? _pendingInvite;

  /// Only ever true in a build with no Supabase keys, where there is no door to
  /// stand at. Not a way past the gate in a real build.
  bool _skippedGate = false;

  @override
  void initState() {
    super.initState();
    if (Backend.isAvailable) {
      // Sign-in and sign-out both land here, which is what lets the sign-in
      // screen finish without navigating and the profile sheet sign you out
      // straight back to the door.
      _auth = Backend.client.auth.onAuthStateChange.listen((_) {
        if (mounted) setState(() {});
        unawaited(_adoptAccount());
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_adoptAccount()));
    if (BackendConfig.isConfigured) {
      // The stream carries the link the app was opened with as well as any
      // that arrive while it is running.
      try {
        _links = AppLinks().uriLinkStream.listen(_onLink, onError: (_) {});
      } catch (_) {
        // No platform side (tests). Links simply do nothing.
      }
    }
  }

  void _onLink(Uri uri) {
    final code = InviteLinks.codeIn(uri);
    if (code == null || !mounted) return;
    setState(() => _pendingInvite = code);
  }

  /// Shows the waiting link once the app proper is on screen.
  void _showPendingInvite() {
    final code = _pendingInvite;
    if (code == null || !mounted) return;
    _pendingInvite = null;
    unawaited(showInviteSheet(context, code));
  }

  /// Finishes onboarding for someone the account already knows.
  ///
  /// The gate asks two questions — is there a session, and has this install
  /// been set up — and only the first of them is about the person. A restored
  /// session sitting next to an empty `mull.json` is a real state: a reinstall
  /// keeps the keychain, and "start over" clears the file but not the session.
  /// Without this, both of those open on "what should we call you?" for
  /// somebody who answered that months ago.
  Future<void> _adoptAccount() async {
    if (!mounted || !Backend.isSignedIn) return;
    final store = StoreScope.read(context);
    if (store.profile.onboarded) return _healName(store);
    final account = await AuthService.fetchProfile();
    if (!mounted || account == null || account.name.trim().isEmpty) return;
    store.adoptAccount(name: account.name, upiId: account.upiId);
  }

  /// The account this launch has already checked has a name on the server.
  String? _nameCheckedFor;

  /// Puts this phone's name on an account that has none.
  ///
  /// Onboarding used to save the name once, at the very end, and never again
  /// if that one request failed — so there are accounts in use every day with
  /// an empty name on the server, which everybody else sees as a bare email.
  /// Once per account per launch: cheap, and it heals them without a prompt.
  Future<void> _healName(MullStore store) async {
    final user = Backend.user?.id;
    final name = store.profile.name.trim();
    if (user == null || _nameCheckedFor == user) return;
    _nameCheckedFor = user;
    final account = await AuthService.fetchProfile();
    if (account == null) {
      _nameCheckedFor = null; // offline; try again on the next auth event
      return;
    }
    if (account.name.trim().isNotEmpty) {
      // The other way round: this phone lost the name, the account kept it.
      if (name.isEmpty && mounted) store.updateProfile((p) => p.name = account.name.trim());
      return;
    }
    if (name.isEmpty) return; // the root is already asking for one
    if (!await AuthService.saveProfile(name: name)) _nameCheckedFor = null;
  }

  @override
  void dispose() {
    _auth?.cancel();
    _links?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Widget screen;
    if (!BackendConfig.isConfigured && !_skippedGate) {
      screen = NotConfiguredScreen(
        key: const ValueKey('unconfigured'),
        onContinue: () => setState(() => _skippedGate = true),
      );
    } else if ((BackendConfig.isConfigured && !Backend.isSignedIn) ||
        !context.store.profile.onboarded ||
        // Set up, but nameless: an older build let the name be cleared. The
        // flow opens on its name step for a signed-in account, so this asks
        // the one question and hands straight back.
        context.store.profile.name.trim().isEmpty) {
      // One flow covers both, because they are one flow: welcome, sign in, then
      // the three things Mull needs to know about you. It works out for itself
      // where to start, so a sign-out drops a returning user at the code step
      // rather than back at "here is what Mull is".
      screen = const OnboardingFlow(key: ValueKey('onboarding'));
    } else {
      screen = const AppShell(key: ValueKey('shell'));
      if (_pendingInvite != null) {
        // After the shell's own first frame and the switch into it, so the
        // sheet opens over the app rather than over the door it replaced.
        Future.delayed(const Duration(milliseconds: 650), _showPendingInvite);
      }
    }

    return AnimatedSwitcher(duration: const Duration(milliseconds: 500), child: screen);
  }
}
