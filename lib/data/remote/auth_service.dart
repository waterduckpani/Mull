/// Signing in, by a six-digit code sent to an email address.
///
/// A code rather than a magic link: a link has to leave the app, come back
/// through a custom URL scheme and land on the right screen, and every step of
/// that is somewhere a login can get lost. A code is typed where you already
/// are. Supabase sends one as long as the confirmation template contains
/// `{{ .Token }}`.
library;

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'backend.dart';
import 'push_service.dart';

enum AuthStep { enterEmail, enterCode, signedIn }

class AuthResult {
  const AuthResult.ok() : error = null;
  const AuthResult.failed(this.error);

  final String? error;
  bool get isOk => error == null;
}

class AuthService {
  /// The account Apple's reviewers sign in with.
  ///
  /// App Review cannot receive a code sent to an address it does not own, so
  /// this one address skips the email: its "code" is the account's password,
  /// which lives in the review notes in App Store Connect and nowhere in this
  /// app. Knowing the address gets you nothing without it. The account holds
  /// seeded demo groups and shares nothing with anybody real; see
  /// `tool/review-account.sh`.
  static const reviewEmail = 'review@mull.oblunestudio.com';

  static bool isReview(String email) => email.trim().toLowerCase() == reviewEmail;

  /// Sends a fresh code. Also used to resend.
  static Future<AuthResult> sendCode(String email) async {
    final address = email.trim().toLowerCase();
    if (!_looksLikeEmail(address)) {
      return const AuthResult.failed("That doesn't look like an email address.");
    }
    if (!Backend.isAvailable) return const AuthResult.failed(_noBackend);
    // Nothing to send. The code step asks for the review code instead.
    if (isReview(address)) return const AuthResult.ok();

    try {
      await Backend.client.auth.signInWithOtp(email: address, shouldCreateUser: true);
      return const AuthResult.ok();
    } on AuthException catch (e) {
      debugPrint('mull: sendCode refused (${e.statusCode} ${e.code} ${e.message})');
      return AuthResult.failed(sendError(e));
    } catch (e) {
      debugPrint('mull: sendCode failed ($e)');
      return const AuthResult.failed(_offline);
    }
  }

  /// Exchanges the code for a session, then claims any seat that was waiting.
  static Future<AuthResult> verify({required String email, required String code}) async {
    if (!Backend.isAvailable) return const AuthResult.failed(_noBackend);
    if (isReview(email)) return _verifyReview(code);
    final digits = code.replaceAll(RegExp(r'\D'), '');
    if (digits.length < 6) return const AuthResult.failed('The code is six digits.');

    final address = email.trim().toLowerCase();
    try {
      // Supabase sends a first-time address the "Confirm signup" template and a
      // returning one "Magic Link", and the two mint different token types. The
      // user has no idea which they got, so try the common one and fall back
      // rather than telling them a perfectly good code is wrong.
      try {
        await Backend.client.auth.verifyOTP(email: address, token: digits, type: OtpType.email);
      } on AuthException catch (e) {
        // Rate limited is not "wrong type": a second call only digs deeper.
        if (_rateLimited(e)) rethrow;
        await Backend.client.auth.verifyOTP(email: address, token: digits, type: OtpType.signup);
      }
      // Seats are claimed by GroupsSync, not here. A successful verify makes a
      // session appear, which wakes the sync's auth listener, which claims and
      // *then* pulls. Claiming here as well would race that pull rather than
      // precede it — the seat would land after the data it should have been in.
      return const AuthResult.ok();
    } on AuthException catch (e) {
      debugPrint('mull: verify refused (${e.statusCode} ${e.code} ${e.message})');
      return AuthResult.failed(verifyError(e));
    } catch (e) {
      debugPrint('mull: verify failed ($e)');
      return const AuthResult.failed(_offline);
    }
  }

  /// Takes ownership of everything that was waiting on this address: group
  /// seats, and friend requests sent before there was an account to send them
  /// to.
  ///
  /// This is what lets someone add you to a flat before you have heard of
  /// Mull: the seat sits there holding your share, and signing up collects it.
  ///
  /// Null if the server could not be reached, so the caller can try again.
  static Future<({int seats, int friends})?> claimSeats() async {
    if (!Backend.isAvailable) return (seats: 0, friends: 0);
    try {
      final claimed = await Backend.client.rpc('claim_invitations');
      final map = claimed as Map<String, dynamic>?;
      return (
        seats: (map?['seats'] as num?)?.toInt() ?? 0,
        friends: (map?['friends'] as num?)?.toInt() ?? 0,
      );
    } catch (e) {
      debugPrint('mull: claim_invitations failed ($e)');
      return null;
    }
  }

  /// The profile row behind the current session.
  ///
  /// This is what tells a returning user apart from a new one, and it has to
  /// come off the server because the flag the app used to ask — `onboarded` in
  /// `mull.json` — is a fact about *this install*, not about the account. A new
  /// phone, a reinstall or a "start over" all clear it, and every one of those
  /// used to drop someone who has been using Mull for months back into "what
  /// should we call you?".
  ///
  /// A brand new account has a row too, created by the signup trigger, with an
  /// empty name. So the question is not "is there a profile" but "does it know
  /// who you are yet".
  static Future<({String name, String? upiId})?> fetchProfile() async {
    final id = Backend.user?.id;
    if (id == null) return null;
    try {
      final row = await Backend.client
          .from('profiles')
          .select('name, upi_id')
          .eq('id', id)
          .maybeSingle();
      if (row == null) return null;
      return (
        name: (row['name'] as String?) ?? '',
        upiId: (row['upi_id'] as String?)?.trim().isEmpty ?? true
            ? null
            : (row['upi_id'] as String).trim(),
      );
    } catch (e) {
      debugPrint('mull: fetchProfile failed ($e)');
      return null;
    }
  }

  static Future<AuthResult> _verifyReview(String code) async {
    try {
      // Seats are claimed by GroupsSync once the session appears, as below.
      await Backend.client.auth.signInWithPassword(email: reviewEmail, password: code.trim());
      return const AuthResult.ok();
    } on AuthException catch (e) {
      debugPrint('mull: review sign-in failed (${e.message})');
      return const AuthResult.failed("That review code didn't match.");
    } catch (e) {
      debugPrint('mull: review sign-in failed ($e)');
      return const AuthResult.failed(_offline);
    }
  }

  static Future<void> signOut() async {
    if (!Backend.isAvailable) return;
    // First, while the session can still say whose token this is. A phone
    // handed back to its owner should not keep buzzing with your ledgers.
    await PushService.forget();
    try {
      await Backend.client.auth.signOut();
    } catch (e) {
      debugPrint('mull: signOut failed ($e)');
    }
  }

  /// Deletes the account, server side, then ends the session.
  ///
  /// The ledgers other people share with you stay — they are their history
  /// too — with your seats left under your name and every way of reaching or
  /// paying you removed. See `delete_my_account()` in the 2026-09-21 migration.
  static Future<AuthResult> deleteAccount() async {
    if (!Backend.isAvailable || Backend.user == null) return const AuthResult.failed(_noBackend);
    try {
      await Backend.client.rpc('delete_my_account');
    } catch (e) {
      debugPrint('mull: delete_my_account failed ($e)');
      return const AuthResult.failed(_offline);
    }
    await signOut();
    return const AuthResult.ok();
  }

  /// Keeps the profile row in step with what the user has told the app.
  ///
  /// An empty name is never sent: an account without a name shows up in other
  /// people's lists as a bare email, and reminders go out as " is waiting".
  /// False when it did not land, so a caller can try again.
  static Future<bool> saveProfile({String? name, String? upiId}) async {
    final id = Backend.user?.id;
    if (id == null) return false;
    final cleanName = name?.trim();
    final fields = {
      if (cleanName != null && cleanName.isNotEmpty) 'name': cleanName,
      if (upiId != null) 'upi_id': upiId.trim().isEmpty ? null : upiId.trim(),
    };
    if (fields.isEmpty) return true;
    try {
      await Backend.client.from('profiles').update(fields).eq('id', id);
      return true;
    } catch (e) {
      debugPrint('mull: saveProfile failed ($e)');
      return false;
    }
  }

  /// Whether Mull may send its own reminders (rent due, money owed in a quiet
  /// group, getting-started tips): `profiles.nudges`, which the server's
  /// run_nudges() checks every evening. Null when it could not be read.
  static Future<bool?> fetchNudges() async {
    final id = Backend.user?.id;
    if (id == null) return null;
    try {
      final row = await Backend.client.from('profiles').select('nudges').eq('id', id).maybeSingle();
      return row?['nudges'] as bool?;
    } catch (e) {
      debugPrint('mull: fetchNudges failed ($e)');
      return null;
    }
  }

  static Future<bool> saveNudges(bool on) async {
    final id = Backend.user?.id;
    if (id == null) return false;
    try {
      await Backend.client.from('profiles').update({'nudges': on}).eq('id', id);
      return true;
    } catch (e) {
      debugPrint('mull: saveNudges failed ($e)');
      return false;
    }
  }

  static const _noBackend = 'Mull is not connected to a server in this build.';
  static const _offline = "Couldn't reach Mull. Check your connection and try again.";

  static final _email = RegExp(r'^[^@\s]+@[^@\s.]+\.[^@\s]{2,}$');

  static bool _looksLikeEmail(String value) => _email.hasMatch(value);

  /// What went wrong asking for a code, in words for people.
  ///
  /// Kept apart from [verifyError] on purpose. They used to share one mapper
  /// that turned anything containing "invalid" into "that code didn't work" —
  /// and Supabase refuses a bad address with "Email address … is invalid", so
  /// a typo in the email was reported as a wrong code, on the email screen.
  @visibleForTesting
  static String sendError(AuthException e) {
    final message = e.message.toLowerCase();
    final code = e.code ?? '';
    if (code == 'email_address_invalid' ||
        code == 'validation_failed' ||
        (message.contains('email') && (message.contains('invalid') || message.contains('validate')))) {
      return "That email address doesn't work. Check it for typos.";
    }
    // The per-address gap between codes: "you can only request this after
    // 42 seconds". Say the number rather than a vague "later".
    final wait = RegExp(r'after (\d+) seconds?').firstMatch(message);
    if (wait != null) return 'Wait ${wait.group(1)} seconds, then send another code.';
    if (code.startsWith('over_') || message.contains('rate limit') || e.statusCode == '429') {
      return 'Too many codes sent. Give it a few minutes.';
    }
    if (code == 'signup_disabled') return 'New accounts are paused right now. Try again later.';
    return "Couldn't send a code. Try again.";
  }

  /// What went wrong checking a code.
  @visibleForTesting
  static String verifyError(AuthException e) {
    final message = e.message.toLowerCase();
    if (e.statusCode == '429' || (e.code ?? '').startsWith('over_') || message.contains('rate limit')) {
      return 'Too many tries. Give it a minute.';
    }
    // Supabase says "Token has expired or is invalid" for both, and a resend
    // retires every earlier code, so the usual cause is an older email.
    return "That code didn't work. Use the one in the newest email, or send a new one.";
  }

  static bool _rateLimited(AuthException e) =>
      e.statusCode == '429' || (e.code ?? '').startsWith('over_');
}
