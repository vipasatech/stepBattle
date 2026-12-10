import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../config/colors.dart';
import '../widgets/app_icon.dart';
import '../widgets/bottom_sheet_handle.dart';

/// One third-party asset and where it came from.
class _Credit {
  final AppIconAsset asset;
  final String where;
  final String url;

  /// The designer, as Flaticon credits them on the icon's page.
  ///
  /// `null` means we don't have it yet. Flaticon returns 403 to
  /// automated requests, so the name has to be read off the page or the
  /// download's licence file by hand. The sheet degrades to crediting
  /// Flaticon alone rather than showing a placeholder — a made-up
  /// author would be worse than an incomplete credit.
  final String? author;

  const _Credit({
    required this.asset,
    required this.where,
    required this.url,
    // No entry passes this yet — see the field doc. Kept so filling in
    // a designer's name is a one-word edit rather than a refactor.
    // ignore: unused_element_parameter
    this.author,
  });
}

const _credits = <_Credit>[
  _Credit(
    asset: AppIconAsset.mission,
    where: "Today's Mission · Featured Missions",
    url: 'https://www.flaticon.com/free-icon/mission_1628579',
  ),
  _Credit(
    asset: AppIconAsset.run,
    where: 'Track tab',
    url: 'https://www.flaticon.com/free-icon/running-man_5073994',
  ),
  _Credit(
    asset: AppIconAsset.sneaker,
    where: "Today's cell in the streak strip",
    url: 'https://www.flaticon.com/free-icon/sneaker_8160075',
  ),
];

/// Attribution for the Flaticon artwork, as the free licence requires.
///
/// Reachable from Settings → Support & About → Icon credits. It has to
/// be *visible in the product*, not just in a repo file — that's the
/// condition the free licence actually attaches.
class IconCreditsSheet extends StatelessWidget {
  const IconCreditsSheet({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Container(
      decoration: BoxDecoration(
        color: AppColors.surfaceContainer,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      ),
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BottomSheetHandle(),
          const SizedBox(height: 4),
          Text(
            'Icon credits',
            style: theme.textTheme.headlineSmall
                ?.copyWith(fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 6),
          Text(
            'Some icons in StepBattle come from Flaticon, used under '
            'their free licence.',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: AppColors.onSurfaceVariant),
          ),
          const SizedBox(height: 20),
          for (final c in _credits) ...[
            InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => launchUrl(
                Uri.parse(c.url),
                mode: LaunchMode.externalApplication,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: AppColors.primary.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Center(
                        child: AppIcon(c.asset,
                            size: 22, color: AppColors.primary),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            c.author == null
                                ? 'Icon from Flaticon'
                                : 'Icon by ${c.author}, from Flaticon',
                            style: theme.textTheme.bodyMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            c.where,
                            style: theme.textTheme.labelSmall
                                ?.copyWith(color: AppColors.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    Icon(Icons.open_in_new_rounded,
                        size: 16, color: AppColors.onSurfaceVariant),
                  ],
                ),
              ),
            ),
            if (c != _credits.last)
              Divider(
                height: 1,
                color: AppColors.outlineVariant.withValues(alpha: 0.4),
              ),
          ],
          const SizedBox(height: 18),
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => launchUrl(
              Uri.parse('https://www.flaticon.com'),
              mode: LaunchMode.externalApplication,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text(
                'www.flaticon.com',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: AppColors.primary,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
