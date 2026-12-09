import 'package:flutter/material.dart';

/// The custom PNG glyphs in `assets/icons/`, rendered so they sit
/// interchangeably with a Material [Icon].
///
/// ### Why this exists rather than a bare `ImageIcon`
///
/// A Material icon is drawn in a 24dp em box with the artwork inset
/// about 2dp on every side — the live area is roughly 83% of the
/// nominal size. Flaticon art has no such convention: measured on the
/// three files we shipped, `mission.png` bleeds to 100% of its canvas,
/// `running-man.png` to 95%, `sneaker.png` to 88%.
///
/// So `ImageIcon(size: 20)` dropped in where `Icon(size: 20)` used to be
/// renders artwork ~20% larger than its neighbours, and reads as
/// heavier and misaligned even though the numbers match.
///
/// [AppIcon] fixes that by keeping the LAYOUT box at exactly [size] —
/// so nothing reflows at any call site — while scaling the artwork
/// inside it to the Material live area. The factor is derived from each
/// file's measured alpha bounding box, not eyeballed; re-measure with
/// the snippet in `assets/icons/README.md` if a file is ever replaced.
enum AppIconAsset {
  /// Target-and-arrow. Used for both Today's Mission and Featured
  /// Missions — one mission glyph across the app.
  mission('assets/icons/mission.png', 1.00),

  /// Running figure. The Track tab in the bottom nav.
  run('assets/icons/running-man.png', 0.95),

  /// Sneaker. Not currently mounted anywhere — kept declared so it is
  /// bundled and ready.
  sneaker('assets/icons/sneaker.png', 0.88);

  const AppIconAsset(this.path, this.fillRatio);

  /// Asset path, as declared in `pubspec.yaml`.
  final String path;

  /// Fraction of the source canvas the artwork actually covers, from
  /// its alpha bounding box. 1.00 means full bleed.
  final double fillRatio;

  /// Multiplier that brings this art to the Material live area.
  double get opticalScale => _materialLiveArea / fillRatio;
}

/// Material's glyph live area: a 20dp drawing in a 24dp box.
const double _materialLiveArea = 20 / 24;

class AppIcon extends StatelessWidget {
  final AppIconAsset asset;

  /// Nominal size, read the same way [Icon.size] is — this is the
  /// widget's layout footprint, not the artwork's drawn size. Falls
  /// back to the ambient [IconTheme], then to 24, exactly like [Icon].
  final double? size;

  /// Tint. The assets are single-colour alpha masks, so this replaces
  /// their colour outright (srcIn). Falls back to the ambient
  /// [IconTheme] colour.
  final Color? color;

  /// Mirrors [Icon.semanticLabel].
  final String? semanticLabel;

  const AppIcon(
    this.asset, {
    super.key,
    this.size,
    this.color,
    this.semanticLabel,
  });

  @override
  Widget build(BuildContext context) {
    final iconTheme = IconTheme.of(context);
    final box = size ?? iconTheme.size ?? 24.0;
    final tint = color ?? iconTheme.color;

    return SizedBox(
      // Layout box stays at the nominal size so swapping an Icon for an
      // AppIcon never shifts a row by a pixel.
      width: box,
      height: box,
      child: Center(
        child: ImageIcon(
          AssetImage(asset.path),
          size: box * asset.opticalScale,
          color: tint,
          semanticLabel: semanticLabel,
        ),
      ),
    );
  }
}
