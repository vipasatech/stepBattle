import 'package:supabase_flutter/supabase_flutter.dart';

import 'app_logger.dart';

/// True when [error] means "the access token had expired when this call
/// hit the server".
///
/// PostgREST reports it as code `PGRST303` with message "JWT expired";
/// GoTrue and the storage/functions endpoints report a bare 401. We
/// match on both the code and the message text because the same
/// condition arrives wrapped differently depending on which endpoint
/// rejected it.
///
/// Deliberately narrow: a 401 from a *missing* session is not a
/// JWT-expiry (there is nothing to refresh), so "no session" and
/// "invalid refresh token" must not match here — retrying those would
/// burn a refresh token and, with rotation on, risk the reuse-detection
/// path that signs the user out.
bool isJwtExpiredError(Object error) {
  if (error is PostgrestException) {
    if (error.code == 'PGRST303') return true;
    final m = error.message.toLowerCase();
    return m.contains('jwt expired') || m.contains('jwt is expired');
  }
  final s = error.toString().toLowerCase();
  if (s.contains('invalid refresh token') || s.contains('refresh_token_not_found')) {
    return false;
  }
  return s.contains('pgrst303') ||
      s.contains('jwt expired') ||
      s.contains('jwt is expired');
}

/// The one in-flight refresh, shared by every caller that hits a 401 at
/// the same moment. Null when no refresh is running.
Future<void>? _refreshInFlight;

/// Forces at most ONE session refresh across all concurrent callers.
///
/// This single-flighting is not an optimisation, it is a correctness
/// requirement. Refresh-token rotation is on, so N concurrent
/// `refreshSession()` calls consume N tokens and trip Supabase's
/// reuse-detection, which kills the session and silently signs the user
/// out — the exact failure mode `main.dart`'s `_refreshSessionIfStale`
/// header warns about. The 2026-12-13 log cluster had **six** calls
/// fail on the same expired token within the same second (step-log
/// write, iOS health sync, and four leaderboard reads), so a naive
/// per-call refresh would have reliably reproduced that sign-out.
///
/// Callers that arrive while a refresh is already running await the
/// same future and so see the same outcome.
Future<void> _refreshOnce() {
  return _refreshInFlight ??= _doRefresh().whenComplete(() {
    _refreshInFlight = null;
  });
}

Future<void> _doRefresh() async {
  final client = Supabase.instance.client;
  final session = client.auth.currentSession;

  // Someone else's refresh already landed a fresh token while we were
  // queueing behind a failed call. Nothing to do — don't spend another
  // refresh token on it.
  if (session != null && !session.isExpired) {
    AppLogger.session.i('jwtRetry:alreadyFresh',
        fields: {'expiresIn': session.expiresIn});
    return;
  }
  if (session == null) {
    // No session to refresh. Let the original error stand.
    AppLogger.session.i('jwtRetry:noSession');
    return;
  }

  final sw = Stopwatch()..start();
  final refreshed = await client.auth.refreshSession();
  sw.stop();
  AppLogger.session.i('jwtRetry:refreshed', fields: {
    'ms': sw.elapsedMilliseconds,
    'newExpiresIn': refreshed.session?.expiresIn,
  });
}

/// Runs [op]; if it fails because the access token had expired, forces
/// one shared session refresh and retries [op] exactly once.
///
/// Supabase's SDK auto-refreshes on a timer on the main isolate, but
/// that is not a guarantee at the moment of a call: a token that expires
/// while the app is backgrounded, or a tick that fires before the timer
/// catches up, lands on the server with a dead JWT and simply fails.
/// Before this helper existed there was no runtime recovery at all —
/// the only refresh in the app was the cold-start one in `main.dart` —
/// so a mid-session expiry meant the step write for that tick was lost
/// outright.
///
/// Exactly one retry: if the call fails again, the error propagates
/// unchanged, so a genuinely broken session still surfaces instead of
/// spinning. Any non-JWT error is rethrown untouched on the first
/// attempt.
///
/// [op] must be safe to run twice. The first attempt failed with a 401
/// at the auth layer, which means the server rejected it before any
/// write took place, so a plain PostgREST call qualifies. Do not wrap a
/// multi-step sequence whose earlier steps may already have committed.
Future<T> withJwtRetry<T>(
  Future<T> Function() op, {
  required String label,
}) async {
  try {
    return await op();
  } catch (e) {
    if (!isJwtExpiredError(e)) rethrow;
    AppLogger.session.w('jwtRetry:expired', fields: {'op': label});
    await _refreshOnce();
    final out = await op();
    AppLogger.session.i('jwtRetry:recovered', fields: {'op': label});
    return out;
  }
}
