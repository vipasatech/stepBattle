import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';

/// Opens a user's profile — the one way to do it, everywhere.
///
/// Extracted from `leaderboard_screen._showProfile` in 1.1.8, which was
/// the only place that got this right. Every other surface showing a
/// person either pushed `/users/:id` directly (missing the self case)
/// or wasn't tappable at all — the friend-search results being the
/// clearest example: you could find someone by username and have no
/// way to look at them.
///
/// The self case is the reason this exists rather than a bare
/// `context.push`. Routing yourself to `/users/:selfUid` renders the
/// public profile, which reads from the `profiles_public` view — it
/// drops fields our own profile has and shows an "Add friend" button
/// pointed at yourself. Self goes to the Profile tab instead.
///
/// Takes [selfUid] rather than a `WidgetRef` because several callers
/// are plain `StatelessWidget` rows that already carry the current uid
/// but have no ref; threading one through just for this would mean
/// converting them to consumers for no other gain.
///
/// [popFirst] dismisses the current route before navigating. Pass it
/// from inside a bottom sheet so the profile page lands on the shell
/// navigator rather than behind the sheet.
///
/// [replace] swaps the current route for the profile instead of stacking
/// on top of it. Pass it from a transient screen that must not be
/// returned to — the deep-link resolver at `/u/:code` being the case it
/// was added for: pushing would leave the resolver underneath, so Back
/// from the profile would land on a spinner that immediately resolves
/// forward again.
void openUserProfile(
  BuildContext context, {
  required String userId,
  required String? selfUid,
  bool popFirst = false,
  bool replace = false,
}) {
  if (userId.isEmpty) return;

  final isSelf = selfUid != null && selfUid.isNotEmpty && userId == selfUid;

  // Resolve the router BEFORE popping — afterwards this widget's own
  // context can be defunct and GoRouter.of() would throw.
  final router = GoRouter.of(context);
  if (popFirst) Navigator.of(context).pop();

  final destination = isSelf ? '/profile' : '/users/$userId';
  if (replace) {
    router.pushReplacement(destination);
  } else {
    router.push(destination);
  }
}
