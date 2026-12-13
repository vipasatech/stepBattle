import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../config/constants.dart';
import '../models/mission_model.dart';
import '../models/step_log_model.dart';
import '../utils/app_logger.dart';
import '../utils/jwt_retry.dart';
import 'google_fit_service.dart';
import 'health_service.dart';
import 'mission_service.dart';
import 'native_step_service.dart';
import 'step_source_aggregator.dart';
import 'perfect_month_service.dart';
import 'xp_service.dart';

/// Syncs step data between the local health store and Supabase.
///
/// Per-sync flow:
///   1. Upsert `step_logs` row for (user, today) and increment
///      `profiles.total_steps_all_time` by the delta vs. the previous value.
///   2. Award XP for crossed 1k-step thresholds + daily-goal bonus.
///   3. Propagate to mission progress, active battles, and clan member rows.
///
/// Phase-2 status:
///   • step_logs + profile counters: Supabase ✓
///   • XP awards: Supabase ✓ (via XPService — already migrated)
///   • Mission / battle / clan propagation: stubbed; remaining phases will
///     replace these.
class StepService {
  final SupabaseClient _supabase;
  final MissionService _missionService;
  final XPService _xpService;
  final PerfectMonthService _perfectMonthService;

  StepService({
    SupabaseClient? supabase,
    MissionService? missionService,
    XPService? xpService,
    PerfectMonthService? perfectMonthService,
  })  : _supabase = supabase ?? Supabase.instance.client,
        _missionService = missionService ?? MissionService(),
        _xpService = xpService ?? XPService(),
        _perfectMonthService =
            perfectMonthService ?? PerfectMonthService();

  /// Largest jump in a single sync we'll accept. World-record steppers
  /// peak around 200k/day; any single-call delta beyond this is the
  /// poisoned-baseline failure mode we hit on 2026-05-26.
  static const int _perSyncMaxDelta = 100000;

  // ---------------------------------------------------------------------------
  // MAIN SYNC
  // ---------------------------------------------------------------------------

  /// Monotonic tick counter, and when the previous tick ran. Instance state,
  /// so a fresh background isolate starts clean — correct, because it has no
  /// previous tick of its own to measure against.
  int _tick = 0;
  DateTime? _lastTickAt;

  /// Fastest cadence a human sustains, in steps per second. Sprinters peak
  /// near 4.4. Anything above this across a multi-second gap is a sensor
  /// artefact, not a walk — and it is the signal both historical pedometer
  /// blowups would have tripped, while sailing straight through the
  /// 100,000-step caps.
  static const double _maxHumanStepsPerSecond = 5.0;

  /// [reading] is optional and used ONLY to enrich the canonical `sync` log
  /// line with the per-source breakdown that produced [steps]. Pass it where
  /// you have it — without it the line still records the outcome, just not
  /// which source won or what the others said.
  Future<void> syncSteps({
    required String userId,
    required int steps,
    required String source,
    StepReading? reading,
  }) async {
    final startedAt = DateTime.now();
    final today = DateFormat('yyyy-MM-dd').format(startedAt);
    final calories = (steps * AppConstants.caloriesPerStep).round();

    final tick = ++_tick;
    final sinceLast = _lastTickAt == null
        ? null
        : startedAt.difference(_lastTickAt!).inSeconds;
    _lastTickAt = startedAt;

    // Names the stage that threw, so `sync:failed` says WHERE rather than
    // just that the tick died.
    var phase = 'stepLog';
    try {
      final write = await _writeStepLog(
        userId: userId,
        today: today,
        steps: steps,
        calories: calories,
        source: source,
      );

      // Streak-milestone XP — the streak counters themselves are
      // updated by a DB trigger on step_logs insert; we just read
      // the fresh values and pay out first-7 / every-30-day bonuses
      // if the user crossed a new threshold.
      phase = 'streakMilestone';
      await _awardStreakMilestoneXP(userId: userId);

      // Perfect-month XP — tier-scaled bonus for a calendar month
      // with `step_count > 0` on every day. Idempotent (guarded by
      // profiles.last_perfect_month_awarded), safe to call every
      // sync — short-circuits quickly on months we've already paid.
      phase = 'perfectMonth';
      await _perfectMonthService.checkAndAward(userId: userId);

      // Phase 3 — mission progress.
      phase = 'missions';
      final missions = await _propagateToMissions(userId, steps);

      // Phase 4 — active battles. `steps` is diagnostics-only here (see the
      // method's doc); it takes no part in either scoring formula.
      phase = 'battles';
      final battles = await _propagateToActiveBattles(userId, steps);

      // Phase 6 — clan member's `steps_today` (the dashboard ranks members
      // by this).
      phase = 'clan';
      final inClan = await _propagateToClan(userId, steps);

      // Physically-impossible cadence. Warned rather than blocked: by this
      // point the write has happened, and a false positive must not be able
      // to stall a real user's steps. The warn is the hook a future hard
      // gate can be built on once we have field data on how often it fires.
      final rate = (sinceLast != null && sinceLast > 0 && write.delta > 0)
          ? write.delta / sinceLast
          : null;
      if (rate != null && rate > _maxHumanStepsPerSecond) {
        AppLogger.step.w('sync:impossibleRate', fields: {
          'tick': tick,
          'delta': write.delta,
          'seconds': sinceLast,
          'stepsPerSec': rate.toStringAsFixed(1),
          'limit': _maxHumanStepsPerSecond,
          'source': source,
        });
      }

      // ---- THE CANONICAL LINE -------------------------------------------
      // One entry per tick carrying the whole decision. This replaces ~15
      // narrow entries; at 1/tick the 500-slot ring buffer spans hours
      // instead of ~30 minutes, so the in-app viewer can actually reach
      // back to when a problem started.
      //
      // `natGap` is the drift canary: native minus the value we accepted.
      // A persistent positive value is a poisoned pedometer baseline, and
      // it is the single number whose absence made the 2026-12-11
      // battle-score drift invisible.
      AppLogger.step.i('sync', fields: {
        'tick': tick,
        'ms': DateTime.now().difference(startedAt).inMilliseconds,
        'since': sinceLast,
        'rate': rate?.toStringAsFixed(1),
        'src': source,
        'agg': steps,
        if (reading != null) 'hc': reading.healthConnectError ?? reading.healthConnectSteps,
        if (reading != null) 'hcMs': reading.healthConnectLatency.inMilliseconds,
        if (reading != null) 'fit': reading.googleFitError ?? reading.googleFitSteps,
        if (reading != null) 'nat': reading.nativeError ?? reading.nativeSteps,
        if (reading != null) 'natMs': reading.nativeLatency.inMilliseconds,
        if (reading != null) 'natGap': reading.nativeSteps - steps,
        'prev': write.prev,
        'delta': write.delta,
        'logged': write.written,
        'life': battles.lifetime,
        'battles': battles.lines,
        'missions': missions,
        'clan': inClan,
      });
    } catch (e, s) {
      AppLogger.step.e('sync:failed',
          fields: {
            'tick': tick,
            'phase': phase,
            'userId': userId,
            'steps': steps,
            'source': source,
          },
          error: e,
          stack: s);
      rethrow;
    }
  }

  // ---------------------------------------------------------------------------
  // step_logs upsert + profile lifetime counter
  // ---------------------------------------------------------------------------

  /// Returns what happened, for the caller's canonical `sync` line, instead
  /// of logging a line of its own. `written` is false when the absurd-delta
  /// gate discarded the write.
  Future<({int prev, int delta, bool written})> _writeStepLog({
    required String userId,
    required String today,
    required int steps,
    required int calories,
    required String source,
  }) async {
    // Read previous so we can compute the delta to apply to total_steps_all_time.
    //
    // The JWT-expiry retry sits on THIS call and nowhere else in this
    // method, for two reasons:
    //
    //  1. It is side-effect free, so re-running it is always safe. The
    //     three writes below are not: if a token died after the
    //     `step_logs` upsert committed, re-running the whole method
    //     would re-read `prev` as the already-written value, compute
    //     `delta == 0`, and skip the `total_steps_all_time` increment —
    //     silently under-counting the lifetime counter that every
    //     active battle's `current_steps` is derived from.
    //  2. It is the first authed call of the tick, so healing it heals
    //     the rest: `withJwtRetry` refreshes the token on the shared
    //     client, and every later call in this method and in the
    //     streak / mission / battle / clan phases then proceeds on a
    //     fresh token. In the 2026-12-13 cluster all six failures came
    //     from one already-expired token, so this single guard covers
    //     the whole observed shape.
    //
    // A token that expires *mid-tick* (after this read succeeds) still
    // fails that tick, exactly as before — no worse than today, and the
    // next tick recovers.
    final existing = await withJwtRetry(
      () => _supabase
          .from('step_logs')
          .select('step_count')
          .eq('user_id', userId)
          .eq('date', today)
          .maybeSingle(),
      label: 'readStepLogPrev',
    );
    final previousSteps = (existing?['step_count'] as num?)?.toInt() ?? 0;
    final delta = steps - previousSteps;

    // Sanity gate: a single sync should never move today's count by more
    // than `_perSyncMaxDelta`. A larger jump means the source was
    // corrupted (the 40k/80k bug we saw with a poisoned native baseline)
    // — skip the write entirely so the lifetime counter doesn't get
    // polluted. The aggregator will repair the source on the next pass.
    if (delta.abs() > _perSyncMaxDelta) {
      AppLogger.step.w('sync:absurdDelta', fields: {
        'date': today,
        'prev': previousSteps,
        'new': steps,
        'delta': delta,
        'cap': _perSyncMaxDelta,
        'note': 'write discarded, step_logs unchanged',
      });
      return (prev: previousSteps, delta: delta, written: false);
    }

    try {
      await _supabase.from('step_logs').upsert(
        {
          'user_id': userId,
          'date': today,
          'step_count': steps,
          'calories': calories,
          'source': source,
          'synced_at': DateTime.now().toUtc().toIso8601String(),
        },
        onConflict: 'user_id,date',
      );

      if (delta > 0) {
        // Read-modify-write the lifetime counter. Postgres doesn't expose
        // FieldValue.increment-style atomic ops through PostgREST, so we
        // approximate by reading current then writing current+delta. Two
        // concurrent syncs could under-count; we accept that for MVP (steps
        // are monotonic and converge on the next sync).
        final profile = await _supabase
            .from('profiles')
            .select('total_steps_all_time')
            .eq('id', userId)
            .maybeSingle();
        final lifetime =
            (profile?['total_steps_all_time'] as num?)?.toInt() ?? 0;
        await _supabase.from('profiles').update({
          'total_steps_all_time': lifetime + delta,
          'last_active_at': DateTime.now().toUtc().toIso8601String(),
        }).eq('id', userId);
      } else if (delta < 0) {
        // The source revised today's count DOWN (a priority switch in
        // StepSourceAggregator, HC → native → Fit, can do this). `step_logs`
        // follows it down via the upsert above, but the lifetime counter
        // deliberately does NOT — it is a high-water mark. Every active
        // battle's `current_steps` is derived from that counter, so from this
        // moment the battle cards read HIGH against the Home card by
        // `-delta` until the source catches back up. Logged explicitly
        // because it is otherwise invisible: nothing fails and nothing warns.
        AppLogger.step.w('sync:lifetimeHeld', fields: {
          'date': today,
          'prev': previousSteps,
          'new': steps,
          'delta': delta,
          'note': 'total_steps_all_time not decremented (high-water mark)',
        });
      }
    } catch (e, s) {
      AppLogger.step.e('sync:stepLogFailed',
          fields: {'userId': userId, 'date': today}, error: e, stack: s);
      rethrow;
    }

    return (prev: previousSteps, delta: delta, written: true);
  }

  // ---------------------------------------------------------------------------
  // XP drip + daily goal bonus
  // ---------------------------------------------------------------------------

  /// Fetch the user's current + best streak from `profiles` (both
  /// maintained server-side by the step-log trigger) and delegate to
  /// [XPService.checkStreakMilestones] to award the first-7-day and
  /// every-30-day bonuses if the user has crossed a new threshold.
  /// Fires on every step sync — the XP service's flags make repeated
  /// calls idempotent.
  Future<void> _awardStreakMilestoneXP({required String userId}) async {
    try {
      final profile = await _supabase
          .from('profiles')
          .select('current_streak, longest_streak')
          .eq('id', userId)
          .maybeSingle();
      if (profile == null) return;
      final currentStreak =
          (profile['current_streak'] as num?)?.toInt() ?? 0;
      final bestStreak =
          (profile['longest_streak'] as num?)?.toInt() ?? 0;
      await _xpService.checkStreakMilestones(
        userId: userId,
        currentStreak: currentStreak,
        bestStreak: bestStreak,
      );
    } catch (e) {
      AppLogger.step.w('awardStreakMilestoneXP:failed',
          fields: {'userId': userId, 'err': e.toString()});
    }
  }

  // ---------------------------------------------------------------------------
  // Read helpers
  // ---------------------------------------------------------------------------

  /// Stream today's step log row. Emits null when the row doesn't exist
  /// yet (fresh day, no sync has run).
  ///
  /// Filter is `date == today` server-side. `step_logs` has an RLS
  /// policy scoping every row to `user_id = auth.uid()` (migration
  /// 0001), so the client already only ever sees the current user's
  /// rows — filtering by date alone is enough to reduce the wire
  /// payload to one row. Previously we filtered on `user_id` and
  /// picked today's row client-side, which streamed every daily row
  /// the user had (hundreds after a year) on every change.
  ///
  /// Supabase's realtime `.stream()` supports only ONE filter — see
  /// SupabaseStreamFilterBuilder in supabase 2.10; chaining a second
  /// `.eq()` doesn't compose.
  ///
  /// `today` is captured at subscription time; if the day rolls over
  /// while the stream is live, the caller should invalidate this
  /// provider to re-anchor on the new date.
  Stream<StepLogModel?> watchTodaySteps(String userId) {
    final today = DateFormat('yyyy-MM-dd').format(DateTime.now());
    return _supabase
        .from('step_logs')
        .stream(primaryKey: ['id'])
        .eq('date', today)
        .map((rows) {
          // Defensive: RLS should already restrict rows to this user,
          // but pin the check client-side too so a mis-scoped policy
          // can't leak someone else's row into the widget.
          final match = rows.firstWhere(
            (r) => r['user_id'] == userId,
            orElse: () => <String, dynamic>{},
          );
          if (match.isEmpty) return null;
          return StepLogModel.fromSupabaseRow(match);
        });
  }

  Future<List<StepLogModel>> getStepHistory({
    required String userId,
    required DateTime from,
    required DateTime to,
  }) async {
    final fmt = DateFormat('yyyy-MM-dd');
    final fromStr = fmt.format(from);
    final toStr = fmt.format(to);

    final rows = await _supabase
        .from('step_logs')
        .select()
        .eq('user_id', userId)
        .gte('date', fromStr)
        .lte('date', toStr)
        .order('date', ascending: false);

    return (rows as List)
        .map((r) =>
            StepLogModel.fromSupabaseRow(r as Map<String, dynamic>))
        .toList();
  }

  Future<int> getDailyTotal({
    required String userId,
    required DateTime date,
  }) async {
    final dateStr = DateFormat('yyyy-MM-dd').format(date);
    final row = await _supabase
        .from('step_logs')
        .select('step_count')
        .eq('user_id', userId)
        .eq('date', dateStr)
        .maybeSingle();
    return (row?['step_count'] as num?)?.toInt() ?? 0;
  }

  Future<int> getWeeklyTotal(String userId) async {
    final now = DateTime.now();
    final monday = now.subtract(Duration(days: now.weekday - 1));
    final start = DateTime(monday.year, monday.month, monday.day);

    final logs = await getStepHistory(userId: userId, from: start, to: now);
    return logs.fold<int>(0, (total, log) => total + log.stepCount);
  }

  // ---------------------------------------------------------------------------
  // Battle propagation (Phase 4)
  //
  // Each active battle this user participates in gets its `current_steps`
  // refreshed. There are TWO scoring models, and the one that applies is
  // decided by the battle's shape — never mixed:
  //
  //   DAILY (series_id != null)
  //     `current_steps = step_logs.step_count` for the participant's
  //     `competing_date`. This is the SAME source the server resolver reads
  //     (`resolve_daily_series_battle` in migration 0046), so the number on
  //     the card is by construction the number that decides the winner.
  //
  //   MULTI-DAY (series_id == null)
  //     `current_steps = profiles.total_steps_all_time − start_steps_baseline`.
  //     The baseline was captured when the battle activated (BattleService.
  //     _activateBattle), so steps before activation are not counted and
  //     steps keep accumulating across midnight without resetting. `step_logs`
  //     is per-date and cannot express a window spanning several days, which
  //     is why these battles still use the lifetime counter.
  // ---------------------------------------------------------------------------

  /// Why daily battles were moved off the lifetime counter (2026-12-11):
  ///
  /// `total_steps_all_time` is a HIGH-WATER MARK — `_writeStepLog` applies the
  /// delta only `if (delta > 0)` — while the per-day aggregate it is fed from
  /// can be revised DOWN. Any transient over-read therefore became a permanent
  /// positive offset on every live battle score, and the daily resolver would
  /// later overwrite `current_steps` from `step_logs` anyway. On battle
  /// `9e8f…` that offset was +517 for one player and +1,156 for the other,
  /// which showed one player leading by 476 when the resolver would have
  /// declared the OTHER the winner by 163.
  ///
  /// Reading `step_logs` here removes the disagreement at the source rather
  /// than papering over it, and makes the live score self-correcting: when a
  /// source revises down, the card follows.
  ///
  /// [todaySteps] is the aggregate this sync tick carried in — the same number
  /// the Home card renders. LOGGING ONLY; it never enters either calculation,
  /// because `step_logs` (already written by [_writeStepLog] earlier in this
  /// same [syncSteps] call) is the authoritative per-day value even when the
  /// absurd-delta gate rejected this tick's reading.
  /// Returns the lifetime counter it read (the caller's canonical `sync`
  /// line reports it, so no extra query is needed) and one compact
  /// descriptor per battle touched:
  ///
  ///   `9e8f:D:3438:drift+517`   daily — score, and the drift this fix is
  ///                             absorbing vs the old baseline arithmetic
  ///   `0013:M:174`              multi-day — score from lifetime − baseline
  Future<({int lifetime, List<String> lines})> _propagateToActiveBattles(
    String userId,
    int todaySteps,
  ) async {
    // Same auth-identity guard as _propagateToMissions — skip when
    // the caller's userId doesn't match the current session (typical
    // when a step-sync tick outlives a sign-out).
    final authUid = _supabase.auth.currentUser?.id;
    if (authUid == null || authUid != userId) {
      AppLogger.battle.w('sync:battleSkipStaleUser', fields: {
        'requested': userId,
        'authUid': authUid,
      });
      return (lifetime: 0, lines: const <String>[]);
    }
    try {
      // Read this user's lifetime counter — single profile lookup.
      final profile = await _supabase
          .from('profiles')
          .select('total_steps_all_time')
          .eq('id', userId)
          .maybeSingle();
      final lifetime =
          (profile?['total_steps_all_time'] as num?)?.toInt() ?? 0;

      // Read all participant rows for this user — server-side join with
      // battles restricts to active ones. `series_id` selects the scoring
      // model; `competing_date` is the date a daily battle scores on.
      final rows = await _supabase
          .from('battle_participants')
          .select('battle_id, start_steps_baseline, competing_date, '
              'battles!inner(status, series_id)')
          .eq('user_id', userId)
          .eq('invite_status', 'accepted')
          .eq('battles.status', 'active');

      // One `step_logs` read per distinct competing date, not per battle.
      // In practice this is a single query — every daily battle a user has
      // open is scoring on the same local date.
      final Map<String, int> loggedByDate = {};
      Future<int> loggedStepsFor(String dateStr) async {
        final cached = loggedByDate[dateStr];
        if (cached != null) return cached;
        final row = await _supabase
            .from('step_logs')
            .select('step_count')
            .eq('user_id', userId)
            .eq('date', dateStr)
            .maybeSingle();
        final value = (row?['step_count'] as num?)?.toInt() ?? 0;
        loggedByDate[dateStr] = value;
        return value;
      }

      int healed = 0;
      final lines = <String>[];
      for (final r in rows as List) {
        final m = r as Map<String, dynamic>;
        final battleId = m['battle_id'] as String;
        final rawBaseline = m['start_steps_baseline'] as num?;
        final seriesId = _embeddedSeriesId(m['battles']);
        final competingDate = m['competing_date'] as String?;

        // ---- DAILY: step_logs is authoritative ---------------------------
        // Checked BEFORE the baseline auto-heal below, because a daily
        // battle no longer needs a baseline at all. That retires the whole
        // class of bug the heal was written for (the 0046 spawn function
        // omitting `start_steps_baseline`, which left daily battles stuck
        // at zero) rather than continuing to patch around it.
        if (seriesId != null && competingDate != null) {
          final logged = await loggedStepsFor(competingDate);
          // `drift` is what the OLD baseline arithmetic would have shown
          // minus what step_logs actually says. It should trend to zero
          // once no source over-reads; a persistent value means a poisoned
          // pedometer baseline is still being banked into the lifetime
          // counter, even though daily scoring no longer reads it.
          final legacy = rawBaseline == null
              ? null
              : (lifetime - rawBaseline.toInt()).clamp(0, lifetime);
          final drift = legacy == null ? null : legacy - logged;
          lines.add('${battleId.substring(0, 4)}:D:$logged'
              '${drift == null || drift == 0 ? '' : ':drift${drift > 0 ? '+' : ''}$drift'}');
          await _supabase
              .from('battle_participants')
              .update({'current_steps': logged})
              .eq('battle_id', battleId)
              .eq('user_id', userId);
          continue;
        }

        if (seriesId != null) {
          // Accepted daily row with no competing_date. Shouldn't happen —
          // 0046 sets it on accept — but fall through to the lifetime path
          // rather than writing a 0 that would wipe a live score.
          AppLogger.battle.w('sync:battleMissingCompetingDate', fields: {
            'battleId': battleId,
            'seriesId': seriesId,
          });
        }

        // AUTO-HEAL — daily-recurring series instances are spawned by
        // the SQL function in migration 0046 without a start_steps_baseline
        // (the spawn INSERT omits the column). That left every daily
        // battle stuck at current_steps = 0 because the null baseline
        // fell back to lifetime, making `lifetime - baseline` always 0.
        //
        // Detect the NULL baseline on an active battle and patch it to
        // the user's current lifetime so tracking starts from THIS
        // moment. Progress made before the heal is lost (there's no
        // way to recover the historical value), but the battle starts
        // working going forward instead of never counting steps.
        //
        // A server-side migration in PENDING_MIGRATIONS.md fixes the
        // spawn function so future daily instances arrive with a
        // proper baseline; this client patch keeps existing instances
        // working until that ships.
        if (rawBaseline == null) {
          await _supabase
              .from('battle_participants')
              .update({
                'start_steps_baseline': lifetime,
                'current_steps': 0,
              })
              .eq('battle_id', battleId)
              .eq('user_id', userId);
          healed++;
          AppLogger.battle.i('sync:battleBaselineHealed', fields: {
            'battleId': battleId,
            'baseline': lifetime,
          });
          continue;
        }

        final baseline = rawBaseline.toInt();
        final battleSteps = (lifetime - baseline).clamp(0, lifetime);

        // No drift field here: a multi-day battle legitimately counts steps
        // from days before today, so a gap against `todaySteps` is expected
        // and means nothing.
        lines.add('${battleId.substring(0, 4)}:M:$battleSteps');

        await _supabase
            .from('battle_participants')
            .update({'current_steps': battleSteps})
            .eq('battle_id', battleId)
            .eq('user_id', userId);
      }

      if (healed > 0) {
        AppLogger.battle.i('sync:battleBaselineHealed',
            fields: {'userId': userId, 'count': healed});
      }

      return (lifetime: lifetime, lines: lines);
    } catch (e, s) {
      AppLogger.battle.e('sync:battlesFailed',
          fields: {'userId': userId}, error: e, stack: s);
      // Don't rethrow — same rationale as missions.
      return (lifetime: 0, lines: const <String>[]);
    }
  }

  /// Pull `series_id` out of the `battles!inner(...)` embed.
  ///
  /// PostgREST returns a to-one embed as a Map, but a stale schema cache can
  /// hand back a single-element List instead. Both are accepted because a
  /// cast error here would be swallowed by the caller's catch and silently
  /// stop ALL battle propagation — the failure mode this whole method exists
  /// to make visible.
  static String? _embeddedSeriesId(dynamic embedded) {
    final Map<String, dynamic>? row = switch (embedded) {
      Map<String, dynamic> m => m,
      List l when l.isNotEmpty && l.first is Map<String, dynamic> =>
        l.first as Map<String, dynamic>,
      _ => null,
    };
    return row?['series_id'] as String?;
  }

  // ---------------------------------------------------------------------------
  // Clan propagation (Phase 6)
  //
  // Each user's `clan_members.steps_today` row is bumped to their today's
  // step total (the dashboard ranks members by it). If the user isn't in a
  // clan, this is a no-op.
  // ---------------------------------------------------------------------------

  /// Returns true when the user is in a clan and the row was bumped.
  /// Reports to the caller's canonical `sync` line instead of logging.
  Future<bool> _propagateToClan(String userId, int todaySteps) async {
    try {
      final profile = await _supabase
          .from('profiles')
          .select('clan_id')
          .eq('id', userId)
          .maybeSingle();
      final clanId = profile?['clan_id'] as String?;
      if (clanId == null || clanId.isEmpty) return false;
      await _supabase
          .from('clan_members')
          .update({'steps_today': todaySteps})
          .eq('clan_id', clanId)
          .eq('user_id', userId);
      return true;
    } catch (e, s) {
      AppLogger.clan.e('sync:clanFailed',
          fields: {'userId': userId}, error: e, stack: s);
      // Don't rethrow — clan propagation isn't critical to step sync.
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // Mission propagation (Phase 3)
  //
  // Updates every step-category daily mission with today's step total and
  // every step-category weekly mission with this week's cumulative total.
  // Awards mission XP exactly once per (mission, period) on the false→true
  // completion transition.
  // ---------------------------------------------------------------------------

  /// Returns how many step-category mission rows were touched. Reports to
  /// the caller's canonical `sync` line instead of logging per mission.
  Future<int> _propagateToMissions(String userId, int todaySteps) async {
    // Auth-identity guard. `_upsertProgress` writes rows keyed by
    // `user_id = userId`, and RLS enforces `user_id = auth.uid()`.
    // If `userId` comes from a stale reference (typical case: user
    // signed out of account A, signed in as B, but a pending
    // step-sync tick still holds A's uid), the upsert 42501s and
    // spams Diagnostics with `upsertProgress:failed`. Skip early
    // when the caller's userId doesn't match the current session.
    final authUid = _supabase.auth.currentUser?.id;
    if (authUid == null || authUid != userId) {
      AppLogger.mission.w('sync:missionSkipStaleUser', fields: {
        'requested': userId,
        'authUid': authUid,
      });
      return 0;
    }
    final today = DateFormat('yyyy-MM-dd').format(DateTime.now());
    final weekStart = _weekStart();

    try {
      final daily = await _missionService.getDailyMissions();
      final weekly = await _missionService.getWeeklyMissions();
      final weeklyTotal = await getWeeklyTotal(userId);

      // Scheduling-window gate (migration 0068). A mission outside its
      // [starts_at, ends_at) window earns nothing.
      //
      // This is the gate that actually matters. `_upsertProgress` awards
      // XP on the false->true completion transition, and `period_start`
      // rolls over at midnight — so an ENDED mission left in this loop
      // would re-complete and re-pay its reward every single day,
      // forever. XP is purchasable with real money through Razorpay, so
      // that is a live leak, not a cosmetic bug.
      //
      // Missions with both columns null (every row that pre-dates 0068)
      // are always live, so this filter is a no-op until an admin
      // actually schedules something.
      final now = DateTime.now();
      final dailySteps = daily
          .where((m) => m.category == MissionCategory.steps && m.isLiveAt(now))
          .toList();
      final weeklySteps = weekly
          .where((m) => m.category == MissionCategory.steps && m.isLiveAt(now))
          .toList();

      final skippedOffWindow = [
        ...daily, ...weekly,
      ]
          .where((m) =>
              m.category == MissionCategory.steps && !m.isLiveAt(now))
          .map((m) => m.missionId)
          .toList();

      // Anomaly only. The normal counts ride on the canonical `sync` line;
      // a mission silently earning nothing because it is outside its
      // scheduling window is the case that needs saying out loud.
      if (skippedOffWindow.isNotEmpty) {
        AppLogger.mission.w('sync:missionOffWindow', fields: {
          'missions': skippedOffWindow,
          'today': today,
        });
      }

      for (final m in dailySteps) {
        await _upsertProgress(
          userId: userId,
          mission: m,
          currentValue: todaySteps,
          periodStart: today,
        );
      }
      for (final m in weeklySteps) {
        await _upsertProgress(
          userId: userId,
          mission: m,
          currentValue: weeklyTotal,
          periodStart: weekStart,
        );
      }

      return dailySteps.length + weeklySteps.length;
    } catch (e, s) {
      AppLogger.mission.e('sync:missionsFailed',
          fields: {'userId': userId, 'todaySteps': todaySteps},
          error: e,
          stack: s);
      // Don't rethrow — failing mission propagation shouldn't abort the
      // whole step sync; the next sync will retry.
      return 0;
    }
  }

  /// Upsert the (user, mission, periodStart) progress row. Idempotent on
  /// the composite PK. Awards XP on a false→true completion transition.
  Future<void> _upsertProgress({
    required String userId,
    required MissionModel mission,
    required int currentValue,
    required String periodStart,
  }) async {
    try {
      final existing = await _supabase
          .from('user_mission_progress')
          .select('current_value, is_completed')
          .eq('user_id', userId)
          .eq('mission_id', mission.missionId)
          .eq('period_start', periodStart)
          .maybeSingle();

      final wasCompleted = existing?['is_completed'] as bool? ?? false;
      final reachedTarget = currentValue >= mission.targetValue;
      // Completion is monotonic-true: once a mission is done for a period
      // it stays done, even if the source step value transiently dips
      // (we saw this when the aggregator flickered between HC=440 and a
      // poisoned native=40543 — XP got awarded on the spike and the
      // mission then un-completed). Keep XP, keep the green checkmark.
      final nowCompleted = wasCompleted || reachedTarget;

      await _supabase.from('user_mission_progress').upsert(
        {
          'user_id': userId,
          'mission_id': mission.missionId,
          'period_start': periodStart,
          // Keep `current_value` honest — show the latest count even if
          // the mission is already locked completed.
          'current_value': currentValue,
          'target_value': mission.targetValue,
          'is_completed': nowCompleted,
          if (nowCompleted && !wasCompleted)
            'completed_at': DateTime.now().toUtc().toIso8601String(),
        },
        onConflict: 'user_id,mission_id,period_start',
      );

      if (!wasCompleted && nowCompleted) {
        AppLogger.mission.i('missionCompleted', fields: {
          'missionId': mission.missionId,
          'userId': userId,
          'xpReward': mission.xpReward,
        });
        await _xpService.awardXP(
          userId: userId,
          amount: mission.xpReward,
          reason: mission.title,
        );
      }
    } catch (e, s) {
      AppLogger.mission.e('sync:missionUpsertFailed',
          fields: {
            'userId': userId,
            'missionId': mission.missionId,
            'periodStart': periodStart,
          },
          error: e,
          stack: s);
      rethrow;
    }
  }

  static String _weekStart() {
    final now = DateTime.now();
    final monday = now.subtract(Duration(days: now.weekday - 1));
    return DateFormat('yyyy-MM-dd').format(monday);
  }

  // ---------------------------------------------------------------------------
  // MISSED-DAYS BACKFILL
  //
  // When the app was terminated across one or more calendar days and the
  // user walked during that window, the periodic WorkManager sync may
  // have missed writing step_logs rows for those days entirely (Xiaomi /
  // Realme aggressive battery savers). This routine reconciles those
  // gaps on next app open.
  //
  // Strategy — try sources in order of accuracy:
  //   1. Google Fit history (if the user enabled the Fit fallback).
  //      Fit's REST API returns per-day totals; accurate to whatever
  //      Fit itself observed via its own background sensor listener.
  //   2. Native pedometer time-proportional estimate. We know the
  //      sensor cumulative at the last snapshot + the cumulative now,
  //      and how much wall-clock time elapsed. Distribute the delta
  //      across the missed days weighted by hours-in-window. Rough,
  //      but honest — the resulting rows are tagged with source
  //      `native_estimate` so downstream code / the UI can flag them.
  //
  // Rows already present with non-trivial step_count (>100) are left
  // alone — we assume WorkManager captured them at some point during
  // that day, and any better value we could synthesise is speculative.
  //
  // Runs once per session from MainShell._runInitialSync. Skips
  // silently when there's no gap to fill.
  // ---------------------------------------------------------------------------

  /// Max number of calendar days back to check. Prevents runaway
  /// backfill for users who haven't opened the app in months (which
  /// would be a much bigger data-quality problem anyway).
  static const int _maxBackfillDays = 14;

  /// Threshold for "this row already has plausible data" — a WorkManager
  /// sync that only ran once and wrote a partial 3pm value would still
  /// exceed 100, so we don't overwrite it.
  static const int _plausibleStepFloor = 100;

  /// Number of days back the health-store sweep reconciles.
  ///
  /// Seven covers the "closed the app for a week" case while keeping the
  /// query count small — [HealthService.getStepsForDate] is one platform
  /// round-trip per day, and HealthKit/Health Connect are not free.
  static const int _healthReconcileDays = 7;

  /// Minimum shortfall before a stored day is rewritten.
  ///
  /// Small disagreements between the health store and what we logged are
  /// normal — different sample windows, a late-arriving write, rounding
  /// in the aggregator. Rewriting on a 12-step difference would mean a
  /// network round-trip on nearly every launch for no visible gain.
  static const int _healthReconcileMinDelta = 50;

  /// Correct recent days against the platform health store.
  ///
  /// This exists because every other step path only advances while the
  /// app is running. On iOS there is no background sync at all
  /// (`BackgroundSync` is Android-only), so a day the user walked with
  /// the app closed is logged as whatever had been synced before they
  /// closed it, and nothing ever revisits it — one observed day read
  /// 1,032 in `step_logs` against 2,529 in HealthKit.
  ///
  /// [backfillMissedDays] cannot fix that: a day holding 1,032 steps
  /// clears its plausibility floor, so it is skipped as "already has
  /// data". The floor is right for an estimated source and wrong for an
  /// authoritative one, which is why this is a separate sweep.
  ///
  /// Only ever revises a day UPWARDS. The health store can legitimately
  /// hold less than we logged — a user with no step-source app feeding
  /// Health Connect, or HealthKit permission granted only recently —
  /// and trusting it downwards would delete real history.
  ///
  /// Does not touch today: the live aggregator already prefers the
  /// health store for the current day, and today's total is still
  /// climbing.
  Future<void> reconcileRecentDaysFromHealth({
    required String userId,
    required HealthService health,
  }) async {
    if (!health.isAuthorized) return;
    try {
      final fmt = DateFormat('yyyy-MM-dd');
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);

      // Yesterday backwards. Today is deliberately excluded (above).
      final dates = <DateTime>[
        for (var i = 1; i <= _healthReconcileDays; i++)
          today.subtract(Duration(days: i)),
      ];

      // One round-trip for every day we are about to consider, so the
      // common case — nothing to correct — costs a single query and no
      // writes at all.
      final existingRows = await _supabase
          .from('step_logs')
          .select('date, step_count')
          .eq('user_id', userId)
          .inFilter('date', dates.map(fmt.format).toList());
      final existingByDate = <String, int>{
        for (final r in existingRows as List)
          (r as Map)['date'] as String:
              (r['step_count'] as num?)?.toInt() ?? 0,
      };

      var corrected = 0;
      var checked = 0;

      for (final date in dates) {
        final dateStr = fmt.format(date);
        final existing = existingByDate[dateStr] ?? 0;

        // Returns 0 on any read error, which is indistinguishable from
        // a genuine zero-step day. Either way there is nothing to
        // raise, so both fall through the guard below.
        final healthSteps = await health.getStepsForDate(date);
        checked++;
        if (healthSteps <= 0) continue;
        if (healthSteps - existing < _healthReconcileMinDelta) continue;

        try {
          await _supabase.from('step_logs').upsert(
            {
              'user_id': userId,
              'date': dateStr,
              'step_count': healthSteps,
              'calories':
                  (healthSteps * AppConstants.caloriesPerStep).round(),
              'source': '${health.sourceName}_reconcile',
              // Distance deliberately left alone, matching
              // backfillMissedDays: stride length is a guess, and a
              // corrected step count should not drag a fabricated
              // distance along with it.
            },
            onConflict: 'user_id,date',
          );
          corrected++;
          AppLogger.step.i('healthReconcile:corrected', fields: {
            'date': dateStr,
            'was': existing,
            'now': healthSteps,
            'source': health.sourceName,
          });
        } catch (e) {
          AppLogger.step.w('healthReconcile:upsertFailed', fields: {
            'date': dateStr,
            'err': e.toString(),
          });
        }
      }

      AppLogger.step.i('healthReconcile:done', fields: {
        'checked': checked,
        'corrected': corrected,
        'source': health.sourceName,
      });
    } catch (e, s) {
      // Never let historical repair take down the launch path.
      AppLogger.step.e('healthReconcile:failed', error: e, stack: s);
    }
  }

  Future<void> backfillMissedDays({
    required String userId,
    required NativeStepService native,
    required GoogleFitService googleFit,
  }) async {
    try {
      // Bail early if we've never captured a snapshot — nothing to
      // reason about.
      final lastKnownDate = native.lastKnownDate;
      if (lastKnownDate == null) return;

      final today = DateFormat('yyyy-MM-dd').format(DateTime.now());
      if (lastKnownDate == today) return;   // no gap

      final lastDate = _parseYmd(lastKnownDate);
      final todayDate = _parseYmd(today);
      if (lastDate == null || todayDate == null) return;

      // Missed days are the calendar days STRICTLY BETWEEN lastDate
      // and today. lastDate itself may have received a rollover
      // snapshot; today is being handled by normal sync flow.
      final daysGap = todayDate.difference(lastDate).inDays;
      if (daysGap <= 0) return;
      // Include lastDate in the backfill sweep too — its final total
      // was frozen at whatever time we snapshotted, so if any steps
      // happened between that snapshot and midnight, the row is
      // under-reported. Bounded by _maxBackfillDays for safety.
      final missedDays = <DateTime>[];
      for (var i = 0; i <= daysGap - 1; i++) {
        missedDays.add(lastDate.add(Duration(days: i)));
        if (missedDays.length >= _maxBackfillDays) break;
      }
      if (missedDays.isEmpty) return;

      AppLogger.step.i('backfillMissedDays:start', fields: {
        'userId': userId,
        'lastKnownDate': lastKnownDate,
        'today': today,
        'daysToBackfill': missedDays.length,
        'fitEnabled': googleFit.isEnabled,
      });

      // Fetch existing rows in ONE round-trip so we can skip days
      // that already have plausible data.
      final existingRows = await _supabase
          .from('step_logs')
          .select('date, step_count')
          .eq('user_id', userId)
          .inFilter(
            'date',
            missedDays
                .map((d) => DateFormat('yyyy-MM-dd').format(d))
                .toList(),
          );
      final existingByDate = <String, int>{
        for (final r in existingRows as List)
          (r as Map)['date'] as String:
              (r['step_count'] as num?)?.toInt() ?? 0,
      };

      // Pre-compute the total sensor delta across the whole silent
      // window. Only used for the time-proportional fallback.
      final currentCumulative = native.currentCumulative;
      final lastCumulative = native.lastKnownCumulative;
      final lastAt = native.lastKnownAt;
      final sensorDelta = (currentCumulative != null &&
              lastCumulative != null &&
              currentCumulative >= lastCumulative)
          ? currentCumulative - lastCumulative
          : 0;
      final elapsedHours = lastAt == null
          ? 0.0
          : DateTime.now().difference(lastAt).inMinutes / 60.0;

      var backfilled = 0;
      var skippedExisting = 0;
      var skippedNoSource = 0;

      for (final missedDate in missedDays) {
        final dateStr = DateFormat('yyyy-MM-dd').format(missedDate);
        final existing = existingByDate[dateStr] ?? 0;
        if (existing >= _plausibleStepFloor) {
          skippedExisting++;
          continue;
        }

        // Try Google Fit first — authoritative when available.
        int? steps;
        String source = 'unknown';
        if (googleFit.isEnabled) {
          steps = await googleFit.getStepsForDate(missedDate);
          if (steps != null && steps > 0) source = 'google_fit_backfill';
        }

        // Fall back to native time-proportional estimation. Only
        // meaningful when we have a sensor delta AND a reasonable
        // elapsed window; otherwise skip (better than fabricating a
        // number out of nowhere).
        if ((steps == null || steps == 0) &&
            sensorDelta > 0 &&
            elapsedHours > 0.5) {
          steps = _proportionalEstimate(
            date: missedDate,
            lastAt: lastAt!,
            totalDelta: sensorDelta,
            totalElapsedHours: elapsedHours,
          );
          if (steps > 0) source = 'native_estimate';
        }

        if (steps == null || steps <= 0) {
          skippedNoSource++;
          continue;
        }

        // UPSERT the row. Never OVERWRITE a plausibly-larger existing
        // count — if for some reason the row already has more, keep it.
        final finalCount = steps > existing ? steps : existing;
        try {
          await _supabase.from('step_logs').upsert(
            {
              'user_id': userId,
              'date': dateStr,
              'step_count': finalCount,
              // Calories derived from step count via the same
              // constant used elsewhere. Better than 0.
              'calories': (finalCount * AppConstants.caloriesPerStep).round(),
              'source': source,
              // Distance not attempted here — the client's stride
              // conversion is a stroll approximation; missed-day
              // estimates shouldn't fabricate distance too.
            },
            onConflict: 'user_id,date',
          );
          backfilled++;
          AppLogger.step.i('backfillMissedDays:filled', fields: {
            'date': dateStr,
            'source': source,
            'steps': finalCount,
          });
        } catch (e) {
          AppLogger.step.w('backfillMissedDays:upsertFailed', fields: {
            'date': dateStr,
            'err': e.toString(),
          });
        }
      }

      AppLogger.step.i('backfillMissedDays:done', fields: {
        'userId': userId,
        'backfilled': backfilled,
        'skippedExisting': skippedExisting,
        'skippedNoSource': skippedNoSource,
      });
    } catch (e, s) {
      // Never abort startup on backfill failure.
      AppLogger.step.e('backfillMissedDays:failed',
          fields: {'userId': userId}, error: e, stack: s);
    }
  }

  /// Time-proportional attribution of `totalDelta` to a single day
  /// within the silent window `[lastAt .. now]`. Weighted by the
  /// number of hours of `date` that fall inside the window.
  ///
  /// Example: if lastAt was yesterday 8pm and now is today 10am (14h
  /// window), yesterday contributed 4h and today 10h. A delta of
  /// 5000 steps allocates 5000 * (4/14) ≈ 1428 to yesterday.
  int _proportionalEstimate({
    required DateTime date,
    required DateTime lastAt,
    required int totalDelta,
    required double totalElapsedHours,
  }) {
    final dayStart = DateTime(date.year, date.month, date.day);
    final dayEnd = dayStart.add(const Duration(days: 1));
    final windowStart = lastAt.isBefore(dayStart) ? dayStart : lastAt;
    final now = DateTime.now();
    final windowEnd = now.isAfter(dayEnd) ? dayEnd : now;
    if (!windowEnd.isAfter(windowStart)) return 0;
    final hoursInDay =
        windowEnd.difference(windowStart).inMinutes / 60.0;
    final ratio = hoursInDay / totalElapsedHours;
    return (totalDelta * ratio).round();
  }

  static DateTime? _parseYmd(String s) {
    try {
      return DateFormat('yyyy-MM-dd').parseStrict(s);
    } catch (_) {
      return null;
    }
  }
}
