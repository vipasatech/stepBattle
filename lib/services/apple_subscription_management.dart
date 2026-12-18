import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../config/purchases.dart';
import '../utils/app_logger.dart';

/// Opens Apple's subscription management for the "Manage subscription"
/// button on iOS.
///
/// Prefers Apple's in-app sheet (`AppStore.showManageSubscriptions`, via
/// `ManageSubscriptionsBridge` in AppDelegate.swift). Unlike the
/// apps.apple.com web page it shows sandbox subscriptions in TestFlight,
/// and it keeps the user inside the app. If the sheet can't be shown,
/// falls back to the web page — what this button did before.
class AppleSubscriptionManagement {
  AppleSubscriptionManagement._();

  static const MethodChannel _channel =
      MethodChannel('com.vipasa.stepbattle/subscriptions');

  static Future<void> open() async {
    try {
      final shown =
          await _channel.invokeMethod<bool>('showManageSubscriptions');
      if (shown == true) return;
      AppLogger.payments.w('appleManageSubs:sheetUnavailable');
    } catch (e) {
      AppLogger.payments
          .w('appleManageSubs:sheetFailed', fields: {'err': e.toString()});
    }
    await launchUrl(
      Uri.parse(Purchases.appleManageSubscriptionsUrl),
      mode: LaunchMode.externalApplication,
    );
  }
}
