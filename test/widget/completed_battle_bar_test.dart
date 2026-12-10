import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stepbattle/models/battle_model.dart';
import 'package:stepbattle/screens/battles/widgets/battle_card.dart';
import 'package:stepbattle/widgets/dual_fill_bar.dart';

import '../helpers/test_helpers.dart';

/// Pulls the two gradient fills out of a rendered [DualFillBar] by the
/// colour each one starts on, so a test can read both the laid-out width
/// and the alpha without the widget exposing keys it doesn't otherwise
/// need.
Finder _fillStartingWith(Color base) {
  return find.byWidgetPredicate((w) {
    if (w is! DecoratedBox) return false;
    final d = w.decoration;
    if (d is! BoxDecoration) return false;
    final g = d.gradient;
    if (g is! LinearGradient || g.colors.isEmpty) return false;
    final c = g.colors.first;
    return c.r == base.r && c.g == base.g && c.b == base.b;
  });
}

const _amberBase = Color(0xFFF59E0B);

BattleModel _completed1v1({required int mine, required int theirs}) {
  return BattleModel(
    battleId: 'b-complete',
    type: BattleType.oneVsOne,
    status: BattleStatus.completed,
    participants: [
      BattleParticipant(userId: 'u1', displayName: 'Me', currentSteps: mine),
      BattleParticipant(
          userId: 'u2', displayName: 'Sanvith', currentSteps: theirs),
    ],
    startTime: DateTime(2026, 12, 9),
    endTime: DateTime(2026, 12, 9, 23, 59),
    durationDays: 1,
    xpReward: 100,
    createdBy: 'u1',
    createdAt: DateTime(2026, 12, 9),
    winnerId: mine >= theirs ? 'u1' : 'u2',
  );
}

void main() {
  group('DualFillBar fade', () {
    testWidgets('full strength by default', (tester) async {
      await tester.pumpWidget(createTestScaffold(
        const SizedBox(
          width: 300,
          child: DualFillBar(yourSteps: 7000, opponentSteps: 3000),
        ),
      ));
      await tester.pumpAndSettle();

      final box = tester.widget<DecoratedBox>(_fillStartingWith(_amberBase));
      final g = (box.decoration as BoxDecoration).gradient as LinearGradient;
      expect(g.colors.first.a, closeTo(1.0, 0.001));
    });

    testWidgets('fade lowers the fill alpha without touching the ratio',
        (tester) async {
      await tester.pumpWidget(createTestScaffold(
        const SizedBox(
          width: 300,
          child: DualFillBar(
            yourSteps: 7000,
            opponentSteps: 3000,
            height: 10,
            fade: 0.7,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final box = tester.widget<DecoratedBox>(_fillStartingWith(_amberBase));
      final g = (box.decoration as BoxDecoration).gradient as LinearGradient;
      expect(g.colors.first.a, closeTo(0.7, 0.001));

      // 7000 of 10000 — the split must still land at 70 % of the track.
      expect(
        tester.getSize(_fillStartingWith(_amberBase)).width,
        closeTo(90, 0.5),
      );
    });

    testWidgets('no fills at all before either side has stepped',
        (tester) async {
      await tester.pumpWidget(createTestScaffold(
        const SizedBox(
          width: 300,
          child: DualFillBar(yourSteps: 0, opponentSteps: 0),
        ),
      ));
      await tester.pumpAndSettle();

      expect(_fillStartingWith(_amberBase), findsNothing);
    });
  });

  group('completed 1v1 card', () {
    testWidgets('freezes the bar at the split the battle ended on',
        (tester) async {
      await tester.pumpWidget(createTestScaffold(
        SingleChildScrollView(
          child: BattleCard(
            battle: _completed1v1(mine: 2535, theirs: 1054),
            currentUserId: 'u1',
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final bar = tester.widget<DualFillBar>(find.byType(DualFillBar));
      expect(bar.yourSteps, 2535);
      expect(bar.opponentSteps, 1054);
      expect(bar.fade, 0.7);
      expect(bar.height, 10);
    });

    testWidgets('a win and the mirrored loss no longer draw the same bar',
        (tester) async {
      Future<double> amberWidthFor(String uid) async {
        await tester.pumpWidget(createTestScaffold(
          SingleChildScrollView(
            child: BattleCard(
              battle: _completed1v1(mine: 2535, theirs: 1054),
              currentUserId: uid,
            ),
          ),
        ));
        await tester.pumpAndSettle();
        return tester.getSize(_fillStartingWith(_amberBase)).width;
      }

      // u1 won 2535-1054; from u2's seat the same battle is 1054-2535.
      // Before this change both drew one flat full-width Container.
      final asWinner = await amberWidthFor('u1');
      final asLoser = await amberWidthFor('u2');

      expect(asWinner, lessThan(asLoser));
    });
  });
}
