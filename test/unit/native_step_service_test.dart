import 'package:flutter_test/flutter_test.dart';
import 'package:stepbattle/services/native_step_service.dart';

/// Tests for the pedometer baseline arithmetic.
///
/// This math has shipped a catastrophic bug twice — 2026-05-26 (40k-200k
/// values from a poisoned baseline) and 2026-12-10 (17,949 steps against a
/// real 1,256, which then permanently inflated `total_steps_all_time` and
/// every battle baselined before it). Neither was caught by the numeric caps
/// in `StepSourceAggregator` / `StepService`, both of which sit at 100,000.
///
/// If you are reordering the branches in [computeTodaySteps], the
/// "reboot AND new day" group below is the one that matters.
void main() {
  // Convenience wrapper so each case reads as state-in / steps-out.
  StepBaselineState compute({
    required int cumulative,
    required String today,
    int? baseline,
    String? lastDate,
    int? lastCumulative,
    int? preRebootDelta,
  }) =>
      computeTodaySteps(
        currentCumulative: cumulative,
        today: today,
        storedBaseline: baseline,
        storedLastDate: lastDate,
        storedLastCumulative: lastCumulative,
        storedPreRebootDelta: preRebootDelta,
      );

  group('fresh install', () {
    test('first ever reading reports 0, not the device lifetime', () {
      // A phone that has been up for weeks hands us a huge cumulative on the
      // very first read. Reporting that as "today" was the original sin.
      final r = compute(cumulative: 482913, today: '2026-12-10');

      expect(r.todaySteps, 0);
      expect(r.baseline, 482913);
      expect(r.preRebootDelta, 0);
      expect(r.lastDate, '2026-12-10');
    });

    test('steps accumulate from the anchor once state exists', () {
      final r = compute(
        cumulative: 483913,
        today: '2026-12-10',
        baseline: 482913,
        lastDate: '2026-12-10',
        lastCumulative: 482913,
        preRebootDelta: 0,
      );

      expect(r.todaySteps, 1000);
    });
  });

  group('same day, no reboot', () {
    test('counts the delta above the midnight baseline', () {
      final r = compute(
        cumulative: 12500,
        today: '2026-12-10',
        baseline: 10000,
        lastDate: '2026-12-10',
        lastCumulative: 12000,
        preRebootDelta: 0,
      );

      expect(r.todaySteps, 2500);
      expect(r.baseline, 10000, reason: 'baseline must not move mid-day');
      expect(r.preRebootDelta, 0);
    });

    test('carries an earlier reboot delta forward', () {
      final r = compute(
        cumulative: 400,
        today: '2026-12-10',
        baseline: 0,
        lastDate: '2026-12-10',
        lastCumulative: 300,
        preRebootDelta: 1300,
      );

      expect(r.todaySteps, 1700);
    });
  });

  group('same day, reboot', () {
    test('preserves pre-reboot steps and restarts from 0', () {
      // Walked 1,300 today (499,000 -> 500,300), then rebooted. The sensor
      // restarts near 0 and has since counted 300 more.
      final r = compute(
        cumulative: 300,
        today: '2026-12-10',
        baseline: 499000,
        lastDate: '2026-12-10',
        lastCumulative: 500300,
        preRebootDelta: 0,
      );

      expect(r.todaySteps, 1600, reason: '1300 before the reboot + 300 after');
      expect(r.baseline, 0);
      expect(r.preRebootDelta, 1300);
    });

    test('a second reboot in the same day stacks correctly', () {
      final r = compute(
        cumulative: 50,
        today: '2026-12-10',
        baseline: 0,
        lastDate: '2026-12-10',
        lastCumulative: 900,
        preRebootDelta: 1300,
      );

      expect(r.todaySteps, 2250, reason: '1300 + 900 earlier + 50 since');
      expect(r.preRebootDelta, 2200);
    });
  });

  group('new day, no reboot', () {
    test('re-anchors to the current reading and starts from 0', () {
      final r = compute(
        cumulative: 520000,
        today: '2026-12-10',
        baseline: 500000,
        lastDate: '2026-12-09',
        lastCumulative: 519000,
        preRebootDelta: 0,
      );

      expect(r.todaySteps, 0);
      expect(r.baseline, 520000);
      expect(r.lastDate, '2026-12-10');
      expect(r.preRebootDelta, 0,
          reason: "yesterday's reboot delta must not carry into today");
    });
  });

  group('REGRESSION: reboot AND new day', () {
    test('does not report the previous boot session as today', () {
      // The exact 2026-12-10 failure. Device rebooted overnight; the app was
      // first opened the next day. Both branches apply in one call.
      //
      // Before the fix the reboot branch read the baseline that the rollover
      // branch had just re-anchored to `c`:
      //   preRebootDelta = 18000 - 50 = 17950
      //   today          = 17950 + (50 - 0) = 18000
      // i.e. today collapsed to `lastCumulative` exactly.
      final r = compute(
        cumulative: 50,
        today: '2026-12-10',
        baseline: 100,
        lastDate: '2026-12-09',
        lastCumulative: 18000,
        preRebootDelta: 0,
      );

      expect(r.todaySteps, 0);
      expect(r.todaySteps, isNot(18000),
          reason: 'this is the shipped bug: today == lastCumulative');
      expect(r.preRebootDelta, 0,
          reason: "yesterday's steps are not today's");
    });

    test('never returns lastCumulative, at any magnitude', () {
      // The caps are at 100,000, so the bug is only loud when the device has
      // been up long enough. Small values slipped through silently.
      for (final last in [900, 17949, 18000, 99999, 480000]) {
        final r = compute(
          cumulative: 42,
          today: '2026-12-10',
          baseline: 123,
          lastDate: '2026-12-09',
          lastCumulative: last,
          preRebootDelta: 0,
        );

        expect(r.todaySteps, 0, reason: 'lastCumulative=$last leaked through');
      }
    });

    test('a pre-existing preRebootDelta is still discarded', () {
      final r = compute(
        cumulative: 10,
        today: '2026-12-10',
        baseline: 0,
        lastDate: '2026-12-09',
        lastCumulative: 5000,
        preRebootDelta: 4000,
      );

      expect(r.todaySteps, 0);
      expect(r.preRebootDelta, 0);
    });
  });

  group('invariants', () {
    test('never negative', () {
      final r = compute(
        cumulative: 100,
        today: '2026-12-10',
        baseline: 900,
        lastDate: '2026-12-10',
        lastCumulative: 100,
        preRebootDelta: 0,
      );

      expect(r.todaySteps, greaterThanOrEqualTo(0));
    });

    test('today can never exceed the current cumulative reading plus carry',
        () {
      // The failure mode in both incidents was today's count exceeding what
      // the sensor could possibly have counted this boot. Assert the bound
      // directly so any future reordering trips here.
      final cases = <Map<String, Object?>>[
        {'c': 50, 'b': 100, 'ld': '2026-12-09', 'lc': 18000, 'prd': 0},
        {'c': 300, 'b': 499000, 'ld': '2026-12-10', 'lc': 500300, 'prd': 0},
        {'c': 12500, 'b': 10000, 'ld': '2026-12-10', 'lc': 12000, 'prd': 0},
        {'c': 20, 'b': null, 'ld': null, 'lc': null, 'prd': null},
      ];

      for (final k in cases) {
        final r = compute(
          cumulative: k['c']! as int,
          today: '2026-12-10',
          baseline: k['b'] as int?,
          lastDate: k['ld'] as String?,
          lastCumulative: k['lc'] as int?,
          preRebootDelta: k['prd'] as int?,
        );

        expect(r.todaySteps, lessThanOrEqualTo(r.preRebootDelta + r.lastCumulative),
            reason: 'unbounded total for $k');
      }
    });

    test('returned state round-trips into a stable second call', () {
      // Calling twice with no new sensor data must not change the answer.
      final first = compute(
        cumulative: 300,
        today: '2026-12-10',
        baseline: 499000,
        lastDate: '2026-12-10',
        lastCumulative: 500300,
        preRebootDelta: 0,
      );

      final second = compute(
        cumulative: 300,
        today: '2026-12-10',
        baseline: first.baseline,
        lastDate: first.lastDate,
        lastCumulative: first.lastCumulative,
        preRebootDelta: first.preRebootDelta,
      );

      expect(second.todaySteps, first.todaySteps);
      expect(second.baseline, first.baseline);
      expect(second.preRebootDelta, first.preRebootDelta);
    });
  });
}
