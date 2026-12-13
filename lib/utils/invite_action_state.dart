import '../models/notification_model.dart';

/// What the notification card should render where Accept / Decline go.
enum InviteActionState {
  /// Show Accept / Decline. The invite is live, or we don't yet know
  /// enough to say otherwise.
  actionable,

  /// The invite was real but is no longer pending — it was accepted or
  /// declined somewhere else (the Battles tab, a toast, another device),
  /// or the sender withdrew it. Show a muted "Already handled" line
  /// instead of buttons that would fire into a dead RPC.
  resolved,

  /// Not an actionable kind at all, or already marked read. Render
  /// nothing — this is what the card did before this function existed.
  none,
}

/// Decides whether a notification's Accept / Decline buttons should be
/// live, by cross-referencing the notification against the *live*
/// pending-invite state rather than the notification row's own flags.
///
/// Why this exists: [NotificationModel.isActionable] is gated on the
/// row's `read` flag, which only gets written when the user resolves
/// the invite **from the notifications sheet itself**. Accepting the
/// same invite from the Battles tab, an invite toast, or another device
/// left the row unread, so the card kept showing Accept — and tapping
/// it hit the server's already-resolved path (`not_pending_participant`,
/// P0001) and surfaced as a red "Action failed" snackbar. Deriving the
/// state from live data instead fixes every one of those paths at once,
/// including paths that don't exist yet.
///
/// The pending-id sets come from the three realtime providers the app
/// already watches for its badge counts, so this costs no extra queries
/// or subscriptions.
///
/// **A null set means "not known yet"** (still loading, errored, or the
/// user is signed out) and must never hide a live action — the function
/// returns [InviteActionState.actionable] in that case, preserving the
/// previous behaviour. Hiding a genuine invite because of a network
/// blip would be a worse bug than the one this fixes. The same
/// fallback applies when the payload carries no id to match on, which
/// is possible for notifications written by older app versions.
InviteActionState inviteActionState({
  required NotificationModel notification,
  Set<String>? pendingBattleIds,
  Set<String>? pendingClanIds,
  Set<String>? pendingRelationshipIds,
}) {
  // Read, or a type that never had buttons. Unchanged behaviour.
  if (!notification.isActionable) return InviteActionState.none;

  final (id, pending) = switch (notification.type) {
    NotificationType.battleInvite => (
        _str(notification.data, 'battle_id', 'battleId'),
        pendingBattleIds,
      ),
    NotificationType.clanInvite => (
        _str(notification.data, 'clan_id', 'clanId'),
        pendingClanIds,
      ),
    NotificationType.friendRequest => (
        _str(notification.data, 'relationship_id', 'relationshipId'),
        pendingRelationshipIds,
      ),
    // isActionable already excluded every other type; this arm only
    // exists to keep the switch exhaustive.
    _ => (null, null),
  };

  // Can't match it, or don't know the live set yet → leave the buttons
  // alone. Never suppress an action on incomplete information.
  if (id == null || id.isEmpty) return InviteActionState.actionable;
  if (pending == null) return InviteActionState.actionable;

  return pending.contains(id)
      ? InviteActionState.actionable
      : InviteActionState.resolved;
}

/// Reads a string from a notification payload, accepting either the
/// snake_case key the server writes or the camelCase variant some
/// older client-side writers used. Mirrors how the sheet's own accept
/// handlers read these keys.
String? _str(Map<String, dynamic> data, String snake, String camel) {
  final v = data[snake] ?? data[camel];
  return v is String ? v : null;
}

/// True when [error] means "this invite was already accepted or declined".
///
/// This is the race [inviteActionState] cannot close: two taps a second
/// apart, or a resolution on another device landing between the card
/// rendering and the user tapping. The outcome the user wants in that
/// case is "oh, it's already done" — not a red failure — and the
/// Diagnostics error log shouldn't fill up with it either.
///
/// `not_pending_participant` is raised by the server's accept path when
/// the participant row is no longer `pending`. It arrives as a
/// PostgrestException with code P0001, which carries no structured
/// detail beyond the message, so the message text is what we match on.
/// Matching is substring-based and case-insensitive because the same
/// condition surfaces with different wrappers depending on whether it
/// came from an RPC or a direct table write.
bool isAlreadyResolvedInviteError(Object error) {
  final s = error.toString().toLowerCase();
  return s.contains('not_pending_participant') ||
      s.contains('already_accepted') ||
      s.contains('already_resolved') ||
      s.contains('invite_not_pending');
}
