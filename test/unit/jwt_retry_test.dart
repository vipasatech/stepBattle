import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:stepbattle/utils/jwt_retry.dart';

void main() {
  group('isJwtExpiredError', () {
    test('matches the PostgREST expiry code', () {
      expect(
        isJwtExpiredError(
          PostgrestException(message: 'JWT expired', code: 'PGRST303'),
        ),
        isTrue,
      );
    });

    test('matches a PostgrestException by message when the code differs', () {
      expect(
        isJwtExpiredError(
          PostgrestException(message: 'JWT expired', code: '401'),
        ),
        isTrue,
      );
    });

    test('matches the stringified form from a wrapped error', () {
      // What the step pipeline actually logged on 2026-12-13.
      expect(
        isJwtExpiredError(
          Exception(
            'PostgrestException(message: JWT expired, code: PGRST303, '
            'details: Unauthorized, hint: null)',
          ),
        ),
        isTrue,
      );
    });

    test('is case-insensitive', () {
      expect(isJwtExpiredError(Exception('jwt expired')), isTrue);
      expect(isJwtExpiredError(Exception('JWT IS EXPIRED')), isTrue);
    });

    // CRITICAL: a dead refresh token must NOT be retried. Refreshing on
    // it burns a rotated token and can trip Supabase's reuse-detection,
    // which signs the user out.
    test('does NOT match a dead refresh token', () {
      for (final m in [
        'Invalid Refresh Token: Already Used',
        'refresh_token_not_found',
        // The case the dead-token guard actually exists for: GoTrue can
        // report the dead refresh token AND mention the expired access
        // token in one message. Without the guard the substring match
        // on "jwt expired" wins and we'd retry — burning a rotated
        // refresh token and risking the reuse-detection sign-out.
        'AuthApiException(message: Invalid Refresh Token: Already Used, '
            'statusCode: 400) while renewing a jwt expired session',
        'refresh_token_not_found (jwt expired)',
      ]) {
        expect(isJwtExpiredError(Exception(m)), isFalse, reason: m);
      }
    });

    test('does NOT match unrelated failures', () {
      for (final m in [
        'not_pending_participant',
        'SocketException: Failed host lookup',
        'permission denied for table step_logs',
        'insufficient_xp',
        'duplicate key value violates unique constraint',
      ]) {
        expect(isJwtExpiredError(Exception(m)), isFalse, reason: m);
      }
    });

    test('does not match a PostgrestException for an ordinary RLS denial', () {
      expect(
        isJwtExpiredError(
          PostgrestException(
            message: 'new row violates row-level security policy',
            code: '42501',
          ),
        ),
        isFalse,
      );
    });
  });

  group('withJwtRetry', () {
    test('returns the value and calls op once on success', () async {
      var calls = 0;
      final out = await withJwtRetry(() async {
        calls++;
        return 7;
      }, label: 'ok');
      expect(out, 7);
      expect(calls, 1);
    });

    test('rethrows a non-JWT error without retrying', () async {
      var calls = 0;
      await expectLater(
        withJwtRetry(() async {
          calls++;
          throw Exception('insufficient_xp');
        }, label: 'other'),
        throwsA(isA<Exception>()),
      );
      // The whole point: an unrelated failure must not be run twice.
      expect(calls, 1);
    });
  });
}
