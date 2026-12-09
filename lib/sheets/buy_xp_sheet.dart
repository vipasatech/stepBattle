import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/colors.dart';
import '../config/pricing.dart';
import '../config/purchases.dart';
import '../providers/auth_provider.dart';
import '../providers/currency_provider.dart';
import '../providers/payment_provider_provider.dart';
import '../services/apple_iap_service.dart';
import '../services/razorpay_service.dart';
import '../services/stripe_service.dart';
import '../utils/network_errors.dart';
import '../widgets/bottom_sheet_handle.dart';
import '../widgets/no_network_sheet.dart';
import '../widgets/xp_purchase_celebration.dart';
import 'xp_history_sheet.dart';

/// Buy-XP bottom sheet — ₹1 → 1 XP.
///
/// Surfaces preset packs (100 / 500 / 1000 / 2500 / 5000 / 10000 XP) and
/// kicks off the Razorpay checkout via [RazorpayService.startPurchase].
/// On payment success the server-side Edge Function verifies the signature
/// and credits the user's `profiles.total_xp` via `credit_user_xp` — see
/// migration 0016 + the `razorpay_verify` Edge Function spec in
/// `supabase/functions/razorpay_verify/README.md`.
///
/// Why Razorpay over Google Play Billing:
///   • Razorpay: ~2% MDR vs Play's 15–30% take.
///   • UPI native — most Indian users prefer it.
///   • GST compliance + automated INR receipts built in.
///   • CCI's India carve-out lets us bill outside Play for skill-game
///     currency (we are a fitness app, not gambling) — see Anthropic
///     guidance in CLAUDE.md for the legal note.
class BuyXpSheet extends ConsumerStatefulWidget {
  const BuyXpSheet({super.key});

  @override
  ConsumerState<BuyXpSheet> createState() => _BuyXpSheetState();
}

class _BuyXpSheetState extends ConsumerState<BuyXpSheet> {
  /// Preset packs (in INR / XP — they're equal so one int per pack works).
  static const _packs = [100, 500, 1000, 2500, 5000, 10000];

  /// The packs to actually offer, for a given rail.
  ///
  /// Razorpay and Stripe always get the full [_packs] catalog — their
  /// amounts are validated server-side against our own pricing, so any
  /// listed amount is purchasable. **Nothing about those rails changes.**
  ///
  /// Apple is different: every purchasable amount must exist as a
  /// product in App Store Connect, those products are created by hand
  /// one at a time, and the set may legitimately be a subset of
  /// [_packs] — as it is at launch, with only 100 / 500 / 1,000
  /// created. A pack with no product would otherwise render a tile
  /// priced from `lib/config/pricing.dart`, a figure Apple will never
  /// charge, and fail with "not available from the App Store yet" the
  /// moment it is tapped.
  ///
  /// Deriving from [AppleIapService.products] rather than a second
  /// hardcoded list means creating a product in App Store Connect
  /// makes its tile appear with no code change, and removing one makes
  /// it vanish. There is nothing to keep in sync.
  ///
  /// The `isNotEmpty` guard separates "the store says these exist" from
  /// "the query hasn't finished, or failed". `init()` is fired
  /// unawaited at app start (`app.dart:45`), so a cold boot or dead
  /// network can reach here with nothing loaded — and an empty grid is
  /// a worse failure than optimistic tiles, because the user is left
  /// with no way to buy anything at all.
  List<int> _visiblePacks(PaymentProvider provider, AppleIapService? iap) {
    // Deliberately untyped: `ProductDetails` lives in `in_app_purchase`,
    // which this sheet has no other reason to import.
    final catalog = iap?.products;
    if (provider != PaymentProvider.apple ||
        catalog == null ||
        catalog.isEmpty) {
      return _packs;
    }
    final available = _packs
        .where((a) => catalog.containsKey(AppleProducts.xpByAmount[a]))
        .toList(growable: false);
    // Everything filtered out means the catalog loaded but matched
    // nothing we know about — a config mismatch, not an empty store.
    // Fall back rather than render a dead sheet.
    return available.isEmpty ? _packs : available;
  }

  /// [_selected] clamped onto a pack that is actually purchasable.
  ///
  /// Only ever moves on the Apple rail, and only when the App Store
  /// omits the selected amount. Without it the CTA would quote a price
  /// for one pack while [_pay] charged for another.
  int _effectiveSelected(List<int> packs) =>
      packs.contains(_selected) || packs.isEmpty ? _selected : packs.first;

  /// Hard server-side cap on `amount_inr` — mirrors the Edge Function's
  /// validation (1 â‰¤ amount â‰¤ 100,000). The custom-input field is
  /// silently clamped to this range so the user never sends an invalid
  /// amount and gets a server rejection.
  static const int _maxXp = 100000;
  static const int _minXp = 100;

  int _selected = 500;
  bool _processing = false;
  String? _error;

  /// Validation error for the custom-amount TextField. Non-null when the
  /// user's typed value is outside [_minXp, _maxXp]. When set, the pay
  /// button is disabled AND the field renders in error state so the user
  /// sees exactly what's wrong instead of the previous silent-clamp
  /// behaviour that changed ₹10 → ₹100 without telling them.
  String? _customError;

  final _customController = TextEditingController();
  final _customFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    // Keep the custom-input visually in sync with preset taps — when the
    // user picks a preset card the input clears so they're not confused
    // about which value will be charged.
    _customController.addListener(_onCustomChanged);
  }

  @override
  void dispose() {
    _customController.removeListener(_onCustomChanged);
    _customController.dispose();
    _customFocus.dispose();
    super.dispose();
  }

  void _onCustomChanged() {
    final raw = _customController.text.trim();
    // Empty input → fall back to the preset selection. No error state;
    // the button re-enables and shows the preset price.
    if (raw.isEmpty) {
      if (_customError != null) setState(() => _customError = null);
      return;
    }
    final parsed = int.tryParse(raw);
    if (parsed == null) {
      if (_customError != 'Enter a whole rupee amount') {
        setState(() => _customError = 'Enter a whole rupee amount');
      }
      return;
    }
    // Below-min / above-max → surface an explicit error instead of the
    // silent .clamp() we used to do. The user typed ₹10 and expected
    // to see WHY it wouldn't proceed, not have ₹100 charged in place.
    if (parsed < _minXp) {
      setState(() => _customError = 'Minimum is ₹${_fmt(_minXp)}');
      return;
    }
    if (parsed > _maxXp) {
      setState(() => _customError = 'Maximum is ₹${_fmt(_maxXp)}');
      return;
    }
    // Valid input — commit to _selected and clear any error.
    setState(() {
      _selected = parsed;
      _customError = null;
    });
  }

  void _pickPreset(int amount) {
    setState(() {
      _selected = amount;
      // Tapping a preset invalidates any pending custom-input error;
      // the preset amount is by definition within range.
      _customError = null;
    });
    // Clear the custom field so the UI doesn't show two competing values.
    _customController.clear();
    _customFocus.unfocus();
  }

  Future<void> _checkout() async {
    final me = ref.read(currentUserProvider).valueOrNull;
    if (me == null) return;

    // Capture navigators / messengers BEFORE the async gap so we can
    // safely fire the celebration + error surfaces after the sheet's
    // own `context` may have been torn down by pop().
    final rootNavigator = Navigator.of(context, rootNavigator: true);
    final messenger = ScaffoldMessenger.of(context);

    setState(() {
      _processing = true;
      _error = null;
    });
    try {
      // Route via the PAYMENT_PROVIDER feature flag. Both providers
      // ship in every build so we can flip via .env without a code
      // change; the server-side Edge Functions for both stay alive so
      // in-flight purchases on old clients continue to settle.
      final provider = ref.read(paymentProviderProvider);
      // Exhaustive switch — no `default`, no `_`. That is deliberate:
      // it is what makes the analyzer fail the build if a fourth rail
      // is ever added without a checkout, and on iOS a missed rail
      // means a Razorpay checkout inside the binary, which is an App
      // Store guideline 3.1.1 rejection.
      final bool ok;
      switch (provider) {
        case PaymentProvider.stripe:
          final currency = ref.read(selectedCurrencyProvider);
          ok = await ref.read(stripeServiceProvider).startPurchase(
                xpAmount: _selected,
                currency: currency,
                userId: me.userId,
                userEmail: me.email,
                userName: me.displayName,
              );

        case PaymentProvider.razorpay:
          // Razorpay path — India-native, INR-only.
          // 1. Edge Function `razorpay_create_order` creates a server-side
          //    order (returns order_id).
          // 2. We launch the Razorpay checkout with that order_id.
          // 3. On success Razorpay calls our Edge Function `razorpay_verify`
          //    with the signature; verify_signature() + credit_user_xp()
          //    finalize the credit.
          ok = await ref.read(razorpayServiceProvider).startPurchase(
                amountInr: _selected,
                xpAmount: _selected,
                userId: me.userId,
                userEmail: me.email,
                userName: me.displayName,
              );

        case PaymentProvider.apple:
          // Apple path. No server-side order is created first — the
          // purchase happens entirely on-device and `apple_iap_verify`
          // learns about it afterwards from the transaction id. See
          // AppleIapService for why nothing here sends a receipt.
          // Charge exactly what the CTA quoted. On this rail the
          // offered set is the App Store's, not [_packs], so the
          // selection has to be clamped the same way build() clamps
          // it — otherwise a trimmed catalog would show one price and
          // bill a different product.
          final iap = ref.read(appleIapServiceProvider);
          final amount = _effectiveSelected(
              _visiblePacks(PaymentProvider.apple, iap));
          final outcome = await iap.buyXp(amount);
          ok = outcome.isSuccess;
          if (!ok && mounted) {
            setState(() {
              _processing = false;
              // A cancel is not an error and gets the same quiet
              // treatment as the other rails. Pending (Ask to Buy) and
              // real failures carry their own message.
              _error = switch (outcome.result) {
                IapResult.cancelled => 'Payment cancelled.',
                _ => outcome.message ?? 'Payment could not be completed.',
              };
            });
            return;
          }
      }
      if (ok) {
        // Refresh the profile so the badge reflects the new balance,
        // pop the sheet, then celebrate. Celebration is pushed on the
        // root navigator so it stays visible after the sheet dismisses.
        ref.invalidate(currentUserProvider);
        final creditedAmount = _selected;
        if (mounted) Navigator.of(context).pop(true);
        // Defer the celebration push until AFTER the sheet's pop has
        // settled. Same-tick push-after-pop trips Navigator's
        // `!_debugLocked` assertion because the navigator is still
        // finalising the pop when the new push tries to acquire the
        // lock. A single post-frame callback is enough to unlock.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          // ignore_for_file: use_build_context_synchronously — rootNavigator
          // was captured before the await, so its context is still valid.
          // ignore: unawaited_futures
          showXpPurchaseCelebration(
            rootNavigator.context,
            xpAmount: creditedAmount,
          );
        });
      } else {
        if (mounted) {
          setState(() {
            _processing = false;
            _error = 'Payment cancelled.';
          });
        }
      }
    } catch (e) {
      if (!mounted) return;
      // Network / DNS failures get the friendly "No connection" sheet
      // instead of the raw exception text. Same treatment as the auth
      // screens.
      if (isNetworkError(e)) {
        setState(() {
          _processing = false;
          _error = null;
        });
        final retry = await showNoNetworkSheet(
          rootNavigator.context,
          subtitle:
              "Couldn't reach the payment server. Connect to Wi-Fi or "
              "mobile data and try again.",
        );
        if (retry == true && mounted) {
          // Fire the checkout again on retry — user stays in the sheet.
          // ignore: unawaited_futures
          _checkout();
        }
        return;
      }
      // Non-network failure: keep the existing inline + SnackBar surface
      // so payment-server 4xx/5xx errors still reach the user clearly.
      final msg = e.toString().replaceFirst('Exception: ', '');
      setState(() {
        _processing = false;
        _error = msg;
      });
      messenger.showSnackBar(
        SnackBar(
          content: Text(msg),
          duration: const Duration(seconds: 6),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    // Backstop, not a gate. All three callers of this sheet already
    // check [Purchases.enabled]; this fires in debug if a fourth is
    // ever added without one. It compiles away entirely in release, so
    // it can never show a user anything — the cost of missing it is an
    // App Store rejection under guideline 3.1.1, which is a slow and
    // expensive way to find out.
    assert(
      Purchases.enabled,
      'BuyXpSheet opened where purchases are disabled — the caller is '
      'missing a Purchases.enabled check.',
    );
    final theme = Theme.of(context);
    // `select` — only rebuild when the XP balance actually changes.
    // The full profile row updates constantly (steps, streak, missions).
    final balance = ref.watch(currentUserProvider
        .select((async) => async.valueOrNull?.totalXP ?? 0));
    final paymentProvider = ref.watch(paymentProviderProvider);
    final currency = ref.watch(selectedCurrencyProvider);
    // Stripe uses fixed tiers with server-side price validation; custom
    // amount doesn't fit that model. Apple is stricter still — every
    // purchasable amount must be a product registered in App Store
    // Connect, so an arbitrary number is impossible by construction.
    // Only the Razorpay path can take a free-form amount.
    final showCustomInput = paymentProvider == PaymentProvider.razorpay;

    // On the Apple rail, prices come from the App Store rather than
    // lib/config/pricing.dart. Apple sets the charged amount per
    // storefront, inclusive of local tax, and showing a figure the
    // store does not charge is both a review risk and wrong for any
    // buyer outside India.
    final appleIap = paymentProvider == PaymentProvider.apple
        ? ref.read(appleIapServiceProvider)
        : null;

    // Which packs to render. See [_visiblePacks].
    //
    // `_packs` is the full catalog and is what Razorpay and Stripe
    // always show — untouched. On the Apple rail the real catalog is
    // whatever App Store Connect actually returned, which may be a
    // subset: products are created by hand, one at a time, and a pack
    // that has no product yet would otherwise render a tile priced
    // from `lib/config/pricing.dart` — a figure Apple will never
    // charge — that errors with "not available from the App Store yet"
    // the moment it's tapped.
    //
    // Deriving the list from `products` instead of a second hardcoded
    // constant means adding a pack in App Store Connect makes it
    // appear with no code change, and removing one makes it vanish.
    // Nothing to keep in sync.
    //
    // The `isNotEmpty` guard distinguishes "the store says these three
    // exist" from "the query hasn't finished, or failed". `init()` is
    // fired unawaited at app start (app.dart:45), so a cold boot or a
    // dead network can land here with nothing loaded — and an empty
    // grid is a worse failure than optimistic tiles, because the user
    // sees no way to buy anything at all.
    final packs = _visiblePacks(paymentProvider, appleIap);
    final selected = _effectiveSelected(packs);

    // Subtitle changes per provider — Razorpay is INR-only, Stripe
    // shows the active currency so the user sees which region they're
    // being priced in, and Apple names the store because the charge
    // appears on the user's Apple account, not their card.
    final subtitle = switch (paymentProvider) {
      PaymentProvider.razorpay =>
        '₹1 = 1 XP · current balance ${_fmt(balance)} XP',
      PaymentProvider.stripe =>
        'Prices in ${currency.code} · current balance ${_fmt(balance)} XP',
      PaymentProvider.apple =>
        'Billed to your Apple account · balance ${_fmt(balance)} XP',
    };
    // Pull ColorScheme from the actual resolved theme rather than
    // AppColors.* — inside a bottom sheet the AppColors global-brightness
    // flag can go stale (see [AppColors.updateBrightness] docs), and
    // hardcoded Colors.white on the input rendered as white-on-white in
    // light mode.
    final scheme = theme.colorScheme;
    // Push the whole sheet up by the on-screen keyboard height so the
    // custom-amount TextField stays visible when the user starts typing.
    // DraggableScrollableSheet doesn't auto-resize on keyboard inset —
    // we handle it explicitly in the outer Padding here.
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    return DraggableScrollableSheet(
      initialChildSize: 0.75,
      minChildSize: 0.5,
      maxChildSize: 0.92,
      expand: false,
      builder: (context, scrollController) => Padding(
        padding: EdgeInsets.only(bottom: keyboardInset),
        child: Container(
        decoration: BoxDecoration(
          color: AppColors.surfaceContainer,
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        ),
        child: Column(
          children: [
            const BottomSheetHandle(),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Buy XP',
                            style: theme.textTheme.headlineSmall?.copyWith(
                              color: scheme.onSurface,
                              fontWeight: FontWeight.w900,
                            )),
                        const SizedBox(height: 4),
                        Text(
                          subtitle,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  // "i" affordance → opens the XP history sheet so users
                  // can see every earn / spend / refund from the last 7
                  // days before deciding to top up. Tap target matches
                  // the header baseline so it doesn't feel bolted-on.
                  IconButton(
                    tooltip: 'XP history',
                    icon: Icon(Icons.info_outline, color: scheme.primary),
                    onPressed: () => showXpHistorySheet(context),
                  ),
                ],
              ),
            ),
            // Preset grid + custom amount field stay together in a
            // scroll view so the layout doesn't break when the keyboard
            // opens on small phones.
            Expanded(
              child: ListView(
                controller: scrollController,
                padding: const EdgeInsets.fromLTRB(24, 12, 24, 12),
                children: [
                  GridView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 2,
                      mainAxisSpacing: 10,
                      crossAxisSpacing: 10,
                      childAspectRatio: 1.8,
                    ),
                    itemCount: packs.length,
                    itemBuilder: (_, i) => _PackTile(
                      amount: packs[i],
                      currency: currency,
                      // Non-null only on the Apple rail. When the App
                      // Store hasn't returned this product yet (common
                      // before the Paid Applications Agreement clears)
                      // it stays null and the tile falls back to the
                      // catalog price rather than rendering blank.
                      applePrice: appleIap
                          ?.products[AppleProducts.xpByAmount[packs[i]]]
                          ?.price,
                      // The preset is "selected" only when the custom
                      // input is empty AND the amount matches — that
                      // way typing a custom value visually deselects
                      // the preset cards.
                      selected: (_customController.text.trim().isEmpty ||
                              !showCustomInput) &&
                          packs[i] == selected,
                      onTap: () => _pickPreset(_packs[i]),
                    ),
                  ),
                  if (showCustomInput) ...[
                    const SizedBox(height: 18),
                    Row(
                      children: [
                        Expanded(
                          child: Container(
                            height: 1,
                            color: AppColors.outlineVariant
                                .withValues(alpha: 0.5),
                          ),
                        ),
                        Padding(
                          padding:
                              const EdgeInsets.symmetric(horizontal: 10),
                          child: Text(
                            'OR ENTER A CUSTOM AMOUNT',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: AppColors.onSurfaceVariant,
                              letterSpacing: 1.5,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Container(
                            height: 1,
                            color: AppColors.outlineVariant
                                .withValues(alpha: 0.5),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _customController,
                      focusNode: _customFocus,
                      keyboardType: TextInputType.number,
                      inputFormatters: [
                        FilteringTextInputFormatter.digitsOnly,
                        LengthLimitingTextInputFormatter(6),
                      ],
                      cursorColor: scheme.primary,
                      // Use the RESOLVED color scheme — the previous
                      // `Colors.white` rendered as white-on-white when
                      // the sheet opened in light mode. `onSurface` from
                      // the inherited theme always matches the actual
                      // rendered brightness.
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: scheme.onSurface,
                      ),
                      decoration: InputDecoration(
                        prefixText: '₹ ',
                        prefixStyle: TextStyle(
                          color: scheme.onSurfaceVariant,
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                        ),
                        hintText: 'e.g. 750',
                        hintStyle: TextStyle(
                          color: scheme.onSurfaceVariant,
                        ),
                        // errorText takes priority; helperText shows the
                        // range hint when there's no active error. Both
                        // occupy the same slot below the field so the
                        // sheet height doesn't jump when validation
                        // toggles.
                        errorText: _customError,
                        errorStyle: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                        helperText: _customError == null
                            ? 'Min ₹$_minXp · Max ₹$_maxXp · ₹1 = 1 XP'
                            : null,
                        helperStyle: TextStyle(
                          color: AppColors.onSurfaceVariant,
                          fontSize: 12,
                        ),
                        filled: true,
                        fillColor: AppColors.surfaceContainerLow,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 18,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: BorderSide.none,
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: BorderSide(
                            color: AppColors.primary,
                            width: 2,
                          ),
                        ),
                      ),
                    ),
                  ],
                  // Reserve room above the CTA so the very bottom of the
                  // grid is reachable when the on-screen keyboard pushes
                  // the sheet up.
                  const SizedBox(height: 12),
                ],
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Text(_error!,
                    style: TextStyle(color: AppColors.error)),
              ),
            // Wrap the CTA in SafeArea(top: false) so its bottom padding
            // stretches to clear the system nav bar on 3-button-nav
            // devices (~48 dp) while still sitting flush on gesture-nav
            // devices (~0-24 dp) — 2026-08-31 feedback: the Pay button
            // was being clipped by the 3-button nav bar on some phones.
            // `minimum` guarantees at least 16 dp of breathing room even
            // on devices with zero system bottom inset (a plain 24 dp
            // padding block was fine on gesture-nav; not on 3-button).
            // SafeArea reads `viewPadding` (which measures the nav bar);
            // it doesn't fight the outer `keyboardInset` padding because
            // that uses `viewInsets` (the keyboard).
            SafeArea(
              top: false,
              minimum: const EdgeInsets.only(bottom: 16),
              child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
              child: SizedBox(
                width: double.infinity,
                height: 56,
                child: FilledButton.icon(
                  // Disabled while a payment is in flight OR the custom
                  // input has a validation error. Preset taps clear the
                  // error automatically (see _pickPreset), so a user
                  // stuck on the error can always tap a preset to
                  // recover — no dead-end.
                  onPressed: (_processing || _customError != null)
                      ? null
                      : _checkout,
                  icon: _processing
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.lock_outline),
                  label: Text(
                    _processing
                        ? 'Processing…'
                        : (_customError != null
                            // While error is active, the button becomes
                            // a nudge back to a valid amount instead of
                            // showing a misleading "Pay ₹100" price.
                            ? 'Enter ₹$_minXp – ₹${_fmt(_maxXp)}'
                            : _ctaLabel(
                                paymentProvider,
                                currency,
                                selected,
                                applePrice: appleIap
                                    ?.products[
                                        AppleProducts.xpByAmount[selected]]
                                    ?.price,
                              )),
                  ),
                ),
              ),
            ),
            ),
          ],
        ),
      ),
      ),
    );
  }

  static String _fmt(int n) {
    final s = n.toString();
    final buf = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) buf.write(',');
      buf.write(s[i]);
    }
    return buf.toString();
  }

  /// CTA button label. Razorpay shows "Pay ₹NNN via Razorpay" using the
  /// custom-amount value. Stripe uses the tier's price in the active
  /// currency (via the pricing catalog). Apple uses the App Store's own
  /// price string and deliberately does not name a gateway — the charge
  /// lands on the user's Apple account, and naming anything else would
  /// be both inaccurate and a steering risk.
  static String _ctaLabel(
    PaymentProvider provider,
    PriceCurrency currency,
    int selected, {
    String? applePrice,
  }) {
    switch (provider) {
      case PaymentProvider.razorpay:
        return 'Pay ₹${_fmt(selected)} via Razorpay';
      case PaymentProvider.stripe:
        final tier = priceTierFor(selected);
        if (tier == null) return 'Pay via Stripe';
        return 'Pay ${currency.formatMinor(tier.minorFor(currency))} via Stripe';
      case PaymentProvider.apple:
        // Null while the product list is still loading, or when the
        // product doesn't exist in App Store Connect yet.
        return applePrice == null ? 'Continue' : 'Pay $applePrice';
    }
  }
}

class _PackTile extends StatelessWidget {
  final int amount;
  final bool selected;
  final VoidCallback onTap;
  final PriceCurrency currency;

  /// Apple's own localised, tax-inclusive price string, when this is
  /// the Apple rail and the product has loaded. Takes precedence over
  /// the local catalog because it is what the store will actually
  /// charge.
  final String? applePrice;

  const _PackTile({
    required this.amount,
    required this.currency,
    required this.selected,
    required this.onTap,
    this.applePrice,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // Price rendered in the active currency via the pricing catalog.
    // Falls back to ₹NNN if the tier isn't in the catalog (shouldn't
    // happen — the preset list matches the catalog exactly).
    final tier = priceTierFor(amount);
    final priceLabel = applePrice ??
        (tier != null
            ? currency.formatMinor(tier.minorFor(currency))
            : '₹${_fmt(amount)}');
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: selected
              ? AppColors.primary.withValues(alpha: 0.15)
              : AppColors.surfaceContainerLow,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected
                ? AppColors.primary
                : AppColors.outlineVariant,
            width: selected ? 2 : 1,
          ),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${_fmt(amount)} XP',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w800,
                color: selected
                    ? AppColors.primary
                    : AppColors.onSurface,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              priceLabel,
              style: theme.textTheme.bodySmall?.copyWith(
                color: AppColors.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  static String _fmt(int n) {
    final s = n.toString();
    final buf = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) buf.write(',');
      buf.write(s[i]);
    }
    return buf.toString();
  }
}
