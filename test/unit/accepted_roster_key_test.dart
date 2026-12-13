import 'package:flutter_test/flutter_test.dart';
import 'package:stepbattle/models/battle_model.dart';
import 'package:stepbattle/providers/battle_provider.dart';

/// Pins [acceptedRosterKey], which is the whole mechanism behind the
/// battle-ground arena no longer blinking once per step refresh.
///
/// The bug it replaced is worth restating, because the code carried a
/// comment asserting the behaviour it did not have.
/// `battleParticipantGoalsProvider` opened with
/// `await ref.watch(battleDetailProvider(id).future)`, under a comment
/// claiming step-count emissions did not retrigger it. They did:
/// `watch(provider.future)` depends on the PROVIDER, and
/// `battleDetailProvider` is a realtime stream that emits on every step
/// change. So each emission reloaded the goals provider into
/// `AsyncLoading`, and the arena renders `loading` as a FULL-SCREEN
/// shimmer — the entire arena blinked off and on, once per tick.
///
/// The fix selects the battle down to this key before registering the
/// dependency. Which makes the first test below the load-bearing one:
/// if steps change and the key moves, the blink is back.
void main() {
  BattleParticipant p(
    String id, {
    ParticipantInviteStatus status = ParticipantInviteStatus.accepted,
    int steps = 0,
  }) =>
      BattleParticipant(
        userId: id,
        displayName: id,
        currentSteps: steps,
        inviteStatus: status,
      );

  group('acceptedRosterKey', () {
    test('is UNCHANGED when only step counts move', () {
      final before = [p('bbb', steps: 3438), p('aaa', steps: 3275)];
      final after = [p('bbb', steps: 9999), p('aaa', steps: 8432)];

      expect(acceptedRosterKey(before), acceptedRosterKey(after),
          reason: 'this equality is what stops Riverpod reloading the goals '
              'provider on every step tick — if it breaks, the arena '
              'blinks once per refresh again');
    });

    test('is unchanged when the payload reorders the same people', () {
      expect(
        acceptedRosterKey([p('aaa'), p('bbb'), p('ccc')]),
        acceptedRosterKey([p('ccc'), p('aaa'), p('bbb')]),
        reason: 'realtime does not guarantee participant order, so an '
            'unsorted join would churn the key on a pure reordering',
      );
    });

    test('deduplicates a repeated user id', () {
      expect(acceptedRosterKey([p('aaa'), p('aaa'), p('bbb')]), 'aaa,bbb');
    });

    test('CHANGES when someone accepts into the battle', () {
      final before = acceptedRosterKey([p('aaa'), p('bbb')]);
      final after = acceptedRosterKey([p('aaa'), p('bbb'), p('ccc')]);

      expect(after, isNot(before),
          reason: 'a genuine roster change MUST still refetch the goals — '
              'the fix must not over-filter into staleness');
    });

    test('CHANGES when someone leaves the battle', () {
      expect(
        acceptedRosterKey([p('aaa'), p('bbb')]),
        isNot(acceptedRosterKey([p('aaa')])),
      );
    });

    test('CHANGES when a pending invite is accepted', () {
      final pending = acceptedRosterKey(
        [p('aaa'), p('bbb', status: ParticipantInviteStatus.pending)],
      );
      final accepted = acceptedRosterKey([p('aaa'), p('bbb')]);

      expect(accepted, isNot(pending));
    });

    test('counts only accepted participants', () {
      final key = acceptedRosterKey([
        p('aaa'),
        p('bbb', status: ParticipantInviteStatus.pending),
        p('ccc', status: ParticipantInviteStatus.rejected),
      ]);

      expect(key, 'aaa',
          reason: 'goals are fetched for people actually in the battle');
    });

    test('is empty for null, empty, and nobody-accepted', () {
      expect(acceptedRosterKey(null), '');
      expect(acceptedRosterKey(const []), '');
      expect(
        acceptedRosterKey([p('aaa', status: ParticipantInviteStatus.pending)]),
        '',
        reason: 'the provider short-circuits on an empty key, so these three '
            'must agree',
      );
    });

    test('round-trips through the split the provider does', () {
      // The provider rebuilds its userIds with `rosterKey.split(',')`.
      // Participant ids are UUIDs, so the separator cannot appear inside
      // one -- but the round-trip is what the provider relies on, so it
      // is asserted rather than assumed.
      final ids = ['3465d428', '6ecd04ef', 'a0b9e39d'];
      final key = acceptedRosterKey(ids.map(p).toList());

      expect(key.split(','), ids..sort());
    });
  });
}
