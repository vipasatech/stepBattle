/// One tap on a push notification.
class PushTap {
  /// FCM message id. Null only if the platform did not supply one.
  final String? id;
  final Map<String, dynamic> data;

  /// Which FCM path reported it: `opened` (the tap stream) or `initial`
  /// (`getInitialMessage`). For logs only.
  final String source;

  const PushTap({required this.id, required this.data, required this.source});
}

/// Holds a notification tap until the main shell is ready to act on it.
///
/// FCM's tap stream buffers nothing, so a tap reported before anyone
/// listens is lost. On iOS that is every tap that launches the app: under
/// the UIScene lifecycle the launch options no longer carry the
/// notification, so `getInitialMessage` returns null and the tap arrives
/// on the stream instead, while the splash screen is still up.
///
/// Android can report one tap on both paths, so repeats are dropped by
/// message id.
class PushTapInbox {
  final Set<String> _seenIds = {};
  PushTap? _held;
  void Function(PushTap tap)? _listener;
  bool _signedIn = true;

  /// Deliver [tap] now, or hold it until [attach]. Only the latest tap is
  /// held: one tap can open one screen.
  void add(PushTap tap) {
    final id = tap.id;
    if (id != null && !_seenIds.add(id)) return;
    if (!_signedIn) return;
    final listener = _listener;
    if (listener == null) {
      _held = tap;
    } else {
      listener(tap);
    }
  }

  /// Start delivering to [listener], beginning with any held tap.
  void attach(void Function(PushTap tap) listener) {
    _listener = listener;
    final held = _held;
    _held = null;
    if (held != null) listener(held);
  }

  /// Stop delivering to [listener]. Does nothing if another listener has
  /// replaced it, because a new shell can mount before the old one is
  /// disposed.
  void detach(void Function(PushTap tap) listener) {
    if (_listener == listener) _listener = null;
  }

  /// While signed out, taps are discarded rather than held, so an old tap
  /// can't move someone to another screen after they log in. Starts as
  /// true because a launch tap arrives before the session is restored.
  void setSignedIn(bool signedIn) {
    _signedIn = signedIn;
    if (!signedIn) _held = null;
  }
}
