import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
// Test-only: the fake store must extend the platform interface, which
// in_app_purchase depends on but does not re-export.
// ignore: depend_on_referenced_packages
import 'package:in_app_purchase_platform_interface/in_app_purchase_platform_interface.dart';
import 'package:stepbattle/services/apple_iap_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Mirrors `SK2PurchaseDetails` from in_app_purchase_storekit 0.4.4:
/// under StoreKit 2 every transaction arrives as `restored`, and the
/// plugin only reports `pendingCompletePurchase` for `purchased`. That
/// combination is what left transactions unfinished in production.
class _Sk2Purchase extends PurchaseDetails {
  _Sk2Purchase(String productId, String txnId)
      : super(
          productID: productId,
          purchaseID: txnId,
          verificationData: PurchaseVerificationData(
              localVerificationData: '',
              serverVerificationData: '',
              source: 'app_store'),
          transactionDate: '2026-12-17 22:57:48',
          status: PurchaseStatus.restored,
        );

  @override
  bool get pendingCompletePurchase => status == PurchaseStatus.purchased;
}

class _FakeStore extends InAppPurchasePlatform {
  final finished = <String>[];

  /// Simulates the plugin's `finish` never completing when StoreKit
  /// can't find the transaction.
  bool hangOnFinish = false;

  @override
  Future<void> completePurchase(PurchaseDetails purchase) {
    if (hangOnFinish) return Completer<void>().future;
    finished.add(purchase.purchaseID!);
    return Future.value();
  }
}

const _xp500 = 'com.vipasa.stepbattle.xp.500';
const _proYearly = 'com.vipasa.stepbattle.sub.pro.yearly';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeStore store;
  late ProviderContainer container;
  late SupabaseClient client;

  AppleIapService build(
    FutureOr<FunctionResponse> Function(Map<String, dynamic>) verify, {
    String? userId = 'user-1',
  }) {
    final provider = Provider<AppleIapService>((ref) => AppleIapService(
          ref,
          client,
          currentUserId: () => userId,
          invokeVerify: (b) async => verify(b),
          finishTimeout: const Duration(milliseconds: 200),
        ));
    return container.read(provider);
  }

  setUpAll(() {
    // Create the facade once while posing as a desktop host, so it
    // registers no real store plugin over the fake installed below.
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    InAppPurchase.instance;
    debugDefaultTargetPlatformOverride = null;
  });

  setUp(() {
    store = _FakeStore();
    InAppPurchasePlatform.instance = store;
    container = ProviderContainer();
    client = SupabaseClient('http://localhost:1', 'anon-key');
  });

  tearDown(() async {
    container.dispose();
    await client.dispose();
  });

  test('a new XP purchase is credited, finished and celebrated', () async {
    final svc = build((_) => FunctionResponse(
        status: 200, data: {'credited': true, 'new_balance': 5935}));
    final outcome = svc.debugAwait(_xp500);

    await svc.debugHandle([_Sk2Purchase(_xp500, '2000001300000001')]);

    expect((await outcome).result, IapResult.success);
    expect(store.finished, ['2000001300000001']);
  });

  test('an already-credited XP transaction is finished but NOT celebrated',
      () async {
    final svc = build((_) => FunctionResponse(
        status: 200, data: {'credited': true, 'idempotent': true}));
    final outcome = svc.debugAwait(_xp500);

    await svc.debugHandle([_Sk2Purchase(_xp500, '2000001277923320')]);

    final o = await outcome;
    expect(o.result, IapResult.error);
    expect(o.isSuccess, isFalse);
    expect(o.message, contains('already added'));
    // Finished, so StoreKit stops handing it back and the retry is a
    // genuinely new purchase.
    expect(store.finished, ['2000001277923320']);
  });

  test('stale transactions redelivered at launch are finished', () async {
    final svc = build((_) => FunctionResponse(
        status: 200, data: {'credited': true, 'idempotent': true}));

    await svc.debugHandle([
      _Sk2Purchase(_xp500, '2000001277923320'),
      _Sk2Purchase(_xp500, '2000001277575490'),
      _Sk2Purchase(_proYearly, '2000001277000001'),
    ]);

    expect(store.finished,
        ['2000001277923320', '2000001277575490', '2000001277000001']);
  });

  test('a subscription replay still counts as success (grant re-applied)',
      () async {
    final svc = build((_) =>
        FunctionResponse(status: 200, data: {'granted': true, 'idempotent': true}));
    final outcome = svc.debugAwait(_proYearly);

    await svc.debugHandle([_Sk2Purchase(_proYearly, '2000001277000001')]);

    expect((await outcome).result, IapResult.success);
    expect(store.finished, ['2000001277000001']);
  });

  test('server unreachable: transaction left unfinished for retry', () async {
    final svc = build((_) => throw TimeoutException('offline'));
    final outcome = svc.debugAwait(_xp500);

    await svc.debugHandle([_Sk2Purchase(_xp500, '2000001300000002')]);

    expect((await outcome).result, IapResult.error);
    expect(store.finished, isEmpty);
  });

  test('server error (500): left unfinished for retry', () async {
    final svc = build((_) => throw const FunctionException(
        status: 500, details: {'credited': false, 'error': 'credit_failed'}));
    final outcome = svc.debugAwait(_xp500);

    await svc.debugHandle([_Sk2Purchase(_xp500, '2000001300000003')]);

    final o = await outcome;
    expect(o.result, IapResult.error);
    expect(o.message, contains('could not be verified'));
    expect(store.finished, isEmpty);
  });

  test('revoked (409): finished so it stops coming back', () async {
    final svc = build((_) => throw const FunctionException(
        status: 409, details: {'error': 'transaction_revoked'}));

    await svc.debugHandle([_Sk2Purchase(_xp500, '2000001300000004')]);

    expect(store.finished, ['2000001300000004']);
  });

  test('signed out: never finished, so it credits after sign-in', () async {
    final svc = build(
        (_) => FunctionResponse(status: 200, data: {'credited': true}),
        userId: null);

    await svc.debugHandle([_Sk2Purchase(_xp500, '2000001300000005')]);

    expect(store.finished, isEmpty);
  });

  test('a finish that never returns does not stall later purchases',
      () async {
    store.hangOnFinish = true;
    final svc = build((_) => FunctionResponse(
        status: 200, data: {'credited': true, 'new_balance': 1}));
    final first = svc.debugAwait(_xp500);

    await svc
        .debugHandle([_Sk2Purchase(_xp500, '2000001300000006')])
        .timeout(const Duration(seconds: 5));

    expect((await first).result, IapResult.success);
  });
}
