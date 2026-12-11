import 'package:flutter_test/flutter_test.dart';
import 'package:stepbattle/services/step_source_aggregator.dart';

/// Tests for the source-priority decision.
///
/// This is the second pure function extracted out of the step pipeline for
/// the same reason as `computeTodaySteps`: a wrong answer here becomes a
/// PERMANENT database write, because `profiles.total_steps_all_time` is a
/// high-water mark that never follows a revision back down.
///
/// The bug these exist to pin down (2026-12-11): a 3-second Health Connect
/// timeout used to return the integer `0`, which passed the `>= 0` validity
/// check but lost the `> 0` priority test — so a hiccup was indistinguishable
/// from "you walked zero steps" and silently handed the aggregate to a native
/// pedometer whose stored day-baseline was drifting high. On battle `9e8f…`
/// that banked +517 steps for one player and +1,156 for the other,
/// permanently, and would have declared the wrong winner.
///
/// The group that matters if you are reordering the branches is
/// "an authorized Health Connect that does not answer".
void main() {
  AggregatePick pick({
    int? hc,
    required int native,
    int? fit,
    bool hcKnownToWork = false,
    int failures = 0,
  }) =>
      pickAggregate(
        hcSteps: hc,
        nativeSteps: native,
        fitSteps: fit,
        hcKnownToWork: hcKnownToWork,
        hcConsecutiveFailures: failures,
      );

  group('normal priority order', () {
    test('Health Connect wins when it answers with steps', () {
      final r = pick(hc: 1159, native: 1676, fit: 900);
      expect(r.steps, 1159);
      expect(r.winner, StepSourceWinner.healthConnect);
      expect(r.suppressed, isFalse);
    });

    test('Fit OUTRANKS native — native is the last resort', () {
      // Changed 2026-12-11. Native used to win here. Both platform
      // aggregators now outrank the raw sensor, because the sensor's figure
      // is derived from a stored day-baseline that can be poisoned without
      // bound or warning, and HC/Fit report an already-reconciled number.
      final r = pick(hc: null, native: 1676, fit: 900);
      expect(r.steps, 900);
      expect(r.winner, StepSourceWinner.googleFit);
      expect(r.suppressed, isFalse);
    });

    test('native wins when it is all the device has', () {
      final r = pick(hc: null, native: 1676, fit: null);
      expect(r.steps, 1676);
      expect(r.winner, StepSourceWinner.native);
      expect(r.suppressed, isFalse);
    });

    test('Fit wins when HC is absent and native reads zero', () {
      final r = pick(hc: null, native: 0, fit: 900);
      expect(r.steps, 900);
      expect(r.winner, StepSourceWinner.googleFit);
    });

    test('HC still outranks Fit', () {
      final r = pick(hc: 1159, native: 1676, fit: 900);
      expect(r.steps, 1159);
      expect(r.winner, StepSourceWinner.healthConnect);
    });

    test('nothing anywhere reports zero, not a crash', () {
      final r = pick(hc: null, native: 0, fit: null);
      expect(r.steps, 0);
      expect(r.winner, StepSourceWinner.none);
      expect(r.suppressed, isFalse);
    });
  });

  group('an authorized Health Connect that does not answer', () {
    // THE REGRESSION TEST. Before the fix this returned native's 1676 and
    // wrote it to step_logs, ratcheting the lifetime counter by the 517-step
    // difference and inflating every live battle score for good.
    test('does NOT fall back to native — the tick is skipped', () {
      final r = pick(hc: null, native: 1676, hcKnownToWork: true);
      expect(r.steps, 0, reason: 'a 0 aggregate makes every syncSteps call '
          'site skip the write instead of persisting native drift');
      expect(r.winner, StepSourceWinner.none);
      expect(r.suppressed, isTrue);
    });

    test('does NOT suppress when Fit answered — Fit is trusted', () {
      // The suppression exists to keep the raw sensor out, not to throw away
      // a reconciled reading. Fit is checked BEFORE the suppression branch.
      final r = pick(hc: null, native: 0, fit: 4000, hcKnownToWork: true);
      expect(r.steps, 4000);
      expect(r.winner, StepSourceWinner.googleFit);
      expect(r.suppressed, isFalse);
    });

    test('suppresses when HC and Fit are both silent', () {
      final r = pick(hc: null, native: 1676, fit: null, hcKnownToWork: true);
      expect(r.steps, 0);
      expect(r.winner, StepSourceWinner.none);
      expect(r.suppressed, isTrue);
    });

    test('an HC answer of exactly zero is an ANSWER, so native may win', () {
      // Distinguishing these two cases is the entire fix: 0 means "you have
      // not walked today", null means "we do not know".
      final r = pick(hc: 0, native: 1676, hcKnownToWork: true);
      expect(r.steps, 1676);
      expect(r.winner, StepSourceWinner.native);
      expect(r.suppressed, isFalse);
    });

    test('gives up after the failure cap so tracking cannot freeze', () {
      final capped = pick(
        hc: null,
        native: 1676,
        hcKnownToWork: true,
        failures: kHcFailuresBeforeFallback,
      );
      expect(capped.steps, 1676);
      expect(capped.winner, StepSourceWinner.native);
      expect(capped.suppressed, isFalse);
    });

    test('still suppresses on the tick just below the cap', () {
      final r = pick(
        hc: null,
        native: 1676,
        hcKnownToWork: true,
        failures: kHcFailuresBeforeFallback - 1,
      );
      expect(r.suppressed, isTrue);
    });

    test('fails OPEN when HC is not known to work', () {
      // A device that genuinely has no Health Connect must be unaffected.
      final r = pick(hc: null, native: 1676, hcKnownToWork: false);
      expect(r.steps, 1676);
      expect(r.suppressed, isFalse);
    });
  });

  group('per-day sanity cap', () {
    test('an absurd Health Connect value is rejected, native wins', () {
      final r = pick(hc: kStepsPerDayMax + 1, native: 1676);
      expect(r.hcValid, isFalse);
      expect(r.steps, 1676);
      expect(r.winner, StepSourceWinner.native);
    });

    test('an absurd native value is rejected, HC still wins', () {
      final r = pick(hc: 1159, native: kStepsPerDayMax + 1);
      expect(r.nativeValid, isFalse);
      expect(r.steps, 1159);
    });

    test('an absurd native value with no HC falls through to Fit', () {
      final r = pick(hc: null, native: kStepsPerDayMax + 1, fit: 900);
      expect(r.nativeValid, isFalse);
      expect(r.steps, 900);
      expect(r.winner, StepSourceWinner.googleFit);
    });

    test('a null source is valid-but-absent, never invalid', () {
      final r = pick(hc: null, native: 100, fit: null);
      expect(r.hcValid, isTrue);
      expect(r.fitValid, isTrue);
    });

    test('exactly at the cap is still accepted', () {
      final r = pick(hc: kStepsPerDayMax, native: 10);
      expect(r.hcValid, isTrue);
      expect(r.steps, kStepsPerDayMax);
    });

    test('a negative reading is rejected', () {
      final r = pick(hc: -1, native: 500);
      expect(r.hcValid, isFalse);
      expect(r.steps, 500);
    });
  });
}
