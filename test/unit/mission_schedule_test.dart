import 'package:flutter_test/flutter_test.dart';
import 'package:stepbattle/models/mission_model.dart';
import 'package:stepbattle/widgets/mission_countdown.dart';

/// Migration 0068 — the scheduling window.
///
/// The first group is the regression guard that matters: a mission with
/// no window must behave exactly as it did before 0068 existed, because
/// every row in the live catalog is in that state.
void main() {
  MissionModel mission({DateTime? startsAt, DateTime? endsAt}) => MissionModel(
        missionId: 'm',
        type: MissionType.daily,
        title: 'T',
        description: '',
        category: MissionCategory.steps,
        targetValue: 1000,
        xpReward: 50,
        difficulty: 'easy',
        startsAt: startsAt,
        endsAt: endsAt,
      );

  final now = DateTime(2026, 12, 8, 12, 0);

  group('unscheduled missions are unaffected', () {
    test('no bounds → always live', () {
      expect(mission().isLiveAt(now), isTrue);
      expect(mission().isLiveAt(DateTime(1999)), isTrue);
      expect(mission().isLiveAt(DateTime(2099)), isTrue);
    });

    test('a row with no schedule keys parses to no bounds', () {
      final m = MissionModel.fromSupabaseRow({
        'id': 'legacy',
        'type': 'daily',
        'title': 'Legacy',
        'category': 'steps',
        'target_value': 5000,
        'xp_reward': 100,
      });
      expect(m.startsAt, isNull);
      expect(m.endsAt, isNull);
      expect(m.isLiveAt(now), isTrue);
    });

    test('no end → nothing to count down', () {
      expect(mission().hasFutureEnd(now), isFalse);
      expect(mission().remainingAt(now), isNull);
    });
  });

  group('window boundaries', () {
    test('start is inclusive, end is exclusive', () {
      final start = DateTime(2026, 12, 8, 10);
      final end = DateTime(2026, 12, 8, 14);
      final m = mission(startsAt: start, endsAt: end);

      expect(m.isLiveAt(start.subtract(const Duration(seconds: 1))), isFalse);
      expect(m.isLiveAt(start), isTrue, reason: 'start is inclusive');
      expect(m.isLiveAt(end.subtract(const Duration(seconds: 1))), isTrue);
      expect(m.isLiveAt(end), isFalse, reason: 'end is exclusive');
    });

    test('back-to-back windows never overlap', () {
      final boundary = DateTime(2026, 12, 8, 14);
      final first = mission(endsAt: boundary);
      final second = mission(startsAt: boundary);
      // Exactly one is live at the shared instant.
      expect(first.isLiveAt(boundary) ^ second.isLiveAt(boundary), isTrue);
    });

    test('open-ended start only', () {
      final m = mission(endsAt: DateTime(2026, 12, 8, 14));
      expect(m.isLiveAt(DateTime(1999)), isTrue);
      expect(m.isLiveAt(DateTime(2027)), isFalse);
    });

    test('open-ended end only', () {
      final m = mission(startsAt: DateTime(2026, 12, 8, 14));
      expect(m.isLiveAt(DateTime(2026, 12, 8, 13)), isFalse);
      expect(m.isLiveAt(DateTime(2099)), isTrue);
    });
  });

  group('remaining time', () {
    test('clamps at zero rather than going negative', () {
      final m = mission(endsAt: DateTime(2026, 12, 8, 11));
      expect(m.remainingAt(now), Duration.zero);
    });

    test('reports the gap while live', () {
      final m = mission(endsAt: DateTime(2026, 12, 8, 14, 30));
      expect(m.remainingAt(now), const Duration(hours: 2, minutes: 30));
    });
  });

  group('timestamp parsing degrades to unbounded', () {
    test('garbage, empty and null all parse to null', () {
      for (final v in <Object?>[null, '', '   ', 'not-a-date', 42]) {
        final m = MissionModel.fromSupabaseRow({
          'id': 'x',
          'type': 'daily',
          'title': 'X',
          'starts_at': v,
          'ends_at': v,
        });
        expect(m.startsAt, isNull, reason: 'starts_at from $v');
        expect(m.endsAt, isNull, reason: 'ends_at from $v');
        expect(m.isLiveAt(now), isTrue,
            reason: 'a malformed window must fail OPEN, not hide the mission');
      }
    });

    test('an ISO UTC string lands as the same instant in local time', () {
      final m = MissionModel.fromSupabaseRow({
        'id': 'x',
        'type': 'daily',
        'title': 'X',
        'ends_at': '2026-12-08T18:30:00+00:00',
      });
      expect(m.endsAt!.toUtc(), DateTime.utc(2026, 12, 8, 18, 30));
      expect(m.endsAt!.isUtc, isFalse, reason: 'stored local for display');
    });
  });

  group('countdown formatting', () {
    test('two units at most, largest first', () {
      expect(MissionCountdown.formatLeft(const Duration(days: 2, hours: 1)),
          '2d 1h');
      expect(MissionCountdown.formatLeft(const Duration(days: 3)), '3d');
      expect(
          MissionCountdown.formatLeft(
              const Duration(hours: 5, minutes: 12, seconds: 40)),
          '5h 12m');
    });

    test('under an hour shows seconds so it never looks frozen', () {
      expect(
          MissionCountdown.formatLeft(
              const Duration(minutes: 40, seconds: 7)),
          '40:07');
      expect(MissionCountdown.formatLeft(const Duration(seconds: 9)), '0:09');
      expect(MissionCountdown.formatLeft(Duration.zero), '0:00');
    });
  });
}
