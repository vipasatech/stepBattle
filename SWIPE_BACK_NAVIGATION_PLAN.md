# Swipe-Back Navigation — Impact Analysis

**Status:** implemented 2026-12-10. See §11 for what shipped and what
changed from this analysis. Not yet tested on a device.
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
| `sharedAxisYPage` | `/users/:userId` `/u/:code` `/missions` `/battle-status/:id` `/battles/completed` `/day-summary/:date` `/track/save` `/track/session/:id` `/track/history` `/track/session/:id/edit` `/profile` `/settings` `/profile/step-sources` `/profile/health-setup` `battles/pending` `battles/discover` `clan/create-battle` `clan/join-battle` `clan/details` |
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
`/profile/health-setup`, `/profile/health-setup/brand/:id`,
`/day-summary/:date`, `/battles/pending`, `/battles/discover`,
`/battles/completed`, `/battle-status/:id`, `/track/history`,
`/track/session/:id`, `/clan/create-battle`, `/clan/join-battle`,
`/clan/details`, `/family`, `/battle-ground/:id`,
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
| 2 | Every transition in §3 changes appearance | **Critical** | The detector wraps the child; it does not replace any transition. One deliberate edit to `RouteTransitions` was needed after all — see §11.2 — but no push, no tap-back pop and no reduced-motion path changes. Four tests pin the exact curved value each builder produces, on both platforms |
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

1. **Interactive follow, or simple threshold?** **Answered: interactive**,
   per §4.1. Risk #1 is handled and tested; see §11.
2. **`/battle-ground/:id` and `/team-lobby/:battleId`** — **Answered: in.**
   Neither holds unsaved state, so an accidental back costs a re-entry and
   nothing more, and they are exactly the "own world" screens an iOS user
   reaches for the gesture on. Still the first place to look if the device
   pass turns up a conflict with the arena's horizontal drags.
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

1. ~~Settle §8.1 and §8.2~~ — §8
2. ~~The gesture detector plus its disable conditions, behind an iOS
   check~~ — `lib/config/swipe_back_page.dart`
3. ~~Wire it into the shared page builders, with an opt-out flag~~ —
   `lib/config/route_transitions.dart`
4. ~~Mark the §5 exclusions~~ — `lib/config/routes.dart`
5. ~~Tests~~ — `test/widget/swipe_back_test.dart`
6. **Device pass**, including the "nothing moved" check on transitions —
   §9, outstanding
7. Build 53

---

## 11. What shipped

### 11.1 Files

| File | What |
|---|---|
| `lib/config/swipe_back_page.dart` | New. `SwipeBackPage` (a `CustomTransitionPage` subclass with one `swipeBack` flag), its route, `EdgeSwipeBackDetector`, `SwipeBackGestureController` |
| `lib/config/route_transitions.dart` | Each helper now returns a `SwipeBackPage` and takes `swipeBack`. Plus the one behavioural change in §11.2 |
| `lib/config/routes.dart` | `swipeBack: false` on the nine §5 call sites |
| `test/widget/swipe_back_test.dart` | 13 tests |

The route re-implements go_router's own (private)
`_CustomTransitionPageRoute` getter for getter, so it behaves identically in
every respect other than the gesture. The disable conditions are not
re-derived: the detector asks Flutter's own `PageRoute.popGestureEnabled`,
which already covers first-in-navigator, a vetoing `PopScope`, a fullscreen
dialog, a transition mid-flight and a gesture already running. Decision 1
therefore needs no code — a tab root has nothing to pop, so `isFirst` turns
the gesture off by itself.

Two placement details that are not obvious and will break the gesture
silently if moved:

- **The detector wraps the child inside `buildTransitions`, not
  `buildPage`.** `_ModalScope` wraps page content in `IgnorePointer` for the
  duration of any user gesture, so a `Listener` inside the page would stop
  receiving pointers the instant the drag began. Flutter's Cupertino
  implementation sits at exactly this level for the same reason.
- **`Stack(fit: StackFit.passthrough)`** hands the incoming constraints to
  the page unchanged, so adding the detector cannot move any screen's
  layout. The edge `Listener` is `HitTestBehavior.translucent`, so a tap
  still reaches the back button or list row behind it and only a drag wins
  the arena.
- **The gesture start bails instead of asserting.** Cupertino asserts that
  the route is still swipeable when the recognizer wins the arena. That
  window is ~50ms wide — long enough in this app for a realtime battle
  update to `go()` somewhere while a finger is still inside the 18pt touch
  slop, which would crash a debug build mid-gesture. The check is re-run and
  the drag dropped instead.

### 11.2 The one correction to this analysis

§6 risk #2 said `RouteTransitions` would not be edited and the three
builders would stay byte-identical. That turned out to be wrong, and the
reason only shows up once the drag is actually driving a controller.

The builders map their animation through a curve, and
`Motion.curves.emphasized` is `easeOutQuint`. Run backwards from a finger,
that mapping is nearly dead: at drag progress 0.5, `easeOutQuint` is still
**0.97**, so the page would not visibly move until the very end of the swipe
and would then appear to snap. The gesture would have read as broken.

Flutter hits the same wall and solves it the same way — mid-drag,
`CupertinoPageTransition` drops its curve and runs linearly so the page
tracks the finger. So each builder now picks between the raw animation and
its `CurvedAnimation`, guarded by `SwipeBackPage.isDragging(context)`.

What that does **not** change, and what the tests pin:

- A push: unchanged. A tap-back pop: unchanged. Reduced motion: unchanged.
- Android: unchanged on every path — the scope that carries the flag is only
  built when the gesture is installed, which never happens off iOS.
- The switch itself is invisible: linear and curved agree exactly at 0.0 and
  1.0, and those are the only values at which the gesture enters or leaves
  linear mode.

The user-visible guarantee in risk #2 holds. The wording did not.

### 11.3 Verification

`flutter analyze` clean. 13 new tests pass; the suite is 215 passing with
the one pre-existing `constants_test.dart` failure (expects a 50000 max step
goal against `AppConstants.maxStepGoal` of 30000 — both files last touched
in `ceee524`, unrelated to this work).

Every test was checked against a mutated implementation rather than trusted
because it was green. Each mutation below failed exactly the tests that
should catch it, and no others:

| Mutation | Caught by |
|---|---|
| Detector never installed | detector-present, long-drag-pops, linear-tracking |
| Linear tracking removed (always curved) | linear-tracking |
| Curve removed (always linear) | all four transition guards, iOS and Android |
| Edge-only restriction removed | drag-away-from-the-edge |
| `swipeBack: false` ignored | both excluded-route tests |
| `didStopUserGesture` dropped after a settle | both drag-pairing assertions |

That last one is risk #1 — the failure mode is a Navigator gesture lock held
forever, which silently refuses every later gesture. It is caught on both
the committed and the abandoned path.

### 11.4 Still outstanding

The device pass in §9. Nothing here has run on an iPhone yet, and three
things can only be judged there:

- Whether the drag *feels* right. The transitions were designed as 220ms
  taps, not as something you drag; a 28dp slide tracking a finger across
  the full screen width is a small movement for a large gesture.
- `/battle-ground/:id` and `/team-lobby/:battleId` against their own
  horizontal drags — §8.2.
- §8.3's unverified Android assumption, which decision 2 rests on.


---

## 12. Follow-up: full-width swipe (requested after testing 53)

**Status:** analysis only. No code written. Awaiting go-ahead.
**Date:** 2026-12-10

### 12.1 The ask

Build 53 shipped edge-only (§4.2). On device it reads as too narrow — the
request is to let the drag start **anywhere on the screen**, the way
Instagram behaves.

### 12.2 Why "delete the width check" is the wrong fix

§4.2's reason for edge-only still stands: seventeen screens own horizontal
drags, and a full-width recognizer competes with every one of them. What
changes is that there is a correct way to lose that competition, and the
current code is wired to **win** it.

Today the detector is a `Listener` in a `Stack`, painted on top of the page.
Flutter hit-tests topmost-first, so that `Listener` registers its recognizer
with the pointer router *before* anything inside the page does. Both
recognizers claim the drag the moment it passes the touch slop, and the one
dispatched first takes the arena. Widening that strip to the whole screen
would hand every carousel, map and swipe-to-delete row to the back gesture.

### 12.3 The fix: change who wins, not how wide the strip is

Move the `Listener` from a `Stack` sibling to an **ancestor** wrapping the
page. A `RenderPointerListener` hit-tests its child first and adds itself
afterwards, so dispatch runs deepest-first and the page's own recognizers
register ahead of ours. Any inner horizontal gesture then claims the drag,
and the back gesture fires only when nothing else wants it.

That is the Instagram behaviour exactly: drag on empty space and the screen
goes back; drag on a carousel and the carousel moves.

It also removes the `Stack` and its `HitTestBehavior.translucent` pass-through
entirely — an ancestor `Listener` never sits between a tap and its target,
so the tap-still-reaches-the-back-button concern in §11.1 disappears rather
than being worked around.

### 12.4 What could break

| # | Risk | Severity | Notes |
|---|---|---|---|
| 1 | A map claims horizontal pans unreliably, so panning left-to-right exits the screen | **High** | `FlutterMap` runs its own recognizers rather than a `Scrollable`. Affects `/track/session/:id` and the day-summary map preview card. `/track/live` is already excluded. **This is the one that needs a device, not a test** |
| 2 | Vertical lists | Low | Direction disambiguates — a vertical drag never reaches our horizontal recognizer's slop first |
| 3 | `Dismissible` swipe-to-delete rows | Low | Horizontal and deeper in the tree, so they win under §12.3 |
| 4 | Carousels and `PageView`s | Low | Same as #3. Onboarding's is excluded anyway |
| 5 | Arena ordering is asserted, not yet proven | Medium | §12.3 is the documented dispatch order, but it must be pinned by a test before it is trusted — see §12.5 |
| 6 | Transitions change | None | Untouched. The §11.2 linear switch and all four curve guards stay as they are |
| 7 | Android | None | Still never installed off iOS |

### 12.5 Test changes

- **Invert** `ignores a drag that starts away from the edge` — that is now
  the behaviour being added, not prevented.
- **Add**: a horizontal `PageView` inside the page wins the drag; the route
  does not pop. This is the test that pins §12.3, and it must be checked
  against an implementation with the old `Stack` ordering to prove it is not
  vacuous.
- **Add**: a drag on empty space pops, as before.
- Everything else in §9 stands, including the four transition guards.

### 12.6 Implemented — and what the tests caught

Shipped as described: the detector is now an ancestor `Listener`, renamed
`SwipeBackDetector`, with no width restriction. `HitTestBehavior.opaque`
rather than the default `deferToChild`, so a drag starting on bare
background with no hit-testable widget under it still reaches the detector;
children are added to the hit-test result first either way, so their
priority is unaffected.

**§12.4 risk #5 was justified.** The first version of the PageView test
passed against *both* implementations — it proved nothing. Two separate
reasons, both worth recording:

1. It dragged right from page 0, which only over-scrolls and springs back.
   "The carousel stayed put" was indistinguishable from "no gesture
   happened at all". Fixed by starting on page 1, so a won drag has a
   visible, assertable result.
2. It dragged 400 of the 800pt test window — exactly half. The route sits
   precisely on its own `value > 0.5` decision boundary there, and a
   `PageView` rounds a half-page back to where it started. Neither outcome
   could be read. Fixed by using 560 (0.7), decisive for both.

With both fixed, reverting the detector to a full-width overlay fails the
PageView test and nothing else — so the ancestor ordering in §12.3 is now
proven rather than asserted, which is what risk #5 asked for.

The rest of the battery still holds: `swipeBack: false` ignored fails both
exclusion tests, the curve removed fails all four transition guards, and
dropping `didStopUserGesture` on the animating path fails both drag-pairing
assertions. 14 tests, suite at 217 passing with the one pre-existing
`constants_test.dart` failure.

### 12.7 Still device-only

Risk #1. The maps cannot be judged from a widget test, so the device pass has
to cover a horizontal pan on the Track session detail map and on the
day-summary preview card. If either exits the screen, those two routes get
`swipeBack: false` the same way the Track screens did.
