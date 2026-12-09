import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

import '../config/colors.dart';
import '../config/purchases.dart';
import '../models/subscription_model.dart';
import '../providers/auth_provider.dart';
import '../providers/payment_provider_provider.dart';
import '../providers/subscription_provider.dart';
import '../providers/user_provider.dart';
import '../services/apple_iap_service.dart';
import '../services/razorpay_service.dart';

/// Full subscription-plans sheet. Opens when the user taps a
/// disabled Create/Join button, the "Remaining X entries" usage
/// pill on Battles, or any explicit "Upgrade" affordance.
///
/// Shows three plan cards (Free / Pro / Family) side-by-side with
/// prices, feature bullets, and an "Upgrade" button that opens the
/// hosted Razorpay checkout in the OS browser. The mobile app never
/// touches Razorpay directly — it hands off with the current user's
/// uid so the webhook can attribute the payment.
///
/// Monthly / Yearly toggle changes the price on the plan cards AND
/// the query param sent to the checkout URL.
Future<void> showUpgradeCtaSheet(
  BuildContext context, {
  /// Pre-highlight this tier (typically comes from
  /// [LimitDecision.upgradeTo] — the tier the user would need to
  /// unblock whatever they just tried).
  SubscriptionTier? focusTier,
  /// Contextual upsell headline shown above the plan cards, replacing
  /// the generic "Upgrade your plan" header. Pass this when the sheet
  /// is opened as a Pro-gate for a specific feature (e.g. direct 1-on-1
  /// battle invites), so the user immediately sees WHY they're here.
  /// [contextDescription] is the short second line under it.
  String? contextTitle,
  String? contextDescription,
}) {
  // iOS ships with no purchase path (see [Purchases]). The branch lives
  // HERE rather than at the call sites deliberately: this function has
  // around ten callers spread across battles, discover, the usage pill,
  // the home banner, public profiles, the profile subscription section
  // and both battle-setup sheets. Gating each one would mean ten chances
  // to miss one, and a single missed Razorpay checkout is a guideline
  // 3.1.1 rejection. Branching at the single entry point means every
  // caller stays byte-identical and none of them can leak.
  if (!Purchases.enabled) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      useRootNavigator: true,
      builder: (_) => _FreePlanLimitSheet(
        title: contextTitle,
        description: contextDescription,
      ),
    );
  }
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    useRootNavigator: true,
    builder: (_) => _UpgradeCtaSheet(
      focusTier: focusTier,
      contextTitle: contextTitle,
      contextDescription: contextDescription,
    ),
  );
}

/// Neutral, purchase-free counterpart to [_UpgradeCtaSheet], shown
/// wherever [Purchases.enabled] is false.
///
/// Deliberately says nothing about price, plans, or where a plan could
/// be bought. The blocking callers — the battle-limit gates in
/// battles_screen, discover_battles and both setup sheets — still need
/// to tell the user WHY they were stopped, otherwise the button simply
/// appears broken. This does that and stops there: no plan cards, no
/// pricing, no checkout, and no hint that a purchase exists elsewhere
/// (see [Purchases] for why that last part is not optional).
class _FreePlanLimitSheet extends StatelessWidget {
  final String? title;
  final String? description;

  const _FreePlanLimitSheet({this.title, this.description});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      top: false,
      child: Container(
        decoration: const BoxDecoration(
          color: Color(0xFF14141A),
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        ),
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.25),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 18),
            Text(
              // Callers that pass a contextTitle already phrase this
              // better than a generic header can — they know which
              // limit was hit.
              title ?? "You've hit your free limit",
              style: theme.textTheme.titleMedium?.copyWith(
                color: Colors.white,
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              description ??
                  'This is as far as the free plan goes right now. Your '
                      'battle limits reset at the start of each month.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: Colors.white.withValues(alpha: 0.7),
                height: 1.55,
              ),
            ),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: () => Navigator.of(context).pop(),
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.primary,
                  padding: const EdgeInsets.symmetric(vertical: 13),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                child: const Text('Got it'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _UpgradeCtaSheet extends ConsumerStatefulWidget {
  final SubscriptionTier? focusTier;
  final String? contextTitle;
  final String? contextDescription;
  const _UpgradeCtaSheet({
    this.focusTier,
    this.contextTitle,
    this.contextDescription,
  });

  @override
  ConsumerState<_UpgradeCtaSheet> createState() => _UpgradeCtaSheetState();
}

class _UpgradeCtaSheetState extends ConsumerState<_UpgradeCtaSheet> {
  bool _yearly = true; // default to yearly — bigger effective saving

  /// True while the native Razorpay SDK checkout is on-screen. Blocks
  /// double-tap on the plan buttons + swaps the CTA label to a loader.
  bool _busy = false;

  /// Primary flow (2026-08-30 revision): open the native Razorpay
  /// SDK checkout via [RazorpayService.startSubscription]. Mirrors
  /// the Buy-XP flow which has always worked reliably. The native
  /// SDK has SMS-reader permission on Android → OTP auto-fills, so
  /// the "OTP never arrived at the web checkout" issue users hit
  /// on the previous web-hop is bypassed entirely.
  /// Warns before starting an App Store subscription for someone who
  /// already has an active plan. Returns true to proceed.
  ///
  /// Says nothing about where an existing subscription was bought and
  /// points nowhere — naming or linking an external purchase path is
  /// what guideline 3.1.1(a) forbids. Stating the user's own account
  /// status is not steering.
  Future<bool> _confirmIfAlreadySubscribed() async {
    final sub = ref.read(subscriptionProvider);
    final expiry = sub.expiresAt;
    final active = sub.tier != SubscriptionTier.basic &&
        expiry != null &&
        expiry.isAfter(DateTime.now());
    if (!active) return true;

    final until = DateFormat('d MMM yyyy').format(expiry);
    final proceed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('You already have a plan'),
        content: Text(
          'Your current plan runs until $until. Continuing starts a new '
          'App Store subscription, billed separately from any plan you '
          'already have.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    return proceed ?? false;
  }

  Future<void> _startNativeCheckout(SubscriptionTier tier) async {
    final uid = ref.read(authStateProvider).valueOrNull?.id;
    if (uid == null || uid.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Please sign in to subscribe.')),
        );
      }
      return;
    }
    final profile = ref.read(userProfileProvider).valueOrNull;
    setState(() => _busy = true);
    bool granted = false;
    try {
      final period = _yearly ? 'yearly' : 'monthly';
      // Exhaustive switch for the same reason as buy_xp_sheet: a rail
      // without a case is a compile error rather than a Razorpay
      // checkout shipped inside an iOS binary.
      switch (ref.read(paymentProviderProvider)) {
        case PaymentProvider.razorpay:
        case PaymentProvider.stripe:
          // Subscriptions have only ever gone through Razorpay —
          // `subscription_orders.provider` accepts 'razorpay' and
          // 'apple' and nothing else. Stripe shares this arm because
          // the Stripe rail sells XP only; there is no Stripe
          // subscription path to route to.
          granted = await ref.read(razorpayServiceProvider).startSubscription(
                tier: tier.wire,
                period: period,
                userId: uid,
                userEmail: profile?.email,
                userName: profile?.friendlyName,
              );

        case PaymentProvider.apple:
          // Double-subscribe guard.
          //
          // `apple_iap_verify` refuses to downgrade someone who already
          // holds a longer or higher entitlement, but by the time it
          // runs Apple has taken the money and only Apple can give it
          // back. The only place a double charge can actually be
          // prevented is here, before StoreKit opens.
          //
          // A confirmation rather than a block, deliberately: an Apple
          // subscriber upgrading Pro → Max is also "already
          // subscribed", and blocking them would refuse a legitimate
          // upgrade that Apple itself prorates correctly. Asking costs
          // one tap and cannot produce a wrong outcome.
          if (!await _confirmIfAlreadySubscribed()) {
            if (mounted) setState(() => _busy = false);
            return;
          }
          final outcome =
              await ref.read(appleIapServiceProvider).buySubscription(
                    tier: tier.wire,
                    period: period,
                  );
          granted = outcome.isSuccess;
          // Cancel stays silent, matching the Razorpay arm where a
          // cancel returns false without an exception and leaves the
          // sheet open. Anything else gets its message surfaced.
          if (!granted &&
              outcome.result != IapResult.cancelled &&
              outcome.message != null &&
              mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(outcome.message!),
                duration: const Duration(seconds: 5),
              ),
            );
          }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e.toString().replaceFirst('Exception: ', '')),
            duration: const Duration(seconds: 5),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!mounted) return;
    if (granted) {
      // Nudge the subscription provider to re-read the profile so the
      // whole app sees the new tier immediately (usage-counter pills,
      // gated buttons, etc.). The provider re-listens as usual on
      // subsequent frames — this just fires the refresh eagerly.
      ref.invalidate(subscriptionProvider);
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Welcome to ${tier.displayName}. 🎉'),
          duration: const Duration(seconds: 3),
        ),
      );
    }
    // On cancel (granted=false without exception) we leave the sheet
    // open so the user can try again or pick a different tier.
  }

  /// Fallback flow — preserved for users on devices where the native
  /// SDK misbehaves (rare, but non-zero). Opens the same
  /// `stepbattle.fit/upgrade` page the old primary flow used. The
  /// webhook backstop grants the tier once payment settles.
  Future<void> _launchWebCheckout() async {
    final uid = ref.read(authStateProvider).valueOrNull?.id;
    if (uid == null || uid.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Please sign in to subscribe.')),
        );
      }
      return;
    }
    // Default the browser hop to Pro if the user hasn't focused a
    // specific tier — matches what the plan-card CTA would have used.
    final tier = widget.focusTier ?? SubscriptionTier.pro;
    final url = Uri.parse(
      '$kSubscriptionUpgradeUrlBase'
      '?uid=$uid'
      '&plan=${tier.wire}'
      '&period=${_yearly ? 'yearly' : 'monthly'}',
    );
    try {
      final ok =
          await launchUrl(url, mode: LaunchMode.externalApplication);
      if (!ok && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not open checkout.')),
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not open checkout.')),
        );
      }
    }
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final sub = ref.watch(subscriptionProvider);
    return DraggableScrollableSheet(
      initialChildSize: 0.85,
      minChildSize: 0.5,
      maxChildSize: 0.95,
      expand: false,
      builder: (context, scrollController) {
        // Theme-aware sheet background — dark in dark mode, near-
        // white in light mode. All child colors also read from the
        // colorScheme so the sheet adapts across the whole tree.
        final scheme = theme.colorScheme;
        return Container(
          decoration: BoxDecoration(
            color: scheme.surface,
            borderRadius: const BorderRadius.vertical(
              top: Radius.circular(24),
            ),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: ListView(
            controller: scrollController,
            // Dynamic bottom padding = fixed breathing room + system
            // nav bar inset. On gesture-nav devices the inset is
            // ~0-24 dp; on 3-button-nav devices it's ~48 dp. Fixed 32
            // dp alone was clipping the last row (browser-fallback
            // text link) under the 3-button nav bar. 2026-08-31.
            padding: EdgeInsets.only(
              top: 12,
              bottom: 32 + MediaQuery.viewPaddingOf(context).bottom,
            ),
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 20),
                  decoration: BoxDecoration(
                    color: scheme.onSurface.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              if (widget.contextTitle != null) ...[
                // Contextual header — sheet was opened as a Pro-gate
                // for a specific feature. Show what they're unlocking
                // instead of the generic "Upgrade your plan" copy.
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer.withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: scheme.primary.withValues(alpha: 0.25),
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.lock_outline,
                          color: scheme.primary, size: 22),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              widget.contextTitle!,
                              style:
                                  theme.textTheme.titleMedium?.copyWith(
                                color: scheme.onSurface,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            if ((widget.contextDescription ?? '')
                                .isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                widget.contextDescription!,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  height: 1.4,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ] else ...[
                Text(
                  'Upgrade your plan',
                  style: theme.textTheme.headlineSmall?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  sub.tier == SubscriptionTier.basic
                      ? 'You\'re on Free. Unlock more battles + rewards.'
                      : 'You\'re on ${sub.tier.displayName}. Switch anytime.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 20),
              _BillingToggle(
                yearly: _yearly,
                onChanged: (v) => setState(() => _yearly = v),
              ),
              const SizedBox(height: 20),
              _PlanCard(
                tier: SubscriptionTier.basic,
                currentTier: sub.tier,
                focused: widget.focusTier == SubscriptionTier.basic,
                yearly: _yearly,
                onUpgrade: null, // Free has no upgrade action
              ),
              const SizedBox(height: 12),
              _PlanCard(
                tier: SubscriptionTier.pro,
                currentTier: sub.tier,
                focused: widget.focusTier == SubscriptionTier.pro,
                yearly: _yearly,
                busy: _busy,
                onUpgrade: _busy
                    ? null
                    : () => _startNativeCheckout(SubscriptionTier.pro),
              ),
              const SizedBox(height: 12),
              _PlanCard(
                tier: SubscriptionTier.max,
                currentTier: sub.tier,
                focused: widget.focusTier == SubscriptionTier.max,
                yearly: _yearly,
                busy: _busy,
                onUpgrade: _busy
                    ? null
                    : () => _startNativeCheckout(SubscriptionTier.max),
              ),
              // "Manage Family" — only for owners. Members don't have
              // management privileges (only the owner does).
              if (sub.isFamilyOwner) ...[
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: () {
                      Navigator.of(context).pop();
                      context.push('/family');
                    },
                    icon: const Icon(Icons.family_restroom),
                    label: const Text('Manage Family'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.tertiary,
                      side: BorderSide(
                          color: AppColors.tertiary
                              .withValues(alpha: 0.5)),
                      padding:
                          const EdgeInsets.symmetric(vertical: 14),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 24),
              Text(
                Purchases.appleRail
                    ? 'Billed to your Apple account. Manage or cancel '
                        'any time in Settings.'
                    : 'Payments are processed by Razorpay right here in '
                        'the app. Card OTPs auto-fill from SMS.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),

              // ---- Web-checkout fallback — ANDROID ONLY. ----
              //
              // Opens stepbattle.fit/upgrade in the browser, preserved
              // for the rare device where the native Razorpay SDK
              // misbehaves.
              //
              // It must NEVER render on iOS. Pointing an iOS user at an
              // external purchase page is anti-steering under App Store
              // guideline 3.1.1(a), which is only permitted with an
              // External Purchase Link entitlement — available in a
              // handful of storefronts, none of them India, which is
              // where our users are. A single visible link here is a
              // rejection.
              //
              // This was invisible on iOS for free until 2026-11-24,
              // because the whole sheet was swapped for
              // _FreePlanLimitSheet whenever purchases were disabled.
              // Enabling Apple IAP removed that cover, so the gate is
              // now explicit and has to stay.
              if (!Purchases.appleRail) ...[
                const SizedBox(height: 8),
                Center(
                  child: TextButton(
                    onPressed: _busy ? null : _launchWebCheckout,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      foregroundColor: AppColors.primary,
                    ),
                    child: Text(
                      'Prefer the browser? Pay on our website ↗',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: AppColors.primary,
                        fontWeight: FontWeight.w700,
                        decoration: TextDecoration.underline,
                        decorationColor: AppColors.primary,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _BillingToggle extends StatelessWidget {
  final bool yearly;
  final ValueChanged<bool> onChanged;
  const _BillingToggle({required this.yearly, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: scheme.onSurface.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Expanded(child: _TogglePill(
            selected: !yearly,
            onTap: () => onChanged(false),
            label: 'Monthly',
          )),
          Expanded(child: _TogglePill(
            selected: yearly,
            onTap: () => onChanged(true),
            label: 'Yearly',
            badge: 'Save 16%',
          )),
        ],
      ),
    );
  }
}

class _TogglePill extends StatelessWidget {
  final bool selected;
  final VoidCallback onTap;
  final String label;
  final String? badge;
  const _TogglePill({
    required this.selected,
    required this.onTap,
    required this.label,
    this.badge,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: BoxDecoration(
          color: selected ? AppColors.primary : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: TextStyle(
                // Selected pill has a purple bg → white text reads
                // correctly in both light & dark modes.
                // Unselected sits on the sheet bg → theme-aware muted
                // color adapts.
                color: selected
                    ? Colors.white
                    : scheme.onSurface.withValues(alpha: 0.7),
                fontFamily: 'Manrope',
                fontSize: 13,
                fontWeight: FontWeight.w800,
              ),
            ),
            if (badge != null) ...[
              const SizedBox(width: 6),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: selected
                      ? Colors.white.withValues(alpha: 0.2)
                      : AppColors.tertiary.withValues(alpha: 0.25),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  badge!,
                  style: TextStyle(
                    color: selected ? Colors.white : AppColors.tertiary,
                    fontFamily: 'Manrope',
                    fontSize: 9,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 0.4,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _PlanCard extends StatelessWidget {
  final SubscriptionTier tier;
  final SubscriptionTier currentTier;
  final bool focused;
  final bool yearly;
  final VoidCallback? onUpgrade;
  final bool busy;

  const _PlanCard({
    required this.tier,
    required this.currentTier,
    required this.focused,
    required this.yearly,
    this.onUpgrade,
    this.busy = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final limits = SubscriptionLimits.forTier(tier);
    final pricing = SubscriptionPricing.forTier(tier);
    final isCurrent = currentTier == tier;

    final accent = tier == SubscriptionTier.max
        ? AppColors.tertiary
        : (tier == SubscriptionTier.pro
            ? AppColors.primary
            : scheme.onSurface.withValues(alpha: 0.4));

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: focused
            ? accent.withValues(alpha: 0.12)
            : scheme.onSurface.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: focused
              ? accent
              : scheme.onSurface.withValues(alpha: 0.1),
          width: focused ? 1.5 : 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                // Max was previously `family_restroom` back when the
                // top tier was "Family". After the rename (migration
                // 0051) it's "Max" — a personal premium tier — so a
                // diamond reads correctly without implying multi-seat.
                tier == SubscriptionTier.max
                    ? Icons.diamond_outlined
                    : (tier == SubscriptionTier.pro
                        ? Icons.workspace_premium
                        : Icons.circle_outlined),
                color: accent,
                size: 20,
              ),
              const SizedBox(width: 8),
              Text(
                // Clarify Basic = $0 in the heading. Every other tier
                // already carries a price row underneath, so it only
                // needs the "(Free)" qualifier here.
                tier == SubscriptionTier.basic
                    ? '${tier.displayName} (Free)'
                    : tier.displayName,
                style: theme.textTheme.titleMedium?.copyWith(
                  color: scheme.onSurface,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const Spacer(),
              if (isCurrent)
                Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: scheme.onSurface.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    'CURRENT',
                    style: TextStyle(
                      color: scheme.onSurface,
                      fontFamily: 'Manrope',
                      fontSize: 9,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 1,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          // Price line — always framed per month, even on Yearly,
          // so the user can compare apples-to-apples. The small
          // amber line below clarifies the actual charge amount +
          // billing cadence for the yearly view.
          if (pricing != null) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(
                  '₹${yearly ? pricing.yearlyMonthEquivalent : pricing.monthlyRupees}',
                  style: theme.textTheme.headlineMedium?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w900,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '/ month',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            if (yearly) ...[
              const SizedBox(height: 4),
              Text(
                'billed annually · ₹${NumberFormat.decimalPattern("en_IN").format(pricing.yearlyRupees)}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: AppColors.tertiary,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ] else
            Text(
              // Basic replaced Free in migration 0051. The plan name
              // sits in the heading above; this slot occupies the
              // price-line position so it just reads "Free" to make
              // the $0 story unambiguous.
              'Free',
              style: theme.textTheme.headlineMedium?.copyWith(
                color: scheme.onSurface,
                fontWeight: FontWeight.w900,
              ),
            ),
          const SizedBox(height: 14),
          _bullet(
            context,
            '${limits.monthlyBattleEntries} battle entries / month',
          ),
          _bullet(
              context, '${limits.monthlyCreates} battles you can create'),
          _bullet(
            context,
            limits.unlimitedPublic
                ? 'Unlimited public joins'
                : '${limits.monthlyJoinPublic} public joins',
          ),
          _bullet(context, '${limits.monthlyJoinPrivate} private joins'),
          _bullet(
            context,
            '${limits.perfectMonthXpBonus} XP monthly streak bonus',
          ),
          _bullet(
            context,
            limits.battleHistoryDays >= 180
                ? '6 months battle history'
                : '${limits.battleHistoryDays} days battle history',
          ),
          if (tier == SubscriptionTier.max)
            _bullet(context, 'Up to 4 accounts on one plan'),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: isCurrent ? null : onUpgrade,
              style: FilledButton.styleFrom(
                backgroundColor: accent,
                foregroundColor: Colors.white,
                disabledBackgroundColor:
                    scheme.onSurface.withValues(alpha: 0.08),
                disabledForegroundColor:
                    scheme.onSurface.withValues(alpha: 0.4),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                padding: const EdgeInsets.symmetric(vertical: 12),
              ),
              child: busy && !isCurrent && tier != SubscriptionTier.basic
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        valueColor: AlwaysStoppedAnimation(Colors.white),
                      ),
                    )
                  : Text(
                      isCurrent
                          ? 'Current plan'
                          : (tier == SubscriptionTier.basic
                              ? 'Default'
                              : 'Upgrade to ${tier.displayName}'),
                      style: const TextStyle(
                        fontFamily: 'Manrope',
                        fontSize: 14,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.3,
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _bullet(BuildContext context, String text) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.check_rounded,
              size: 15,
              color: scheme.onSurface.withValues(alpha: 0.75)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                color: scheme.onSurface,
                fontFamily: 'Manrope',
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
