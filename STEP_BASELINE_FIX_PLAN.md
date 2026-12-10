# Corrupt pedometer baseline — reboot + next-day first open

**Status:** diagnosed, confirmed by the reporter, NOT yet fixed. Written
2026-12-10 from an admin tester's build-50/51 screenshots showing **17,949
steps** on Home and a daily battle reading **19,190 vs 102** while the real
count for the day was **1,256**.

---

## The bug

[`native_step_service.dart:179-194`](lib/services/native_step_service.dart#L179-L194).
Two branches run in sequence and the second consumes a variable the first has
already overwritten:

```dart
// 1. Midnight rollover
if (lastDate != today) {
  baseline = c;            // re-anchored to the CURRENT (post-reboot) counter
  preRebootDelta = 0;
}

// 2. Reboot detection
if (c < lastCumulative) {
  preRebootDelta += (lastCumulative - baseline);   // <- reads the NEW baseline
  baseline = 0;
}

final today_ = preRebootDelta + (c - baseline);
```

When both fire in the same call, substitute through:

```
preRebootDelta = lastCumulative − c
today_         = (lastCumulative − c) + (c − 0)
today_         = lastCumulative
```

**Today's step count becomes the previous boot session's entire cumulative
sensor reading.** Branch 2 was written assuming `baseline` still held
yesterday's midnight anchor. Branch 1 has already replaced it with the small
post-reboot value, so instead of recovering "steps walked today before the
reboot", it recovers everything the sensor counted since the device last
booted.

17,949 is not a step count. It is where that phone's `TYPE_STEP_COUNTER` had
got to when the app last read it before rebooting.

### Trigger conditions — all three required

1. Device reboots (sensor counter resets, so `c < lastCumulative`).
2. The first `getTodaySteps()` after that reboot lands on a **later calendar
   day** than the last reading. **Confirmed by the reporter.**
3. The native pedometer is the winning source — i.e. no Health Connect and no
   Google Fit feeding data.

Condition 3 is visible in the screenshot: the "Connect Health Connect" nudge
only renders when HC and Fit both have nothing
([`health_sync_nudge_card.dart:40-45`](lib/screens/home/widgets/health_sync_nudge_card.dart#L40-L45)).

### Not Android-only

The Dart arithmetic is shared — `package:pedometer` backs both platforms and
there is no platform branch in `getTodaySteps()`. iOS exposure is lower in
practice because HealthKit normally wins the aggregate (this tester's iPhone
logs show `source: healthkit` throughout), but an iOS user who denies HealthKit
falls back to native and is exposed to the identical defect.

### It exists twice

[`background_sync.dart:321-323`](lib/services/background_sync.dart#L321-L323)
builds `NativeStepService(box: bgBox)` against the **background-scoped** Hive
box and calls the same `readWithDebug()`. The BG isolate therefore carries its
own independent copy of this state and its own copy of the bug. On Android the
scheduled sync is frequently what performs the first read of a new day, so the
BG isolate may well be where the corruption originates — the UI then simply
displays it. Any fix must land in the shared method (it does — there is only
one `getTodaySteps()`), and testing must cover a BG-originated trigger.

---

## Why no guard caught it

Every existing defence was sized for the **2026-05-26** incident, which emitted
40k–200k values:

| Guard | Where | Threshold | 17,949 |
| --- | --- | --- | --- |
| `_perDayMax` | `step_source_aggregator.dart:87` | 100,000 | passes |
| `_perSyncMaxDelta` | `step_service.dart:48` | 100,000 | passes |
| HC drift repair | `step_source_aggregator.dart:90` | needs HC present | never runs |

The thresholds were tuned to the previous occurrence's *symptom*, not its
mechanism. This variant sits comfortably under all of them, and the repair path
is unreachable precisely because the absence of Health Connect is one of the
trigger conditions.

**Do not "fix" this by lowering the thresholds.** A user whose app was shut all
day can legitimately sync a 15k jump on first open. The ordering bug is the
defect; the caps are a backstop for a different failure and should stay where
they are.

---

## Blast radius

### Permanent, and not undone by fixing the code

[`step_service.dart:169-183`](lib/services/step_service.dart#L169-L183):

```dart
if (delta > 0) {
  'total_steps_all_time': lifetime + delta,
}
```

The lifetime counter is **monotonic — it only ever increases**. The spike added
roughly +17,844 to this user's `total_steps_all_time` and nothing in the
codebase will ever bring it back down.

Battle scoring is `current_steps = total_steps_all_time − start_steps_baseline`
([`battle_service.dart:42`](lib/services/battle_service.dart#L42)), so **every
battle whose baseline predates the spike inherited the full inflation.** That is
the 19,190-vs-102 daily battle: 17,949 + 1,256 = 19,205, within 15 of the score
shown, the gap being sync timing.

Downstream of the same counter: leaderboards, clan totals, XP awards already
granted for the inflated day, and any mission that completed on it.

### Lesser effects

- **Track sessions.** `run_tracking_service.dart:179` takes
  `_baselineSteps = _native.getTodaySteps()` at session start and
  `_currentSteps = (today − _baselineSteps).clamp(0, …)` on tick. A session
  started on a corrupt reading would show **0** steps rather than an inflated
  figure — the clamp absorbs it. Wrong, but harmless by comparison.
- **The day's `step_logs` row** holds 17,949 with `source: native_pedometer`.

---

## The fix

Make the reboot compensation conditional on it still being the same day:

```dart
final isNewDay = lastDate != today;
if (isNewDay) {
  baseline = c;
  preRebootDelta = 0;
  lastDate = today;
}

// Reboot compensation is only meaningful WITHIN a day. On a new day
// yesterday's pre-reboot steps are not today's, and `baseline` has already
// been re-anchored to `c` above — so this branch would fold the entire
// previous boot session into today. That is the 2026-12-10 defect.
if (!isNewDay && c < lastCumulative) {
  preRebootDelta += (lastCumulative - baseline);
  baseline = 0;
}
```

**This introduces no new behaviour.** With the guard, reboot-plus-new-day
computes `today_ = 0 + (c − c) = 0` — byte-identical to what a plain new-day
rollover already does without a reboot. The fix deletes a special case that was
wrong; it does not invent a new one.

The cost is the pre-existing, already-accepted under-count: steps walked
between midnight and the first read of the day are not recovered from the
native sensor. That is what already happens every normal day, and the existing
recovery paths (`backfillMissedDays`,
`reconcileRecentDaysFromHealth`) are what address it where a trusted source
exists.

---

## What this could break

### Will not break

- **Android vs iOS.** No platform branch is added or removed; the method is
  already shared.
- **Normal same-day reboot.** Condition unchanged — `!isNewDay` is true, branch
  2 runs exactly as before and still recovers pre-reboot steps correctly.
- **Normal new day without reboot.** Branch 2 never fired in this case anyway
  (`c > lastCumulative`), so behaviour is bit-identical.
- **Health Connect / Google Fit users.** HC wins the aggregate; the native
  value is not selected. Unaffected either way.
- **The BG isolate.** Same method, same fix, no signature change.
- **Supabase schema, migrations, XP reasons, background session safety.** No
  database or isolate-session surface is touched by the code fix.

### Worth watching

1. **Under-count on reboot-plus-new-day becomes visible.** Previously this case
   produced a wildly high number; now it produces 0 and climbs from the first
   read. A user who reboots overnight and walks before opening the app loses
   those steps on a native-only device. This is correct-but-lossy, and strictly
   better than the current wrong-and-loud. Worth saying out loud because it
   could read as a new bug.
2. **No test coverage exists at all.** There is no `test/unit/` file for
   `native_step_service`. The fix must ship with tests, or the next person
   reorders those branches and we are back here a third time.
3. **Hive state already on devices is not repaired by the fix.** The persisted
   `baselineAtMidnight` / `lastCumulative` / `preRebootDelta` on an affected
   phone stay as they are. The next normal rollover re-anchors them, so this
   self-heals — but the already-written `step_logs` row and lifetime counter do
   not.
4. **Two boxes can disagree.** Main and background keep separate state by
   design. The fix does not change that, but a device could have been corrupted
   via one box and not the other.

---

## The data repair — separate piece of work

The code fix stops new corruption. It does **not** undo what is already stored.
Three things need correcting, and all of them are Supabase-side, so under the
project's migration rule they get staged in `PENDING_MIGRATIONS.md` for the
user to apply rather than run from here:

1. `step_logs` row for the affected user + date → correct step count.
2. `profiles.total_steps_all_time` → decrement by the inflation.
3. Affected `battle_participants.start_steps_baseline` → re-anchor, or void the
   battle.

**Open question for the user before writing any SQL:** how many users are
affected? A query over `step_logs` for rows where `source = 'native_pedometer'`
and `step_count` is implausibly above that user's trailing average would size
it. If it is only this one admin tester, a targeted one-row correction is
simpler and safer than a sweeping update. The 1v1 opponent ("Bunny", 102 steps)
also lost that battle unfairly and may warrant the same treatment.

---

## Order of work

1. ⬜ Fix the branch ordering in `getTodaySteps()`.
2. ⬜ Add `test/unit/native_step_service_test.dart` covering: plain new day,
   same-day reboot, **reboot + new day** (the regression), fresh install, and
   no-reading cold start.
3. ⬜ `flutter analyze` + `flutter test`.
4. ⬜ Scope the data damage with a read-only query; decide targeted vs sweeping.
5. ⬜ Stage the correction SQL in `PENDING_MIGRATIONS.md`.
6. ⬜ Separately: platform-gate the "Connect Health Connect" nudge, which has no
   `Platform` check and would show Android-only copy to an iOS user whose
   HealthKit is empty.
