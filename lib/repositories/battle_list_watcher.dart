import 'dart:async';

import '../models/battle_model.dart';

/// Drives the user's live battle list from TWO realtime sources:
///
///   1. the user's OWN `battle_participants` rows — joins, leaves,
///      invites, and their own step syncs; and
///   2. EVERY participant row of the user's currently ACTIVE battles —
///      so an opponent's step sync shows up on Home and the Battles tab
///      within about a second.
///
/// Before (2) existed, the list only refetched when the user's own row
/// changed. An opponent's new count sat unseen until the user walked,
/// pulled to refresh or resumed the app — the "opponent steps lag"
/// testers reported. The arena never had this problem because it
/// streams by `battle_id`.
///
/// Both sources feed one trailing debounce, so a sync that touches the
/// user's own row (seen by both streams) still costs a single refetch.
/// Refetches never overlap: a trigger that lands mid-fetch queues one
/// more pass, which keeps emits in order.
class BattleListWatcher {
  BattleListWatcher._();

  static Stream<List<BattleModel>> watch({
    required Stream<List<Map<String, dynamic>>> Function() ownRows,
    required Stream<Object?> Function(List<String> activeBattleIds) peerRows,
    required Future<List<BattleModel>?> Function(List<String> battleIds)
        resolve,
    List<BattleModel>? cached,
    Duration debounce = const Duration(milliseconds: 500),
  }) {
    final controller = StreamController<List<BattleModel>>();
    StreamSubscription<List<Map<String, dynamic>>>? ownSub;
    StreamSubscription<Object?>? peerSub;
    Timer? timer;
    var ownBattleIds = <String>[];
    var haveOwn = false;
    var peerIds = <String>{};
    var running = false;
    var dirty = false;
    var closed = false;
    // Declared ahead so [updatePeers] can schedule a refetch.
    late final void Function() kick;

    void updatePeers(List<BattleModel> battles) {
      final next = {
        for (final b in battles)
          if (b.status == BattleStatus.active) b.battleId,
      };
      if (next.length == peerIds.length && next.containsAll(peerIds)) return;
      peerIds = next;
      unawaited(peerSub?.cancel());
      peerSub = null;
      if (next.isEmpty) return;
      final ids = next.toList()..sort();
      peerSub = peerRows(ids).listen((_) => kick(), onError: (_) {});
    }

    Future<void> run() async {
      if (!haveOwn) return;
      if (running) {
        dirty = true;
        return;
      }
      running = true;
      try {
        do {
          dirty = false;
          final result = await resolve(List.of(ownBattleIds));
          if (closed) return;
          if (result != null) {
            controller.add(result);
            updatePeers(result);
          }
        } while (dirty && !closed);
      } finally {
        running = false;
      }
    }

    kick = () {
      if (closed) return;
      timer?.cancel();
      timer = Timer(debounce, () => unawaited(run()));
    };

    controller.onListen = () {
      if (cached != null && cached.isNotEmpty) controller.add(cached);
      ownSub = ownRows().listen(
        (rows) {
          ownBattleIds =
              rows.map((r) => r['battle_id'] as String).toSet().toList();
          haveOwn = true;
          kick();
        },
        onError: (_) {},
      );
    };

    controller.onCancel = () async {
      closed = true;
      timer?.cancel();
      await ownSub?.cancel();
      await peerSub?.cancel();
      ownSub = null;
      peerSub = null;
    };

    return controller.stream;
  }
}
