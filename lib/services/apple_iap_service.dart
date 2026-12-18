import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../providers/auth_provider.dart';
import '../providers/subscription_provider.dart';
import '../utils/app_logger.dart';

/// Apple In-App Purchase client + server-side verification glue.
///
/// Counterpart to [RazorpayService] / [StripeService]: same job, same
/// rough API shape, completely different mechanics. Selected by
/// `paymentProviderProvider` returning [PaymentProvider.apple], which
/// happens on iOS and only on iOS.
///
/// ## Round trip
///
///   1. UI calls [buyXp] or [buySubscription] with a product id.
///   2. StoreKit runs the purchase sheet. The money moves **on-device**;
///      our server is not involved and knows nothing yet.
///   3. The result arrives asynchronously on [InAppPurchase.purchaseStream]
///      — NOT as the return value of `buyConsumable`.
///   4. We send `purchaseID` (StoreKit's transaction identifier) to the
///      `apple_iap_verify` Edge Function, which asks Apple's App Store
///      Server API what that transaction really was and credits the XP
///      or grants the tier.
///   5. Only once the server says yes do we call `completePurchase`.
///
/// ## Three things that are easy to get wrong here
///
/// **`completePurchase` comes last.** Finishing a transaction tells
/// StoreKit we've delivered the goods and it may forget about it
/// forever. Finish before the server confirms and a failed verification
/// leaves the user charged with nothing credited, unrecoverable without
/// a manual refund. Everything below is ordered around this.
///
/// **The stream outlives any screen.** StoreKit redelivers unfinished
/// transactions at app launch, so [init] runs from `main()` and the
/// handler must be able to credit a purchase with no sheet open and
/// nobody waiting. That is also what makes Restore Purchases work.
///
/// **Pending is a real outcome, not a failure.** Ask to Buy parks a
/// purchase awaiting a parent's approval, for hours or days. Treated as
/// an error the user sees a false failure; ignored, the sheet spins
/// forever. It gets its own [IapResult].
///
/// **Never gate finishing on `pendingCompletePurchase`.**
/// `in_app_purchase_storekit` 0.4.x runs StoreKit 2 by default, and in
/// that mode it reports EVERY transaction as `PurchaseStatus.restored`
/// (even a brand-new purchase) while `pendingCompletePurchase` is only
/// true for `purchased`. Gating on it meant nothing was ever finished,
/// so StoreKit kept handing back an old, already-credited XP
/// transaction instead of charging a new one; the server correctly
/// refused to credit it twice and the sheet still celebrated. See
/// [_finish].
///
/// ## Android
///
/// Nothing on Android constructs this class. [init] returns immediately
/// off iOS, and `paymentProviderProvider` can never return `apple`
/// there. The `in_app_purchase` package is linked into the Android
/// build but never initialised.

/// Outcome of a purchase attempt, as the UI needs to understand it.
enum IapResult {
  /// Verified server-side and credited. The only outcome that should
  /// trigger a celebration.
  success,

  /// User dismissed the StoreKit sheet. Not an error; say nothing loud.
  cancelled,

  /// Awaiting external approval (Ask to Buy / Screen Time). The money
  /// has not moved. It may complete later, in a future app session, via
  /// the stream handler — so the message must not promise anything.
  pending,

  /// StoreKit or our verification failed. [IapOutcome.message] says why.
  error,
}

class IapOutcome {
  final IapResult result;
  final String? message;
  const IapOutcome(this.result, [this.message]);

  bool get isSuccess => result == IapResult.success;
}

/// Product identifiers, mirroring the catalogue in
/// `supabase/functions/apple_iap_verify/index.ts`. These strings are
/// permanent — App Store Connect will not let a product id be edited or
/// reused after creation — so a typo here is forever.
class AppleProducts {
  AppleProducts._();

  static const Map<int, String> xpByAmount = {
    100: 'com.vipasa.stepbattle.xp.100',
    500: 'com.vipasa.stepbattle.xp.500',
    1000: 'com.vipasa.stepbattle.xp.1000',
    2500: 'com.vipasa.stepbattle.xp.2500',
    5000: 'com.vipasa.stepbattle.xp.5000',
    10000: 'com.vipasa.stepbattle.xp.10000',
  };

  /// `tier` is the app-facing name (`pro` / `max`), matching
  /// `SubscriptionTier.wire`. The server maps `max` to the `family`
  /// enum member when it writes the row.
  static String subscription(String tier, String period) =>
      'com.vipasa.stepbattle.sub.$tier.$period';

  static const List<String> subscriptionIds = [
    'com.vipasa.stepbattle.sub.pro.monthly',
    'com.vipasa.stepbattle.sub.pro.yearly',
    'com.vipasa.stepbattle.sub.max.monthly',
    'com.vipasa.stepbattle.sub.max.yearly',
  ];

  static Set<String> get all =>
      {...xpByAmount.values, ...subscriptionIds};
}

class AppleIapService {
  AppleIapService(
    this._ref,
    this._supabase, {
    @visibleForTesting String? Function()? currentUserId,
    @visibleForTesting
    Future<FunctionResponse> Function(Map<String, dynamic> body)? invokeVerify,
    @visibleForTesting Duration finishTimeout = const Duration(seconds: 15),
  })  : _currentUserIdOverride = currentUserId,
        _invokeVerifyOverride = invokeVerify,
        _finishTimeout = finishTimeout;

  final Ref _ref;
  final SupabaseClient _supabase;
  final String? Function()? _currentUserIdOverride;
  final Future<FunctionResponse> Function(Map<String, dynamic> body)?
      _invokeVerifyOverride;
  final Duration _finishTimeout;

  final InAppPurchase _iap = InAppPurchase.instance;
  StreamSubscription<List<PurchaseDetails>>? _sub;

  /// Product details keyed by id, populated by [loadProducts].
  final Map<String, ProductDetails> _products = {};

  /// Ids App Store Connect didn't recognise. Normal before the Paid
  /// Applications Agreement clears or before products are approved, so
  /// the UI reports it rather than rendering an empty list.
  final Set<String> _missing = {};

  /// One completer per in-flight product id. The purchase stream is the
  /// only place a result arrives, so this is how an `await buyXp(...)`
  /// in the UI gets an answer.
  final Map<String, Completer<IapOutcome>> _waiting = {};

  bool _initialised = false;

  Map<String, ProductDetails> get products => Map.unmodifiable(_products);
  Set<String> get missingProductIds => Set.unmodifiable(_missing);

  /// Subscribes to the purchase stream. Call once, from `main()`,
  /// before any UI exists.
  ///
  /// Idempotent and a no-op off iOS.
  Future<void> init() async {
    if (!Platform.isIOS || _initialised) return;
    _initialised = true;

    final available = await _iap.isAvailable();
    if (!available) {
      AppLogger.payments.w('appleIap:store_unavailable');
      return;
    }

    _sub = _iap.purchaseStream.listen(
      _onPurchases,
      onError: (Object e, StackTrace s) {
        AppLogger.payments
            .e('appleIap:stream_error', fields: {'err': e.toString()},
                error: e, stack: s);
      },
    );

    // Warm the catalogue so the Buy XP sheet can render real prices the
    // first time it opens rather than after a round trip.
    unawaited(loadProducts());
  }

  void dispose() {
    _sub?.cancel();
    _sub = null;
  }

  /// Fetches localised prices from the App Store.
  ///
  /// We display [ProductDetails.price] rather than our own pricing
  /// table because Apple sets the actual charged amount per storefront,
  /// inclusive of local tax. Showing a price the store does not charge
  /// is both a review risk and simply wrong for anyone outside India.
  Future<void> loadProducts() async {
    if (!Platform.isIOS) return;
    try {
      final res = await _iap
          .queryProductDetails(AppleProducts.all)
          .timeout(const Duration(seconds: 20));
      _products
        ..clear()
        ..addEntries(res.productDetails.map((p) => MapEntry(p.id, p)));
      _missing
        ..clear()
        ..addAll(res.notFoundIDs);
      if (res.notFoundIDs.isNotEmpty) {
        AppLogger.payments.w('appleIap:products_missing',
            fields: {'ids': res.notFoundIDs.join(',')});
      }
      AppLogger.payments
          .i('appleIap:products_loaded', fields: {'n': _products.length});
    } catch (e, s) {
      AppLogger.payments.e('appleIap:product_query_failed',
          fields: {'err': e.toString()}, error: e, stack: s);
    }
  }

  /// Buys an XP pack. [xpAmount] must be one of [AppleProducts.xpByAmount].
  Future<IapOutcome> buyXp(int xpAmount) async {
    final id = AppleProducts.xpByAmount[xpAmount];
    if (id == null) {
      return const IapOutcome(
          IapResult.error, 'That XP amount is not available on iOS.');
    }
    return _buy(id, consumable: true);
  }

  /// Buys a subscription. [tier] is `pro` or `max`; [period] is
  /// `monthly` or `yearly`.
  Future<IapOutcome> buySubscription({
    required String tier,
    required String period,
  }) =>
      _buy(AppleProducts.subscription(tier, period), consumable: false);

  Future<IapOutcome> _buy(String productId, {required bool consumable}) async {
    if (!Platform.isIOS) {
      return const IapOutcome(IapResult.error, 'Unsupported platform.');
    }
    if (_waiting.containsKey(productId)) {
      return const IapOutcome(
          IapResult.error, 'That purchase is already in progress.');
    }

    var product = _products[productId];
    if (product == null) {
      await loadProducts();
      product = _products[productId];
    }
    if (product == null) {
      // Overwhelmingly the pre-launch state: the product exists in our
      // code but not yet in App Store Connect, or isn't approved.
      return const IapOutcome(IapResult.error,
          'This item is not available from the App Store yet.');
    }

    final completer = Completer<IapOutcome>();
    _waiting[productId] = completer;

    final param = PurchaseParam(productDetails: product);
    try {
      // Subscriptions go through buyNonConsumable — the plugin uses
      // that path for anything that is not a consumable, including
      // auto-renewables. buyConsumable's `autoConsume` is an Android
      // concept and irrelevant here.
      final started = consumable
          ? await _iap.buyConsumable(purchaseParam: param, autoConsume: true)
          : await _iap.buyNonConsumable(purchaseParam: param);
      if (!started) {
        _waiting.remove(productId);
        return const IapOutcome(
            IapResult.error, 'The App Store declined to start the purchase.');
      }
    } catch (e, s) {
      _waiting.remove(productId);
      AppLogger.payments.e('appleIap:buy_threw',
          fields: {'product': productId, 'err': e.toString()},
          error: e, stack: s);
      return IapOutcome(IapResult.error, _friendly(e));
    }

    // Generous, because the user may be entering an Apple ID password,
    // approving with Face ID, or adding a payment method. The timeout
    // exists to stop the sheet hanging forever, not to bound the
    // purchase — if it fires, the stream handler still credits the
    // purchase whenever it arrives.
    return completer.future.timeout(
      const Duration(minutes: 5),
      onTimeout: () {
        _waiting.remove(productId);
        return const IapOutcome(IapResult.pending,
            "Still waiting on the App Store. If you were charged, your "
            "purchase will appear shortly.");
      },
    );
  }

  /// Re-delivers past non-consumable and subscription purchases.
  ///
  /// Required by guideline 3.1.1 for subscriptions. Restored
  /// transactions arrive on the same stream and run the same
  /// verification, which is why `apple_iap_verify` re-applies the
  /// profile grant on a replay instead of returning early.
  ///
  /// Consumables are NOT restorable by design — spent XP is spent.
  Future<void> restore() async {
    if (!Platform.isIOS) return;
    await _iap.restorePurchases();
  }

  // -------------------------------------------------------------------
  // Stream handling
  // -------------------------------------------------------------------

  Future<void> _onPurchases(List<PurchaseDetails> purchases) async {
    for (final p in purchases) {
      try {
        await _handle(p);
      } catch (e, s) {
        AppLogger.payments.e('appleIap:handle_threw',
            fields: {'product': p.productID, 'err': e.toString()},
            error: e, stack: s);
        _settle(p.productID, IapOutcome(IapResult.error, _friendly(e)));
        // Still finish the transaction — leaving it unfinished makes
        // StoreKit redeliver it on every launch forever. Kept on the
        // plugin's flag here: this path never reached the server, so
        // on StoreKit 2 (flag false) StoreKit retrying it is the safe
        // choice.
        if (p.pendingCompletePurchase) {
          await _finish(p);
        }
      }
    }
  }

  Future<void> _handle(PurchaseDetails p) async {
    switch (p.status) {
      case PurchaseStatus.pending:
        // Ask to Buy, or a slow payment method. Nothing to finish and
        // nothing to credit; the real result arrives later.
        AppLogger.payments
            .i('appleIap:pending', fields: {'product': p.productID});
        _settle(p.productID, const IapOutcome(IapResult.pending,
            'Waiting for approval. Your XP will arrive once it is approved.'));
        return;

      case PurchaseStatus.canceled:
        AppLogger.payments
            .i('appleIap:cancelled', fields: {'product': p.productID});
        if (p.pendingCompletePurchase) await _finish(p);
        _settle(p.productID, const IapOutcome(IapResult.cancelled));
        return;

      case PurchaseStatus.error:
        AppLogger.payments.w('appleIap:store_error', fields: {
          'product': p.productID,
          'err': p.error?.message ?? 'unknown',
        });
        if (p.pendingCompletePurchase) await _finish(p);
        _settle(
          p.productID,
          IapOutcome(IapResult.error,
              p.error?.message ?? 'The App Store reported an error.'),
        );
        return;

      case PurchaseStatus.purchased:
      case PurchaseStatus.restored:
        await _verifyAndFinish(p);
        return;
    }
  }

  Future<void> _verifyAndFinish(PurchaseDetails p) async {
    final userId = _currentUserIdOverride != null
        ? _currentUserIdOverride()
        : _supabase.auth.currentUser?.id;
    if (userId == null) {
      // Signed out mid-purchase. Deliberately do NOT finish the
      // transaction — StoreKit will redeliver it next launch, by which
      // time the user is likely signed back in and we can credit it to
      // the right account. Finishing here would lose the purchase.
      AppLogger.payments
          .w('appleIap:verify_no_session', fields: {'product': p.productID});
      _settle(p.productID, const IapOutcome(IapResult.error,
          'Please sign in to finish this purchase.'));
      return;
    }

    // purchaseID is SKPaymentTransaction.transactionIdentifier on iOS —
    // the only thing the server needs. We deliberately do not send the
    // receipt; the Edge Function asks Apple directly.
    final transactionId = p.purchaseID;
    if (transactionId == null || transactionId.isEmpty) {
      AppLogger.payments
          .e('appleIap:no_transaction_id', fields: {'product': p.productID});
      _settle(p.productID, const IapOutcome(
          IapResult.error, 'The App Store did not return a transaction id.'));
      return;
    }

    late final FunctionResponse res;
    try {
      final body = <String, dynamic>{
        'user_id': userId,
        'transaction_id': transactionId,
        'product_id': p.productID,
      };
      res = await (_invokeVerifyOverride != null
              ? _invokeVerifyOverride(body)
              : _supabase.functions.invoke('apple_iap_verify', body: body))
          .timeout(const Duration(seconds: 25));
    } on FunctionException catch (e) {
      // supabase_flutter throws on any non-2xx instead of returning it.
      // The server DID answer, so route it to the rejection handling
      // below rather than the "couldn't reach the server" branch —
      // otherwise a 409 (revoked) transaction is never finished and
      // comes back on every launch.
      res = FunctionResponse(data: e.details, status: e.status);
    } catch (e, s) {
      AppLogger.payments.e('appleIap:verify_invoke_failed',
          fields: {'product': p.productID, 'err': e.toString()},
          error: e, stack: s);
      // Leave the transaction unfinished so StoreKit retries on the
      // next launch. The user is charged; losing it here is the one
      // outcome we must not allow.
      _settle(p.productID, const IapOutcome(IapResult.error,
          "Couldn't reach the server to confirm your purchase. It will "
          'be applied automatically — please reopen the app shortly.'));
      return;
    }

    final status = res.status;
    if (status < 200 || status >= 300) {
      final body = res.data;
      final detail = body is Map ? (body['error'] ?? body['detail']) : body;
      AppLogger.payments.e('appleIap:verify_rejected', fields: {
        'product': p.productID,
        'status': status,
        'detail': detail?.toString() ?? '',
      });

      // A 409 means Apple itself says the transaction is revoked or the
      // row is in a terminal state. Retrying will never help, so finish
      // it rather than redelivering forever.
      if (status == 409) {
        await _finish(p);
      }
      _settle(p.productID, IapOutcome(IapResult.error,
          detail != null
              ? 'Purchase could not be verified ($detail).'
              : 'Purchase could not be verified.'));
      return;
    }

    // Verified. NOW it is safe to finish — always, whatever the
    // plugin's `pendingCompletePurchase` says (see the class doc).
    await _finish(p);

    // The server answers `idempotent: true` when it already credited
    // this exact transaction id. That is a redelivery of an old
    // purchase, not new XP, so it must never trigger "+N XP added".
    final data = res.data;
    final replayed = data is Map && data['idempotent'] == true;
    final isXp = AppleProducts.xpByAmount.containsValue(p.productID);

    AppLogger.payments.i('appleIap:verified', fields: {
      'product': p.productID,
      'restored': (p.status == PurchaseStatus.restored).toString(),
      'replay': replayed.toString(),
    });

    _refreshEntitlements();

    if (isXp && replayed) {
      // Subscriptions are different: a replay re-applies the grant, so
      // "success" is still true for them.
      _settle(p.productID, const IapOutcome(IapResult.error,
          'That purchase was already added to your balance, so no new XP '
          'was added. Please try again.'));
      return;
    }
    _settle(p.productID, const IapOutcome(IapResult.success));
  }

  /// Tells StoreKit the transaction is delivered so it stops handing it
  /// back. Bounded: the StoreKit 2 plugin never completes its `finish`
  /// call when it cannot find the transaction, and an unbounded await
  /// here would stall every later purchase on the stream.
  Future<void> _finish(PurchaseDetails p) async {
    try {
      await _iap.completePurchase(p).timeout(_finishTimeout);
    } catch (e) {
      // Not fatal: the server is idempotent, so a transaction that
      // comes back is re-verified and finished next time.
      AppLogger.payments.w('appleIap:finish_failed',
          fields: {'product': p.productID, 'err': e.toString()});
    }
  }

  /// Test hook: registers an awaiting buyer for [productId] the way
  /// [_buy] does, without starting a StoreKit purchase.
  @visibleForTesting
  Future<IapOutcome> debugAwait(String productId) {
    final c = Completer<IapOutcome>();
    _waiting[productId] = c;
    return c.future;
  }

  /// Test hook: feeds purchases through the same handler as the stream.
  @visibleForTesting
  Future<void> debugHandle(List<PurchaseDetails> purchases) =>
      _onPurchases(purchases);

  /// Completes whoever is awaiting this product, if anyone.
  ///
  /// There may be nobody: a transaction redelivered at launch, or a
  /// restore, arrives with no sheet open. That is the normal path for
  /// Restore Purchases and must not throw.
  void _settle(String productId, IapOutcome outcome) {
    final c = _waiting.remove(productId);
    if (c != null && !c.isCompleted) c.complete(outcome);
  }

  /// Nudges the providers that render balance and tier so the change is
  /// visible immediately — including when the credit happened with no
  /// UI open at all, which is the normal case for a transaction
  /// redelivered at launch or a restore.
  ///
  /// Mirrors what `buy_xp_sheet` and `upgrade_cta_sheet` already do on
  /// the Razorpay path (`invalidate(currentUserProvider)` and
  /// `invalidate(subscriptionProvider)` respectively); doing it here
  /// too means the Apple path doesn't depend on a sheet being alive.
  void _refreshEntitlements() {
    try {
      _ref.invalidate(currentUserProvider);
      _ref.invalidate(subscriptionProvider);
    } catch (_) {
      // Invalidation is a nicety; the next natural rebuild picks the
      // change up regardless. Never let it break a completed purchase.
    }
  }

  String _friendly(Object e) {
    final msg = e.toString();
    if (msg.contains('status: 404') || msg.contains('NOT_FOUND')) {
      return 'Purchases are being upgraded on our end. Please try again '
          'in a few minutes.';
    }
    return "Couldn't complete the purchase. ($e)";
  }
}

final appleIapServiceProvider = Provider<AppleIapService>((ref) {
  final service = AppleIapService(ref, Supabase.instance.client);
  ref.onDispose(service.dispose);
  return service;
});
