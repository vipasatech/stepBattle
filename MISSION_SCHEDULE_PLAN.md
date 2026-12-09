# Mission scheduling — impact analysis

Item 4 of the 2026-12-08 batch: *"in web or anywhere we are not showing
when it ends, it should have a countdown in mission card in app and the
end time in web and when it started in web and also should be able to
create a mission between a particular start time and end time"*.

Written before touching code, per the standing rule.

**Status: implemented 2026-12-08.** All 7 steps done. `flutter analyze`
clean, 13 new unit tests pass, Android release build 116.3 MB (unchanged),
`vite build` clean, no new ESLint errors. Migration 0068 is **staged, not
applied** — it's in `PENDING_MIGRATIONS.md` for you to paste.

---

## What exists today

`public.missions` has **no time columns at all**:

```
id, type, title, description, category, target_value, xp_reward,
difficulty, should_show_in_home, poster_url, display_order
```

A mission is live from the instant the admin creates it until the
instant the admin deletes it. `type` (`daily` | `weekly`) does **not**
mean "expires after a day" — it only picks which `period_start` the
progress row is keyed by:

| `type`   | `period_start`            | Resets    |
|----------|---------------------------|-----------|
| `daily`  | `yyyy-MM-dd` of today     | midnight  |
| `weekly` | `yyyy-MM-dd` of Monday    | Monday    |

So "ending daily / weekly" in the request is really two separate
questions, and the DB answers neither:

1. **When does the progress counter reset?** → `type`, already works.
2. **When does the mission stop existing?** → nothing. This is the gap.

## The change

Two nullable columns:

```sql
starts_at timestamptz null
ends_at   timestamptz null
```

`NULL` means unbounded. Every one of the existing rows gets `NULL` for
both, so **every existing mission behaves exactly as it does today** —
that is the whole no-regression argument. New behaviour only exists for
rows an admin deliberately schedules.

Model gains one predicate:

```dart
bool isLiveAt(DateTime now) =>
    (startsAt == null || !now.isBefore(startsAt!)) &&
    (endsAt   == null ||  now.isBefore(endsAt!));
```

## Blast radius — every consumer of the mission catalog

`dailyMissionsProvider` / `weeklyMissionsProvider` are the only readers
of the catalog. Three things derive from them, plus one service path
that fetches independently:

| # | Site | Today | After | Risk |
|---|------|-------|-------|------|
| 1 | `homeHighlightedMissionsProvider` → Home featured deck + `MissionsPage` | shows every `should_show_in_home` row | hides rows outside their window | **none** while both columns are NULL |
| 2 | `missionPosterCandidatesProvider` → full-screen poster popup | pops for any row with a poster | won't pop before start / after end | **none** when NULL; this is the behaviour the admin wants |
| 3 | `missionStatsProvider` → the "3 / 7 missions" denominator | counts every row | counts live rows only | **none** when NULL. If not gated, an unstarted mission would inflate the denominator and the user could never reach 7/7 |
| 4 | `StepService._propagateToMissions` → **awards XP** | upserts progress + awards XP for every `steps`-category row | skips rows outside their window | ⚠️ the one money-adjacent path. See below |

Nothing else reads it. `BattleService`'s battle-category propagation was
already removed in 1.1.6+29 (dead comment at `battle_service.dart:975`),
so there is no second scoring path to gate.

### #4 is the one that matters

`_propagateToMissions` is what turns steps into XP. If an ended mission
stays in that loop, a user keeps earning its XP forever — and because
`type: daily` re-keys `period_start` every midnight, the
false→true completion transition fires **again each day**, so the reward
repeats daily with no end. That is a slow XP leak, and XP is purchasable
with real money through Razorpay. Gating here is not optional.

What gating does **not** do, deliberately:

- **No clawback.** Progress rows already written stay. XP already in
  `xp_ledger` stays. An expiring mission stops paying; it never takes
  back. Reversing credits would need a new `p_reason` and therefore a
  `xp_ledger` CHECK migration, and would be the wrong behaviour anyway.
- **Completion stays monotonic.** The `wasCompleted || reachedTarget`
  rule at `step_service.dart:555` is untouched, so a mission completed
  at 18:00 and expiring at 18:30 keeps its checkmark for that period.
- **The cron is untouched.** `0008_battle_lifecycle_cron.sql` derives
  `period_start` from `type`. It never reads the catalog's new columns
  and does not need to.

## Things that could break, and why they don't

**Hive cache of raw rows.** `MissionRepository.fetchDefs` caches the raw
`Map` list (`writeRawList`). Rows cached by the current build have no
`starts_at` key → `d['starts_at']` is `null` → unbounded → live. An old
cache therefore degrades to exactly today's behaviour rather than
hiding missions. Safe.

**Realtime stream.** `_streamMissionDefs` uses `.stream()` with no
column list, and `fetchDefs` uses bare `.select()`. Both pick up new
columns with no change.

**The web admin's `list()` does NOT.** `api/admin-missions.js` selects
an explicit 11-column list. If I add the columns to the DB and the form
but forget this, the editor would load `undefined` for both fields and
the first save of an unrelated edit would **wipe the schedule**. This is
the single sharpest edge in the change.

**`datetime-local` is wall-clock, not UTC.** The browser input yields
`2026-12-09T18:00` with no zone. Posting that string straight to a
`timestamptz` makes Postgres read it as UTC, so an IST admin typing 6 PM
would schedule 11:30 PM local. Must convert local→ISO on save and
UTC→local on load.

**Device clock drives the gate.** A user with a wrong clock sees the
wrong window. Already true of `period_start` and the streak logic, so
this adds no new class of problem.

**A window narrower than its period.** `type: daily` + a 2-hour window
is legal and means "counts today's steps, but only visible/earnable
between 16:00 and 18:00". Slightly odd but coherent; not blocked.

**`ends_at` before `starts_at`.** Blocked server-side in the API rather
than with a DB CHECK, so a bad admin edit fails loudly in the form
instead of 500-ing.

## Assumption I am proceeding on

The window **gates activity, not just display**. The request says
"should be able to create a mission between a particular start time and
end time", which only means something if the mission is inert outside
it; a window that merely hid the card while still paying XP would be a
display bug dressed as a feature. So: outside the window a mission is
hidden *and* earns nothing.

If you only wanted the countdown and the dates shown in web — with the
mission always earnable — say so and I'll drop the gate at #4 and keep
everything else.

## Plan

| Step | Where |
|------|-------|
| 1 | `0068_mission_schedule.sql` — two nullable columns + index, staged in `PENDING_MIGRATIONS.md` |
| 2 | `mission_model.dart` — parse both, `isLiveAt`, `endsWithin`, keep `toSupabaseRow` symmetric |
| 3 | `mission_provider.dart` — `missionClockProvider` (30 s tick) + `liveDailyMissionsProvider` / `liveWeeklyMissionsProvider`; repoint #1, #2, #3 |
| 4 | `step_service.dart` — gate #4 |
| 5 | `mission_countdown.dart` — new 1 s-ticking pill; mount on `HighlightedMissionCard` and `MissionDetailSheet` |
| 6 | web `api/admin-missions.js` — add columns to `list()` select, validate + persist on upsert |
| 7 | web `Admin.jsx` — two `datetime-local` fields, local↔UTC conversion, a "Window" column in the table |

Steps 1–5 are this repo; 6–7 are `stepBattle_web`.
