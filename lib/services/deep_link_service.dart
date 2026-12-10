import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:go_router/go_router.dart';

import '../config/share_links.dart';
import '../utils/app_logger.dart';
import '../utils/cross_isolate_kv.dart';

/// Receives incoming links (shared profile URLs, scanned QRs) and routes
/// them.
///
/// ## Why this, and not `FlutterDeepLinkingEnabled`
///
/// Flutter can be told to hand every incoming URL to the router via an
/// Info.plist flag. We deliberately do not, because this app already
/// registers two auth callback schemes — `io.supabase.stepbattle` for
/// Supabase magic-link/OAuth returns and the Google Sign-In reversed
/// client id. Routing those through go_router means they match nothing,
/// hit the redirect gate and bounce the user mid-sign-in.
///
/// Listening explicitly inverts the default: nothing is acted on unless
/// [ShareLinks.profileRouteFromUri] recognises it, so an auth callback is
/// ignored here and left to the plugin that owns it. `app_links` is
/// already in the tree (supabase_flutter depends on it) and is now a
/// direct dependency so a supabase upgrade cannot silently remove it.
///
/// ## Cold start vs warm
///
/// A link that *launched* the app cannot simply be navigated to: the
/// router starts at `/splash`, and the splash screen owns the cold-launch
/// routing decision (it waits for the session to restore, then calls
/// `context.go` itself — see the comment in `routes.dart`). Navigating
/// underneath it would be clobbered a moment later.
///
/// So a cold-start link is stashed with [CrossIsolateKV.savePendingProfileLink]
/// and the router's redirect gate replays it once auth and onboarding have
/// settled — the same mechanism that rescues a link tapped while signed
/// out. A link arriving while the app is already running is navigated
/// directly, since there is no splash to race.
class DeepLinkService {
  DeepLinkService(this._router, {AppLinks? appLinks})
      : _appLinks = appLinks ?? AppLinks();

  final GoRouter _router;
  final AppLinks _appLinks;
  StreamSubscription<Uri>? _sub;
  bool _started = false;

  /// Begin listening. Safe to call more than once; later calls are no-ops.
  Future<void> start() async {
    if (_started) return;
    _started = true;

    // The link the app was launched with, if any.
    try {
      final initial = await _appLinks.getInitialLink();
      if (initial != null) {
        await _handle(initial, cold: true);
      }
    } catch (e, s) {
      // A failure here must never block app start.
      AppLogger.nav.e('deepLink:initialFailed', error: e, stack: s);
    }

    // Links delivered while the app is alive.
    _sub = _appLinks.uriLinkStream.listen(
      (uri) => _handle(uri, cold: false),
      onError: (Object e, StackTrace s) =>
          AppLogger.nav.e('deepLink:streamError', error: e, stack: s),
    );
  }

  Future<void> _handle(Uri uri, {required bool cold}) async {
    final route = ShareLinks.profileRouteFromUri(uri);

    if (route == null) {
      // Not ours — an auth callback, or a link to some other part of the
      // site. Logged at debug because auth callbacks come through here on
      // every social sign-in and are entirely expected.
      AppLogger.nav.d('deepLink:ignored', fields: {
        'scheme': uri.scheme,
        'host': uri.host,
        'cold': cold,
      });
      return;
    }

    AppLogger.nav.i('deepLink:profile', fields: {'to': route, 'cold': cold});

    if (cold) {
      // Stash and let the redirect gate replay it after splash resolves.
      await CrossIsolateKV.savePendingProfileLink(route);
      return;
    }
    _router.go(route);
  }

  Future<void> dispose() async {
    await _sub?.cancel();
    _sub = null;
    _started = false;
  }
}
