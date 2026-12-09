import 'dart:async';

import 'package:flutter/material.dart';

import '../config/colors.dart';
import '../models/mission_model.dart';

/// "Ends in 2d 4h" pill for a scheduled mission (migration 0068).
///
/// Renders nothing at all when the mission has no `ends_at` — which is
/// every mission that pre-dates 0068 — so an unscheduled card stays
/// pixel-identical to before. That is deliberate: the countdown is
/// additive, never a re-layout.
///
/// Three states:
///   • not started yet → "Starts in …"   (outline/neutral)
///   • running, > 1 h left → "Ends in …" (neutral, minute precision)
///   • running, ≤ 1 h left → "Ends in …" (amber, second precision)
///
/// ### Why its own ticker
/// The window gate lives in `missionClockProvider`, which ticks every
/// 30 s because it rebuilds whole lists. A countdown needs per-second
/// resolution in its last hour, and repainting the Home deck once a
/// second to get it would be wasteful. So this widget owns a local
/// timer whose period it chooses from how much time is left: 1 s inside
/// the final hour, 30 s before that. A card showing "2d 4h" has no
/// reason to wake up every second.
class MissionCountdown extends StatefulWidget {
  final MissionModel mission;

  /// Compact form drops the leading icon and tightens the padding —
  /// used on the Home card where horizontal room is scarce. The detail
  /// sheet uses the full form.
  final bool compact;

  const MissionCountdown({
    super.key,
    required this.mission,
    this.compact = false,
  });

  @override
  State<MissionCountdown> createState() => _MissionCountdownState();

  /// Human-readable remaining time, two units at most.
  ///
  ///   49 h  → "2d 1h"
  ///   5 h   → "5h 12m"
  ///   40 m  → "40m"
  ///   40 s  → "0:40"
  ///
  /// Public + static so the detail sheet can reuse the formatting
  /// without instantiating a ticker.
  static String formatLeft(Duration d) {
    final days = d.inDays;
    final hours = d.inHours % 24;
    final mins = d.inMinutes % 60;
    final secs = d.inSeconds % 60;
    if (days > 0) return hours > 0 ? '${days}d ${hours}h' : '${days}d';
    if (d.inHours > 0) return '${d.inHours}h ${mins}m';
    if (d.inMinutes > 0) {
      // Under an hour, show m:ss — the seconds are the point of the
      // urgency state and "3m" alone would look frozen for a minute.
      return '$mins:${secs.toString().padLeft(2, '0')}';
    }
    return '0:${secs.toString().padLeft(2, '0')}';
  }
}

class _MissionCountdownState extends State<MissionCountdown> {
  Timer? _timer;
  late DateTime _now;

  @override
  void initState() {
    super.initState();
    _now = DateTime.now();
    _schedule();
  }

  @override
  void didUpdateWidget(MissionCountdown old) {
    super.didUpdateWidget(old);
    // The deck recycles cards as the user swipes, so the same State can
    // be handed a different mission with a different urgency. Re-pick
    // the tick period rather than keeping the old one.
    if (old.mission.endsAt != widget.mission.endsAt ||
        old.mission.startsAt != widget.mission.startsAt) {
      _schedule();
    }
  }

  /// (Re)arm the timer at a period matched to the remaining time.
  void _schedule() {
    _timer?.cancel();
    final target = _targetInstant();
    if (target == null) return;
    final left = target.difference(DateTime.now());
    if (left.isNegative) return; // nothing left to count
    final period = left.inMinutes < 60
        ? const Duration(seconds: 1)
        : const Duration(seconds: 30);
    _timer = Timer.periodic(period, (_) {
      if (!mounted) return;
      setState(() => _now = DateTime.now());
      // Crossing the one-hour line has to upgrade 30 s → 1 s, and
      // crossing zero has to stop the timer entirely.
      final remaining = _targetInstant()?.difference(_now);
      if (remaining == null ||
          remaining.isNegative ||
          (remaining.inMinutes < 60 && period.inSeconds != 1)) {
        _schedule();
      }
    });
  }

  /// Whichever boundary we're counting toward: the start if the mission
  /// hasn't begun, otherwise the end.
  DateTime? _targetInstant() {
    final m = widget.mission;
    final start = m.startsAt;
    if (start != null && DateTime.now().isBefore(start)) return start;
    return m.endsAt;
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Theme.of so the pill rebuilds on a light/dark toggle — AppColors
    // getters read the ambient brightness and won't repaint on their
    // own without a dependency on the inherited theme.
    final theme = Theme.of(context);
    final m = widget.mission;

    final start = m.startsAt;
    final pending = start != null && _now.isBefore(start);
    final target = pending ? start : m.endsAt;
    if (target == null) return const SizedBox.shrink();

    final left = target.difference(_now);
    if (left.isNegative) {
      // Expired. The live-mission filter normally removes the card
      // before this is reachable; it's here for the 30 s window between
      // the mission ending and `missionClockProvider` noticing.
      return _pill(
        theme,
        label: 'Ended',
        color: AppColors.onSurfaceVariant,
        icon: Icons.history_rounded,
      );
    }

    final urgent = !pending && left.inMinutes < 60;
    return _pill(
      theme,
      label: '${pending ? 'Starts' : 'Ends'} in ${MissionCountdown.formatLeft(left)}',
      color: urgent ? AppColors.amber : AppColors.onSurfaceVariant,
      icon: pending ? Icons.schedule_rounded : Icons.timer_outlined,
    );
  }

  Widget _pill(
    ThemeData theme, {
    required String label,
    required Color color,
    required IconData icon,
  }) {
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: widget.compact ? 8 : 10,
        vertical: widget.compact ? 3 : 5,
      ),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!widget.compact) ...[
            Icon(icon, size: 12, color: color),
            const SizedBox(width: 5),
          ],
          Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(
              color: color,
              fontWeight: FontWeight.w800,
              fontSize: widget.compact ? 10 : 11,
              // Digits change every second in the final hour; tabular
              // figures stop the pill from twitching wider and narrower
              // as 1s become 8s.
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}
