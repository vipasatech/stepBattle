# Swipe-Back Navigation — Impact Analysis

**Status:** analysis only. No code written. Awaiting go-ahead.
**Date:** 2026-12-10
**Branch:** `ios-iap-mission-schedule`
**Ships in:** build 53 or later

---

## 1. The ask

Swipe from the left edge to go back one screen, the way iOS apps normally
behave. Home → Profile → Settings, then two swipes returns to Home.

### Decisions already taken

| # | Question | Decision |
|---|---|---|
| 1 | Swipe on a tab root (nothing above it) | **Do nothing** |
| 2 | Android | **Rely on the system back gesture**, no app-level swipe |
| 3 | Screens to exclude | My recommendation — §5 |

---

## 2. Correcting the framing

The ask mentions keeping track of the session so we can step back one
navigation at a time. **That part already exists and needs no work.**

`GoRouter` maintains the navigation stack. Every `push` is recorded and
`pop` already walks back exactly one entry. There is nothing to build and
nothing to store.

What is missing is a *gesture*. Nothing reads the stack when you swipe.

---

## 3. Why the swipe does nothing today — verified

On iOS the edge-swipe-back gesture is not a system feature applied to any
app. It ships as part of `CupertinoPageRoute`: that route installs a
private `_CupertinoBackGestureDetector` alongside its slide animation.

This app does not use it. Every route in `lib/config/routes.dart` goes
through `RouteTransitions` (`lib/config/route_transitions.dart`), which
returns a `CustomTransitionPage` with the app's own fade / shared-axis /
scale-fade animations:

| Transition | Used by |
|---|---|
| `fadeThroughPage` | `/welcome` `/login` `/signup` `/verify-otp` `/onboarding` `brand/:id` |
| `sharedAxisYPage` | `/users/:userId` `/u/:code` `/missions` `/battle-status/:id` `/battles/completed` `/day-summary/:date` `/track/save` `/track/session/:id` `/track/history` `/track/session/:id/edit` `/profile` `/settings` `/profile/step-sources` `/profile/health-setup` `battles/pending` `battles/discover` |
| `scaleFadePage` | `/family` `/battle-ground/:id` `/team-lobby/:battleId` `/track/live` |

So the gesture was dropped as a side effect of replacing the default
transitions with the design system's own. The history is intact; nothing
listens for a drag.

**This means the fix must not change any transition.** Swapping routes to
`CupertinoPageRoute` to get the gesture for free would replace every
animation in the table above with the iOS slide — a visible change to
every screen in the app, which is not acceptable.

---

## 4. Proposed approach

### 4.1 Drive the existing route animation from the drag

Each `CustomTransitionPage` route already owns an `AnimationController`
that runs its transition from 0 → 1 on push. A left-edge drag can drive
that same controller backwards, 1 → 0, following the finger.

- Release past the threshold (or with enough velocity) → finish to 0 and
  `pop`.
- Release short → settle back to 1, no navigation.

The payoff is that the screen rewinds using **the app's own transition**,
not a borrowed iOS slide. A `sharedAxisYPage` screen un-slides the way it
slid in. Nothing in §3's table changes.

The alternative — a plain threshold detector that just calls `pop()` with
no live follow — is simpler but feels unfinished: the screen does not
track the finger, so it reads as a tap, not a gesture. Recommend the
interactive version.

### 4.2 Edge-only, not full-width

The drag must start within ~20 pt of the left edge, matching iOS.

This is not cosmetic. These screens contain horizontal gesture surfaces a
full-width swipe would fight:

`onboarding_screen` `welcome_screen` `all_completed_battles_screen`
`discover_battles_screen` `battle_ground_screen` `day_summary_screen`
`map_preview_card` `streak_strip` `leaderboard_screen` `map_screen`
`public_profile_screen` `profile_stats_strip` `team_lobby_page`
`edit_session_screen` `save_activity_screen` `track_live_screen`
`track_session_detail_screen` and three sheets.

An edge-only start avoids nearly all of them, because carousels and maps
do not begin at the extreme left edge.

### 4.3 Gesture disabled when

Mirroring the conditions `CupertinoRouteTransitionMixin` applies:

- the route is the first in its navigator (**decision 1 — tab roots do
  nothing**, which falls out naturally since there is nothing to pop)
- a `PopScope` blocks the pop
- the route is a fullscreen dialog
- the transition is still animating
- another user gesture is already in progress
- the screen is on the §5 exclusion list

### 4.4 iOS only

Per decision 2, the detector is installed only on iOS. Android keeps its
system back gesture, which already pops correctly.

---

## 5. Recommended exclusions

| Route | Why |
|---|---|
| `/onboarding` | Contains a `PageView` — a horizontal drag is already its own control. Also mid-signup; silently reversing it is wrong |
| `/verify-otp` | Mid-auth. There is a deliberate pending-OTP restore mechanism; an accidental back fights it |
| `/welcome` `/login` `/signup` | Auth surfaces whose presence is governed by the redirect gate. Popping can strand the user on a screen the gate immediately re-evaluates |
| `/track/live` | A running GPS session. Backing out of a live run by accident is the worst possible outcome. Also full of map pan gestures |
| `/track/save` | Holds an unsaved finished run. A back here discards it |
| `/track/session/:id/edit` | Unsaved edits |

Everywhere else gets the gesture: `/users/:userId`, `/u/:code`,
`/missions`, `/settings`, `/profile`, `/profile/step-sources`,
`/profile/health-setup`, `/day-summary/:date`, `/battles/pending`,
`/battles/discover`, `/battles/completed`, `/battle-status/:id`,
`/track/history`, `/track/session/:id`, `/family`, `/battle-ground/:id`,
`/team-lobby/:battleId`.

Two of those are worth a second look during testing rather than now:
`/battle-ground/:id` and `/team-lobby/:battleId` are "own world"
full-screen destinations. They are read-only enough that back is safe,
but they are also the screens where an accidental exit is most annoying.

---

## 6. Impact analysis — what could break

| # | Risk | Severity | Mitigation |
|---|---|---|---|
| 1 | Driving the route controller by hand desyncs the Navigator — route popped visually but still on the stack, or vice versa | **Critical** | Bracket the drag with `navigator.didStartUserGesture()` / `didStopUserGesture()`, exactly as Cupertino's own controller does. Abandoning this pairing is how routes leak |
| 2 | Every transition in §3 changes appearance | **Critical** | Non-negotiable: `RouteTransitions` is not edited. The detector wraps the child; the transition builders stay byte-identical. A test should assert the three builders are untouched |
| 3 | Gesture fights a horizontal carousel / map pan | High | Edge-only start (§4.2) |
| 4 | Back out of a live GPS run or an unsaved activity | High | §5 exclusions |
| 5 | Back during sign-in strands the user against the redirect gate | High | §5 exclusions |
| 6 | Android regressions | Medium | iOS-only install. Android code path untouched |
| 7 | Interaction with modal bottom sheets (the app uses many) | Medium | Sheets are routes on the root navigator with their own drag-to-dismiss. The detector must not install inside a sheet |
| 8 | Reduced-motion users | Low–Med | `Motion.adaptDuration` collapses the *visual* to an instant swap but the controller still runs, so the drag still drives a pop — it just will not animate. Verify rather than assume |
| 9 | A pop lands somewhere unexpected from a `pushReplacement` screen | Low | `/u/:code` already replaces itself, so back from a profile reached by link goes where the user came from — the behaviour added with the deep-link work |

### Explicitly unaffected

- Step tracking, Health Connect, background sync
- IAP / Razorpay
- The deep-link work just shipped
- Android behaviour of any kind

---

## 7. Deliberately not doing

- **Full-width swipe-back.** §4.2.
- **Switching tabs on a swipe at a tab root.** Decision 1.
- **Android predictive back animations.** See §8.3 — worth a look, but a
  separate piece of work.
- **Replacing the app's transitions with Cupertino ones.** That is the
  cheap way to get this and it is exactly what must not happen.

---

## 8. Open questions

1. **Interactive follow, or simple threshold?** §4.1 recommends
   interactive. It is more code and carries risk #1. The threshold
   version is maybe a fifth of the work and nearly zero risk, but feels
   noticeably less native.
2. **`/battle-ground/:id` and `/team-lobby/:battleId`** — in or out? §5.
3. **Android predictive back, for later.** `targetSdk` is 36 but
   `android:enableOnBackInvokedCallback` is not set in the manifest.
   Apps targeting SDK 35+ get predictive back by default on Android 15+,
   while Flutter 3.27 only renders the predictive animation for routes
   using Material's transitions builder — which this app does not use.
   Expectation is that back still pops correctly with no preview
   animation. **This is an expectation, not a verified fact** — it needs
   a check on an Android 15+ device. Out of scope here; flagged because
   decision 2 rests on Android's system gesture already being right.

---

## 9. Test plan

**Automated**
- The three `RouteTransitions` builders are unchanged (guards risk #2)
- The detector is absent on excluded routes, present elsewhere
- Gesture disabled when the route is first in its navigator (decision 1)
- A completed drag pops exactly one entry; an abandoned drag pops none
- `didStartUserGesture` / `didStopUserGesture` are always paired, including
  on an abandoned drag (guards risk #1)

**Manual, on device**
- Home → Profile → Settings, two swipes back to Home — *the actual ask*
- Swipe on each tab root: nothing happens, no flicker
- Swipe over the Home carousel and the Track map: no conflict
- Half-swipe and release: settles back, no navigation
- Each excluded screen: swipe does nothing
- Every transition still looks exactly as it does today
- Android: system back unchanged
- iOS reduced-motion: swipe still navigates

---

## 10. Suggested order

1. Settle §8.1 and §8.2
2. The gesture detector plus its disable conditions, behind an iOS check
3. Wire it into the shared page builders, with an opt-out flag
4. Mark the §5 exclusions
5. Tests
6. Device pass, including the "nothing moved" check on transitions
7. Build 53

Steps 2–4 are contained: a new widget and one parameter threaded through
`RouteTransitions`. No route's transition code changes.
