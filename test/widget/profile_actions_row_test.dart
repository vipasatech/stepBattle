import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stepbattle/screens/profile/profile_screen.dart';

/// Regression cover for the Profile action pills.
///
/// The shipped bug: both pills were `Expanded`, forcing an exact 50/50
/// split. "Edit" sat in a half-empty pill while "Share my QR Code" was
/// starved by a few px and wrapped onto a second line inside its pill.
///
/// These tests pin the three behaviours the fix has to keep:
///   1. Edit is sized to its own label, never half the row.
///   2. The label shrinks (to a floor) before anything else gives.
///   3. At the floor the pills stack full-width instead of wrapping text.
void main() {
  Future<void> pumpAt(WidgetTester tester, double width) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: width,
              child: const ProfileActionsRow(userCode: 'ABC123'),
            ),
          ),
        ),
      ),
    );
  }

  // NB: find.byType matches the exact runtime type, and OutlinedButton.icon
  // builds a private _OutlinedButtonWithIcon subclass — so a byType finder
  // matches nothing here. Predicate finder it is.
  Finder pillWith(String label) => find.ancestor(
        of: find.text(label),
        matching: find.byWidgetPredicate((w) => w is OutlinedButton),
      );

  double fontOf(WidgetTester tester, String label) {
    final text = tester.widget<Text>(find.text(label));
    // The size lives on the button's ButtonStyle, not the Text itself.
    final button = tester.widget<OutlinedButton>(pillWith(label));
    final style = button.style!.textStyle!.resolve(<WidgetState>{})!;
    expect(text.maxLines, 1, reason: 'label must never wrap inside the pill');
    return style.fontSize!;
  }

  group('ProfileActionsRow — side by side', () {
    testWidgets('Edit is sized to its label, not to half the row',
        (tester) async {
      await pumpAt(tester, 500);

      final shareW = tester.getSize(pillWith('Share my QR Code')).width;
      final editW = tester.getSize(pillWith('Edit')).width;

      expect(editW, lessThan(shareW),
          reason: 'the 50/50 split is exactly what caused the wrap');
      // Share should absorb the leftover: the two pills plus the 10 gap
      // fill the row.
      expect(shareW + editW + 10, closeTo(500, 1.0));
    });

    testWidgets('neither label wraps at a comfortable width', (tester) async {
      await pumpAt(tester, 500);
      expect(find.byType(Row), findsWidgets);
      expect(find.byType(Column), findsNothing);
      expect(fontOf(tester, 'Share my QR Code'), 13);
    });

    testWidgets('both pills always share one font size', (tester) async {
      for (final w in <double>[500, 400, 360, 340]) {
        await pumpAt(tester, w);
        expect(fontOf(tester, 'Share my QR Code'), fontOf(tester, 'Edit'),
            reason: 'mismatched pill type at width $w looks broken');
      }
    });
  });

  group('ProfileActionsRow — shrinking', () {
    testWidgets('type shrinks as the row narrows, never growing',
        (tester) async {
      double? previous;
      for (final w in <double>[500, 420, 390, 370, 350]) {
        await pumpAt(tester, w);
        if (find.byType(Column).evaluate().isNotEmpty) break;
        final f = fontOf(tester, 'Share my QR Code');
        if (previous != null) {
          expect(f, lessThanOrEqualTo(previous),
              reason: 'font grew while the row got narrower (width $w)');
        }
        previous = f;
      }
      expect(previous, isNotNull);
    });

    testWidgets('never shrinks below the 11 px floor', (tester) async {
      for (final w in <double>[500, 420, 390, 370, 350, 330, 300, 260, 200]) {
        await pumpAt(tester, w);
        final f = fontOf(tester, 'Share my QR Code');
        expect(f, greaterThanOrEqualTo(11),
            reason: 'pill type went under the legibility floor at width $w');
        expect(f, lessThanOrEqualTo(13));
      }
    });
  });

  group('ProfileActionsRow — stacking fallback', () {
    testWidgets('stacks full-width once the floor cannot fit', (tester) async {
      await pumpAt(tester, 200);

      final shareW = tester.getSize(pillWith('Share my QR Code')).width;
      final editW = tester.getSize(pillWith('Edit')).width;

      expect(shareW, closeTo(200, 1.0), reason: 'stacked pills go full width');
      expect(editW, closeTo(200, 1.0));
      expect(fontOf(tester, 'Share my QR Code'), 11);
    });

    testWidgets('a large accessibility text scale stacks rather than clipping',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2.0)),
            child: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 390,
                  child: const ProfileActionsRow(userCode: 'ABC123'),
                ),
              ),
            ),
          ),
        ),
      );

      final shareW = tester.getSize(pillWith('Share my QR Code')).width;
      expect(shareW, closeTo(390, 1.0),
          reason: 'at 2x text the pills must stack, not ellipsize');
    });
  });

  group('ProfileActionsRow — behaviour preserved', () {
    testWidgets('Share is disabled when the user has no code', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              child: ProfileActionsRow(userCode: ''),
            ),
          ),
        ),
      );
      final share = tester.widget<OutlinedButton>(pillWith('Share my QR Code'));
      expect(share.onPressed, isNull);
      // Edit never depends on the code.
      final edit = tester.widget<OutlinedButton>(pillWith('Edit'));
      expect(edit.onPressed, isNotNull);
    });

    testWidgets('tap height stays 34 even at the font floor', (tester) async {
      await pumpAt(tester, 200);
      expect(tester.getSize(pillWith('Edit')).height,
          greaterThanOrEqualTo(34.0));
    });
  });
}
