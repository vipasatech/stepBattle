/// Rank badge diameter as a fraction of the avatar size.
const double kRankBadgeFrac = 0.35;

/// Space between the rank badge and the avatar below it.
const double kRankBadgeGap = 4;

/// How far the "You" label hangs below the avatar, as a fraction of its size.
const double kYouLabelFrac = 0.20;

/// Where the painted step-gap marking goes between #1 and #2.
///
/// The marking must not touch #2's rank badge, which floats ABOVE the
/// sprite, or the "You" label, which hangs BELOW it. When the number is
/// too long for the free road between the two, it moves beside the
/// runners (still on the cobblestone) instead of running under the badge.
class StepGapLayout {
  final double spanTop;
  final double spanBottom;

  /// Centre of the number along the road.
  final double textCentreY;

  /// Sideways shift of the number from the road's centre line.
  final double textDx;

  /// False when there is only room for the number.
  final bool showArrow;

  const StepGapLayout({
    required this.spanTop,
    required this.spanBottom,
    required this.textCentreY,
    required this.textDx,
    required this.showArrow,
  });

  factory StepGapLayout.compute({
    required double leaderTop,
    required double trailerTop,
    required double avatarSize,
    required bool leaderIsMe,
    required bool trailerOnRoadCentre,
    required double textLength,
    required double arrowHeight,
    required double stemTextPad,
    required double viewportWidth,
  }) {
    final spanTop = leaderTop +
        avatarSize +
        (leaderIsMe ? avatarSize * kYouLabelFrac + 4 : 10);
    final spanBottom =
        trailerTop - avatarSize * kRankBadgeFrac - kRankBadgeGap - 4;
    final span = spanBottom - spanTop;
    final midY = (spanTop + spanBottom) / 2;
    final fits = span >= textLength;

    return StepGapLayout(
      spanTop: spanTop,
      spanBottom: spanBottom,
      // Too long, but #2's row leaves the road centre free: start just
      // below the leader and let the number run between those runners.
      textCentreY:
          fits || trailerOnRoadCentre ? midY : spanTop + textLength / 2,
      // 5.5% keeps the digits clear of the badge and inside the road edge.
      textDx: fits || !trailerOnRoadCentre ? 0 : viewportWidth * 0.055,
      showArrow: span >= arrowHeight + textLength + stemTextPad * 2 + 8,
    );
  }
}
