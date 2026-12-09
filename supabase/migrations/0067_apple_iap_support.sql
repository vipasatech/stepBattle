-- Migration 0067 — Apple In-App Purchase support.
--
-- Prepares `xp_purchases` and `subscription_orders` to record Apple
-- StoreKit transactions alongside the existing Razorpay (live) and
-- Stripe (dormant) rows.
--
-- WRITTEN AGAINST PRODUCTION, NOT THE REPO. Both tables have drifted:
-- `subscription_orders` has no CREATE TABLE in migrations at all, its
-- `tier` column is an untracked enum type, and `xp_purchases` gained
-- provider/stripe/currency/amount_minor columns outside version
-- control. The shapes below were read from information_schema on
-- 2026-11-24. A catch-up migration recording the drift is still owed.
--
-- Every statement is additive or a constraint relaxation. Nothing
-- existing changes type, nothing is dropped, and no row is rewritten,
-- because live Razorpay money flows through both tables.
--
-- NOTE ON NULL + UNIQUE: Postgres treats NULLs as distinct in a unique
-- index, so dropping NOT NULL on `razorpay_order_id` does NOT require
-- rebuilding the existing unconditional unique indexes — any number of
-- Apple rows can carry NULL there without colliding. Left as-is
-- deliberately; rebuilding them would lock the tables for no gain.

begin;

-- ---------------------------------------------------------------------------
-- 1. xp_purchases — consumable XP packs
-- ---------------------------------------------------------------------------

-- 'apple' joins the provider vocabulary. Dropped and recreated rather
-- than altered because Postgres has no ALTER CONSTRAINT for CHECK.
alter table public.xp_purchases
  drop constraint if exists xp_purchases_provider_check;
alter table public.xp_purchases
  add constraint xp_purchases_provider_check
  check (provider in ('razorpay', 'stripe', 'apple'));

-- An Apple purchase has no Razorpay order. Still NOT NULL in prod,
-- which is why no non-Razorpay row can be inserted today -- including
-- Stripe's, which would have failed the moment those keys went live.
alter table public.xp_purchases
  alter column razorpay_order_id drop not null;

-- Apple bills in the buyer's local currency; `currency` +
-- `amount_minor` already carry that correctly. `amount_inr` is
-- meaningless for a US or EU buyer, so it stops being mandatory.
-- Its CHECK (amount_inr > 0) still holds for Razorpay rows and
-- passes trivially on NULL.
alter table public.xp_purchases
  alter column amount_inr drop not null;

-- Apple's transaction identity.
--   transaction_id           — unique per purchase; the replay guard.
--   original_transaction_id  — stable across restores of the same buy.
alter table public.xp_purchases
  add column if not exists apple_transaction_id text;
alter table public.xp_purchases
  add column if not exists apple_original_transaction_id text;

-- The idempotency guarantee. StoreKit can re-deliver a transaction
-- (app reinstall, restore, interrupted finish), and without this a
-- replay would credit XP twice. Partial so the existing Razorpay and
-- Stripe rows, which have NULL here, are unaffected.
create unique index if not exists xp_purchases_apple_txn_uniq
  on public.xp_purchases (apple_transaction_id)
  where apple_transaction_id is not null;

-- ---------------------------------------------------------------------------
-- 2. subscription_orders — Pro / Family passes
-- ---------------------------------------------------------------------------

-- This table had no provider concept at all.
alter table public.subscription_orders
  add column if not exists provider text not null default 'razorpay';
alter table public.subscription_orders
  drop constraint if exists subscription_orders_provider_check;
alter table public.subscription_orders
  add constraint subscription_orders_provider_check
  check (provider in ('razorpay', 'apple'));

alter table public.subscription_orders
  alter column razorpay_order_id drop not null;

-- `amount_paise` is INR-specific in both name and intent. Mirror
-- xp_purchases' currency-neutral pair rather than overloading it.
alter table public.subscription_orders
  add column if not exists amount_minor integer;
alter table public.subscription_orders
  alter column amount_paise drop not null;

alter table public.subscription_orders
  add column if not exists apple_transaction_id text;
alter table public.subscription_orders
  add column if not exists apple_original_transaction_id text;

-- Per-transaction expiry and renewal state.
--
-- Razorpay "subscriptions" here are really one-off orders: the verify
-- function computes an expiry from the billing period and stamps
-- profiles. Apple's renew themselves, and each renewal arrives as its
-- own transaction over App Store Server Notifications with its own
-- expiry. Recording both per row is what lets the notification handler
-- reconcile `profiles.subscription_expires_at` without guessing.
alter table public.subscription_orders
  add column if not exists expires_at timestamptz;
alter table public.subscription_orders
  add column if not exists auto_renew boolean;

create unique index if not exists subscription_orders_apple_txn_uniq
  on public.subscription_orders (apple_transaction_id)
  where apple_transaction_id is not null;

-- Renewals share an original_transaction_id with the first purchase.
-- This is the lookup the notification handler uses to find the
-- subscription a RENEWAL / DID_CHANGE_RENEWAL_STATUS / REFUND event
-- belongs to, so it must be indexed but NOT unique.
create index if not exists subscription_orders_apple_original_idx
  on public.subscription_orders (apple_original_transaction_id)
  where apple_original_transaction_id is not null;

commit;
