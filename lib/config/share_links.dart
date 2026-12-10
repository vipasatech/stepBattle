/// Canonical shareable links for StepBattle, and the parsing that turns an
/// incoming one back into something the app can look up.
///
/// Everything about the profile-link format lives here so the QR payload,
/// the shared text, the route matcher and the deep-link handler cannot
/// drift apart — they are the same string built and parsed in one place.
///
/// ## Why the code is rewritten on the way in and out
///
/// `UserModel.generateUserCode()` returns `'#$code'`, so a user_code is
/// stored in Postgres *with* its leading `#` and every lookup matches on
/// that exact value (`FriendService.search` branches on `startsWith('#')`,
/// `FamilyService.inviteByUserCode` compares the raw string).
///
/// `#` is the URL fragment delimiter. A link like
/// `https://stepbattle.fit/u/#C6CSQ` would be parsed by every browser and
/// by both mobile OSes as path `/u/` plus fragment `C6CSQ` — the code is
/// never sent to the server, and iOS/Android Universal-Link path matching
/// (which matches on the path, not the fragment) would not fire.
///
/// So the wire format drops the `#` and [storedCodeFrom] puts it back.
/// Nothing about the database contract changes.
library;

class ShareLinks {
  ShareLinks._();

  /// The domain declared in `ios/Runner/Runner.entitlements`
  /// (`applinks:stepbattle.fit`) and in the Android App Link intent filter.
  /// Changing this means changing both, plus the two files served from
  /// `/.well-known/` — see PROFILE_SHARE_DEEPLINK_PLAN.md.
  static const String host = 'stepbattle.fit';

  /// First path segment of a profile link: `/u/<CODE>`.
  static const String profileSegment = 'u';

  /// The alphabet [UserModel.generateUserCode] draws from — deliberately
  /// free of look-alike characters (no 0/O, no 1/I). Used to reject junk
  /// from an incoming URL before it ever reaches Supabase.
  static const String codeAlphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

  /// Length of a generated code, excluding the stored `#`.
  static const int codeLength = 5;

  /// The shareable URL for a profile. [userCode] may be given in either
  /// form (`#C6CSQ` or `C6CSQ`); the result never contains a `#`.
  ///
  /// Returns null when the code is not a well-formed user code, so callers
  /// cannot accidentally publish a link to nowhere.
  static String? profileUrl(String userCode) {
    final bare = _bareCodeFrom(userCode);
    if (bare == null) return null;
    return 'https://$host/$profileSegment/$bare';
  }

  /// Message body for the OS share sheet.
  ///
  /// Carries both the human code and the link on purpose: some apps (SMS,
  /// a few older clients) do not linkify, and the code alone is still
  /// usable by hand through friend search.
  static String? profileShareText(String userCode, {String? displayName}) {
    final url = profileUrl(userCode);
    if (url == null) return null;
    final stored = storedCodeFrom(userCode)!;
    final who = (displayName == null || displayName.trim().isEmpty)
        ? 'me'
        : displayName.trim();
    return 'Add $who on StepBattle: $stored\n$url';
  }

  /// Pull a profile code out of an incoming link, in the stored `#CODE`
  /// form ready for `FriendService.searchByUserCode`.
  ///
  /// Accepts what real links look like in the wild:
  ///   https://stepbattle.fit/u/C6CSQ
  ///   https://www.stepbattle.fit/u/c6csq/      (www, lowercase, trailing /)
  ///   stepbattle://u/C6CSQ                      (custom scheme)
  ///   https://stepbattle.fit/u/%23C6CSQ         (someone encoded the #)
  ///
  /// Returns null for anything else — including other paths on the same
  /// host, so `/pricing` or an auth callback can never be mistaken for a
  /// profile link.
  static String? profileCodeFromUri(Uri uri) {
    if (!_isOurHost(uri)) return null;

    // For the custom scheme the authority IS the first segment:
    // Uri.parse('stepbattle://u/C6CSQ') gives host 'u' and path '/C6CSQ',
    // not two path segments. (This is also why the existing upgrade link
    // is written `stepbattle://upgrade` with the verb as the host.)
    final segments = <String>[
      if (uri.scheme.toLowerCase() == 'stepbattle' && uri.host.isNotEmpty)
        uri.host,
      ...uri.pathSegments.where((s) => s.isNotEmpty),
    ];
    if (segments.length != 2) return null;
    if (segments.first.toLowerCase() != profileSegment) return null;

    return storedCodeFrom(segments[1]);
  }

  /// The in-app route for an incoming link, e.g. `/u/C6CSQ`, or null if
  /// the URI is not a profile link.
  ///
  /// Deliberately returns the BARE code: a go_router location is itself a
  /// URL string, so `/u/#C6CSQ` would be parsed as path `/u/` plus
  /// fragment `C6CSQ` and the route would never match. The resolver screen
  /// puts the `#` back before querying.
  static String? profileRouteFromUri(Uri uri) {
    final stored = profileCodeFromUri(uri);
    if (stored == null) return null;
    return '/$profileSegment/${stored.substring(1)}';
  }

  /// Normalise any spelling of a code to the stored form, `#C6CSQ`.
  /// Returns null when it is not a valid code.
  static String? storedCodeFrom(String raw) {
    final bare = _bareCodeFrom(raw);
    return bare == null ? null : '#$bare';
  }

  /// Normalise to the bare, URL-safe form, `C6CSQ`. Null when invalid.
  static String? _bareCodeFrom(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return null;

    // `%23` is an encoded '#'. Decoding the whole string with Uri.decode
    // would also eat '+' as a space, so strip just this one prefix. The
    // escape has no letters, so there is no lowercase variant to handle.
    if (s.startsWith('%23')) {
      s = s.substring(3);
    }
    while (s.startsWith('#')) {
      s = s.substring(1);
    }

    s = s.trim().toUpperCase();
    if (s.length != codeLength) return null;
    for (final unit in s.codeUnits) {
      if (!codeAlphabet.codeUnits.contains(unit)) return null;
    }
    return s;
  }

  /// True for our https domain (with or without `www.`) and for the
  /// `stepbattle://` custom scheme.
  ///
  /// Scheme and host are compared case-insensitively because `Uri` only
  /// lower-cases them for well-known schemes, and a hand-typed or
  /// third-party-rewritten link can arrive as `HTTPS://StepBattle.fit`.
  static bool _isOurHost(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    final host0 = uri.host.toLowerCase();
    if (scheme == 'stepbattle') return true;
    if (scheme != 'https' && scheme != 'http') return false;
    return host0 == host || host0 == 'www.$host';
  }
}
