import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../config/colors.dart';
import '../../config/share_links.dart';
import '../../providers/auth_provider.dart';
import '../../providers/friend_provider.dart';
import '../../utils/app_logger.dart';
import '../../utils/open_user_profile.dart';

/// Landing screen for `/u/:code` — a scanned QR or a tapped share link.
///
/// A share link carries the user *code* (`C6CSQ`), but every profile
/// surface in the app is addressed by uuid. This screen is the one place
/// that bridges the two: resolve the code, then hand straight off to
/// [openUserProfile] so a link lands on exactly the screen a Leaderboard
/// or Friends tap lands on — including the self case, where [openUserProfile]
/// sends you to your own Profile tab rather than a public profile of
/// yourself with an "Add friend" button pointing at you.
///
/// It replaces itself in the history stack rather than pushing, so Back
/// from the profile does not return to a spinner that would immediately
/// resolve forward again.
class UserCodeResolverScreen extends ConsumerStatefulWidget {
  /// The raw path segment, exactly as it appeared in the link.
  final String code;
  const UserCodeResolverScreen({super.key, required this.code});

  @override
  ConsumerState<UserCodeResolverScreen> createState() =>
      _UserCodeResolverScreenState();
}

enum _Outcome { loading, notFound, malformed, offline }

class _UserCodeResolverScreenState
    extends ConsumerState<UserCodeResolverScreen> {
  _Outcome _state = _Outcome.loading;

  @override
  void initState() {
    super.initState();
    // Resolution must not run during build — it navigates.
    WidgetsBinding.instance.addPostFrameCallback((_) => _resolve());
  }

  Future<void> _resolve() async {
    if (!mounted) return;
    setState(() => _state = _Outcome.loading);

    // Normalise here rather than trusting the URL: this re-adds the '#'
    // the wire format drops, and rejects anything that is not a
    // well-formed code before it reaches Supabase.
    final stored = ShareLinks.storedCodeFrom(widget.code);
    if (stored == null) {
      AppLogger.friend.w('userCodeResolver:malformed',
          fields: {'raw': widget.code});
      if (mounted) setState(() => _state = _Outcome.malformed);
      return;
    }

    try {
      final user =
          await ref.read(friendServiceProvider).searchByUserCode(stored);
      if (!mounted) return;

      if (user == null || user.userId.isEmpty) {
        AppLogger.friend.i('userCodeResolver:notFound', fields: {'code': stored});
        setState(() => _state = _Outcome.notFound);
        return;
      }

      AppLogger.friend
          .i('userCodeResolver:resolved', fields: {'code': stored});

      // Hand off to the one function that knows how to open a profile,
      // rather than re-deriving the self case here. `replace` drops this
      // resolver from the stack so Back goes where the user came from.
      openUserProfile(
        context,
        userId: user.userId,
        selfUid: ref.read(authStateProvider).valueOrNull?.id,
        replace: true,
      );
    } catch (e, st) {
      AppLogger.friend.e('userCodeResolver:failed',
          fields: {'code': stored}, error: e, stack: st);
      if (mounted) setState(() => _state = _Outcome.offline);
    }
  }

  void _goHome() {
    final router = GoRouter.of(context);
    if (router.canPop()) {
      router.pop();
    } else {
      router.go('/home');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          color: AppColors.primary,
          onPressed: _goHome,
        ),
      ),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: switch (_state) {
            _Outcome.loading => const _Loading(),
            _Outcome.malformed => _Message(
                icon: Icons.link_off,
                title: 'That link looks broken',
                body: "This doesn't look like a StepBattle profile code. "
                    'Check the link and try again.',
                onHome: _goHome,
              ),
            _Outcome.notFound => _Message(
                icon: Icons.person_search_outlined,
                title: "We couldn't find that person",
                body: 'The code ${widget.code.toUpperCase()} does not match '
                    'anyone. They may have deleted their account.',
                onHome: _goHome,
              ),
            _Outcome.offline => _Message(
                icon: Icons.wifi_off,
                title: "Couldn't reach StepBattle",
                body: 'Check your connection and try again.',
                onRetry: _resolve,
                onHome: _goHome,
              ),
          },
        ),
      ),
    );
  }
}

class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        CircularProgressIndicator(color: AppColors.primary),
        const SizedBox(height: 20),
        Text(
          'Finding profile…',
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.7),
            fontFamily: 'Manrope',
            fontSize: 14,
          ),
        ),
      ],
    );
  }
}

class _Message extends StatelessWidget {
  final IconData icon;
  final String title;
  final String body;
  final VoidCallback? onRetry;
  final VoidCallback onHome;

  const _Message({
    required this.icon,
    required this.title,
    required this.body,
    required this.onHome,
    this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 48, color: AppColors.primary.withValues(alpha: 0.7)),
        const SizedBox(height: 18),
        Text(
          title,
          textAlign: TextAlign.center,
          style: const TextStyle(
            color: Colors.white,
            fontFamily: 'Manrope',
            fontSize: 18,
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(height: 10),
        Text(
          body,
          textAlign: TextAlign.center,
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.6),
            fontFamily: 'Manrope',
            fontSize: 13.5,
            height: 1.5,
          ),
        ),
        const SizedBox(height: 26),
        if (onRetry != null) ...[
          FilledButton(
            onPressed: onRetry,
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primary,
              foregroundColor: Colors.white,
              padding:
                  const EdgeInsets.symmetric(horizontal: 28, vertical: 12),
            ),
            child: const Text('Try again'),
          ),
          const SizedBox(height: 8),
        ],
        TextButton(
          onPressed: onHome,
          style: TextButton.styleFrom(foregroundColor: AppColors.primary),
          child: const Text('Go back'),
        ),
      ],
    );
  }
}
