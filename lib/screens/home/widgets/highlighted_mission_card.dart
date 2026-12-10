import 'package:flutter/material.dart';

import '../../../config/colors.dart';
import '../../../providers/mission_provider.dart';
import '../../../sheets/mission_detail_sheet.dart';
import '../../../widgets/app_icon.dart';
import '../../../widgets/mission_countdown.dart';
import '../../../widgets/premium_card.dart';
import '../../../widgets/progress_bar.dart';

/// Single featured-mission card — big title, description, XP pill,
/// progress bar, "View mission ›" affordance. Tapping opens the
/// mission-detail bottom sheet.
///
/// Rendered by:
///   • Home tab (stacked when there are multiple; via `HighlightedMissionsSection`)
///   • Missions page (full scroll list; via `MissionsPage`)
class HighlightedMissionCard extends StatelessWidget {
  final HomeMissionEntry entry;

  /// Suppresses the tap → mission-detail sheet. Used by the back
  /// cards in a stacked deck (only the front card should be tappable).
  final bool ignoreTap;

  const HighlightedMissionCard({
    super.key,
    required this.entry,
    this.ignoreTap = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mission = entry.mission;
    final fraction = entry.progress?.progressFraction ?? 0.0;

    // PremiumCard, not GlassCard — the violet-lit body Today's Mission
    // already uses. A mission card that reads as a flat grey tile next to
    // it looks disabled rather than secondary. PremiumCard documents
    // itself as a drop-in for GlassCard and draws its own violet
    // perimeter, so the explicit primary-tinted `border` GlassCard needed
    // is now redundant and removed rather than doubled up.
    Widget card = PremiumCard(
      padding: const EdgeInsets.all(16),
      borderRadius: 20,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              // Padding kept so the title's horizontal position is
              // unchanged; only the tinted backdrop is gone.
              Container(
                padding: const EdgeInsets.all(8),
                child: AppIcon(AppIconAsset.mission,
                    size: 20, color: AppColors.primary),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  mission.title,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                    horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: AppColors.tertiary.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                      color:
                          AppColors.tertiary.withValues(alpha: 0.45)),
                ),
                child: Text(
                  '+${mission.xpReward} XP',
                  style: TextStyle(
                    color: AppColors.tertiary,
                    fontFamily: 'Manrope',
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.4,
                  ),
                ),
              ),
            ],
          ),
          if (mission.description.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              mission.description,
              style: theme.textTheme.bodySmall?.copyWith(
                color: AppColors.onSurfaceVariant,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ],
          // Countdown (migration 0068). Collapses to nothing when the
          // mission has no `ends_at`, so an unscheduled card keeps its
          // exact previous layout.
          if (mission.endsAt != null || mission.startsAt != null) ...[
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerLeft,
              child: MissionCountdown(mission: mission, compact: true),
            ),
          ],
          const SizedBox(height: 14),
          StepProgressBar(progress: fraction, height: 10),
          const SizedBox(height: 8),
          Row(
            children: [
              Text(
                '${_fmt(entry.currentValue)} / ${_fmt(mission.targetValue)}',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: AppColors.onSurface,
                ),
              ),
              const Spacer(),
              Text(
                'View mission ›',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: AppColors.primary,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
        ],
      ),
    );

    if (ignoreTap) return card;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => _openDetail(context),
        child: card,
      ),
    );
  }

  void _openDetail(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => MissionDetailSheet(
        mission: entry.mission,
        progress: entry.progress,
      ),
    );
  }

  static String _fmt(int n) {
    final s = n.toString();
    final buf = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) buf.write(',');
      buf.write(s[i]);
    }
    return buf.toString();
  }
}
