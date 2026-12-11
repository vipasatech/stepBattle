import 'dart:developer' as dev;

import '../utils/app_logger.dart';
import 'google_fit_service.dart';
import 'health_service.dart';
import 'native_step_service.dart';

/// Which source produced the aggregate.
enum StepSourceWinner { healthConnect, native, googleFit, none }

/// Outcome of [pickAggregate] — the winning value, who won, and the
/// per-source validity flags the caller needs for logging and [StepReading].
class AggregatePick {
  final int steps;
  final StepSourceWinner winner;

  /// True when a Health Connect that is KNOWN TO WORK on this device simply
  /// did not answer, and we deliberately declined to substitute another
  /// source. [steps] is 0, which every `syncSteps` call site already treats
  /// as "nothing to write" — so the tick is skipped rather than written with
  /// a different source's number.
  final bool suppressed;

  final bool hcValid;
  final bool nativeValid;
  final bool fitValid;

  const AggregatePick({
    required this.steps,
    required this.winner,
    required this.hcValid,
    required this.nativeValid,
    required this.fitValid,
    this.suppressed = false,
  });
}

/// A reading above this can't be a real human walking — almost always a
/// corrupt cumulative baseline.
const int kStepsPerDayMax = 100000;

/// How many consecutive non-answers from a known-working Health Connect we
/// will skip before accepting another source anyway.
///
/// Bounded on purpose: suppressing forever would freeze step tracking
/// completely if HC breaks permanently (an OS-level permission revoke that
/// leaves our cached `isAuthorized` stale), which is a worse failure than
/// drift. Three ticks covers a transient hiccup; beyond that, stale data is
/// the bigger problem.
const int kHcFailuresBeforeFallback = 3;

/// The source-priority decision, as a pure function.
///
/// Extracted for the same reason [computeTodaySteps] is: this is the point
/// where a wrong answer becomes a permanent database write, and it has to be
/// provable without a device. See `test/unit/aggregate_pick_test.dart`.
///
/// [hcSteps] and [fitSteps] are nullable, and `null` means **the source did
/// not answer** — which is NOT the same fact as answering zero. Conflating
/// the two is what caused the 2026-12-11 battle-score drift: a 3-second
/// Health Connect timeout returned the integer 0, which lost the `> 0` test
/// and silently handed the aggregate to a native pedometer whose stored
/// day-baseline was drifting high. That inflated number was written to
/// `step_logs`, and its positive delta ratcheted
/// `profiles.total_steps_all_time` — a high-water mark that never follows a
/// revision back down.
///
/// Priority, in order (changed 2026-12-11 — native was 2nd, now LAST):
///
///   1. Health Connect / HealthKit, if it answered with steps
///   2. Google Fit, if it answered with steps
///   3. Health Connect known-working but SILENT → suppress, return 0,
///      for up to [kHcFailuresBeforeFallback] ticks
///   4. native pedometer, if valid and > 0
///   5. nothing → 0
///
/// The platform aggregators (1, 2) both outrank the raw sensor because the
/// sensor is the only source whose number is DERIVED rather than reported:
/// `TYPE_STEP_COUNTER` is cumulative-since-boot, so today's figure is
/// `sensorTotal − storedDayBaseline`, and it is that stored baseline which
/// gets poisoned — by reboots, by sensor batching, by a missed midnight
/// rollover. When it does, the error is unbounded and silent. This has
/// shipped twice: 40k–200k values on 2026-05-26, and 17,949 steps against a
/// real 1,256 on 2026-12-10. Neither tripped the 100,000 caps here or in
/// `StepService`. Health Connect and Fit report a figure the platform
/// already reconciled, so they have no equivalent failure mode.
///
/// Native is therefore a LAST RESORT: correct to use when it is all the
/// device has, wrong to prefer when a reconciled source is available.
///
/// Note the suppression sits at 3, AFTER Fit — if Health Connect blinks but
/// Fit answered, we take Fit rather than skipping the tick.
AggregatePick pickAggregate({
  required int? hcSteps,
  required int nativeSteps,
  required int? fitSteps,
  required bool hcKnownToWork,
  required int hcConsecutiveFailures,
  int perDayMax = kStepsPerDayMax,
}) {
  final hcValid = hcSteps == null || (hcSteps >= 0 && hcSteps <= perDayMax);
  final nativeValid = nativeSteps >= 0 && nativeSteps <= perDayMax;
  final fitValid = fitSteps == null || (fitSteps >= 0 && fitSteps <= perDayMax);

  AggregatePick pick(int steps, StepSourceWinner winner,
          {bool suppressed = false}) =>
      AggregatePick(
        steps: steps,
        winner: winner,
        hcValid: hcValid,
        nativeValid: nativeValid,
        fitValid: fitValid,
        suppressed: suppressed,
      );

  // 1 — Health Connect / HealthKit. The authoritative source when present.
  if (hcValid && (hcSteps ?? 0) > 0) {
    return pick(hcSteps!, StepSourceWinner.healthConnect);
  }

  // 2 — Google Fit. Also a reconciled platform figure, so it outranks the
  // raw sensor. In practice this branch is rarely reached: Google retired
  // the Fit REST API and `GoogleFitService` auto-disables the toggle on a
  // 403, so Fit is `null` for most users. Kept correct for the ones where
  // it still answers.
  if (fitValid && (fitSteps ?? 0) > 0) {
    return pick(fitSteps!, StepSourceWinner.googleFit);
  }

  // 3 — Health Connect works on this device but gave us nothing this tick,
  // and Fit had nothing either. Decline to substitute the sensor: losing
  // one tick's freshness is recoverable, writing a poisoned baseline into
  // `total_steps_all_time` is not (that counter never decreases).
  if (hcKnownToWork &&
      hcSteps == null &&
      hcConsecutiveFailures < kHcFailuresBeforeFallback) {
    return pick(0, StepSourceWinner.none, suppressed: true);
  }

  // 4 — native pedometer, last resort. See the priority note above.
  if (nativeValid && nativeSteps > 0) {
    return pick(nativeSteps, StepSourceWinner.native);
  }
  return pick(0, StepSourceWinner.none);
}

/// Per-source today-step values plus aggregate. Surfaced to the debug
/// screen so we can see, in real time, which source(s) are agreeing or
/// disagreeing.
class StepReading {
  /// Steps from the device's hardware pedometer (`TYPE_STEP_COUNTER`).
  /// Always available on Android phones with a pedometer chip.
  final int nativeSteps;

  /// Steps from Health Connect (Android 14+) / HealthKit (iOS).
  /// Returns the user's authoritative count when an OEM source is feeding it.
  /// May lag native by 1–15 minutes on Android (Samsung Health batches push).
  final int healthConnectSteps;

  /// Steps from Google Fit REST API. `null` when Fit fallback is disabled
  /// or the user hasn't granted the `fitness.activity.read` scope. A
  /// distinct null vs. 0 lets us tell "Fit said the user walked 0 today"
  /// from "we didn't ask Fit at all."
  final int? googleFitSteps;

  /// Effective value the rest of the app reads. Chosen by [pickAggregate]
  /// (HC-preferred, with per-source sanity checks against impossible
  /// readings).
  final int aggregate;

  /// Per-source timeout / error snapshots for the debug screen.
  final Duration nativeLatency;
  final Duration healthConnectLatency;
  final Duration googleFitLatency;
  final String? nativeError;
  final String? healthConnectError;
  final String? googleFitError;

  const StepReading({
    required this.nativeSteps,
    required this.healthConnectSteps,
    this.googleFitSteps,
    required this.aggregate,
    required this.nativeLatency,
    required this.healthConnectLatency,
    this.googleFitLatency = Duration.zero,
    this.nativeError,
    this.healthConnectError,
    this.googleFitError,
  });
}

/// Orchestrates all step data sources behind a single API.
///
/// Source selection (changed from the original `max()` policy after a
/// corrupt native baseline poisoned today's step count with a 40k+ value
/// — see logs/2026-05-26_15-15-42):
///
///   1. Run a sanity check on each per-source reading. Anything >
///      [_perDayMax] is treated as "this source is lying" and discarded
///      with a `sourceRejected` warning.
///   2. Prefer Health Connect when available — it's the authoritative
///      OEM-fed value on Android (Samsung Health, Mi Fit, Fitbit, etc.).
///   3. Fall back to native pedometer for devices without an HC feeder
///      (Realme/Motorola on a fresh install).
///   4. Google Fit fallback only when explicitly opted in.
///
/// If native disagrees wildly with HC (HC=440, native=40k), trust HC and
/// ask NativeStepService to repair its corrupt baseline (see
/// [NativeStepService.repairBaselineFromTrustedSource]).
class StepSourceAggregator {
  final NativeStepService _native;
  final HealthService _hc;
  final GoogleFitService _fit;

  /// Last computed reading. Used by `getTodaySteps()` callers that want a
  /// monotonic-within-a-day floor and by the debug screen.
  StepReading? _lastReading;
  StepReading? get lastReading => _lastReading;

  /// Anything beyond this is treated as garbage. The world record for
  /// most steps in 24h is around 200k; everyday users top out well below.
  /// 100k gives plenty of headroom but rejects the corrupt-baseline
  /// scenario (which surfaces as the device's lifetime step count, often
  /// in the 40k–200k+ range).
  static const int _perDayMax = 100000;

  /// If native says >10k MORE than HC (when HC is available and trusted),
  /// we conclude native's baseline is wrong and repair it.
  static const int _nativeDriftFromHCToRepair = 10000;

  /// Bumped 1s → 3s in 1.1.6+28.
  ///
  /// Rationale: on mid-range OEM Androids (moto g35, older Realme /
  /// Xiaomi models) the first async pull of TYPE_STEP_COUNTER can
  /// take 2-3 seconds because the sensor batches readings internally.
  /// The prior 1-second cutoff silently dropped native reads on
  /// those devices — surfacing as `slow_native_read` in Diagnostics
  /// and leaving genuinely-counted steps stuck in the sensor. Lavanya's
  /// moto g35 (2026-08-18): 1,085 real steps captured in the sensor,
  /// but never surfaced because every read timed out at 1 second.
  /// 3 seconds gives OEM sensors enough time to respond without
  /// noticeably slowing hot-path reads (which normally return in
  /// <200ms — that's why hot reads still feel instant).
  static const _nativeTimeout = Duration(seconds: 3);
  static const _hcTimeout = Duration(seconds: 3);
  static const _fitTimeout = Duration(seconds: 5);

  /// True once Health Connect has answered at least once in this process —
  /// proof it works on this device, so a later non-answer is a failure to be
  /// skipped rather than an absence to fall back from. See [pickAggregate].
  bool _hcHasAnswered = false;

  /// Consecutive Health Connect non-answers. Reset by any answer, including
  /// a legitimate zero. Bounds the suppression above so a permanently broken
  /// Health Connect can't freeze step tracking.
  int _hcConsecutiveFailures = 0;

  StepSourceAggregator({
    required NativeStepService native,
    required HealthService healthService,
    required GoogleFitService googleFit,
  })  : _native = native,
        _hc = healthService,
        _fit = googleFit;

  Future<void> warmUp() async {
    await _native.start();
  }

  Future<int> getTodaySteps() async {
    final reading = await readWithDebug();
    return reading.aggregate;
  }

  Future<StepReading> readWithDebug() async {
    final nativeStart = DateTime.now();
    final hcStart = DateTime.now();
    final fitStart = DateTime.now();

    final nativeFuture = Future<int>(() {
      try {
        return _native.getTodaySteps();
      } catch (_) {
        return 0;
      }
    });

    // `null`, NOT 0, is the failure sentinel — the same one Google Fit uses
    // below. This matters more than it looks: a slow or throwing Health
    // Connect read used to collapse to the integer 0, which passes the
    // `>= 0` validity check but fails the `> 0` test in the priority pick,
    // so a 3-second hiccup was indistinguishable from "you walked zero
    // steps" and silently handed the aggregate to the native pedometer.
    // Native reads HIGH when its stored day-baseline has drifted, that
    // inflated number got written to `step_logs`, and the positive delta
    // ratcheted `profiles.total_steps_all_time` — which never follows a
    // revision back DOWN. One slow call permanently inflated every live
    // battle score by whatever native happened to be drifting by.
    final Future<int?> hcFuture = _hc
        .getTodaySteps()
        .then<int?>((v) => v)
        .timeout(_hcTimeout, onTimeout: () => null)
        .catchError((_) => null);

    final fitFuture = _fit.isEnabled
        ? _fit
            .getTodaySteps()
            .timeout(_fitTimeout, onTimeout: () => null)
            .catchError((_) => null)
        : Future<int?>.value(null);

    final results = await Future.wait<dynamic>([
      nativeFuture,
      hcFuture,
      fitFuture,
    ]);
    final nativeRaw = results[0] as int;
    // Nullable: `null` means "Health Connect did not answer", which is a
    // different fact from "Health Connect answered zero".
    final hcRaw = results[1] as int?;
    final fitRaw = results[2] as int?;

    final nativeLatency = DateTime.now().difference(nativeStart);
    final hcLatency = DateTime.now().difference(hcStart);
    final fitLatency = DateTime.now().difference(fitStart);

    // -------------------------------------------------------------------
    // Track whether Health Connect is KNOWN to work here, so a non-answer
    // can be told apart from "this device has no Health Connect".
    //
    // Two independent signals, OR'd, because either alone has a blind spot:
    //   • `_hcHasAnswered` — HC has answered at least once in this process.
    //     Accurate, but a fresh background isolate starts without it.
    //   • `_hc.isAuthorized` — the cached permission flag. Covers the fresh
    //     isolate, but is false until something calls `hasPermissions()`.
    // If neither is set we fail OPEN (fall back as before), so a device
    // genuinely without Health Connect is unaffected.
    // -------------------------------------------------------------------
    if (hcRaw != null) {
      _hcHasAnswered = true;
      _hcConsecutiveFailures = 0;
    } else {
      _hcConsecutiveFailures++;
    }
    final hcKnownToWork = _hcHasAnswered || _hc.isAuthorized;

    final pick = pickAggregate(
      hcSteps: hcRaw,
      nativeSteps: nativeRaw,
      fitSteps: fitRaw,
      hcKnownToWork: hcKnownToWork,
      hcConsecutiveFailures: _hcConsecutiveFailures,
      perDayMax: _perDayMax,
    );
    final nativeValid = pick.nativeValid;
    final hcValid = pick.hcValid;
    final fitValid = pick.fitValid;

    if (pick.suppressed) {
      AppLogger.health.w('aggregator:hcFailedNoFallback', fields: {
        'consecutiveFailures': _hcConsecutiveFailures,
        'cap': kHcFailuresBeforeFallback,
        'nativeWouldHaveReported': nativeRaw,
        'hcLatencyMs': hcLatency.inMilliseconds,
        'note': 'skipping this tick rather than writing native drift',
      });
    }

    if (!nativeValid) {
      AppLogger.health.w('aggregator:sourceRejected', fields: {
        'source': 'native',
        'value': nativeRaw,
        'reason': 'exceeds_per_day_max_$_perDayMax',
      });
    }
    if (!hcValid) {
      AppLogger.health.w('aggregator:sourceRejected', fields: {
        'source': 'health_connect',
        'value': hcRaw,
        'reason': 'exceeds_per_day_max_$_perDayMax',
      });
    }
    if (!fitValid) {
      AppLogger.health.w('aggregator:sourceRejected', fields: {
        'source': 'google_fit',
        'value': fitRaw,
        'reason': 'exceeds_per_day_max_$_perDayMax',
      });
    }

    // -------------------------------------------------------------------
    // Detect "native baseline poisoned" — native is valid by itself but
    // dramatically higher than HC, which is the authoritative source when
    // present. Ask NativeStepService to repair so the next read converges.
    // -------------------------------------------------------------------
    if (nativeValid &&
        hcValid &&
        hcRaw != null &&
        hcRaw > 0 &&
        nativeRaw - hcRaw > _nativeDriftFromHCToRepair) {
      AppLogger.health.w('aggregator:nativeBaselineDrift', fields: {
        'native': nativeRaw,
        'hc': hcRaw,
        'drift': nativeRaw - hcRaw,
      });
      // Fire and forget — repair persists to Hive; next read picks up the
      // corrected baseline.
      _native.repairBaselineFromTrustedSource(trustedTodaySteps: hcRaw);
    }

    // The winner was decided above by [pickAggregate] — see its doc for the
    // priority order and why an absent source is skipped rather than scored
    // as zero.
    final aggregate = pick.steps;

    String? nativeErr;
    if (!nativeValid) {
      nativeErr = 'invalid_value_$nativeRaw';
    } else {
      if (nativeLatency > _nativeTimeout) nativeErr = 'slow_native_read';
      if (!_native.isAvailable) nativeErr ??= _native.lastError;
    }

    String? hcErr;
    if (hcRaw == null) {
      // Absent, not zero. Distinguished here so the step-sources screen and
      // the hourly source log can tell a hiccup from an empty day.
      if (pick.suppressed) {
        hcErr = 'no_answer_tick_skipped';
      } else {
        hcErr = hcLatency >= _hcTimeout ? 'timeout' : 'unavailable';
      }
    } else if (!hcValid) {
      hcErr = 'invalid_value_$hcRaw';
    } else if (hcLatency >= _hcTimeout) {
      hcErr = 'timeout';
    }

    String? fitErr;
    if (!fitValid) {
      fitErr = 'invalid_value_$fitRaw';
    } else if (_fit.isEnabled && fitRaw == null) {
      fitErr = _fit.lastError ?? 'fit_unavailable';
    }

    final reading = StepReading(
      // Surface the validated value to consumers (debug screen included)
      // so the dashboard never shows the rejected number as if it were
      // real. Invalid reads collapse to 0 here.
      nativeSteps: nativeValid ? nativeRaw : 0,
      // Stays a non-nullable `int` on purpose: every consumer tests
      // `healthConnectSteps > 0` to mean "HC has data", and an absent read
      // collapsing to 0 is exactly that. `healthConnectError` carries the
      // absent-vs-empty distinction for anything that needs it.
      healthConnectSteps: hcValid ? (hcRaw ?? 0) : 0,
      googleFitSteps: fitValid ? fitRaw : null,
      aggregate: aggregate,
      nativeLatency: nativeLatency,
      healthConnectLatency: hcLatency,
      googleFitLatency: fitLatency,
      nativeError: nativeErr,
      healthConnectError: hcErr,
      googleFitError: fitErr,
    );
    _lastReading = reading;

    dev.log(
      'native=$nativeRaw(${nativeValid ? "ok" : "drop"}) '
      'hc=$hcRaw(${hcValid ? "ok" : "drop"}) '
      'fit=${fitRaw ?? "null"}(${fitValid ? "ok" : "drop"}) '
      'agg=$aggregate '
      'errs={n=${nativeErr ?? "-"}, h=${hcErr ?? "-"}, f=${fitErr ?? "-"}}',
      name: 'StepSourceAggregator',
    );

    return reading;
  }
}
