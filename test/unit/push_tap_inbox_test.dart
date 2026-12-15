import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stepbattle/services/notification_service.dart';
import 'package:stepbattle/utils/push_tap_inbox.dart';

PushTap _tap(String? id, {String source = 'opened'}) =>
    PushTap(id: id, data: {'type': 'battle_invite'}, source: source);

@pragma('vm:entry-point')
Future<void> _background(RemoteMessage _) async {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late PushTapInbox inbox;
  late List<String?> got;
  void listener(PushTap t) => got.add(t.id);

  setUp(() {
    inbox = PushTapInbox();
    got = [];
  });

  test('a tap before the shell is ready is delivered once it is', () {
    inbox.add(_tap('a'));
    inbox.attach(listener);
    expect(got, ['a']);

    // A later shell must not replay it.
    inbox.detach(listener);
    inbox.attach(listener);
    expect(got, ['a']);
  });

  test('taps while the shell is mounted are delivered at once', () {
    inbox.attach(listener);
    inbox.add(_tap('a'));
    inbox.add(_tap('b'));
    expect(got, ['a', 'b']);
  });

  test('the same tap reported on both paths counts once', () {
    inbox.add(_tap('a'));
    inbox.attach(listener);
    inbox.add(_tap('a', source: 'initial'));
    expect(got, ['a']);
  });

  test('taps without an id are never mistaken for repeats', () {
    inbox.attach(listener);
    inbox.add(_tap(null));
    inbox.add(_tap(null));
    expect(got, [null, null]);
  });

  test('signed-out taps are discarded, not replayed after login', () {
    inbox.add(_tap('held'));
    inbox.setSignedIn(false);
    inbox.add(_tap('while out'));
    inbox.setSignedIn(true);
    inbox.attach(listener);
    inbox.add(_tap('while out', source: 'initial'));
    expect(got, isEmpty);

    inbox.add(_tap('after login'));
    expect(got, ['after login']);
  });

  test('an old shell going away does not disconnect the new one', () {
    final second = <String?>[];
    void newer(PushTap t) => second.add(t.id);
    inbox.attach(listener);
    inbox.attach(newer);
    inbox.detach(listener);
    inbox.add(_tap('a'));
    expect(second, ['a']);
  });

  // The reported bug, through the real Firebase plugin code: the tap event
  // arrives from iOS during the splash, before MainShell exists.
  test('a tap that launches the app survives until the shell mounts',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    // Same order as main().
    NotificationService.startPushTapCapture();
    FirebaseMessaging.onBackgroundMessage(_background);

    const channel = 'plugins.flutter.io/firebase_messaging';
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
      channel,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('Messaging#onMessageOpenedApp', {
          'messageId': 'm1',
          'data': {'type': 'battle_invite', 'battle_id': 'b1'},
        }),
      ),
      (_) {},
    );
    await pumpEventQueue();

    // What MainShell used to do: start listening only now.
    final late = <RemoteMessage>[];
    final sub = FirebaseMessaging.onMessageOpenedApp.listen(late.add);
    await pumpEventQueue();
    await sub.cancel();
    expect(late, isEmpty, reason: 'the old approach misses the tap');

    final routes = <String?>[];
    NotificationService.pushTaps
        .attach((t) => routes.add(NotificationService.extractRoute(t.data)));
    expect(routes, ['/battles']);
  });
}
