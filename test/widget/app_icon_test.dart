import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stepbattle/widgets/app_icon.dart';

/// `AppIcon` exists to make a full-bleed PNG sit at the same optical
/// weight as the Material glyph it replaced, WITHOUT changing the
/// layout footprint. Both halves of that are worth pinning: a
/// regression in the first looks wrong, a regression in the second
/// reflows every row the icon sits in.
void main() {
  Future<void> pump(WidgetTester tester, Widget child) =>
      tester.pumpWidget(MaterialApp(home: Scaffold(body: Center(child: child))));

  group('layout footprint is exactly the nominal size', () {
    testWidgets('a full-bleed asset still occupies its nominal box',
        (tester) async {
      await pump(tester, const AppIcon(AppIconAsset.mission, size: 20));
      // The outer box — what neighbouring widgets lay out against.
      final box = tester.getSize(
        find.ancestor(
          of: find.byType(ImageIcon),
          matching: find.byType(SizedBox),
        ).first,
      );
      expect(box, const Size(20, 20),
          reason: 'swapping Icon -> AppIcon must not shift any row');
    });

    testWidgets('matches the Icon it replaces', (tester) async {
      await pump(tester, const Icon(Icons.flag_rounded, size: 20));
      final iconSize = tester.getSize(find.byType(Icon));
      await pump(tester, const AppIcon(AppIconAsset.mission, size: 20));
      final appIconSize = tester.getSize(find.byType(AppIcon));
      expect(appIconSize, iconSize);
    });
  });

  group('artwork is scaled to the Material live area', () {
    test('a 100%-bleed asset is shrunk to 20-in-24', () {
      expect(AppIconAsset.mission.opticalScale, closeTo(20 / 24, 0.001));
    });

    test('a less-full asset is shrunk less', () {
      expect(AppIconAsset.run.opticalScale,
          greaterThan(AppIconAsset.mission.opticalScale));
      expect(AppIconAsset.sneaker.opticalScale,
          greaterThan(AppIconAsset.run.opticalScale));
    });

    test('nothing is ever scaled UP past its box', () {
      for (final a in AppIconAsset.values) {
        expect(a.opticalScale, lessThanOrEqualTo(1.0),
            reason: '${a.name} would overflow its layout box');
        expect(a.fillRatio, greaterThan(0),
            reason: '${a.name} fillRatio must be measured, not zero');
      }
    });

    testWidgets('the drawn glyph is smaller than the box it sits in',
        (tester) async {
      await pump(tester, const AppIcon(AppIconAsset.mission, size: 24));
      final glyph = tester.getSize(find.byType(ImageIcon));
      expect(glyph.width, lessThan(24));
      expect(glyph.width, closeTo(24 * (20 / 24), 0.01));
    });
  });

  group('theming', () {
    testWidgets('inherits size and colour from IconTheme like Icon does',
        (tester) async {
      await pump(
        tester,
        const IconTheme(
          data: IconThemeData(size: 32, color: Color(0xFF00FF00)),
          child: AppIcon(AppIconAsset.run),
        ),
      );
      expect(tester.getSize(find.byType(AppIcon)), const Size(32, 32));
      final rendered = tester.widget<ImageIcon>(find.byType(ImageIcon));
      expect(rendered.color, const Color(0xFF00FF00));
    });

    testWidgets('an explicit colour wins over the ambient theme',
        (tester) async {
      await pump(
        tester,
        const IconTheme(
          data: IconThemeData(color: Color(0xFF00FF00)),
          child: AppIcon(AppIconAsset.run, color: Color(0xFFFF0000)),
        ),
      );
      final rendered = tester.widget<ImageIcon>(find.byType(ImageIcon));
      expect(rendered.color, const Color(0xFFFF0000));
    });
  });

  test('every declared asset points at a real bundled file', () {
    for (final a in AppIconAsset.values) {
      expect(a.path, startsWith('assets/icons/'));
      expect(a.path, endsWith('.png'));
    }
  });
}
