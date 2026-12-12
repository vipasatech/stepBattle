import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:stepbattle/config/theme.dart';
import 'package:stepbattle/providers/run_session_provider.dart';
import 'package:stepbattle/widgets/quick_actions_fab.dart';

/// [QuickActionsFab] needs a real [Router] ancestor — it uses
/// `BackButtonListener`, which asserts on `Router.of(context)` — so this
/// builds `MaterialApp.router` rather than the shared `createTestScaffold`
/// helper, which uses a plain MaterialApp.
///
/// `SizedBox.expand` stands in for the shell's `Stack(fit:
/// StackFit.expand)`: the dial's own Stack holds nothing but Positioned
/// children, so under loose constraints it would collapse to zero.
Widget _harness({
  required bool visible,
  required void Function(int) onGoToBranch,
  bool trackActive = false,
  double navExpandT = 1,
}) {
  final router = GoRouter(
    initialLocation: '/',
    routes: [
      GoRoute(
        path: '/',
        builder: (_, __) => Scaffold(
          body: SizedBox.expand(
            child: QuickActionsFab(
              navExpandT: navExpandT,
              visible: visible,
              onGoToBranch: onGoToBranch,
            ),
          ),
        ),
      ),
      GoRoute(
        path: '/track/live',
        builder: (_, __) => const Scaffold(body: Text('live session')),
      ),
    ],
  );

  return ProviderScope(
    overrides: [isTrackActiveProvider.overrideWithValue(trackActive)],
    child: MaterialApp.router(theme: AppTheme.dark, routerConfig: router),
  );
}

/// The closed dial keeps its rows mounted (scaled + faded to nothing)
/// behind an IgnorePointer, so "is it open?" can't be asked of the
/// widget tree by presence. Tap the row and see whether it fires.
Future<void> _tapRow(WidgetTester tester, String label) async {
  await tester.tap(find.text(label), warnIfMissed: false);
  await tester.pumpAndSettle();
}

void main() {
  group('QuickActionsFab', () {
    testWidgets('renders the three actions', (tester) async {
      await tester.pumpWidget(_harness(visible: true, onGoToBranch: (_) {}));
      await tester.pumpAndSettle();

      expect(find.byKey(QuickActionsFab.mainButtonKey), findsOneWidget);
      expect(find.byIcon(Icons.add), findsNothing,
          reason: 'the main button paints the sparkle glyph, not an Icon');
      expect(find.text('Add / Search friends'), findsOneWidget);
      expect(find.text('New battle'), findsOneWidget);
      expect(find.text('Start Track'), findsOneWidget);
    });

    testWidgets('action rows are inert until the dial is opened',
        (tester) async {
      var branch = -1;
      await tester
          .pumpWidget(_harness(visible: true, onGoToBranch: (i) => branch = i));
      await tester.pumpAndSettle();

      await _tapRow(tester, 'Start Track');
      expect(branch, -1, reason: 'closed dial must not accept taps');
    });

    testWidgets('opening the dial makes Start Track switch to the Track tab',
        (tester) async {
      var branch = -1;
      await tester
          .pumpWidget(_harness(visible: true, onGoToBranch: (i) => branch = i));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(QuickActionsFab.mainButtonKey));
      await tester.pumpAndSettle();

      await _tapRow(tester, 'Start Track');
      // 2 is the Track branch — must match _BottomNavBar._kTrack.
      expect(branch, QuickActionsFab.kTrackBranch);
    });

    testWidgets('firing an action closes the dial behind it', (tester) async {
      var calls = 0;
      await tester
          .pumpWidget(_harness(visible: true, onGoToBranch: (_) => calls++));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(QuickActionsFab.mainButtonKey));
      await tester.pumpAndSettle();
      await _tapRow(tester, 'Start Track');
      expect(calls, 1);

      // Second tap lands on a dial that closed itself — no second call.
      await _tapRow(tester, 'Start Track');
      expect(calls, 1);
    });

    testWidgets('tapping the scrim closes without firing anything',
        (tester) async {
      var calls = 0;
      await tester
          .pumpWidget(_harness(visible: true, onGoToBranch: (_) => calls++));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(QuickActionsFab.mainButtonKey));
      await tester.pumpAndSettle();

      // Top-left corner — scrim only, well clear of every row.
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();

      await _tapRow(tester, 'Start Track');
      expect(calls, 0);
    });

    testWidgets('a live session jumps to /track/live instead of the tab',
        (tester) async {
      var branch = -1;
      await tester.pumpWidget(_harness(
        visible: true,
        trackActive: true,
        onGoToBranch: (i) => branch = i,
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(QuickActionsFab.mainButtonKey));
      await tester.pumpAndSettle();
      await _tapRow(tester, 'Start Track');

      expect(branch, -1, reason: 'should not switch branches');
      expect(find.text('live session'), findsOneWidget);
    });

    testWidgets('is untappable on routes where it is hidden', (tester) async {
      var branch = -1;
      await tester.pumpWidget(
          _harness(visible: false, onGoToBranch: (i) => branch = i));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(QuickActionsFab.mainButtonKey), warnIfMissed: false);
      await tester.pumpAndSettle();

      await _tapRow(tester, 'Start Track');
      expect(branch, -1);
    });
  });
}
