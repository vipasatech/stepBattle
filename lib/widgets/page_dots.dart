import 'package:flutter/material.dart';

import '../config/colors.dart';

/// The pill-and-dots page indicator used under horizontally paged
/// strips — the Home streak strip's week pager and the Profile
/// trendline's week pager.
///
/// Shared rather than copied so the two cannot drift apart: the
/// trendline's pager exists specifically because it should read as the
/// same control as the calendar's, so a second set of magic numbers
/// would be a bug waiting to happen.
///
/// The active dot widens to a 14 dp pill instead of changing size, so
/// the row's height never changes and nothing below it reflows while
/// the animation runs.
class PageDots extends StatelessWidget {
  /// Total number of pages.
  final int count;

  /// Zero-based index of the page currently on screen.
  final int active;

  const PageDots({super.key, required this.count, required this.active});

  @override
  Widget build(BuildContext context) {
    // Establishes the dependency that makes this rebuild on a
    // light/dark toggle. The colours below come from AppColors, which
    // is not an InheritedWidget, so without this the dots keep their
    // previous-theme colour until something else forces a rebuild.
    // The private version this replaced had that bug; it is not
    // carried forward.
    Theme.of(context);

    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (int i = 0; i < count; i++)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 3),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 220),
              width: i == active ? 14 : 6,
              height: 6,
              decoration: BoxDecoration(
                color: i == active
                    ? AppColors.primary
                    : AppColors.outlineVariant.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(3),
              ),
            ),
          ),
      ],
    );
  }
}
