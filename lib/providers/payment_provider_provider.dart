import 'dart:io';

import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Payment gateway the Buy XP flow should use. Read once per app run
/// from the `PAYMENT_PROVIDER` env var, defaults to `razorpay` (the
/// legacy provider that shipped in v1.0.1+8).
///
/// Values:
///   * `razorpay` (default) — India-native, ~2% MDR, native UPI.
///     Requires an Indian merchant account. INR-only.
///   * `stripe`             — Global multi-currency. Requires Stripe
///     account (India or global). INR + USD + EUR + GBP + AUD.
///   * `apple`              — Apple In-App Purchase. **Not selectable
///     via the env var.** Forced on iOS and impossible anywhere else;
///     see [fromEnv].
///
/// The providers do NOT coexist in a single run — this picks exactly
/// one. All three sets of client code + Edge Functions stay alive so a
/// hot-swap between builds is safe.
///
/// To flip between razorpay and stripe: edit `.env`, change
/// `PAYMENT_PROVIDER=stripe`, rebuild the AAB. No Play declaration
/// changes needed either way. iOS ignores the var entirely.
///
/// ## Why the iOS rail lives here rather than in the UI
///
/// App Store guideline 3.1.1 requires digital goods to be sold through
/// Apple, so a single Razorpay checkout reachable on iOS is a
/// rejection. Scattering `Platform.isIOS` checks through the purchase
/// UI would mean one chance to miss per call site.
///
/// Instead the rail is decided once, here, and every checkout switches
/// over this enum **exhaustively** — no `default`, no `_` catch-all.
/// Adding `apple` therefore broke every such switch at compile time
/// until it was handled, and any future payment path that forgets the
/// Apple case will fail `flutter analyze` rather than ship. That is the
/// real 3.1.1 guard; `Purchases.enabled` is now only a readability aid.
enum PaymentProvider {
  razorpay,
  stripe,
  apple;

  static PaymentProvider fromEnv() {
    // iOS is not a choice. Even with PAYMENT_PROVIDER=razorpay in .env
    // — which is exactly what the shared .env says, because Android
    // needs it — an iOS build must never reach a non-Apple checkout.
    if (Platform.isIOS) return PaymentProvider.apple;

    final raw = (dotenv.env['PAYMENT_PROVIDER'] ?? 'razorpay').trim().toLowerCase();
    return switch (raw) {
      'stripe' => PaymentProvider.stripe,
      // 'apple' is deliberately NOT honoured here. It is a platform
      // fact, not a configuration, and an Android build has no way to
      // complete an Apple purchase.
      _ => PaymentProvider.razorpay,
    };
  }
}

final paymentProviderProvider = Provider<PaymentProvider>((ref) {
  return PaymentProvider.fromEnv();
});
