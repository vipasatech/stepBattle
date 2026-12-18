import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:stepbattle/models/battle_model.dart';
import 'package:stepbattle/repositories/battle_list_watcher.dart';

BattleModel _battle(String id, BattleStatus status, int opponentSteps) =>
    BattleModel(
      battleId: id,
      type: BattleType.oneVsOne,
      status: status,
      participants: [
        const BattleParticipant(userId: 'me', displayName: 'Me'),
        BattleParticipant(
            userId: 'opp', displayName: 'Opp', currentSteps: opponentSteps),
      ],
      startTime: DateTime(2026, 12, 18),
      endTime: DateTime(2026, 12, 19),
      durationDays: 1,
      xpReward: 100,
      createdBy: 'me',
      createdAt: DateTime(2026, 12, 18),
    );

/// A fake "server": what the battles JOIN returns, and the two realtime
/// sources as controllers the test pushes into.
class _Harness {
  final own = StreamController<List<Map<String, dynamic>>>.broadcast();
  final peerControllers = <List<String>, StreamController<Object?>>{};
  final peerSubscribedWith = <List<String>>[];
  var opponentSteps = 0;
  var status = BattleStatus.active;
  var resolveCalls = 0;
  Completer<void>? holdResolve;

  Stream<List<BattleModel>> watch() => BattleListWatcher.watch(
        debounce: const Duration(milliseconds: 20),
        ownRows: () => own.stream,
        peerRows: (ids) {
          peerSubscribedWith.add(ids);
          final c = StreamController<Object?>.broadcast();
          peerControllers[ids] = c;
          return c.stream;
        },
        resolve: (ids) async {
          resolveCalls++;
          final hold = holdResolve;
          if (hold != null) await hold.future;
          return [
            for (final id in ids) _battle(id, status, opponentSteps),
          ];
        },
      );

  void opponentSyncs(int steps, String battleId) {
    opponentSteps = steps;
    peerControllers.entries
        .firstWhere((e) => e.key.contains(battleId))
        .value
        .add([
      {'battle_id': battleId, 'user_id': 'opp', 'current_steps': steps}
    ]);
  }
}

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 80));

int _oppSteps(List<BattleModel> list) => list.first.participants
    .firstWhere((p) => p.userId == 'opp')
    .currentSteps;

void main() {
  test('opponent step sync reaches the list without the user syncing',
      () async {
    final h = _Harness();
    final emits = <List<BattleModel>>[];
    final sub = h.watch().listen(emits.add);

    h.own.add([
      {'battle_id': 'b1', 'user_id': 'me'}
    ]);
    await _settle();
    expect(_oppSteps(emits.last), 0);
    expect(h.peerSubscribedWith, [
      ['b1']
    ]);

    // Only the OPPONENT's row changes. Before the fix nothing listened
    // for this, so the list stayed at 0 until the user's own sync.
    h.opponentSyncs(3916, 'b1');
    await _settle();
    expect(_oppSteps(emits.last), 3916);

    await sub.cancel();
  });

  test('own + opponent events in one window cost a single refetch', () async {
    final h = _Harness();
    final sub = h.watch().listen((_) {});
    h.own.add([
      {'battle_id': 'b1', 'user_id': 'me'}
    ]);
    await _settle();
    final before = h.resolveCalls;

    h.own.add([
      {'battle_id': 'b1', 'user_id': 'me'}
    ]);
    h.opponentSyncs(500, 'b1');
    await _settle();

    expect(h.resolveCalls - before, 1);
    await sub.cancel();
  });

  test('only ACTIVE battles are watched, and finishing one unsubscribes',
      () async {
    final h = _Harness()..status = BattleStatus.pending;
    final sub = h.watch().listen((_) {});
    h.own.add([
      {'battle_id': 'b1', 'user_id': 'me'}
    ]);
    await _settle();
    expect(h.peerSubscribedWith, isEmpty, reason: 'pending is not live');

    h.status = BattleStatus.active;
    h.own.add([
      {'battle_id': 'b1', 'user_id': 'me'}
    ]);
    await _settle();
    expect(h.peerSubscribedWith, [
      ['b1']
    ]);

    h.status = BattleStatus.completed;
    h.own.add([
      {'battle_id': 'b1', 'user_id': 'me'}
    ]);
    await _settle();
    expect(h.peerControllers[h.peerSubscribedWith.last]!.hasListener, isFalse);
    await sub.cancel();
  });

  test('an unchanged active set does not resubscribe', () async {
    final h = _Harness();
    final sub = h.watch().listen((_) {});
    h.own.add([
      {'battle_id': 'b1', 'user_id': 'me'}
    ]);
    await _settle();
    for (var i = 0; i < 3; i++) {
      h.opponentSyncs(100 * i, 'b1');
      await _settle();
    }
    expect(h.peerSubscribedWith.length, 1);
    await sub.cancel();
  });

  test('a trigger during a slow refetch runs once more, in order', () async {
    final h = _Harness();
    final emits = <int>[];
    final sub = h.watch().listen((l) => emits.add(_oppSteps(l)));
    h.own.add([
      {'battle_id': 'b1', 'user_id': 'me'}
    ]);
    await _settle();

    h.holdResolve = Completer<void>();
    h.opponentSyncs(10, 'b1');
    await _settle(); // refetch #1 now blocked
    h.opponentSyncs(20, 'b1');
    await _settle(); // queued, not overlapping
    h.holdResolve!.complete();
    h.holdResolve = null;
    await _settle();

    expect(emits.last, 20);
    expect(emits, orderedEquals([...emits]..sort()));
    await sub.cancel();
  });

  test('cancelling tears down both realtime subscriptions', () async {
    final h = _Harness();
    final sub = h.watch().listen((_) {});
    h.own.add([
      {'battle_id': 'b1', 'user_id': 'me'}
    ]);
    await _settle();
    await sub.cancel();

    expect(h.own.hasListener, isFalse);
    expect(h.peerControllers.values.single.hasListener, isFalse);
  });
}
