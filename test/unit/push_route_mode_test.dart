import 'package:flutter_test/flutter_test.dart';
import 'package:stepbattle/services/notification_service.dart';

/// Pins the two halves of the tapped-notification navigation contract:
/// which route a payload resolves to, and whether that route has to be
/// PUSHED rather than `go`-ne to.
///
/// The bug these guard against shipped. `/battle-ground/:id` is declared
/// with `parentNavigatorKey: _rootNavigatorKey`, so it renders above the
/// shell — but the push-tap handler used `context.go` for every route.
/// `go` replaces the stack, leaving the arena as the only entry on the
/// root navigator, and go_router throws `GoError('There is nothing to
/// pop')` instead of no-opping. A throw inside a tap callback is
/// swallowed by the framework, so the arena's close button silently did
/// nothing — reported by a user, and invisible in-house because every
/// in-app route into the arena pushes.
void main() {
  group('extractRoute', () {
    test('battle activation deep-links into the arena', () {
      for (final type in ['battle_started', 'battle_auto_started']) {
        expect(
          NotificationService.extractRoute({'type': type, 'battle_id': 'b1'}),
          '/battle-ground/b1',
          reason: '$type should open the arena for that battle',
        );
      }
    });

    test('falls back to the Battles tab when the id is missing or blank', () {
      expect(
        NotificationService.extractRoute({'type': 'battle_started'}),
        '/battles',
      );
      expect(
        NotificationService.extractRoute(
            {'type': 'battle_started', 'battle_id': ''}),
        '/battles',
        reason: 'an empty id would build the nonsense route /battle-ground/',
      );
    });

    test('every other battle notification lands on the Battles tab', () {
      const types = [
        'battle_invite',
        'battle_result',
        'battle_expired',
        'battle_invite_expiring',
        'battle_rejected',
        'daily_series_dropped',
        'daily_series_ended',
      ];
      for (final t in types) {
        expect(NotificationService.extractRoute({'type': t}), '/battles',
            reason: t);
      }
    });

    test('non-battle types map to their own tabs', () {
      expect(NotificationService.extractRoute({'type': 'level_up'}), '/home');
      expect(
          NotificationService.extractRoute({'type': 'mission_reset'}), '/home');
      expect(NotificationService.extractRoute({'type': 'clan_battle_result'}),
          '/clan');
      expect(NotificationService.extractRoute({'type': 'friend_request'}),
          '/leaderboard');
    });

    test('an unknown or absent type navigates nowhere', () {
      expect(NotificationService.extractRoute({'type': 'who_knows'}), isNull);
      expect(NotificationService.extractRoute(const {}), isNull);
    });
  });

  group('isRootLevelRoute', () {
    test('the arena is root-level, so it MUST be pushed', () {
      expect(NotificationService.isRootLevelRoute('/battle-ground/b1'), isTrue,
          reason: 'if this ever returns false the arena is reached with `go`, '
              'nothing sits beneath it, and its close button goes dead');
    });

    test('shell branches are NOT root-level — `go` is right for a tab', () {
      for (final r in ['/home', '/battles', '/clan', '/leaderboard']) {
        expect(NotificationService.isRootLevelRoute(r), isFalse, reason: r);
      }
    });

    test('/battles/completed is root-level but plain /battles is not', () {
      // The nastiest pair in the table: one is a shell branch and the
      // other renders above it, and they share a prefix.
      expect(
          NotificationService.isRootLevelRoute('/battles/completed'), isTrue);
      expect(NotificationService.isRootLevelRoute('/battles'), isFalse);
    });

    test('/users/:id does not collide with the /u/:code shortlink', () {
      expect(NotificationService.isRootLevelRoute('/users/abc'), isTrue);
      expect(NotificationService.isRootLevelRoute('/u/XY12'), isTrue);
    });

    test('the other above-the-shell routes are classified', () {
      for (final r in [
        '/team-lobby/b1',
        '/battle-status/b1',
        '/day-summary/2026-12-13',
        '/track/live',
        '/track/save',
        '/track/session/s1',
        '/track/history',
        '/missions',
        '/family',
      ]) {
        expect(NotificationService.isRootLevelRoute(r), isTrue, reason: r);
      }
    });

    test('every route extractRoute can emit is classified consistently', () {
      // The contract the push-tap handler relies on: resolve a payload,
      // then pick push-vs-go from the result. Only the arena should come
      // back as push today; if a new notification type starts pointing at
      // an above-the-shell route, this is the test that should change
      // deliberately rather than a close button quietly dying.
      const payloads = [
        {'type': 'battle_started', 'battle_id': 'b1'},
        {'type': 'battle_auto_started', 'battle_id': 'b1'},
        {'type': 'battle_invite'},
        {'type': 'battle_result'},
        {'type': 'level_up'},
        {'type': 'mission_reset'},
        {'type': 'clan_battle_result'},
        {'type': 'friend_request'},
      ];

      final pushed = <String>[];
      for (final p in payloads) {
        final route = NotificationService.extractRoute(p);
        if (route != null && NotificationService.isRootLevelRoute(route)) {
          pushed.add(route);
        }
      }

      expect(pushed, ['/battle-ground/b1', '/battle-ground/b1']);
    });
  });
}
