import 'dart:io';

/// Whether in-app purchase affordances — Buy XP, the Pro/Max upgrade
/// path — may be rendered and opened on this platform.
///
/// **True everywhere as of 2026-11-24.** iOS previously shipped
/// free-only because App Store guideline 3.1.1 requires digital content
/// consumed inside the app to be sold through Apple's own in-app
/// purchase system, and we only had Razorpay. Apple IAP now exists (see
/// [appleRail] and `supabase/functions/apple_iap_verify`), so the
/// affordances are legal on iOS and the gate opens.
///
/// **This getter is no longer a safety mechanism.** While it was
/// `!Platform.isIOS` it was the single thing standing between us and a
/// 3.1.1 rejection, and it is still referenced in seven places that
/// read naturally as "may a purchase UI exist here". It is kept for
/// that readability and for the day a platform needs shutting off
/// again — but it protects nothing now that it is unconditionally true.
///
/// What protects us instead is [PaymentProvider]: `fromEnv()` returns
/// `PaymentProvider.apple` on iOS regardless of the env var, and every
/// checkout site switches over it **exhaustively**, so the analyzer
/// fails the build if a payment path forgets the Apple case. A compile
/// error is a better guard than a boolean nobody is obliged to check.
///
/// **Android is untouched.** This getter evaluated to `true` on Android
/// before the change (`!Platform.isIOS` is true there) and evaluates to
/// `true` after it. Every Android branch guarded by it takes the
/// identical path, byte for byte.
class Purchases {
  Purchases._();

  /// Whether purchase affordances may be rendered at all.
  ///
  /// See the class doc: this is a readability aid, not a guard.
  static bool get enabled => true;

  /// Whether this platform buys through Apple rather than Razorpay or
  /// Stripe.
  ///
  /// Use this for UI that must differ on the Apple rail for *policy*
  /// reasons rather than routing reasons — chiefly anti-steering under
  /// guideline 3.1.1(a), which forbids the app from linking to, naming
  /// or hinting at an external purchase path. India has no external
  /// purchase link entitlement, and India is where our users are.
  ///
  /// Concretely this hides the `stepbattle.fit/upgrade` browser
  /// fallback on the upgrade sheet, and swaps "Manage subscription" to
  /// Apple's own subscription management page, which Apple requires.
  ///
  /// For deciding *which checkout to run*, don't read this — read
  /// `paymentProviderProvider` and switch exhaustively.
  static bool get appleRail => Platform.isIOS;

  /// Apple's subscription management page.
  ///
  /// Apple requires that a subscriber can reach cancellation, and that
  /// it happens on Apple's surface rather than ours — our own
  /// management flow is Razorpay-shaped and would be both wrong and
  /// non-compliant on iOS.
  static const String appleManageSubscriptionsUrl =
      'https://apps.apple.com/account/subscriptions';
}
