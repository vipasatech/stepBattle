# Apple IAP — your checklist

Everything that needs a human with account access. Code side is done
(steps 1–7 of the build plan); see [IOS_IAP_PLAN.md](IOS_IAP_PLAN.md).

> 🛑 **BEFORE PRODUCTION LAUNCH:** rotate the Apple IAP `.p8` key
> (step 2). Deferred by decision on 2026-12-09 — the current key is
> public. Safe for sandbox/TestFlight, **not** safe for live purchases.

Ordered by dependency. ~~Step 3 gates almost everything and takes days~~
— **step 3 turned out to be already done** (verified 2026-12-08), so
nothing is blocked. Work the rest in any order; step 4 is the one with a
calendar deadline.

**Verified 2026-12-08.** Product IDs cross-checked between
`apple_iap_verify/index.ts` and `apple_iap_service.dart` — all ten match
exactly. Prices cross-checked against the live Razorpay pricing so iOS
and Android users pay the same: XP is ₹1 per XP (`buy_xp_sheet.dart:20`),
Pro is ₹149/₹1499 and Max is ₹299/₹2999 (`api/_plans.js`). The
custom-amount field is already hidden on the Apple rail, and Apple's
prices already drive the UI instead of `lib/config/pricing.dart`.

---

## 1. Finish the Supabase secrets · 2 min

Dashboard → Edge Functions → Secrets. Three values:

| Name | Value |
|---|---|
| `APPLE_IAP_KEY_ID` | `9F57L2B3D7` |
| `APPLE_IAP_ISSUER_ID` | `e992e7ef-84f2-4057-9ffc-166a754d41e7` |
| `APPLE_IAP_PRIVATE_KEY` | full `.p8` contents incl. BEGIN/END lines |

Press **Bulk save**. Pasted-but-unsaved looks identical to saved.

## 2. Rotate the key · **DEFERRED by decision 2026-12-09** ⏸️

🛑 **HARD GATE — must happen before the first production iOS
release. Do not ship without it.**

The current `.p8` (Key ID `9F57L2B3D7`) appeared in chat screenshots, so
it is public. **Decision:** keep using it through sandbox/TestFlight
development and rotate before going live.

**Why that's acceptable right now:** no subscribers, no transactions, the
iOS app is not shipped, and the account has no other live iOS app. The
App Store Server API key can read transaction data, sign promotional
offers and extend subscription renewal dates — all of which require
something real to act on, and there is nothing real yet.

**Why it stops being acceptable at launch:** the moment real purchases
exist, anyone holding this key can extend subscription renewal dates
(free Pro/Max for themselves) and read purchase records. Razorpay is
already LIVE, so this app does handle real money — the iOS rail is the
only part that doesn't yet.

**To rotate when the time comes:** Users and Access → Integrations →
In-App Purchase → revoke `StepBattle IAP` → generate a new one → redo
step 1 with the new Key ID and `.p8`. Issuer ID does not change. The new
`.p8` downloads **once only**. Takes 5 minutes; no code change, no
redeploy — the Edge Functions read the key from Supabase secrets at
request time.

## 3. ~~Paid Applications Agreement~~ · **DONE** ✅

**Status:** ~~Pending~~ **Active since 2026-11-22** (verified 2026-12-08
from App Store Connect → Business). Effective through 2027-07-09.

All three prerequisites are complete and Active:

- **Contact info** — done
- **Bank account** — HDFC, India, bank currency INR, royalty currency USD
- **Tax forms** — two, both Active since 2026-11-23: *U.S. Certificate of
  Foreign Status of Beneficial Owner*, and **U.S. Form W-8BEN**

**Correction:** this file previously said W-8BEN-**E**. That was wrong —
`-E` is the entity form. This is an **Individual** developer account, so
W-8BEN is correct, which is what Apple accepted. Nothing to redo; noted
only so the error doesn't get repeated against the Play Console or
Stripe onboarding later, where the same question comes up.

**Consequence:** steps 4, 5 and 8 were never actually blocked. Products
will load in sandbox as soon as they exist.

### Separately: Digital Services Act — **In Review**

Business → Compliance shows DSA trader status for 27 countries, last
updated 2026-11-29, **In Review**. Unrelated to IAP and not blocking it —
but it does gate **EU distribution**: unverified trader status gets apps
pulled from EU storefronts. Nothing to do while it's In Review. If it
comes back needing action, tell me.

## 4. ~~Small Business Program~~ · **SUBMITTED** ✅

**Status:** ~~Pending~~ **Submitted 2026-12-08.** Apple's confirmation:
"We've received your App Store Small Business Program enrollment and
will email you about your status soon." Decision arrives by email.

Declared on the form: Paid Applications Agreement accepted = **Yes**;
all four Associated Developer Account questions = **No** (single Apple
Developer Program membership, no account owns or controls it and it
controls none); under-$1M attestation ticked.

**What to watch for:** the approval email. Per Apple's rule the 15% rate
applies from fifteen days after the end of the fiscal month in which
enrolment is *approved* — so December approval ⇒ mid-January. Apple
publishes no processing time and 2026 forum reports describe multi-week
waits, so don't chase it; just don't let it block anything.


Commission 30% → 15%. ~~Needs the agreement active first.~~ Agreement is
active, so this is ready now.

**Enrol here — NOT in App Store Connect:**
<https://developer.apple.com/app-store/small-business-program/enroll/>

Verified 2026-12-08 against Apple's own page. The Business tab in App
Store Connect has no Small Business section; the form is on the
developer site. (This file previously implied App Store Connect — wrong.)

**Effective date.** Not "the month after approval" — that was also wrong
here. Apple's rule: *"Your proceeds will be adjusted fifteen (15) days
after the end of the fiscal calendar month in which your enrollment is
approved."* Their example: approved 10 Feb → adjusted from 14 Mar. So
approval inside December means 15% from mid-January.

**Rate.** 15% on paid apps and IAP. Apple's FAQ also gives **10% on
subscriptions after their first year** — so year-two Pro/Max renewals are
10%, not 15%.

**Threshold.** Under $1M USD proceeds in the previous calendar year and
the current one. Proceeds are net of commission and certain taxes, so the
gross ceiling is higher.

⚠️ **Associated Developer Accounts count toward the $1M and must be
listed on the form.** If a second Apple Developer Program account exists
under the same name, declare it — an omission gets the enrolment
rejected rather than corrected.

**Processing time: Apple states none,** and developer-forum reports from
Aug and Oct 2026 describe enrolments pending for weeks to months with
only the automated acknowledgement. Submit early and treat approval as
arriving whenever it arrives; don't block anything else on it.

Not a new program, despite Apple's "the new App Store Small Business
Program" news post — that post is dated 2020-12-03.

## 5. Create the products · **ALL SEVEN CREATED** ✅

**Status 2026-12-09:** 3 consumables (`xp.100`, `xp.500`, `xp.1000`) and
4 subscriptions (Pro/Max × monthly/yearly) exist, prices exact, levels
set, group display name set. All show **Prepare for Submission**, which
is the normal resting state — not an error.

**One thing left to confirm** before step 8: every product needs a
localized display name + description **and a review screenshot**, or it
may not load in the sandbox. The three XP packs have them. Check the four
subscriptions have a screenshot under Review Information; if any is
missing, drop any representative app screenshot in.

App Store Connect → StepBattle → Monetization.

**Product IDs are permanent.** They cannot be edited or reused after
creation, even if deleted. Copy-paste rather than type.

### Decision 2026-12-09: six fixed packs on iOS, no custom amount

Android's Buy XP sheet takes a free-form ₹100–₹100,000 amount. **Apple
cannot do that** — every purchasable amount must be a product registered
in App Store Connect. Confirmed and closed; not a limitation to design
around later.

The one workaround was checked and rejected: Apple's quantity field caps
at **10** per transaction (documented: default 1, min 1, max 10), so a
₹99/100 XP product tops out at 1,000 XP in one go — far short of a
₹100,000 field. Developer reports also describe quantity silently
resetting to 1 after payment confirmation.

Already handled in code — `buy_xp_sheet.dart:299`:
`showCustomInput = paymentProvider == PaymentProvider.razorpay`. The
field renders on Android and hides on iOS. **Android is untouched.**

Adding more packs later is purely additive (new product IDs, no
migration, no effect on existing purchases), so this is reversible if
iOS users turn out to want in-between amounts.

### ~~Deferred hardening: `apple_iap_verify` ignores `quantity`~~ ✅

**Done 2026-12-09.** `AppleTransaction` now carries `quantity`, and the
XP path credits `xpPerUnit * quantity`. Apple caps quantity at 10.

Zero behaviour change on every live path — StoreKit 1's `PurchaseParam`
has no quantity field, so the value is absent and `?? 1` reproduces the
old arithmetic exactly. It only matters if a promoted IAP or offer code
ever delivers quantity > 1, which would previously have charged for N
packs and credited one.

Logs `apple_iap_verify:quantity_gt_1` if it ever fires, because Apple
does not document whether the transaction's `price` field is per-unit or
the total — so `amount_minor` would need reconciling against the real
charge before being trusted.

### Decision 2026-12-09: launch iOS with THREE packs

Created so far: `xp.100` (₹99), `xp.500` (₹499), `xp.1000` (₹999).
`xp.2500` / `xp.5000` / `xp.10000` deliberately **not** created yet.

**Code change this required** (`buy_xp_sheet.dart`): the sheet rendered
from a hardcoded `_packs = [100, 500, 1000, 2500, 5000, 10000]`, and on
iOS a pack with no App Store product falls back to the
`lib/config/pricing.dart` price — so three tiles would have shown prices
Apple will never charge and failed with "not available from the App
Store yet" on tap.

Fixed by deriving the iOS list from `AppleIapService.products` —
whatever App Store Connect actually returned — via `_visiblePacks()`.
Consequences:

* **Self-healing.** Create `xp.2500` in App Store Connect and its tile
  appears on next launch with no code change, no rebuild, no release.
  Remove one and it vanishes. Nothing to keep in sync.
* **Android and Stripe are byte-identical.** `_visiblePacks` returns
  `_packs` unchanged for any non-Apple rail, and the free-form
  ₹100–₹100,000 field is untouched.
* **Two fallbacks**, both erring toward showing tiles rather than an
  empty sheet: catalog empty (cold boot / offline / query failed) and
  catalog loaded but matching nothing we know about (config mismatch).
* **`_pay()` clamps identically** via `_effectiveSelected()`, so the CTA
  can never quote one pack's price and bill another.

**Do NOT trim** `AppleProducts.xpByAmount` or the Edge Function's
`XP_PRODUCTS` map to three. Both are keyed by product id and only ever
see ids Apple actually sold, so carrying all six costs nothing and means
adding a product later is purely an App Store Connect action.

**Expect a warning in Diagnostics:** `appleIap:products_missing` listing
the 7 ids that don't exist yet (3 XP + 4 subscriptions). Accurate, not a
bug; it goes quiet as products are created.

### In-App Purchases → ~~six~~ three Consumables (for now)

| Product ID | Reference Name | Price |
|---|---|---|
| `com.vipasa.stepbattle.xp.100` | 100 XP | ₹100 → **₹99** (₹100 not on India's ladder) |
| `com.vipasa.stepbattle.xp.500` | 500 XP | ₹500 |
| `com.vipasa.stepbattle.xp.1000` | 1,000 XP | ₹1,000 |
| `com.vipasa.stepbattle.xp.2500` | 2,500 XP | ₹2,500 |
| `com.vipasa.stepbattle.xp.5000` | 5,000 XP | ₹5,000 |
| `com.vipasa.stepbattle.xp.10000` | 10,000 XP | ₹10,000 |

### Subscriptions → one group, four products

Group name: `StepBattle Membership`

| Product ID | Duration | Price | Level |
|---|---|---|---|
| `com.vipasa.stepbattle.sub.pro.monthly` | 1 month | ₹149 | 2 |
| `com.vipasa.stepbattle.sub.pro.yearly` | 1 year | ₹1,499 | 2 |
| `com.vipasa.stepbattle.sub.max.monthly` | 1 month | ₹299 | 1 |
| `com.vipasa.stepbattle.sub.max.yearly` | 1 year | ₹2,999 | 1 |

All four in **one group** so Apple handles upgrades and proration.

### Level order: both durations share a tier level · **DONE** ✅

**Live arrangement, verified 2026-12-09 from the group page:**

```
Level 1   Max Yearly    1 year
Level 1   Max Monthly   1 month
Level 2   Pro Yearly    1 year
Level 2   Pro Monthly   1 month
```

Apple allows several subscriptions per level ("You can add more than one
subscription to each level", stated on the group page). Both Max products
sit at level 1, both Pro products at level 2.

**History.** The four were first created as Max Monthly 1 / Max Yearly 2
/ Pro Monthly 3 / Pro Yearly 4 — monthly ranked above yearly. Pro→Max
still worked, which is what made it easy to miss: the broken path was the
one nobody thinks to test.

Apple's rules: higher level (lower number) = upgrade, **immediate with a
prorated refund of unused time taken from your proceeds**; lower level =
downgrade, at next renewal; same level = crossgrade, immediate if the
duration matches, otherwise at next renewal.

With Max Monthly at 1 and Max Yearly at 2, Apple read **yearly →
monthly as an upgrade**: a user two months into ₹2,999 Max Yearly could
switch to ₹299 Max Monthly, be switched immediately, and be refunded
~₹2,500 of the unused year — out of our proceeds. `pro.yearly` (4) →
`pro.monthly` (3) had the same leak.

Grouping both durations onto one level closes it: yearly→monthly is now a
same-level crossgrade with a differing duration, which Apple defers to the
next renewal with no refund.

| Change | Move | Result |
|---|---|---|
| Max Yearly → Max Monthly | same level, diff duration | at renewal, **no refund** |
| Pro Yearly → Pro Monthly | same level, diff duration | at renewal, no refund |
| Max Monthly → Max Yearly | same level, diff duration | at renewal |
| Pro Monthly → Pro Yearly | same level, diff duration | at renewal |
| Pro any → Max any | 2→1 upgrade | immediate, prorated |
| Max any → Pro any | 1→2 downgrade | at renewal |

**The one trade-off:** monthly→yearly is also deferred to the next
renewal rather than switching immediately — the user waits up to a month
for the annual plan they just asked for, and we wait up to a month for
₹2,999. The four-level alternative (yearly ranked above monthly within
each tier) makes that switch immediate, at the cost of a prorated refund
capped at one month (₹299 / ₹149). Both are safe. The grouped version is
what is live; do not "correct" it.

Change levels **before** anyone subscribes — doing it later moves the
upgrade paths underneath live subscribers.

### Group display name · **DONE** ✅

Set to `StepBattle Membership` in English (U.S.), verified 2026-12-09.
This is what users see in iOS Settings → Subscriptions when they manage
or cancel — separate from the four products' own display names.

Subscription Group ID: `22680240`.

### Skipped deliberately: Retention Messaging

Optional, blocks nothing, and best written against real churn data
rather than guesses. The offer half auto-discounts anyone who reaches
the cancel screen, which is a margin decision to make with numbers.
Free to add later — no code change, no app update, applies to existing
subscribers immediately. `apple_notifications` re-queries Apple for the
authoritative state, so a discounted win-back renewal stays correct
whatever price it lands on.

Each product also needs, or it will not load in sandbox:
- a **localized display name and description** (English)
- a **review screenshot** (any representative screenshot is fine)

**Base Country or Region must be set to India (INR)**, not the US default.
Apple auto-adjusts prices in every region *except* the base, so a
US-based price would let the rupee price drift with FX — silently
breaking the app's "₹1 = 1 XP" copy with no deploy. India as base locks
the INR price and lets the other 174 regions be the derived ones.

**Round DOWN when a target falls between two price points.** ₹99 for 100
XP means iOS users get marginally more XP per rupee than Android's flat
₹1 = 1 XP — nobody complains about that, and the copy stays true in the
safe direction. Rounding up would charge iOS users more than the app
says while Android charges exactly ₹1.

Apple's India price points are fixed. Pick the nearest to each target and
tell me if any lands more than a rupee or two off — the server stores
Apple's actual price, so a small difference is harmless, but a large one
means I picked the wrong tier.

⚠️ **Watch the XP packs specifically.** Android sells XP at a flat
₹1 = 1 XP, and the Buy XP sheet says so in copy. If Apple has no exact
₹100 / ₹1,000 / ₹10,000 point and the nearest is ₹99 or ₹109, iOS users
get a slightly different rate than that copy promises. The ledger stays
honest either way — `apple_iap_verify` records Apple's actual charged
price, not an assumed one — but tell me the real price points you see and
I'll adjust the iOS copy so it doesn't claim a rate we don't charge.

**The subscriptions are safe from this** — ₹149 / ₹299 / ₹1,499 / ₹2,999
are all standard Indian price points.

Products do **not** need to be approved to test. "Ready to Submit" is
enough for sandbox. Approval happens with the first app submission.

## 6. Deploy the two Edge Functions · **DONE** ✅

**Deployed and verified 2026-12-09.** Both toggles confirmed from
outside with an unauthenticated POST, rather than trusted from the UI:

| Function | Probe result | Means |
|---|---|---|
| `apple_notifications` | HTTP **400** | gateway passed it through, function ran and rejected the empty body — JWT **off** ✅ |
| `apple_iap_verify` | HTTP **401** | gateway blocked it before the function ran — JWT **on** ✅ |

Re-run that check any time both functions are redeployed:

```bash
BASE="https://egdmatrypvewrzkislmo.supabase.co/functions/v1"
for fn in apple_notifications apple_iap_verify; do
  echo "$fn -> $(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/$fn"     -H 'content-type: application/json' -d '{}')"
done
```

A redeploy can silently reset the JWT toggle, and the symptom is
invisible — so this is worth repeating rather than remembering.

Supabase project ref: `egdmatrypvewrzkislmo`.


### Tier mapping verified 2026-12-09 — no change needed

`subscription_tier` was an open question: do the Apple functions write
`max` or `family`? **Answered from the live Razorpay path**, not from a
schema query — `subscription_create_order/index.ts:183` does
`const tierForDb = tier === 'max' ? 'family' : 'pro'` with the comment
"the current DB CHECK still expects those".

So production stores **`family`** for Max today. Both
`apple_iap_verify` and `apple_notifications` already map
`sub.max.*` → `tier: 'family'`, and `subscription_model.dart:47` reads
`'family'` back as `SubscriptionTier.max`. All three agree.

It is a CHECK constraint, not a Postgres enum — so the
`select ... from pg_enum` query this file previously asked for would
have returned zero rows and proved nothing. Don't run it.

If the column is ever renamed to `max`, three places change together:
`subscription_create_order`, `apple_iap_verify`, `apple_notifications`.
`TIER_RANK` already carries both keys at rank 3, so the downgrade guard
survives the rename either way.

### ⚠️ Fixed 2026-12-09 — this had to land before deploying

`fetchTransaction` queried Production first and fell back to Sandbox
**only on 404**. Measured against the live App Store Server API on
2026-12-09 with a valid key: Sandbox answers **400** ("Invalid
transaction id" — i.e. auth succeeded), Production answers **401**,
because the app has never been released and Apple does not recognise
`com.vipasa.stepbattle` in that environment.

So every TestFlight purchase would have thrown
`apple 401 from api.storekit.itunes.apple.com` and credited nothing —
an error that reads exactly like a bad key, which is the trap the
function's own header comment warns about.

Now falls through on **401 / 403 / 404** (`PROD_FALLTHROUGH`). A key that
really is bad still surfaces: Sandbox returns 401 too, and the both-hosts
branch throws a message naming the Issuer ID as the likely cause. The
new branch goes inert once the app is live and Production starts
answering 404 for sandbox transactions.



Both are single-file, so the Dashboard editor works:
Dashboard → Edge Functions → Deploy a new function → paste.

| Function | Source | Verify JWT |
|---|---|---|
| `apple_iap_verify` | `supabase/functions/apple_iap_verify/index.ts` | **ON** (default) |
| `apple_notifications` | `supabase/functions/apple_notifications/index.ts` | **OFF** |

Or by CLI:

```bash
supabase functions deploy apple_iap_verify
supabase functions deploy apple_notifications --no-verify-jwt
```

**`apple_notifications` must have JWT verification OFF.** Apple sends no
Authorization header, so with the default the Supabase gateway returns
401 and the function never runs. Apple retries silently, so the first
symptom would be subscriptions that never expire — a bug you would not
find for weeks.

## 7. Register the notification URL · **DONE (sandbox verified)** ✅

**Sandbox verified 2026-12-09** by triggering a real test notification
through the App Store Server API rather than hunting for a UI button:

```
POST https://api.storekit-sandbox.itunes.apple.com/inApps/v1/notifications/test
  -> HTTP 200, testNotificationToken 85f16289-...
GET  .../notifications/test/{token}
  -> sendAttempt @2026-12-09T12:09:38Z = SUCCESS
```

`SUCCESS` means Apple delivered to our URL and got a 2xx back — which
proves the sandbox URL is saved and correct, that it is **V2** (this
endpoint has no V1 equivalent), that the Supabase gateway passed it
through (JWT off), and that the function verified Apple's signature
chain and answered 200.

**Note on the UI:** this app's dialog has no Version 1 / Version 2
selector — Apple only offers that choice to apps already running V1. A
clean app record gets a single field and it is V2. There was also no
visible "Request a Test Notification" button; the API call above is the
reliable way to do it, and is repeatable
(`scratchpad/apple-test-notification.js`).

**Production URL is NOT verifiable yet.** Apple's production API rejects
an unreleased bundle id with 401, so the same test cannot be run against
it until the app ships. Set the field to the same URL and confirm it
visually; it starts working when the app goes live.



StepBattle → App Information → **App Store Server Notifications**.

Set the **Version 2** URL — not the legacy V1 field — in **both** boxes:

```
https://egdmatrypvewrzkislmo.supabase.co/functions/v1/apple_notifications
```

Production URL *and* Sandbox URL. They are separate fields and TestFlight
uses the sandbox one.

Historical note — the original plan was to press a **Request a Test
Notification** button here and read the Supabase log. No such button was
present in the UI; the API call above replaces it. The log line to look
for, if checking that way, is:

```
apple_notifications:test_received
```

If it does not appear, JWT verification is still on. This is the cheapest
possible check of the whole pipeline — do it before any real money moves.

## 8. Sandbox tester · 5 min · ~~after 3~~ **ready now**

Users and Access → Sandbox → Testers → add one. Use an email address that
is **not** an existing Apple ID.

On the test iPhone: Settings → App Store → Sandbox Account, sign in
there. Do not sign into the main Apple ID with it.

## 9. ~~Then hand back to me~~ — **BUILD 50 ON TESTFLIGHT** ✅

Uploaded 2026-12-09. Delivery UUID `1181e696-9b0e-44cc-8e37-3f237787d3fc`,
79 MB. `--validate-app` passed with no errors before upload.

Version `1.1.7+50`. Build 49 was already consumed — builds 40–49 all
exist on App Store Connect, verified via the API before building rather
than discovered by a rejected upload.

**Two keychain traps cost a failed archive** — recorded in the
`ios-build-keychain` memory. Short version: each SSH command is its own
session, so unlock + `xcodebuild` must be ONE invocation, and
`set-keychain-settings` refuses to run on a locked keychain.

### Sandbox testing — FIRST BUY OF EACH KIND WORKS ✅

**2026-12-10, on build 50 via TestFlight: an XP purchase and a
subscription purchase both completed.** First real end-to-end proof of
the whole chain — StoreKit → `apple_iap_verify` → Supabase — on a
device, with a sandbox account, against Apple's live servers.

This is the payoff for the `PROD_FALLTHROUGH` fix in
`apple_iap_verify` (see section 6). Production answers 401 for a bundle
id that has never shipped, and the old code only fell through to
Sandbox on 404 — so it would have thrown on **every** sandbox purchase.
Nothing would have been credited. The fix was made on reasoning and a
measured probe; this is the first time it has been exercised by a real
transaction.

**The credit path is confirmed too, not just the purchase sheet:** XP
was credited to the balance and the Pro badge appeared in the app. So
`apple_iap_verify` ran, authenticated to Apple, read the transaction,
and wrote to Supabase — `creditXp` and the subscription tier write both
work. A completed StoreKit sheet alone would have proven none of that.

What this does NOT yet confirm — still to do:

- the **other** XP packs and subscription SKUs; only one of each was
  bought. Which ones is not recorded — worth noting next time.
- that the amounts are exact: XP credited matches the pack's advertised
  amount, and `xp_purchases` stores Apple's real charged price rather
  than a hardcoded one. "Badge appeared" does not price-check anything.
- tier **expiry** landing correctly on `profiles`, and a row appearing
  in `subscription_orders`
- restore purchases
- cancel → confirm `apple_notifications` logs the event
- refund → confirm entitlement is revoked
- a renewal notification (sandbox renews fast: 1 month ≈ 5 minutes)

Use **Clear Purchase History** on the sandbox tester between consumable
re-tests, or repeat buys behave oddly.

Watch `apple_iap_verify` logs for `appleIap:products_missing` — it will
list the three XP ids not created yet (`xp.2500`, `xp.5000`,
`xp.10000`). Accurate, not a bug.



Once 1, 3, 5, 6, 7 and 8 are done I can build iOS, push to TestFlight,
and run step 8 of the build plan — each of the ten products, plus
restore, cancel, refund, and the renewal notification.

---

## Separate track, not blocking

- **Google Play India alternative billing.** Razorpay on Android still
  needs the user-choice-billing declaration and the 11–26% service-fee
  reporting. Unrelated to Apple, still outstanding.
- **App Privacy.** Adding purchases may require declaring a "Purchases"
  data type on the app's privacy page.
- **Privacy policy** on stepbattle.fit may need an IAP clause.
