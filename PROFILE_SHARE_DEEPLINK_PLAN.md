# Profile Share + Deep Link — Impact Analysis

**Status:** analysis only. No code written. Awaiting go-ahead.
**Date:** 2026-12-10
**Branch:** `ios-iap-mission-schedule`
**Ships in:** build 53 at the earliest (52 is already uploaded and in Beta App Review)

---

## 1. The ask

One link/QR that represents a person and behaves correctly in three situations:

1. **Share works** — tapping Share in the QR sheet opens the OS share sheet.
2. **Recipient without the app** → App Store (iOS) or Play Store (Android).
3. **Recipient with the app** → app opens on that person's profile: the exact
   screen reached by tapping them in Leaderboard or Friends.
4. **Scanning the QR** behaves identically to tapping the link.

---

## 2. Current state — verified, not assumed

### What already exists

| Piece | Where | Note |
|---|---|---|
| Share button | `lib/widgets/qr_share_sheet.dart:178` | Calls `Share.share`, share_plus 10.1.4. Code is present. |
| One true "open a profile" path | `lib/utils/open_user_profile.dart` | Handles the self case (routes to `/profile`, not `/users/:selfUid`). |
| Code → user lookup | `FriendService.searchByUserCode()` | Queries `profiles_public`, returns a `UserModel`. |
| Profile route | `lib/config/routes.dart:418` → `/users/:userId` | Renders `PublicProfileScreen`. |
| iOS associated domains | `ios/Runner/Runner.entitlements:59` | **Already declares `applinks:stepbattle.fit`.** |

### What does not exist

- **The QR does not encode a link.** It encodes the raw string `#C6CSQ`
  (`qr_share_sheet.dart`, `QrImageView(data: userCode)`). A phone camera
  scanning it shows inert text with nothing to tap.
- **No inbound deep-link handling of any kind.** Confirmed absent:
  - `FlutterDeepLinkingEnabled` — not in `ios/Runner/Info.plist`
  - `flutter_deeplinking_enabled` — not in `AndroidManifest.xml`
  - no `app_links` / `uni_links` / `firebase_dynamic_links` in `pubspec.yaml`
  - Android declares only `stepbattle://upgrade` (custom scheme,
    `autoVerify="false"`), with **no https App Link filter**
  - no Dart code reads an incoming URL anywhere
- **No `apple-app-site-association` / `assetlinks.json`** verified as hosted.
  Cannot be checked from this repo.
- **No QR scanner in the app.** No `mobile_scanner`; `qr_flutter` only
  generates. "Anyone scans the QR" therefore means the phone's native camera.
- **No route accepts a user code.** Only `/users/:userId` (a uuid).

---

## 3. Traps found during analysis

These are the things that would have caused a second round of bugs.

### 3.1 `user_code` contains a literal `#` — collides with URL fragments

`UserModel.generateUserCode()` (`lib/models/user_model.dart:347`) returns
`'#$code'`. **The `#` is stored in the database**, and every lookup matches on
it: `FriendService.search()` branches on `q.startsWith('#')`, and
`family_service.dart:42` compares the raw value.

`#` is the URL fragment delimiter. `https://stepbattle.fit/u/#C6CSQ` would:
- never send `C6CSQ` to the server (fragments are client-only), and
- break Universal Link / App Link path matching.

**Resolution:** the URL carries the bare code (`/u/C6CSQ`). The resolver
re-adds `#` and uppercases before querying, so the DB contract is untouched.
No migration, no change to existing search/family/referral flows.

### 3.2 iOS and Android bundle identifiers differ

- iOS: `com.vipasa.stepbattle`
- Android: `com.stepbattle.stepbattle` (`android/app/build.gradle`, `applicationId`)

Both verification files must carry the correct, different identifier. Using one
value for both silently breaks link verification on one platform — and it fails
*silently*, as "the link opened the browser instead of the app".

### 3.3 Enabling Flutter deep linking can break sign-in

This is the highest-severity risk in this change.

`Info.plist` already registers two custom URL schemes
(`ios/Runner/Info.plist:181`):
- `com.googleusercontent.apps.83248241496-…` — Google Sign-In callback
- `io.supabase.stepbattle` — Supabase auth (magic-link / OAuth return)

Setting `FlutterDeepLinkingEnabled` changes how incoming URLs are dispatched.
If go_router starts receiving the auth callbacks, it will not match them, hit
the `redirect` in `routes.dart:146`, and bounce the user — **breaking login**.

**Mitigation:** do not blanket-enable. Handle `applinks:` via
`application:continueUserActivity` only, leave `openURL` to the existing
plugins, and regression-test Google sign-in and Supabase magic-link on a real
device before merge. This is a sign-in-breaking risk, so it gets its own test
pass, not a smoke check.

### 3.4 The auth gate will swallow the destination

`routes.dart:146` redirects un-onboarded/unauthenticated users to
`/login` / `/onboarding`. A logged-out person tapping a share link is bounced
and the code is lost — they land on login and, after signing in, on `/home`.

**Resolution:** stash the pending link and replay it after onboarding
completes. Note `initialLocation: '/splash'` and the comment at `routes.dart:156`
— the splash screen owns the cold-launch routing decision and explicitly tells
the redirect not to second-guess it. The pending-link replay must cooperate
with that, not fight it.

### 3.5 Install-then-open cannot land on the profile

Requirements 2 and 3 are each satisfiable; the *sequence* is not, for free.
Someone without the app taps the link → store → installs → opens. Neither iOS
nor Android carries the code through installation. They land on home/login,
**not** on Sanvith's profile.

This is "deferred deep linking". Firebase Dynamic Links shut down in
August 2025. The realistic options are Branch.io (third-party SDK, free tier,
privacy review) or a clipboard-read hack (fragile, and iOS shows a paste
banner).

**Recommendation:** ship without it. The link works perfectly for the large
majority case — people who already have the app. Treat deferred deep linking
as a separate, later decision.

### 3.6 Overlap with the existing referral system

`ReferralService.redeem` already consumes a `user_code` and awards XP, with
guards for `self_referral` and `already_redeemed`. A share link carrying a user
code is one small step from auto-redeeming a referral on install.

**Deliberately out of scope here.** Flagged because it is the obvious next
request, and because wiring it in carelessly would mean an XP grant on a path
that currently has no rate limiting. If pursued later it needs its own analysis
and, per the `xp_ledger` CHECK constraint rule, possibly a new `p_reason`
migration.

---

## 4. Proposed design

**Canonical link:** `https://stepbattle.fit/u/<CODE>` — bare code, no `#`.

Both the QR payload and the shared text carry this one URL, so scanning and
tapping are the same path by construction rather than by two parallel
implementations.

**In-app resolution:**

```
/u/:code
  → normalize: trim, uppercase, re-add leading '#'
  → FriendService.searchByUserCode()
    → found      → openUserProfile(userId: user.userId, selfUid: …)
    → not found  → friendly "code not found" screen, not a crash
    → offline    → retry affordance
```

`openUserProfile` is reused deliberately: it is the one place that gets the
self case right, so a user scanning their own QR lands on the Profile tab
rather than a public profile of themselves with an "Add friend" button.

**Web fallback** (`stepbattle_web` repo): a `/u/:code` page that looks up the
display name, shows "Add <name> on StepBattle", and sends iOS → App Store,
Android → Play Store, desktop → a QR to continue on phone.

---

## 5. File-by-file change list

### StepBattle app

| File | Change | Risk |
|---|---|---|
| `lib/config/share_links.dart` *(new)* | Build + parse the canonical URL; owns the `#` normalization in one place | Low |
| `lib/widgets/qr_share_sheet.dart` | QR payload → URL; share text → URL; add try/catch + visible failure | Low–Med (visible UI) |
| `lib/config/routes.dart` | Add `/u/:code`; teach `redirect` to stash+replay a pending link | **High** — touches the redirect every launch goes through |
| `lib/screens/profile/user_code_resolver_screen.dart` *(new)* | Loading / not-found / offline states while resolving | Low |
| `ios/Runner/Info.plist` | Deep-link enablement, scoped to applinks | **High** — can break sign-in (§3.3) |
| `android/app/src/main/AndroidManifest.xml` | https App Link intent filter, `autoVerify="true"` | Medium |
| `pubspec.yaml` | Possibly `app_links` if go_router's built-in handling proves insufficient | Low |

### stepbattle_web repo (separate repo, separate commit)

| File | Change |
|---|---|
| `public/.well-known/apple-app-site-association` | Team `B333G84DWU`, bundle `com.vipasa.stepbattle`, path `/u/*`. Served as `application/json`, **no** `.json` extension, no redirect |
| `public/.well-known/assetlinks.json` | Package `com.stepbattle.stepbattle` + **Play App Signing** SHA-256 (not the local debug/upload cert) |
| `/u/:code` page | Name lookup + platform-sniffing store redirect |

---

## 6. Impact analysis — what could break

| # | Risk | Severity | Mitigation |
|---|---|---|---|
| 1 | Google / Supabase sign-in breaks from URL-dispatch change | **Critical** | Scope to `continueUserActivity`; explicit device regression pass on both sign-in paths before merge (§3.3) |
| 2 | `redirect` change breaks cold launch for everyone | **Critical** | Smallest possible edit; splash keeps owning cold-launch routing; existing redirect branches preserved exactly |
| 3 | Link verification silently fails → opens browser not app | High | Different bundle IDs per platform (§3.2); verify with Apple's AASA validator and `adb shell pm verify-app-links` |
| 4 | QR payload change breaks existing printed/screenshotted codes | Medium | The in-app friend search still accepts a typed `#CODE`; only the QR image content changes. Old QR images already did nothing actionable, so nothing regresses |
| 5 | A user scanning their own QR sees a broken self-profile | Medium | `openUserProfile` already handles self |
| 6 | Resolver leaks profile data to logged-out users | Medium | `/u/:code` sits behind the same auth gate as `/users/:userId`; reads `profiles_public`, which is already the public-safe view |
| 7 | Share still silently fails after the rewrite | Medium | Add try/catch + a snackbar on failure. Diagnose the current failure first (§8) |
| 8 | Android `autoVerify` fails → no App Links at all | Medium | assetlinks must use the Play App Signing cert; verify post-release, not just locally |
| 9 | Deferred deep link expectation unmet | Low (expectation) | Documented in §3.5; stated plainly rather than silently dropped |

### Explicitly unaffected

- Android step tracking, Health Connect, background sync — untouched
- The step-baseline fix shipped in 52 — untouched
- IAP / Razorpay — untouched
- `user_code` DB format, referral redemption, family invites — untouched by design (§3.1)

---

## 7. Deliberately not doing

- **Deferred deep linking** (§3.5) — needs a third-party SDK and its own decision
- **Auto-redeeming referrals from a share link** (§3.6) — separate analysis
- **An in-app QR scanner** — the native camera covers the stated requirement;
  adding `mobile_scanner` means a new camera permission on both stores and its
  own review-copy implications
- **Changing the `#` prefix in the database** — zero upside, touches four
  working flows

---

## 8. Open questions

1. **Is `stepbattle.fit` live, and can we deploy files to it?** The iOS
   entitlement already names it, but nothing in this repo proves the domain is
   wired up. Universal Links and App Links are both impossible without serving
   two files from it over HTTPS with a valid cert and no redirects.
2. **What does "the Share button is not functional" actually look like?**
   Nothing at all, or the sheet opens with wrong content? The code path looks
   correct for iPhone, so if it is genuinely dead there is a second bug that a
   rewrite would carry straight over. Worth 5 minutes on a device first.
3. **Play App Signing SHA-256** — needed for `assetlinks.json`; comes from Play
   Console → Setup → App signing. Not derivable locally.

---

## 9. Test plan

**Automated**
- Unit: URL build/parse round-trip; `#` re-add; lowercase input; whitespace;
  malformed and empty codes
- Unit: resolver states — found / not-found / offline
- Widget: QR payload is the URL, not the bare code

**Manual, on device (the parts no test can cover)**
- Google sign-in still works (iOS + Android) — *gating*
- Supabase magic-link still works — *gating*
- Cold launch with no link — unchanged
- Link tapped, app installed, logged in → lands on the right profile
- Link tapped, app installed, logged out → login, then the right profile
- Link tapped, app not installed → correct store per platform
- Native camera scans the QR → same as tapping
- Scan own QR → Profile tab, not a public self-profile

---

## 10. Suggested order

1. Answer §8 — particularly whether the domain can serve files
2. Diagnose the current Share failure on a device
3. Web repo: host the two verification files; confirm with Apple's validator
4. App: `share_links.dart` + QR/share payload (self-contained, shippable alone)
5. App: `/u/:code` route + resolver screen
6. Platform config + the sign-in regression pass
7. Web `/u/:code` landing page
8. Build 53

Steps 1–4 are low-risk and independently useful: even with nothing else, the
shared link becomes a real URL that works for anyone who has the app once
step 6 lands. Step 6 is the one that needs care.
