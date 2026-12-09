// apple_iap_verify — credits an Apple In-App Purchase after StoreKit
// reports it on-device. Sibling to razorpay_verify (XP top-up) and
// subscription_verify (Pro/Max grant); this one function handles BOTH,
// because Apple gives us a single transaction identifier and we only
// learn which kind of purchase it was after asking Apple.
//
// HTTP:        POST /functions/v1/apple_iap_verify
// Auth:        Supabase JWT (the user's session).
// Input:       {
//                user_id:        uuid,
//                transaction_id: string,  // PurchaseDetails.purchaseID
//                product_id?:    string,  // advisory only, cross-checked
//              }
// Output:      XP           → { credited: bool, new_balance?: int }
//              Subscription → { granted: bool, tier?: string, expires_at?: string }
//
// ---------------------------------------------------------------------------
// WHY THIS DOESN'T LOOK LIKE ITS RAZORPAY SIBLINGS
// ---------------------------------------------------------------------------
// Razorpay is a two-step dance: `*_create_order` inserts a reservation
// row server-side, the user pays, then `*_verify` FINDS that row and
// flips its status. Idempotency comes from the status transition.
//
// Apple has no such step. The purchase happens entirely on-device
// between the app and StoreKit; our server first hears about it after
// the money has already moved. So this function INSERTS the row rather
// than finding one, and idempotency comes from the partial unique
// indexes on `apple_transaction_id` that migration 0067 added. A
// replayed transaction hits a 23505 and returns the original outcome
// instead of crediting twice.
//
// ---------------------------------------------------------------------------
// WHY WE NEVER PARSE A RECEIPT
// ---------------------------------------------------------------------------
// The client sends only an identifier. It cannot send us a payload that
// we treat as true. We hand that identifier to Apple's App Store Server
// API over TLS, authenticated with a JWT signed by our In-App Purchase
// key, and Apple hands back the authoritative transaction. Price,
// product, expiry, refund state and bundle id all come from that
// response — never from the request body.
//
// This also means we never touch the deprecated /verifyReceipt endpoint,
// and we don't need StoreKit 2. The app is pinned to Flutter 3.27.1,
// which caps in_app_purchase_storekit at 0.4.4 (StoreKit 1 only, no JWS
// in serverVerificationData). StoreKit 1 still yields a real transaction
// identifier, which is all this design needs.
//
// On signature verification: the signedTransactionInfo JWS is decoded,
// not cryptographically chain-verified. It arrived over an authenticated
// TLS call to Apple's own API in direct response to our signed request,
// so the transport already establishes provenance — a forged JWS would
// have to come from Apple. Verifying the x5c chain against Apple's root
// CAs is a worthwhile belt-and-braces upgrade, and it stops being
// optional the day we accept a JWS from an untrusted source (e.g.
// straight from the client under StoreKit 2). Flagged rather than
// silently omitted.
//
// ---------------------------------------------------------------------------
// FLOW
// ---------------------------------------------------------------------------
//   1. Validate payload; confirm the caller's auth uid matches user_id.
//   2. Mint an ES256 JWT for the App Store Server API.
//   3. GET /inApps/v1/transactions/{id} against Production; on 401/403/404
//      retry Sandbox (TestFlight and Xcode builds transact there).
//   4. Decode signedTransactionInfo. Reject on bundle mismatch, unknown
//      product, or a present revocationDate (refunded / charged back).
//   5. Branch on our own catalogue, not on Apple's `type` string:
//      • XP pack      → insert xp_purchases, then credit_user_xp.
//      • Subscription → insert subscription_orders, then grant on profiles.
//
// SECRETS (Supabase → Edge Functions → Secrets):
//   APPLE_IAP_KEY_ID      Key ID of the In-App Purchase key (.p8).
//   APPLE_IAP_ISSUER_ID   Issuer ID shown on the In-App Purchase keys
//                         page. NOTE: this is NOT the issuer id from the
//                         App Store Connect API keys page — using that
//                         one yields a 401 that reads like a bad key.
//   APPLE_IAP_PRIVATE_KEY Full PEM contents of the .p8, BEGIN/END lines
//                         included. Literal "\n" sequences are tolerated.
//   APPLE_BUNDLE_ID       Optional; defaults to com.vipasa.stepbattle.

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.45.0';

// Inlined rather than imported from ../_shared/cors.ts, matching the
// other payment functions — the Supabase Dashboard editor can't resolve
// sibling-folder imports when deploying a single file.
const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers':
    'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const BUNDLE_ID = Deno.env.get('APPLE_BUNDLE_ID') ?? 'com.vipasa.stepbattle';

const PROD_API = 'https://api.storekit.itunes.apple.com';
const SANDBOX_API = 'https://api.storekit-sandbox.itunes.apple.com';

// Production statuses that mean "ask Sandbox instead", not "give up".
//   404 - documented answer for a sandbox transaction hitting Production.
//   401/403 - what Production returns while the app has never shipped:
//   Apple does not know the bundle id in that environment, so a perfectly
//   good key reads as unauthorised. Measured 2026-12-09 for
//   com.vipasa.stepbattle: Sandbox 400 (bad txn id), Production 401.
const PROD_FALLTHROUGH = new Set([401, 403, 404]);

// ---------------------------------------------------------------------------
// Product catalogue — the server-side source of truth.
//
// Mirrors lib/config/pricing.dart (XP tiers) and the PLANS constant in
// subscription_create_order (subscription prices). The XP grant is read
// from HERE, never from Apple's response and never from the client, so a
// mis-priced App Store Connect product can overcharge or undercharge a
// user but can never grant the wrong amount of XP.
// ---------------------------------------------------------------------------
const XP_PRODUCTS: Record<string, number> = {
  'com.vipasa.stepbattle.xp.100': 100,
  'com.vipasa.stepbattle.xp.500': 500,
  'com.vipasa.stepbattle.xp.1000': 1000,
  'com.vipasa.stepbattle.xp.2500': 2500,
  'com.vipasa.stepbattle.xp.5000': 5000,
  'com.vipasa.stepbattle.xp.10000': 10000,
};

// `max` is the user-facing name; the subscription_tier enum stores
// 'family' for it. subscription_create_order does the same mapping at
// line ~183 — keep the two in step.
type DbTier = 'pro' | 'family';
type Period = 'monthly' | 'yearly';

const SUB_PRODUCTS: Record<string, { tier: DbTier; period: Period }> = {
  'com.vipasa.stepbattle.sub.pro.monthly': { tier: 'pro', period: 'monthly' },
  'com.vipasa.stepbattle.sub.pro.yearly': { tier: 'pro', period: 'yearly' },
  'com.vipasa.stepbattle.sub.max.monthly': { tier: 'family', period: 'monthly' },
  'com.vipasa.stepbattle.sub.max.yearly': { tier: 'family', period: 'yearly' },
};

// Ordering for the "don't downgrade an existing subscriber" guard below.
// Keys are subscription_tier enum members as they exist in the database.
const TIER_RANK: Record<string, number> = {
  free: 0,
  basic: 1,
  pro: 2,
  family: 3,
  max: 3,
};

/** Apple's JWSTransactionDecodedPayload, trimmed to what we consume. */
interface AppleTransaction {
  transactionId: string;
  originalTransactionId: string;
  bundleId: string;
  productId: string;
  type: string;
  purchaseDate?: number;
  expiresDate?: number;
  revocationDate?: number;
  revocationReason?: number;
  environment?: string;
  /** Milliunits of `currency` — 149000 means ₹149.00. Absent on old rows. */
  price?: number;
  currency?: string;
  /** StoreKit 2 only; absent for every StoreKit 1 purchase we make today. */
  appAccountToken?: string;
  /**
   * Units bought in one transaction. Apple caps it at 10. StoreKit 1's
   * PurchaseParam has no quantity field, so this is absent on everything
   * we sell today and `?? 1` keeps the arithmetic unchanged.
   */
  quantity?: number;
}

interface VerifyBody {
  user_id?: string;
  transaction_id?: string;
  product_id?: string;
}

// The supabase-js client is imported from esm.sh without its type
// surface, so the admin handle stays loosely typed rather than dragging
// a `import type` on a CDN URL into a function the Dashboard has to
// deploy as a single file.
// deno-lint-ignore no-explicit-any
type Db = any;

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }

  try {
    const keyId = Deno.env.get('APPLE_IAP_KEY_ID');
    const issuerId = Deno.env.get('APPLE_IAP_ISSUER_ID');
    const privateKeyPem = Deno.env.get('APPLE_IAP_PRIVATE_KEY');
    if (!keyId || !issuerId || !privateKeyPem) {
      console.error('apple_iap_verify:missing_secrets');
      return json({ error: 'apple iap not configured' }, 500);
    }

    const body = (await req.json()) as VerifyBody;
    const { user_id, transaction_id, product_id } = body;
    if (!user_id || !transaction_id) {
      return json({ error: 'Invalid payload' }, 400);
    }

    // Confirm the caller owns the user_id they're claiming to credit.
    const authHeader = req.headers.get('Authorization') ?? '';
    const supabaseAnon = createClient(
      Deno.env.get('SUPABASE_URL')!,
      Deno.env.get('SUPABASE_ANON_KEY')!,
      { global: { headers: { Authorization: authHeader } } },
    );
    const { data: userData, error: userErr } = await supabaseAnon.auth.getUser();
    if (userErr || !userData.user) {
      return json({ error: 'Not authenticated' }, 401);
    }
    if (userData.user.id !== user_id) {
      return json({ error: 'user_id mismatch' }, 403);
    }

    // ---- Ask Apple what this transaction actually is. -------------------
    let txn: AppleTransaction;
    try {
      txn = await fetchTransaction(
        transaction_id,
        keyId,
        issuerId,
        privateKeyPem,
      );
    } catch (e) {
      console.warn('apple_iap_verify:lookup_failed', {
        transaction_id,
        user_id,
        detail: String(e),
      });
      return json({ error: 'apple_lookup_failed', detail: String(e) }, 400);
    }

    // ---- Validate it against our own expectations. ----------------------
    if (txn.bundleId !== BUNDLE_ID) {
      console.warn('apple_iap_verify:bundle_mismatch', {
        got: txn.bundleId,
        want: BUNDLE_ID,
      });
      return json({ error: 'bundle_mismatch' }, 400);
    }
    if (txn.revocationDate) {
      // Refunded or charged back before we ever got here. Never credit.
      console.warn('apple_iap_verify:revoked', {
        transaction_id,
        reason: txn.revocationReason,
      });
      return json({ error: 'transaction_revoked' }, 409);
    }
    if (product_id && product_id !== txn.productId) {
      // Advisory field disagreed with Apple. Apple wins, but this is
      // worth a log line because it means the client is confused.
      console.warn('apple_iap_verify:product_id_advisory_mismatch', {
        client: product_id,
        apple: txn.productId,
      });
    }
    // StoreKit 2 binds a purchase to an account via appAccountToken.
    // StoreKit 1 (what 0.4.4 gives us) never populates it, so this check
    // is opportunistic: enforce it when present, don't require it. It
    // starts doing real work for free the day we move to StoreKit 2.
    if (
      txn.appAccountToken &&
      txn.appAccountToken.toLowerCase() !== user_id.toLowerCase()
    ) {
      console.warn('apple_iap_verify:account_token_mismatch', {
        transaction_id,
        user_id,
      });
      return json({ error: 'account_token_mismatch' }, 403);
    }

    const supabaseAdmin = createClient(
      Deno.env.get('SUPABASE_URL')!,
      Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
    );

    const xpPerUnit = XP_PRODUCTS[txn.productId];
    const subPlan = SUB_PRODUCTS[txn.productId];

    if (xpPerUnit !== undefined) {
      // Apple allows up to 10 units in one consumable transaction. Nothing
      // we sell today can produce quantity > 1, so `?? 1` is a no-op on
      // every live path; the guard exists so a future promoted IAP or
      // offer code cannot charge for N packs and credit one.
      const qty = Math.max(1, Math.trunc(txn.quantity ?? 1));
      if (qty > 1) {
        // Unverified against a real multi-unit transaction: Apple does not
        // document whether `price` is per-unit or the total. If this ever
        // fires, reconcile xp_purchases.amount_minor against the real
        // charge before trusting the recorded amount.
        console.warn('apple_iap_verify:quantity_gt_1', {
          productId: txn.productId,
          quantity: qty,
          transactionId: txn.transactionId,
        });
      }
      return await creditXp(supabaseAdmin, user_id, txn, xpPerUnit * qty);
    }
    if (subPlan !== undefined) {
      return await grantSubscription(supabaseAdmin, user_id, txn, subPlan);
    }

    console.error('apple_iap_verify:unknown_product', {
      productId: txn.productId,
    });
    return json({ error: 'unknown_product', product_id: txn.productId }, 400);
  } catch (e) {
    console.error('apple_iap_verify:unhandled', e);
    return json({ error: 'unhandled', detail: String(e) }, 500);
  }
});

// ---------------------------------------------------------------------------
// XP consumable
// ---------------------------------------------------------------------------
//
// Ordering deliberately mirrors razorpay_verify: stamp the row 'captured'
// FIRST, credit second, roll the status back to 'created' if the credit
// fails. The alternative (insert 'created' → credit → flip to 'captured')
// loses money the other way: if the final flip fails after a successful
// credit, a retry double-credits. Under-crediting is recoverable by hand;
// double-crediting is not.
async function creditXp(
  db: Db,
  userId: string,
  txn: AppleTransaction,
  xpAmount: number,
): Promise<Response> {
  const { minor, inr } = money(txn);

  const { data: inserted, error: insErr } = await db
    .from('xp_purchases')
    .insert({
      user_id: userId,
      provider: 'apple',
      apple_transaction_id: txn.transactionId,
      apple_original_transaction_id: txn.originalTransactionId,
      xp_credited: xpAmount,
      currency: txn.currency ?? 'USD',
      amount_minor: minor,
      // Whole rupees, matching razorpay_create_order's semantics
      // (`amount: amount_inr * 100`). NULL for every other currency,
      // which migration 0067 made legal.
      amount_inr: inr,
      status: 'captured',
      captured_at: new Date().toISOString(),
    })
    .select('id')
    .maybeSingle();

  if (insErr) {
    if (insErr.code === '23505') {
      // Replay. The partial unique index on apple_transaction_id caught
      // it. Report the original outcome rather than crediting again.
      const { data: existing } = await db
        .from('xp_purchases')
        .select('status')
        .eq('apple_transaction_id', txn.transactionId)
        .maybeSingle();
      if (existing?.status === 'captured') {
        return json({ credited: true, idempotent: true });
      }
      // 'created' means a previous attempt stamped the row, failed to
      // credit, and rolled back. Fall through and retry the credit.
      if (existing?.status !== 'created') {
        return json({ error: `purchase status is ${existing?.status}` }, 409);
      }
    } else {
      console.error('apple_iap_verify:xp_insert_failed', insErr);
      return json({ error: 'db_insert_failed' }, 500);
    }
  }

  const { data: newBalance, error: creditErr } = await db.rpc('credit_user_xp', {
    p_user_id: userId,
    p_delta: xpAmount,
    // Reuses the existing reason. A new string would silently fail the
    // xp_ledger.reason CHECK until a migration widened it.
    p_reason: 'purchase',
    p_context: {
      provider: 'apple',
      apple_transaction_id: txn.transactionId,
      product_id: txn.productId,
      environment: txn.environment ?? 'Production',
    },
  });

  if (creditErr) {
    // Roll back so a retry re-attempts. We keep the Apple identifiers —
    // they are the proof of payment and must survive a re-credit.
    await db
      .from('xp_purchases')
      .update({ status: 'created' })
      .eq('apple_transaction_id', txn.transactionId);
    console.error('apple_iap_verify:credit_failed', creditErr);
    return json({ credited: false, error: 'credit_failed' }, 500);
  }

  // Covers the retry branch above, where the row already existed as
  // 'created' and the insert never ran.
  if (!inserted) {
    await db
      .from('xp_purchases')
      .update({ status: 'captured', captured_at: new Date().toISOString() })
      .eq('apple_transaction_id', txn.transactionId)
      .eq('status', 'created');
  }

  return json({ credited: true, new_balance: newBalance });
}

// ---------------------------------------------------------------------------
// Auto-renewable subscription
// ---------------------------------------------------------------------------
async function grantSubscription(
  db: Db,
  userId: string,
  txn: AppleTransaction,
  plan: { tier: DbTier; period: Period },
): Promise<Response> {
  if (!txn.expiresDate) {
    console.error('apple_iap_verify:sub_without_expiry', {
      productId: txn.productId,
    });
    return json({ error: 'subscription_missing_expiry' }, 400);
  }
  const appleExpires = new Date(txn.expiresDate);
  const { minor, paise } = moneyPaise(txn);

  const { error: insErr } = await db.from('subscription_orders').insert({
    user_id: userId,
    provider: 'apple',
    apple_transaction_id: txn.transactionId,
    apple_original_transaction_id: txn.originalTransactionId,
    tier: plan.tier,
    billing_period: plan.period,
    currency: txn.currency ?? 'USD',
    amount_minor: minor,
    amount_paise: paise,
    expires_at: appleExpires.toISOString(),
    // Apple doesn't report renewal intent on the transaction itself —
    // that lives in the renewal info, which arrives over App Store Server
    // Notifications. A fresh purchase is auto-renewing by definition;
    // apple_notifications corrects this on DID_CHANGE_RENEWAL_STATUS.
    auto_renew: true,
    status: 'success',
    completed_at: new Date().toISOString(),
  });

  // 23505 means this exact transaction was already recorded — a restore,
  // a reinstall, or a double-fire. We deliberately do NOT return early:
  // the whole point of Restore Purchases is to re-apply the grant to a
  // profile that may have been reset or expired since. Re-applying is
  // safe because the profile write below is absolute, not additive.
  const isReplay = insErr?.code === '23505';
  if (insErr && !isReplay) {
    console.error('apple_iap_verify:sub_insert_failed', insErr);
    return json({ error: 'db_insert_failed' }, 500);
  }

  // ---- Don't downgrade an existing subscriber. ------------------------
  // A user may already hold a Razorpay/web subscription. Apple has
  // already taken their money by the time we get here, so refusing the
  // grant is not an option — but neither is clobbering a longer or higher
  // entitlement with a shorter or lower one. Take the better of the two
  // on each axis. The client-side gate that stops the double purchase
  // happening at all belongs in the app (step 7), not here.
  const { data: profile } = await db
    .from('profiles')
    .select('subscription_tier, subscription_expires_at')
    .eq('id', userId)
    .maybeSingle();

  const currentTier = profile?.subscription_tier ?? 'free';
  const currentExpiry = profile?.subscription_expires_at
    ? new Date(profile.subscription_expires_at)
    : null;
  const currentStillValid = currentExpiry !== null && currentExpiry > new Date();

  const keepTier =
    currentStillValid && (TIER_RANK[currentTier] ?? 0) > TIER_RANK[plan.tier];
  const finalTier = keepTier ? currentTier : plan.tier;
  const keepExpiry = currentStillValid && currentExpiry! > appleExpires;
  const finalExpiry = keepExpiry ? currentExpiry! : appleExpires;

  if (keepTier || keepExpiry) {
    console.warn('apple_iap_verify:overlapping_subscription', {
      user_id: userId,
      existing_tier: currentTier,
      existing_expiry: currentExpiry?.toISOString(),
      apple_tier: plan.tier,
      apple_expiry: appleExpires.toISOString(),
    });
  }

  const { error: profileErr } = await db
    .from('profiles')
    .update({
      subscription_tier: finalTier,
      subscription_expires_at: finalExpiry.toISOString(),
      subscription_billing_period: plan.period,
    })
    .eq('id', userId);

  if (profileErr) {
    // Unlike the Razorpay path we do NOT roll the order row back. Apple
    // keeps re-delivering this transaction until the app finishes it, and
    // App Store Server Notifications carry it independently, so the grant
    // has two more chances to land. Rolling back would instead make the
    // 23505 replay branch above look like a fresh purchase.
    console.error('apple_iap_verify:profile_update_failed', profileErr);
    return json({ granted: false, error: 'profile_update_failed' }, 500);
  }

  return json({
    granted: true,
    idempotent: isReplay,
    tier: finalTier,
    expires_at: finalExpiry.toISOString(),
  });
}

// ---------------------------------------------------------------------------
// App Store Server API
// ---------------------------------------------------------------------------

/**
 * Looks a transaction up with Apple. Tries Production first and falls back
 * to Sandbox on any PROD_FALLTHROUGH status. Apple's own guidance is to
 * probe in exactly this order rather than branch on a build flag —
 * TestFlight builds are production binaries that transact in sandbox.
 *
 * Falling through on 401 matters before the app ships: Production rejects
 * an unreleased bundle id outright, so treating 401 as fatal would fail
 * every sandbox purchase with an error that reads like a bad key. A key
 * that really is bad still surfaces, because Sandbox then returns 401 too
 * and the both-hosts branch below says so explicitly.
 */
async function fetchTransaction(
  transactionId: string,
  keyId: string,
  issuerId: string,
  privateKeyPem: string,
): Promise<AppleTransaction> {
  const token = await mintAppleJwt(keyId, issuerId, privateKeyPem);
  let prodStatus: number | null = null;

  for (const host of [PROD_API, SANDBOX_API]) {
    const res = await fetch(
      `${host}/inApps/v1/transactions/${encodeURIComponent(transactionId)}`,
      { headers: { Authorization: `Bearer ${token}` } },
    );

    if (res.ok) {
      const payload = (await res.json()) as { signedTransactionInfo?: string };
      if (!payload.signedTransactionInfo) {
        throw new Error('apple response missing signedTransactionInfo');
      }
      return decodeJwsPayload<AppleTransaction>(payload.signedTransactionInfo);
    }

    if (host === PROD_API && PROD_FALLTHROUGH.has(res.status)) {
      prodStatus = res.status;
      continue; // Not in Production — try Sandbox.
    }

    const text = await res.text();
    if (res.status === 401 && prodStatus === 401) {
      throw new Error(
        'apple 401 from BOTH hosts — the key triple is wrong, not the ' +
          'transaction. Check APPLE_IAP_ISSUER_ID is the id from the ' +
          'In-App Purchase keys page, not the App Store Connect API page.',
      );
    }
    throw new Error(`apple ${res.status} from ${host}: ${text.slice(0, 300)}`);
  }

  throw new Error('transaction not found in production or sandbox');
}

/**
 * Mints the ES256 JWT the App Store Server API expects.
 *
 * Apple caps the lifetime at one hour; we use ten minutes because the
 * token is minted per request and a short window limits the blast radius
 * if one is ever captured in a log.
 */
async function mintAppleJwt(
  keyId: string,
  issuerId: string,
  privateKeyPem: string,
): Promise<string> {
  const now = Math.floor(Date.now() / 1000);
  const header = { alg: 'ES256', kid: keyId, typ: 'JWT' };
  const payload = {
    iss: issuerId,
    iat: now,
    exp: now + 600,
    aud: 'appstoreconnect-v1',
    bid: BUNDLE_ID,
  };

  const signingInput = `${b64urlEncode(JSON.stringify(header))}.${
    b64urlEncode(JSON.stringify(payload))
  }`;

  const key = await importP8(privateKeyPem);
  const sig = await crypto.subtle.sign(
    { name: 'ECDSA', hash: 'SHA-256' },
    key,
    new TextEncoder().encode(signingInput),
  );

  // WebCrypto already emits the raw r||s pair that JWS ES256 wants, so
  // there is no DER unwrapping to do here.
  return `${signingInput}.${b64urlFromBytes(new Uint8Array(sig))}`;
}

/** Imports a PKCS#8 PEM (.p8) EC P-256 private key for signing. */
async function importP8(pem: string): Promise<CryptoKey> {
  // Supabase secrets round-trip multi-line values inconsistently; a
  // literal backslash-n is the usual casualty. Normalise both forms.
  const normalised = pem.includes('\\n') ? pem.replace(/\\n/g, '\n') : pem;
  const b64 = normalised
    .replace(/-----BEGIN PRIVATE KEY-----/, '')
    .replace(/-----END PRIVATE KEY-----/, '')
    .replace(/\s+/g, '');
  if (!b64) {
    throw new Error('APPLE_IAP_PRIVATE_KEY is empty after stripping PEM armour');
  }

  const der = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
  return await crypto.subtle.importKey(
    'pkcs8',
    der,
    { name: 'ECDSA', namedCurve: 'P-256' },
    false,
    ['sign'],
  );
}

/** Decodes a JWS payload segment. See the provenance note in the header. */
function decodeJwsPayload<T>(jws: string): T {
  const parts = jws.split('.');
  if (parts.length !== 3) throw new Error('malformed JWS from apple');
  const text = new TextDecoder().decode(b64urlToBytes(parts[1]));
  return JSON.parse(text) as T;
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/**
 * Apple reports `price` in MILLIUNITS of `currency` — ₹149.00 arrives as
 * 149000, not 14900. Dividing by ten gives the minor unit (paise, cents)
 * our schema stores. Absent on transactions predating the field, so every
 * caller has to tolerate null.
 */
function money(
  txn: AppleTransaction,
): { minor: number | null; inr: number | null } {
  const minor = txn.price != null ? Math.round(txn.price / 10) : null;
  const rupees = minor != null && (txn.currency ?? '').toUpperCase() === 'INR'
    ? Math.round(minor / 100)
    : null;
  // xp_purchases carries CHECK (amount_inr > 0). A zero-price
  // transaction — an introductory offer, a promo code, a sandbox
  // freebie — would fail that CHECK and turn a legitimate purchase into
  // a 500. NULL is now legal there, so prefer it over zero.
  const inr = rupees != null && rupees > 0 ? rupees : null;
  return { minor, inr };
}

function moneyPaise(
  txn: AppleTransaction,
): { minor: number | null; paise: number | null } {
  const minor = txn.price != null ? Math.round(txn.price / 10) : null;
  const inrPaise = (txn.currency ?? '').toUpperCase() === 'INR' ? minor : null;
  // subscription_orders carries CHECK (amount_paise > 0), the same trap
  // as amount_inr on xp_purchases. An introductory offer or free trial
  // arrives priced at zero and would fail the CHECK, turning a
  // successful Apple charge into a 500. NULL is legal here since 0067.
  const paise = inrPaise != null && inrPaise > 0 ? inrPaise : null;
  return { minor, paise };
}

function b64urlEncode(s: string): string {
  return b64urlFromBytes(new TextEncoder().encode(s));
}

function b64urlFromBytes(bytes: Uint8Array): string {
  let bin = '';
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function b64urlToBytes(s: string): Uint8Array {
  const b64 = s.replace(/-/g, '+').replace(/_/g, '/');
  const padded = b64 + '='.repeat((4 - (b64.length % 4)) % 4);
  return Uint8Array.from(atob(padded), (c) => c.charCodeAt(0));
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  });
}
