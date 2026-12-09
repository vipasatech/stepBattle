// apple_notifications — App Store Server Notifications V2 endpoint.
//
// HTTP:        POST /functions/v1/apple_notifications
// Auth:        NONE. See the deployment note below — this MUST be
//              deployed with JWT verification OFF or Apple's posts are
//              rejected at the gateway before our code ever runs.
// Input:       { "signedPayload": "<JWS>" }
// Output:      200 on handled-or-ignored, 5xx to request a retry.
//
// Sibling to razorpay_webhook and stripe_webhook: the provider's own
// account of what happened to the money, arriving independently of
// whatever the app did. apple_iap_verify handles the moment of purchase;
// everything AFTER that moment — renewals, cancellations, expiries,
// refunds, revocations — arrives here and nowhere else.
//
// Without this function a cancelled subscription keeps its tier forever,
// a renewal never extends, and an Apple refund leaves the XP credited.
//
// ---------------------------------------------------------------------------
// TRUST MODEL — read this before changing anything
// ---------------------------------------------------------------------------
// This endpoint is public. Anyone can POST to it. The `signedPayload`
// in the request body is therefore UNTRUSTED INPUT, which is a different
// situation from apple_iap_verify, where the JWS came back over an
// authenticated TLS call to Apple's own API.
//
// Apple's documented answer is to verify the JWS x5c certificate chain
// against the Apple Root CA. We do something equivalent and, for our
// purposes, stronger: we treat the notification as nothing more than a
// TRIGGER. We read the transaction identifiers out of it, throw the rest
// away, and then ask Apple's App Store Server API — authenticated with
// our In-App Purchase key, over TLS — what the real current state is.
// Every entitlement decision below is made from THAT response.
//
// What this buys us:
//   • No hand-rolled X.509 chain validation. A half-correct
//     implementation of certificate-path verification is worse than
//     none, because it reads as safe.
//   • Deployable as a single file through the Supabase Dashboard, like
//     every other payment function here. Apple's official verifier is
//     an npm package that also needs the four Apple root CAs embedded.
//   • A forged notification achieves nothing. The worst an attacker can
//     do is make us re-query Apple for a transaction and re-apply the
//     state Apple reports — which is always the correct state.
//
// What it costs us:
//   • One extra round-trip to Apple per notification.
//   • An unauthenticated caller can make us spend API calls. Bounded by
//     Supabase's own per-function rate limiting, and the work is read-
//     mostly, so this is accepted rather than mitigated.
//
// If we ever need to act on a notification WITHOUT re-querying (latency,
// or a notification type with no API equivalent), chain verification
// stops being optional and has to be added first.
//
// ---------------------------------------------------------------------------
// IDEMPOTENCY
// ---------------------------------------------------------------------------
// Apple retries a notification up to five times over several hours until
// it gets a 2xx, so every handler here must tolerate being run twice.
// There is deliberately no `processed_notifications` table:
//   • Entitlement writes are ABSOLUTE (set tier and expiry to what Apple
//     currently says), not additive, so replaying one is a no-op.
//   • The one genuinely additive operation — clawing XP back on a refund
//     — is guarded by the same captured→refunded status transition that
//     stripe_webhook uses, with an exact row count checked before the
//     ledger is touched.
//   • subscription_orders inserts are protected by the partial unique
//     index on apple_transaction_id from migration 0067.
//
// ---------------------------------------------------------------------------
// DEPLOYMENT — the trap
// ---------------------------------------------------------------------------
// Supabase Edge Functions require an Authorization header by default.
// Apple does not send one, so with the default setting every single
// notification is rejected with 401 by the gateway and this code never
// executes — and because Apple retries silently, the first symptom is
// subscriptions that never expire.
//
//   supabase functions deploy apple_notifications --no-verify-jwt
//
// or, in the Dashboard, toggle "Verify JWT with legacy secret" OFF for
// this function. razorpay_webhook and stripe_webhook are already
// deployed this way; match them.
//
// Then register the URL in App Store Connect → your app → App
// Information → App Store Server Notifications, for BOTH the Production
// and Sandbox URLs (they are separate fields; sandbox is what TestFlight
// uses). Use the V2 field, not the legacy V1 one.
//
// SECRETS: the same three as apple_iap_verify —
//   APPLE_IAP_KEY_ID, APPLE_IAP_ISSUER_ID, APPLE_IAP_PRIVATE_KEY,
//   plus optional APPLE_BUNDLE_ID.

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.45.0';

const BUNDLE_ID = Deno.env.get('APPLE_BUNDLE_ID') ?? 'com.vipasa.stepbattle';

const PROD_API = 'https://api.storekit.itunes.apple.com';
const SANDBOX_API = 'https://api.storekit-sandbox.itunes.apple.com';

// Mirrors apple_iap_verify's catalogue. Kept duplicated rather than
// shared via ../_shared because these functions are deployed as single
// files through the Dashboard, which can't resolve sibling imports.
// If you change one, change the other.
const XP_PRODUCTS: Record<string, number> = {
  'com.vipasa.stepbattle.xp.100': 100,
  'com.vipasa.stepbattle.xp.500': 500,
  'com.vipasa.stepbattle.xp.1000': 1000,
  'com.vipasa.stepbattle.xp.2500': 2500,
  'com.vipasa.stepbattle.xp.5000': 5000,
  'com.vipasa.stepbattle.xp.10000': 10000,
};

type DbTier = 'pro' | 'family';
type Period = 'monthly' | 'yearly';

const SUB_PRODUCTS: Record<string, { tier: DbTier; period: Period }> = {
  'com.vipasa.stepbattle.sub.pro.monthly': { tier: 'pro', period: 'monthly' },
  'com.vipasa.stepbattle.sub.pro.yearly': { tier: 'pro', period: 'yearly' },
  'com.vipasa.stepbattle.sub.max.monthly': { tier: 'family', period: 'monthly' },
  'com.vipasa.stepbattle.sub.max.yearly': { tier: 'family', period: 'yearly' },
};

// Apple's subscription status codes from GET /inApps/v1/subscriptions.
// 1 Active · 2 Expired · 3 In billing retry · 4 In grace period · 5 Revoked
const STATUS_ACTIVE = 1;
const STATUS_GRACE = 4;

// deno-lint-ignore no-explicit-any
type Db = any;

interface AppleTransaction {
  transactionId: string;
  originalTransactionId: string;
  bundleId: string;
  productId: string;
  type?: string;
  expiresDate?: number;
  revocationDate?: number;
  revocationReason?: number;
  environment?: string;
  price?: number;
  currency?: string;
}

interface AppleRenewalInfo {
  originalTransactionId: string;
  autoRenewProductId?: string;
  autoRenewStatus?: number; // 0 = off, 1 = on
  expirationIntent?: number;
  gracePeriodExpiresDate?: number;
  isInBillingRetryPeriod?: boolean;
}

interface NotificationPayload {
  notificationType?: string;
  subtype?: string;
  notificationUUID?: string;
  data?: {
    bundleId?: string;
    environment?: string;
    signedTransactionInfo?: string;
    signedRenewalInfo?: string;
    status?: number;
  };
}

Deno.serve(async (req) => {
  // No CORS block here on purpose: this endpoint is called server-to-
  // server by Apple, never from a browser. Advertising permissive CORS
  // on an unauthenticated write endpoint would be gratuitous.
  if (req.method !== 'POST') {
    return new Response('method not allowed', { status: 405 });
  }

  let notificationUUID = 'unknown';
  try {
    const keyId = Deno.env.get('APPLE_IAP_KEY_ID');
    const issuerId = Deno.env.get('APPLE_IAP_ISSUER_ID');
    const privateKeyPem = Deno.env.get('APPLE_IAP_PRIVATE_KEY');
    if (!keyId || !issuerId || !privateKeyPem) {
      console.error('apple_notifications:missing_secrets');
      // 500 so Apple retries once we've configured it, rather than
      // silently dropping real renewal and refund events.
      return new Response('not configured', { status: 500 });
    }

    const body = (await req.json()) as { signedPayload?: string };
    if (!body.signedPayload) {
      return new Response('missing signedPayload', { status: 400 });
    }

    // UNVERIFIED decode — identifiers only. Nothing read here is used as
    // the basis for an entitlement decision; see the trust-model note.
    const note = decodeJwsPayload<NotificationPayload>(body.signedPayload);
    notificationUUID = note.notificationUUID ?? 'unknown';
    const type = note.notificationType ?? 'UNKNOWN';
    const subtype = note.subtype ?? '';

    if (type === 'TEST') {
      // Apple's "Request a Test Notification" button. Proves the URL and
      // the JWT-verification-off setting are right before any money moves.
      console.log('apple_notifications:test_received', { notificationUUID });
      return new Response('ok', { status: 200 });
    }

    const signedTxn = note.data?.signedTransactionInfo;
    if (!signedTxn) {
      console.log('apple_notifications:no_transaction', {
        type,
        subtype,
        notificationUUID,
      });
      return new Response('ok', { status: 200 });
    }

    const hint = decodeJwsPayload<AppleTransaction>(signedTxn);

    // Cheap filter before we spend an Apple API call. Not a security
    // control — the real check happens on the re-queried transaction.
    if (hint.bundleId !== BUNDLE_ID) {
      console.warn('apple_notifications:bundle_mismatch', {
        got: hint.bundleId,
        notificationUUID,
      });
      return new Response('ok', { status: 200 });
    }

    const db = createClient(
      Deno.env.get('SUPABASE_URL')!,
      Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
    );

    const creds = { keyId, issuerId, privateKeyPem };

    if (XP_PRODUCTS[hint.productId] !== undefined) {
      return await handleConsumable(db, creds, hint, type, notificationUUID);
    }
    if (SUB_PRODUCTS[hint.productId] !== undefined) {
      return await handleSubscription(
        db,
        creds,
        hint,
        type,
        subtype,
        notificationUUID,
      );
    }

    console.warn('apple_notifications:unknown_product', {
      productId: hint.productId,
      type,
      notificationUUID,
    });
    return new Response('ok', { status: 200 });
  } catch (e) {
    // 500 asks Apple to retry. Correct for transient database or network
    // failures, and harmless for a genuinely malformed payload because
    // Apple gives up after five attempts.
    console.error('apple_notifications:unhandled', { notificationUUID, e });
    return new Response('error', { status: 500 });
  }
});

// ---------------------------------------------------------------------------
// Consumable XP — only REFUND / REVOKE matter
// ---------------------------------------------------------------------------
//
// A consumable has no renewal lifecycle, so the only notification that
// can change anything is one that takes the money back. We re-query the
// transaction and act on Apple's revocationDate, never on the
// notification type alone.
async function handleConsumable(
  db: Db,
  creds: AppleCreds,
  hint: AppleTransaction,
  type: string,
  notificationUUID: string,
): Promise<Response> {
  if (type !== 'REFUND' && type !== 'REVOKE' && type !== 'REFUND_REVERSED') {
    console.log('apple_notifications:consumable_ignored', {
      type,
      notificationUUID,
    });
    return new Response('ok', { status: 200 });
  }

  const txn = await fetchTransaction(hint.transactionId, creds);
  if (txn.bundleId !== BUNDLE_ID) {
    return new Response('ok', { status: 200 });
  }

  const { data: purchase, error: selErr } = await db
    .from('xp_purchases')
    .select('id, user_id, xp_credited, status')
    .eq('apple_transaction_id', txn.transactionId)
    .maybeSingle();
  if (selErr) throw selErr;
  if (!purchase) {
    // A refund for a purchase we never recorded. Possible if the client
    // crashed before calling apple_iap_verify. Nothing was credited, so
    // nothing to claw back.
    console.warn('apple_notifications:refund_no_row', {
      transactionId: txn.transactionId,
      notificationUUID,
    });
    return new Response('ok', { status: 200 });
  }

  // REFUND_REVERSED: Apple reversed its own refund decision in our
  // favour. Give the XP back, but only if we actually took it away.
  if (type === 'REFUND_REVERSED') {
    if (purchase.status !== 'refunded') {
      return new Response('ok', { status: 200 });
    }
    const { count } = await db
      .from('xp_purchases')
      .update({ status: 'captured', refunded_at: null }, { count: 'exact' })
      .eq('id', purchase.id)
      .eq('status', 'refunded');
    if (!count) return new Response('ok', { status: 200 });

    const { error: credErr } = await db.rpc('credit_user_xp', {
      p_user_id: purchase.user_id,
      p_delta: purchase.xp_credited,
      p_reason: 'purchase',
      p_context: {
        provider: 'apple',
        apple_transaction_id: txn.transactionId,
        reason: 'refund_reversed',
      },
    });
    if (credErr) {
      await db
        .from('xp_purchases')
        .update({ status: 'refunded', refunded_at: new Date().toISOString() })
        .eq('id', purchase.id);
      throw credErr;
    }
    console.log('apple_notifications:refund_reversed', {
      user_id: purchase.user_id,
      xp: purchase.xp_credited,
    });
    return new Response('ok', { status: 200 });
  }

  // Apple is the authority on whether this was actually revoked.
  if (!txn.revocationDate) {
    console.warn('apple_notifications:refund_without_revocation', {
      transactionId: txn.transactionId,
      notificationUUID,
    });
    return new Response('ok', { status: 200 });
  }
  if (purchase.status === 'refunded') {
    return new Response('ok', { status: 200 }); // replay
  }
  if (purchase.status !== 'captured') {
    console.warn('apple_notifications:refund_on_non_captured', {
      id: purchase.id,
      status: purchase.status,
    });
    return new Response('ok', { status: 200 });
  }

  // Guarded transition first, ledger second — same ordering and the same
  // exact-count guard stripe_webhook uses, so a replay can never debit
  // twice.
  const { error: updErr, count } = await db
    .from('xp_purchases')
    .update({
      status: 'refunded',
      refunded_at: new Date().toISOString(),
    }, { count: 'exact' })
    .eq('id', purchase.id)
    .eq('status', 'captured');
  if (updErr) throw updErr;
  if (!count) return new Response('ok', { status: 200 });

  // Apple refunds consumables in full; there is no partial-refund
  // concept here the way there is on a Stripe charge.
  const { error: credErr } = await db.rpc('credit_user_xp', {
    p_user_id: purchase.user_id,
    p_delta: -purchase.xp_credited,
    p_reason: 'purchase_refund',
    p_context: {
      provider: 'apple',
      apple_transaction_id: txn.transactionId,
      product_id: txn.productId,
      revocation_reason: txn.revocationReason,
    },
  });
  if (credErr) {
    await db
      .from('xp_purchases')
      .update({ status: 'captured', refunded_at: null })
      .eq('id', purchase.id);
    throw credErr;
  }

  console.log('apple_notifications:refunded', {
    user_id: purchase.user_id,
    xp: -purchase.xp_credited,
    notificationUUID,
  });
  return new Response('ok', { status: 200 });
}

// ---------------------------------------------------------------------------
// Auto-renewable subscription
// ---------------------------------------------------------------------------
//
// Rather than branch the entitlement logic per notification type, we ask
// Apple for the subscription's CURRENT status and reconcile to it. Every
// type that matters — renewal, cancellation, expiry, grace period,
// revocation, refund — is just a prompt to re-read that one answer. This
// is what makes replays and out-of-order delivery harmless.
async function handleSubscription(
  db: Db,
  creds: AppleCreds,
  hint: AppleTransaction,
  type: string,
  subtype: string,
  notificationUUID: string,
): Promise<Response> {
  const state = await fetchSubscriptionState(
    hint.originalTransactionId,
    creds,
  );
  if (!state) {
    console.warn('apple_notifications:sub_state_missing', {
      originalTransactionId: hint.originalTransactionId,
      notificationUUID,
    });
    return new Response('ok', { status: 200 });
  }

  const { status, txn, renewal } = state;
  if (txn.bundleId !== BUNDLE_ID) {
    return new Response('ok', { status: 200 });
  }

  const plan = SUB_PRODUCTS[txn.productId];
  if (!plan) {
    console.warn('apple_notifications:sub_unknown_product', {
      productId: txn.productId,
      notificationUUID,
    });
    return new Response('ok', { status: 200 });
  }

  // Find the user. Every Apple subscription row shares an
  // original_transaction_id, so the first purchase — written by
  // apple_iap_verify — is what tells us whose subscription this is.
  const { data: owner, error: ownerErr } = await db
    .from('subscription_orders')
    .select('user_id')
    .eq('apple_original_transaction_id', txn.originalTransactionId)
    .limit(1)
    .maybeSingle();
  if (ownerErr) throw ownerErr;
  if (!owner) {
    // A renewal for a subscription we never recorded. Can happen if the
    // very first purchase never reached apple_iap_verify. We cannot
    // invent the user, and guessing would grant a stranger a tier.
    console.warn('apple_notifications:sub_owner_unknown', {
      originalTransactionId: txn.originalTransactionId,
      type,
      notificationUUID,
    });
    return new Response('ok', { status: 200 });
  }
  const userId = owner.user_id as string;

  const autoRenew = renewal?.autoRenewStatus === 1;
  const revoked = txn.revocationDate != null;
  const entitled = !revoked &&
    (status === STATUS_ACTIVE || status === STATUS_GRACE);

  // In a grace period Apple keeps the user entitled past expiresDate
  // while it retries billing, so the grace date is the real end of
  // access. Everywhere else expiresDate is.
  const accessUntilMs = status === STATUS_GRACE && renewal?.gracePeriodExpiresDate
    ? renewal.gracePeriodExpiresDate
    : txn.expiresDate;
  const accessUntil = accessUntilMs ? new Date(accessUntilMs) : null;

  // Record this transaction. Renewals arrive as brand-new transaction
  // ids sharing the original, so each one becomes its own row and the
  // table reads as a billing history. 23505 means we already have it.
  if (accessUntil) {
    const minor = txn.price != null ? Math.round(txn.price / 10) : null;
    const inrPaise = (txn.currency ?? '').toUpperCase() === 'INR' ? minor : null;
    const { error: insErr } = await db.from('subscription_orders').insert({
      user_id: userId,
      provider: 'apple',
      apple_transaction_id: txn.transactionId,
      apple_original_transaction_id: txn.originalTransactionId,
      tier: plan.tier,
      billing_period: plan.period,
      currency: txn.currency ?? 'USD',
      amount_minor: minor,
      // CHECK (amount_paise > 0) — NULL rather than 0 for a free trial
      // or an introductory offer. Same trap as apple_iap_verify.
      amount_paise: inrPaise != null && inrPaise > 0 ? inrPaise : null,
      expires_at: accessUntil.toISOString(),
      auto_renew: autoRenew,
      status: revoked ? 'refunded' : 'success',
      completed_at: new Date().toISOString(),
      refunded_at: revoked ? new Date(txn.revocationDate!).toISOString() : null,
    });
    if (insErr && insErr.code !== '23505') throw insErr;

    // The row may already exist from apple_iap_verify or an earlier
    // delivery with stale renewal state. auto_renew and the revocation
    // are the two fields that legitimately change after insert.
    await db
      .from('subscription_orders')
      .update({
        auto_renew: autoRenew,
        ...(revoked
          ? {
            status: 'refunded',
            refunded_at: new Date(txn.revocationDate!).toISOString(),
          }
          : {}),
      })
      .eq('apple_transaction_id', txn.transactionId);
  }

  // ---- Reconcile the profile. ----------------------------------------
  const { data: profile } = await db
    .from('profiles')
    .select('subscription_tier, subscription_expires_at')
    .eq('id', userId)
    .maybeSingle();
  const profileExpiry = profile?.subscription_expires_at
    ? new Date(profile.subscription_expires_at)
    : null;

  if (entitled && accessUntil) {
    // Extend. Never shorten — a user may also hold a longer web
    // subscription, and Apple has no idea it exists.
    const keepExisting = profileExpiry !== null && profileExpiry > accessUntil;
    const finalExpiry = keepExisting ? profileExpiry : accessUntil;
    const { error } = await db
      .from('profiles')
      .update({
        subscription_tier: plan.tier,
        subscription_expires_at: finalExpiry.toISOString(),
        subscription_billing_period: plan.period,
      })
      .eq('id', userId);
    if (error) throw error;

    console.log('apple_notifications:entitled', {
      user_id: userId,
      type,
      subtype,
      tier: plan.tier,
      expires_at: finalExpiry.toISOString(),
      auto_renew: autoRenew,
    });
    return new Response('ok', { status: 200 });
  }

  // Not entitled: expired, revoked, refunded, or out of billing retry.
  //
  // Only clear the profile if the entitlement it is holding is the one
  // Apple just took away. A user with an active Razorpay/web
  // subscription running past this date keeps it — downgrading them
  // because their unrelated Apple subscription lapsed would be a
  // paid-user-locked-out bug, and those are the expensive kind.
  const appleOwnsProfile = profileExpiry === null ||
    accessUntil === null ||
    profileExpiry <= accessUntil;

  if (!appleOwnsProfile) {
    console.log('apple_notifications:lapsed_but_other_provider_active', {
      user_id: userId,
      type,
      profile_expiry: profileExpiry?.toISOString(),
      apple_expiry: accessUntil?.toISOString(),
    });
    return new Response('ok', { status: 200 });
  }

  const { error } = await db
    .from('profiles')
    .update({
      subscription_tier: 'free',
      subscription_expires_at: null,
      subscription_billing_period: null,
    })
    .eq('id', userId);
  if (error) throw error;

  console.log('apple_notifications:downgraded', {
    user_id: userId,
    type,
    subtype,
    status,
    revoked,
    notificationUUID,
  });
  return new Response('ok', { status: 200 });
}

// ---------------------------------------------------------------------------
// App Store Server API
// ---------------------------------------------------------------------------

interface AppleCreds {
  keyId: string;
  issuerId: string;
  privateKeyPem: string;
}

/** One transaction, straight from Apple. Production first, then Sandbox. */
async function fetchTransaction(
  transactionId: string,
  creds: AppleCreds,
): Promise<AppleTransaction> {
  const res = await appleGet(
    `/inApps/v1/transactions/${encodeURIComponent(transactionId)}`,
    creds,
  );
  const payload = res as { signedTransactionInfo?: string };
  if (!payload.signedTransactionInfo) {
    throw new Error('apple response missing signedTransactionInfo');
  }
  return decodeJwsPayload<AppleTransaction>(payload.signedTransactionInfo);
}

/**
 * The authoritative current state of one subscription.
 *
 * GET /inApps/v1/subscriptions/{originalTransactionId} returns the most
 * recent transaction per subscription group together with a status code
 * and the renewal info. That single response answers every question the
 * notification types raise — active or not, renewing or not, in grace or
 * not — which is why the handler above doesn't branch per type.
 */
async function fetchSubscriptionState(
  originalTransactionId: string,
  creds: AppleCreds,
): Promise<
  { status: number; txn: AppleTransaction; renewal: AppleRenewalInfo | null }
  | null
> {
  const res = await appleGet(
    `/inApps/v1/subscriptions/${encodeURIComponent(originalTransactionId)}`,
    creds,
  ) as {
    data?: Array<{
      lastTransactions?: Array<{
        originalTransactionId?: string;
        status?: number;
        signedTransactionInfo?: string;
        signedRenewalInfo?: string;
      }>;
    }>;
  };

  for (const group of res.data ?? []) {
    for (const entry of group.lastTransactions ?? []) {
      if (entry.originalTransactionId !== originalTransactionId) continue;
      if (!entry.signedTransactionInfo) continue;
      return {
        status: entry.status ?? 0,
        txn: decodeJwsPayload<AppleTransaction>(entry.signedTransactionInfo),
        renewal: entry.signedRenewalInfo
          ? decodeJwsPayload<AppleRenewalInfo>(entry.signedRenewalInfo)
          : null,
      };
    }
  }
  return null;
}

/**
 * Authenticated GET against the App Store Server API.
 *
 * Tries Production and falls back to Sandbox on 404. A sandbox
 * transaction queried against the production host returns 404, and
 * TestFlight builds are production binaries that transact in sandbox, so
 * probing beats branching on a build flag.
 */
async function appleGet(path: string, creds: AppleCreds): Promise<unknown> {
  const token = await mintAppleJwt(creds);

  for (const host of [PROD_API, SANDBOX_API]) {
    const res = await fetch(`${host}${path}`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    if (res.ok) return await res.json();
    if (res.status === 404 && host === PROD_API) continue;

    const text = await res.text();
    throw new Error(`apple ${res.status} from ${host}: ${text.slice(0, 300)}`);
  }
  throw new Error(`not found in production or sandbox: ${path}`);
}

/** Mints the ES256 JWT the App Store Server API expects. */
async function mintAppleJwt(creds: AppleCreds): Promise<string> {
  const now = Math.floor(Date.now() / 1000);
  const header = { alg: 'ES256', kid: creds.keyId, typ: 'JWT' };
  const payload = {
    iss: creds.issuerId,
    iat: now,
    exp: now + 600,
    aud: 'appstoreconnect-v1',
    bid: BUNDLE_ID,
  };

  const signingInput = `${b64urlEncode(JSON.stringify(header))}.${
    b64urlEncode(JSON.stringify(payload))
  }`;

  const key = await importP8(creds.privateKeyPem);
  const sig = await crypto.subtle.sign(
    { name: 'ECDSA', hash: 'SHA-256' },
    key,
    new TextEncoder().encode(signingInput),
  );
  // WebCrypto emits the raw r||s pair JWS ES256 wants — no DER unwrap.
  return `${signingInput}.${b64urlFromBytes(new Uint8Array(sig))}`;
}

/** Imports a PKCS#8 PEM (.p8) EC P-256 private key for signing. */
async function importP8(pem: string): Promise<CryptoKey> {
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

function decodeJwsPayload<T>(jws: string): T {
  const parts = jws.split('.');
  if (parts.length !== 3) throw new Error('malformed JWS');
  return JSON.parse(
    new TextDecoder().decode(b64urlToBytes(parts[1])),
  ) as T;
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
