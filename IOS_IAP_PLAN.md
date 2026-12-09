# Step 7 — Flutter In-App Purchase integration: impact analysis

**Status:** implemented 2026-11-24. `flutter analyze` clean project-wide.
Not yet device-tested — see "What is still unverified" at the bottom.
**Written:** 2026-11-24, against the live tree at commit `5a573b3`.

Defaults taken where no answer was given: one pass rather than staged, iOS
prices matching web, `basic` treated as dead.

Steps 1–6 are done: migration 0067 is applied, `apple_iap_verify` and
`apple_notifications` are written. This step is the client half, and it is the
only one that touches existing, working, money-handling UI on a platform that
already ships. Everything below is the blast radius.

---

## The safety property that makes this tractable

`Purchases.enabled` is `!Platform.isIOS` today. Step 7 makes it `true`.

**On Android, `!Platform.isIOS` already evaluates to `true`.** Every branch
guarded by that getter therefore takes the exact same path before and after.
No Android code path changes value, so no Android behaviour can change through
this getter. That is what keeps the "not even 1 percent" constraint
satisfiable.

The Android risk in this step is confined to exactly two files — `pubspec.yaml`
and `AndroidManifest.xml` — and both are addressed below.

---

## 1. `pubspec.yaml` — add `in_app_purchase`

```
in_app_purchase: ^3.2.3        # resolves with Flutter 3.27.1 / Dart 3.6.0
```

Resolved transitively: `in_app_purchase_storekit 0.4.4`,
`in_app_purchase_android 0.4.0+3`, `in_app_purchase_platform_interface 1.4.0`.

**What this breaks:** `in_app_purchase_android` merges
`com.android.vending.BILLING` into the Android manifest and links the Play
Billing library into the APK. Play Console would then see StepBattle as a Play
Billing app while Razorpay is the actual biller — an invitation to a policy
question we do not want, given India alternative-billing is already an open
item.

**Mitigation:** remove the permission at merge time (§2). The library stays in
the binary (~200 KB) but is never initialised, because nothing on Android ever
constructs the Apple service.

**Why not avoid the umbrella package?** Depending on `in_app_purchase_storekit`
alone would keep Android untouched, but the plugin's public API
(`InAppPurchase.instance`) lives in the umbrella. Hand-rolling against the
platform interface is more code and more risk than removing one permission.

---

## 2. `android/app/src/main/AndroidManifest.xml`

```xml
<uses-permission android:name="com.android.vending.BILLING" tools:node="remove" />
```

`xmlns:tools` is already declared on `<manifest>`, so no namespace change is
needed.

**Verification:** `flutter build apk --release`, then confirm the permission is
absent from
`build/app/intermediates/merged_manifests/release/AndroidManifest.xml`.
This is a hard gate — if the permission survives, stop and reconsider.

---

## 3. `lib/config/purchases.dart` — `enabled => true`

The single highest-leverage line in the step. Flipping it turns on, **on iOS
only**, every affordance currently removed:

| Site | What appears |
|---|---|
| `upgrade_banner_card.dart:22` | Home upgrade banner |
| `profile_stats_strip.dart:71` | XP tile becomes tappable |
| `subscription_section.dart:267` | "Manage subscription" row |
| `buy_xp_cta.dart:85` | **The `+` on the Home XP pill returns** |
| `insufficient_xp_dialog.dart:114,119` | "Later" + a Buy XP action |
| `upgrade_cta_sheet.dart:49` | Real upgrade sheet replaces `_FreePlanLimitSheet` |
| `buy_xp_sheet.dart:253` | The debug backstop assert now passes on iOS |

That `+` is the thing that went missing on iOS and started this whole thread.
It comes back as a consequence of this line, not as a separate change.

**The danger:** once `enabled` is unconditionally true, the getter stops
protecting us from guideline 3.1.1. Any path that still reaches Razorpay on
iOS becomes a rejection. The getter is no longer the guard — §4 is.

---

## 4. `lib/providers/payment_provider_provider.dart` — compiler-enforced routing

Add `apple` to the `PaymentProvider` enum, and make `fromEnv()` return
`PaymentProvider.apple` whenever `Platform.isIOS`, ignoring the env var.

This is deliberately how the iOS rail is selected, rather than scattering
`Platform.isIOS` checks through the UI. Converting the checkout branches to
**exhaustive switch expressions** then makes the Dart analyzer fail the build if
any checkout site forgets the Apple case. A compiler error is a far better
guard than a getter nobody is obliged to call.

**Android impact:** `fromEnv()` on Android reads the same env var and returns
the same value as today. Unchanged.

**Read sites to update:** `buy_xp_sheet.dart:148` (the checkout branch) and
`buy_xp_sheet.dart:262` (which currently drives `showCustomInput` and the
subtitle off `== PaymentProvider.razorpay`). Both need an Apple arm — see §7.

---

## 5. New — `lib/services/apple_iap_service.dart`

Responsibilities: query the ten products, start a purchase, listen to
`purchaseStream`, verify server-side, and only then finish the transaction.

Three things that are easy to get wrong and expensive to discover:

1. **`completePurchase()` must come AFTER `apple_iap_verify` succeeds.**
   Finishing first means a failed verification leaves the user charged with
   nothing credited and StoreKit will never redeliver.
2. **The stream must be listening before any UI exists.** StoreKit redelivers
   unfinished transactions at app launch, so the listener is registered in
   `main()` (iOS only) and must be able to credit with no sheet open.
3. **`PurchaseStatus.pending` must be handled.** Ask to Buy / parental approval
   parks a purchase for hours or days. Unhandled, the sheet spins forever.

---

## 6. `lib/sheets/upgrade_cta_sheet.dart` — the most dangerous file

Two changes, one of which is a guideline violation if missed:

- `_startNativeCheckout()` (line 185) calls Razorpay directly. Needs the Apple
  branch.
- **The web-checkout fallback button (line ~463) must not render on iOS.** It
  opens `stepbattle.fit/upgrade` through `launchUrl`. Today it is invisible
  because the whole sheet is replaced on iOS; the moment §3 lands, it appears.
  That is anti-steering under 3.1.1(a) — a rejection, and India has no external
  purchase link entitlement. **This is the single line most likely to get the
  build rejected.**
- The adjacent copy at line ~448 ("Card OTPs auto-fill from SMS") is
  Razorpay-specific and must also be iOS-gated, for accuracy rather than policy.

---

## 7. `lib/sheets/buy_xp_sheet.dart` — prices must come from Apple

iOS must display `ProductDetails.price` — Apple's own localised, tax-inclusive
string — not the hardcoded `kXpPriceTiers` table. Showing a price the App Store
does not charge is both a review risk and simply wrong for any buyer outside
India.

Consequences:
- `showCustomInput` must be **false** on the Apple rail. Custom amounts cannot
  exist — every purchasable amount must be a product registered with Apple.
  (It is already false on the Stripe rail for the analogous reason.)
- The subtitle needs an Apple variant.
- If `queryProductDetails` returns `notFoundIDs`, the sheet must say so rather
  than render an empty list. This happens constantly before the Paid
  Applications Agreement clears, so it is the normal state during early testing,
  not an edge case.

---

## 8. `lib/screens/profile/widgets/subscription_section.dart`

"Manage subscription" on iOS must open
`https://apps.apple.com/account/subscriptions`, not our own sheet. Apple
requires it, and our sheet's management path is Razorpay-shaped anyway.

---

## 9. Restore Purchases — `lib/screens/settings/settings_screen.dart`

A restore mechanism is required by 3.1.1 for subscriptions. iOS-only row
calling `InAppPurchase.instance.restorePurchases()`; restored transactions flow
through the same stream listener and the same `apple_iap_verify` call, which is
why that function re-applies the profile grant on a replay rather than
returning early.

---

## 10. Double-subscribe gate

A user with an active web/Razorpay subscription must be stopped **before**
Apple charges them. `apple_iap_verify` already refuses to downgrade such a user
server-side, but by then the money has moved and only Apple can refund it. The
client gate is the only thing that actually prevents the double charge.

---

## What is NOT changing

- Every Razorpay code path, on Android, byte for byte.
- Every Edge Function already in production.
- The Android manifest beyond the one removed permission.
- `lib/config/pricing.dart` — still the source of truth for Razorpay/Stripe.
  iOS simply does not read it.

---

## Verification gates, in order

1. `flutter analyze` — clean, project-wide.
2. `flutter build apk --release` — succeeds, and the merged manifest contains
   **no** `com.android.vending.BILLING`.
3. Android smoke test on a real device: buy XP, upgrade a tier. Live Razorpay
   money, so this is not optional.
4. iOS build + TestFlight.
5. Sandbox: each of the ten products, plus restore, plus cancel, plus refund.

---

## What is still unverified

`flutter analyze` passing proves none of this is syntactically or type-wise
broken. It proves nothing about behaviour. Specifically untested:

- **Every Apple purchase path.** No product exists in App Store Connect yet, so
  `queryProductDetails` currently returns all ten ids in `notFoundIDs` and the
  sheet shows "not available from the App Store yet". That is the correct
  behaviour for today, but it means the buy, restore, pending and verify paths
  have never executed.
- **The Edge Functions.** `apple_iap_verify` and `apple_notifications` are
  written and type-checked but have never run. Apple's "Request a Test
  Notification" button is the first real exercise of the notification path.
- **The Android regression check.** Covered by the release build + merged
  manifest inspection, which is the one gate that must pass before this is
  committed.
- **Anything on a real device.** iOS has not been built since these changes.

## Open decisions

1. **One commit or staged?** The Android-affecting part (§1, §2) could land and
   be verified first, with the iOS surface following. Slower, but it isolates
   the only change that can touch Android.
2. **Price parity** — previously recommended: match web prices and absorb
   Apple's cut. Unconfirmed.
3. **`basic` tier** — present in the `subscription_tier` enum but absent from
   the app's `pro`/`max` model and from the product catalogue. Assumed dead;
   worth confirming before it surprises someone.
