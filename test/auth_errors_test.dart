import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/remote/auth_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  group('sending a code', () {
    test('a rejected address says the address is wrong, not the code', () {
      for (final e in [
        const AuthException('Email address "a@example.com" is invalid', code: 'email_address_invalid', statusCode: '400'),
        const AuthException('Unable to validate email address: invalid format', code: 'validation_failed', statusCode: '400'),
        const AuthException('Email address "x" is invalid', statusCode: '400'),
      ]) {
        final message = AuthService.sendError(e);
        expect(message, contains('email address'), reason: e.message);
        expect(message, isNot(contains('code')), reason: e.message);
      }
    });

    test('asking again too soon says how long to wait', () {
      const e = AuthException(
        'For security purposes, you can only request this after 42 seconds.',
        code: 'over_email_send_rate_limit',
        statusCode: '429',
      );
      expect(AuthService.sendError(e), 'Wait 42 seconds, then send another code.');
    });

    test('the hourly email cap reads as a pause', () {
      const e = AuthException('email rate limit exceeded', code: 'over_email_send_rate_limit', statusCode: '429');
      expect(AuthService.sendError(e), 'Too many codes sent. Give it a few minutes.');
    });
  });

  group('checking a code', () {
    test('an expired or wrong code says so', () {
      const e = AuthException('Token has expired or is invalid', code: 'otp_expired', statusCode: '403');
      expect(AuthService.verifyError(e), contains("code didn't work"));
    });

    test('too many tries says to wait', () {
      const e = AuthException('Request rate limit reached', code: 'over_request_rate_limit', statusCode: '429');
      expect(AuthService.verifyError(e), 'Too many tries. Give it a minute.');
    });
  });
}
