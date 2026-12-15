import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:stepbattle/models/notification_model.dart';
import 'package:stepbattle/providers/auth_provider.dart';
import 'package:stepbattle/providers/battle_provider.dart';
import 'package:stepbattle/providers/clan_provider.dart';
import 'package:stepbattle/providers/friend_provider.dart';
import 'package:stepbattle/providers/notification_provider.dart';
import 'package:stepbattle/sheets/notifications_sheet.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

User _user(String id) => User(
      id: id,
      appMetadata: const {},
      userMetadata: const {},
      aud: 'authenticated',
      createdAt: '2026-01-01T00:00:00Z',
    );

NotificationModel _n(String id, {bool read = false}) => NotificationModel(
      id: id,
      userId: 'u1',
      type: NotificationType.levelUp,
      title: 'Title $id',
      body: 'Body',
      read: read,
      createdAt: DateTime.now(),
    );

Future<void> _tick() => Future<void>.delayed(const Duration(milliseconds: 5));

void main() {
  late StreamController<User?> auth;
  late StreamController<List<NotificationModel>> live;
  late Completer<void> save;

  List<Override> overrides() => [
        authStateProvider.overrideWith((ref) => auth.stream),
        notificationsProvider.overrideWith((ref) => live.stream),
        markAllReadWriterProvider.overrideWithValue((_) => save.future),
      ];

  setUp(() {
    auth = StreamController<User?>.broadcast();
    live = StreamController<List<NotificationModel>>.broadcast();
    save = Completer<void>();
  });
  tearDown(() {
    auth.close();
    live.close();
  });

  Future<ProviderContainer> open() async {
    final c = ProviderContainer(overrides: overrides());
    addTearDown(c.dispose);
    c.listen(unreadNotificationCountProvider, (_, __) {});
    c.listen(locallyReadNotificationsProvider, (_, __) {});
    auth.add(_user('u1'));
    live.add([_n('a'), _n('b')]);
    await _tick();
    expect(c.read(unreadNotificationCountProvider), 2);
    return c;
  }

  Future<bool> tap(ProviderContainer c) =>
      c.read(locallyReadNotificationsProvider.notifier).markAllRead();

  group('mark all as read', () {
    test('clears on tap, before the save or the live list catches up',
        () async {
      final c = await open();
      final result = tap(c);
      expect(c.read(unreadNotificationCountProvider), 0);
      // The raw list, which drives the invite toasts, is untouched.
      expect(
          c.read(notificationsProvider).requireValue.every((n) => !n.read),
          isTrue);
      save.complete();
      expect(await result, isTrue);
      expect(c.read(unreadNotificationCountProvider), 0);
    });

    test('restores the dots when the save fails', () async {
      final c = await open();
      final result = tap(c);
      save.completeError(const SocketException('offline'));
      expect(await result, isFalse);
      expect(c.read(unreadNotificationCountProvider), 2);
    });

    test('a notification arriving mid-tap stays unread', () async {
      final c = await open();
      final result = tap(c);
      live.add([_n('new'), _n('a'), _n('b')]);
      await _tick();
      expect(c.read(unreadNotificationCountProvider), 1);
      save.complete();
      await result;
      expect(c.read(unreadNotificationCountProvider), 1);
    });

    test('nothing carries over to another account', () async {
      final c = await open();
      final result = tap(c);
      expect(c.read(locallyReadNotificationsProvider), {'a', 'b'});
      auth.add(_user('u2'));
      await _tick();
      expect(c.read(locallyReadNotificationsProvider), isEmpty);
      save.completeError(const SocketException('offline'));
      expect(await result, isFalse);
      expect(c.read(locallyReadNotificationsProvider), isEmpty);
    });
  });

  testWidgets('the sheet shows a failed save, then clears it',
      (tester) async {
    // Created here so it runs on the test's fake clock.
    save = Completer<void>();
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ...overrides(),
        incomingBattleInvitesProvider
            .overrideWith((ref) => Stream.value(const [])),
        incomingClanInvitesProvider
            .overrideWith((ref) => Stream.value(const [])),
        incomingRequestsProvider.overrideWithValue(const AsyncData([])),
      ],
      child: const MaterialApp(home: Scaffold(body: NotificationsSheet())),
    ));
    auth.add(_user('u1'));
    live.add([_n('a'), _n('b')]);
    await tester.pumpAndSettle();
    final button = find.text('Mark all as read');
    final error = find.textContaining("Couldn't mark as read");
    expect(button, findsOneWidget);
    final buttonRight = tester
        .getTopRight(find.ancestor(of: button, matching: find.byType(TextButton)))
        .dx;
    expect(buttonRight, 800 - 12);

    await tester.tap(button);
    await tester.pump();
    expect(button, findsNothing);
    save.completeError(const SocketException('offline'));
    await tester.pumpAndSettle();
    expect(button, findsOneWidget);
    expect(error, findsOneWidget);

    // The live list catches up, then a new one arrives: no stale error.
    live.add([_n('a', read: true), _n('b', read: true)]);
    await tester.pumpAndSettle();
    live.add([_n('c'), _n('a', read: true), _n('b', read: true)]);
    await tester.pumpAndSettle();
    expect(button, findsOneWidget);
    expect(error, findsNothing);

    save = Completer<void>()..complete();
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(button, findsNothing);
    expect(error, findsNothing);
  });

  // The reported bug, end to end: the real provider and the real Supabase
  // client against a local server whose reload fails once after a drop.
  test('the list recovers after a failed reload', () async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    final rows = [
      for (final id in ['a', 'b'])
        {
          'id': id,
          'user_id': 'u1',
          'type': 'level_up',
          'read': false,
          'created_at': '2026-12-15T00:00:00Z',
        }
    ];
    var failReload = false;
    var failures = 0;
    WebSocket? socket;
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) async {
      if (WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = socket = await WebSocketTransformer.upgrade(req);
        ws.listen((m) {
          final msg = jsonDecode(m as String) as Map;
          final changes = msg['event'] == 'phx_join'
              ? (msg['payload']['config']['postgres_changes'] as List)
              : const [];
          ws.add(jsonEncode({
            'topic': msg['topic'],
            'event': 'phx_reply',
            'ref': msg['ref'],
            'payload': {
              'status': 'ok',
              'response': {
                'postgres_changes': [
                  for (final c in changes) {...c as Map, 'id': 1}
                ]
              },
            },
          }));
        });
        return;
      }
      await req.drain<void>();
      req.response.headers.contentType = ContentType.json;
      if (req.method == 'PATCH') {
        for (final r in rows) {
          r['read'] = true;
        }
        req.response.statusCode = 204;
      } else if (failReload) {
        failReload = false;
        failures++;
        req.response.statusCode = 401;
        req.response.write('{"code":"PGRST303","message":"JWT expired"}');
      } else {
        req.response.write(jsonEncode(rows));
      }
      await req.response.close();
    });
    await Supabase.initialize(
      url: 'http://127.0.0.1:${server.port}',
      anonKey: 'k',
      debug: false,
      authOptions: const FlutterAuthClientOptions(
        localStorage: EmptyLocalStorage(),
        detectSessionInUri: false,
      ),
    );
    final c = ProviderContainer(
        overrides: [authStateProvider.overrideWith((ref) => auth.stream)]);
    addTearDown(() async {
      c.dispose();
      await Supabase.instance.dispose();
      await server.close(force: true);
    });
    c.listen(notificationsProvider, (_, __) {});
    auth.add(_user('u1'));

    Future<void> until(bool Function() ok) async {
      final limit = DateTime.now().add(const Duration(seconds: 15));
      while (!ok()) {
        if (DateTime.now().isAfter(limit)) fail('timed out');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }

    int? unreadInLiveList() => c
        .read(notificationsProvider)
        .valueOrNull
        ?.where((n) => !n.read)
        .length;

    await until(() => unreadInLiveList() == 2 && socket != null);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    // Every reconnect path reloads, so fail whichever reload comes first.
    failReload = true;
    await socket!.close();
    await until(() => failures == 1);
    await markAllNotificationsRead('u1');
    await until(() => unreadInLiveList() == 0);
  }, timeout: const Timeout(Duration(seconds: 60)));
}
