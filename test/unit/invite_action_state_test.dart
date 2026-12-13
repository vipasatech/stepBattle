import 'package:flutter_test/flutter_test.dart';
import 'package:stepbattle/models/notification_model.dart';
import 'package:stepbattle/utils/invite_action_state.dart';

NotificationModel _n({
  NotificationType type = NotificationType.battleInvite,
  Map<String, dynamic> data = const {'battle_id': 'B1'},
  bool read = false,
}) =>
    NotificationModel(
      id: 'n1',
      userId: 'u1',
      type: type,
      title: 't',
      body: 'b',
      data: data,
      read: read,
      createdAt: DateTime(2026, 12, 13),
    );

void main() {
  group('inviteActionState', () {
    test('actionable when the battle invite is still pending', () {
      expect(
        inviteActionState(
          notification: _n(),
          pendingBattleIds: {'B1', 'B2'},
        ),
        InviteActionState.actionable,
      );
    });

    // THE BUG THIS FIXES: accepted from the Battles tab, so the
    // notification row is still unread but the invite is gone from the
    // live pending set. Buttons must disappear.
    test('resolved when the invite is gone but the row is still unread', () {
      expect(
        inviteActionState(
          notification: _n(read: false),
          pendingBattleIds: {'B2', 'B3'},
        ),
        InviteActionState.resolved,
      );
    });

    test('resolved when the pending set is empty', () {
      expect(
        inviteActionState(
          notification: _n(),
          pendingBattleIds: const <String>{},
        ),
        InviteActionState.resolved,
      );
    });

    // SAFETY RULE: never hide a live action on incomplete information.
    test('actionable while the pending set is unknown (loading or error)', () {
      expect(
        inviteActionState(notification: _n(), pendingBattleIds: null),
        InviteActionState.actionable,
      );
    });

    test('actionable when the payload carries no matchable id', () {
      for (final data in <Map<String, dynamic>>[
        const {},
        const {'battle_id': ''},
        const {'battle_id': 42},
        const {'something_else': 'B1'},
      ]) {
        expect(
          inviteActionState(
            notification: _n(data: data),
            pendingBattleIds: const <String>{},
          ),
          InviteActionState.actionable,
          reason: 'payload $data should fall back to showing buttons',
        );
      }
    });

    test('accepts the camelCase payload key too', () {
      expect(
        inviteActionState(
          notification: _n(data: const {'battleId': 'B1'}),
          pendingBattleIds: {'B1'},
        ),
        InviteActionState.actionable,
      );
      expect(
        inviteActionState(
          notification: _n(data: const {'battleId': 'B1'}),
          pendingBattleIds: const <String>{},
        ),
        InviteActionState.resolved,
      );
    });

    test('none when the row is already read', () {
      expect(
        inviteActionState(
          notification: _n(read: true),
          pendingBattleIds: {'B1'},
        ),
        InviteActionState.none,
      );
    });

    test('none for types that never have buttons', () {
      for (final t in [
        NotificationType.battleStarted,
        NotificationType.battleResult,
        NotificationType.friendAccepted,
        NotificationType.levelUp,
        NotificationType.dailySeriesEnded,
        NotificationType.other,
      ]) {
        expect(
          inviteActionState(
            notification: _n(type: t),
            pendingBattleIds: const <String>{},
          ),
          InviteActionState.none,
          reason: '$t should render no action row',
        );
      }
    });

    test('clan invites match on clan_id, not battle_id', () {
      final n = _n(
        type: NotificationType.clanInvite,
        data: const {'clan_id': 'C1'},
      );
      expect(
        inviteActionState(notification: n, pendingClanIds: {'C1'}),
        InviteActionState.actionable,
      );
      expect(
        inviteActionState(notification: n, pendingClanIds: const <String>{}),
        InviteActionState.resolved,
      );
      // A populated battle set must not accidentally satisfy a clan invite.
      expect(
        inviteActionState(
          notification: n,
          pendingBattleIds: {'C1'},
          pendingClanIds: const <String>{},
        ),
        InviteActionState.resolved,
      );
    });

    test('friend requests match on relationship_id', () {
      final n = _n(
        type: NotificationType.friendRequest,
        data: const {'relationship_id': 'R1'},
      );
      expect(
        inviteActionState(notification: n, pendingRelationshipIds: {'R1'}),
        InviteActionState.actionable,
      );
      expect(
        inviteActionState(
          notification: n,
          pendingRelationshipIds: const <String>{},
        ),
        InviteActionState.resolved,
      );
    });

    test('each type reads only its own set', () {
      // A battle invite is unaffected by clan/friend sets being empty.
      expect(
        inviteActionState(
          notification: _n(),
          pendingBattleIds: {'B1'},
          pendingClanIds: const <String>{},
          pendingRelationshipIds: const <String>{},
        ),
        InviteActionState.actionable,
      );
    });
  });

  group('isAlreadyResolvedInviteError', () {
    test('matches the server condition we actually saw', () {
      // Shape of the real 2026-12-13 failure.
      expect(
        isAlreadyResolvedInviteError(
          Exception(
            'PostgrestException(message: not_pending_participant, '
            'code: P0001, details: , hint: null)',
          ),
        ),
        isTrue,
      );
    });

    test('is case-insensitive', () {
      expect(
        isAlreadyResolvedInviteError(Exception('NOT_PENDING_PARTICIPANT')),
        isTrue,
      );
    });

    test('matches the other already-resolved spellings', () {
      for (final m in [
        'already_accepted',
        'already_resolved',
        'invite_not_pending',
      ]) {
        expect(isAlreadyResolvedInviteError(Exception(m)), isTrue,
            reason: m);
      }
    });

    test('does NOT swallow unrelated failures', () {
      for (final m in [
        'insufficient_xp',
        'network error',
        'JWT expired',
        'permission denied for table battle_participants',
        'battle_not_found',
      ]) {
        expect(isAlreadyResolvedInviteError(Exception(m)), isFalse,
            reason: '$m must still surface as a real error');
      }
    });
  });
}
