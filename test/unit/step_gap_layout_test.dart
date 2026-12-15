import 'package:flutter_test/flutter_test.dart';
import 'package:stepbattle/screens/battle_ground/widgets/step_gap_layout.dart';

void main() {
  const w = 402.0, size = w * 0.14, textLen = 50.0, textAcross = 18.0;

  StepGapLayout at(double gap, {bool me = false, bool centre = true}) =>
      StepGapLayout.compute(
        leaderTop: 100,
        trailerTop: 100 + gap,
        avatarSize: size,
        leaderIsMe: me,
        trailerOnRoadCentre: centre,
        textLength: textLen,
        arrowHeight: w * 0.06,
        stemTextPad: 6,
        viewportWidth: w,
      );

  test('never touches the #2 badge or the leader label, at any gap', () {
    const badge = size * kRankBadgeFrac;
    // Runners closer than size + 8 share a row, so that is the smallest gap.
    for (var gap = size + 8; gap < 900; gap += 1) {
      for (final me in [false, true]) {
        final l = at(gap, me: me);
        final badgeBottom = 100 + gap - kRankBadgeGap;
        final badgeTop = badgeBottom - badge;
        final clearsBelow = l.textCentreY + textLen / 2 <= badgeTop;
        final clearsBeside = l.textDx - textAcross / 2 >= badge / 2;
        expect(clearsBelow || clearsBeside, isTrue, reason: 'gap $gap');
        if (l.textDx == 0) {
          final labelBottom = 100 + size + (me ? size * kYouLabelFrac : 0);
          expect(l.textCentreY - textLen / 2, greaterThan(labelBottom));
        }
        // Road half-width is ~31 of 402.
        expect(l.textDx + textAcross / 2, lessThanOrEqualTo(w * 31.5 / 402));
        if (l.showArrow) expect(l.spanBottom, lessThan(badgeTop));
      }
    }
  });

  test('close race moves the number aside, wide gap keeps the arrow', () {
    expect(at(98).textDx, greaterThan(0));
    expect(at(98).showArrow, isFalse);
    expect(at(320).textDx, 0);
    expect(at(320).showArrow, isTrue);
  });

  test('shared #2 row: number stays centred and starts below the leader', () {
    final l = at(70, centre: false);
    expect(l.textDx, 0);
    expect(l.textCentreY - textLen / 2, closeTo(l.spanTop, 0.001));
  });
}
