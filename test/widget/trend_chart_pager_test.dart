import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:stepbattle/providers/profile_trend_provider.dart';
import 'package:stepbattle/screens/profile/widgets/this_week_trend_chart.dart';
import 'package:stepbattle/widgets/page_dots.dart';

import '../helpers/test_helpers.dart';

/// The Profile trendline's week pager.
///
/// The load-bearing thing here is the gesture split: a bare drag pages
/// the chart, a press-and-hold-then-drag scrubs it. Both live on the
/// same pixels, so a future edit that moves the scrub back onto
/// `onHorizontalDrag*` would silently kill paging — these tests exist
/// to fail loudly if that happens.

DateTime _today() {
  final n = DateTime.now();
  return DateTime(n.year, n.month, n.day);
}

/// 28 days of data, matching what `last28DaysMetricsProvider` serves.
List<DailyMetricPoint> _fixture() {
  final today = _today();
  return List.generate(28, (i) {
    return DailyMetricPoint(
      date: today.subtract(Duration(days: 27 - i)),
      steps: 1000 + i * 10,
      distanceMeters: 100.0 + i,
      calories: 10 + i,
    );
  });
}

/// Header text the chart shows for the window `weeksBack` weeks before
/// the current one. Mirrors `_windowFor` + `_headerLabel`.
String _rangeLabel(int weeksBack) {
  final end = _today().subtract(Duration(days: weeksBack * 7));
  final start = end.subtract(const Duration(days: 6));
  final fmt = DateFormat('MMM d');
  return '${fmt.format(start)} – ${fmt.format(end)}';
}

Future<void> _pump(WidgetTester tester) async {
  await tester.pumpWidget(
    createTestScaffold(
      const ThisWeekTrendChart(),
      overrides: [
        last28DaysMetricsProvider.overrideWith((ref) async => _fixture()),
      ],
    ),
  );
  await tester.pumpAndSettle();
}

int _activeDot(WidgetTester tester) =>
    tester.widget<PageDots>(find.byType(PageDots)).active;

void main() {
  group('trendline week pager', () {
    testWidgets('opens on the current week, exactly as before paging',
        (tester) async {
      await _pump(tester);

      expect(find.text('This Week'), findsOneWidget,
          reason: 'arriving at Profile must look unchanged');
      expect(_activeDot(tester), 3,
          reason: 'the last page is the current week');
      expect(tester.widget<PageDots>(find.byType(PageDots)).count, 4,
          reason: '28 days of data is exactly four 7-day windows');
    });

    testWidgets('a plain horizontal drag pages back a week', (tester) async {
      await _pump(tester);

      // Dragging right reveals the page to the left — the older window.
      // 600 rather than 400: tester.drag subtracts touch slop, and 400 on
      // an 800pt surface lands just under PageView's half-page snap
      // threshold, so the page springs back and the test reads as "paging
      // is broken" when it is only the drag that was too short.
      await tester.drag(find.byType(PageView), const Offset(600, 0));
      await tester.pumpAndSettle();

      expect(_activeDot(tester), 2, reason: 'the drag should page');
      expect(find.text('This Week'), findsNothing,
          reason: 'an older window must not still claim to be this week');
      expect(find.text(_rangeLabel(1)), findsOneWidget,
          reason: 'the header names the window on screen');
    });

    testWidgets('a press-and-hold drag scrubs instead of paging',
        (tester) async {
      await _pump(tester);

      final chart = tester.getCenter(find.byType(PageView));
      final gesture = await tester.startGesture(chart);
      // Hold still past the long-press timeout so the long press wins
      // the arena uncontested.
      await tester.pump(const Duration(milliseconds: 600));
      await gesture.moveBy(const Offset(600, 0));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(_activeDot(tester), 3,
          reason: 'holding first must hand the drag to the scrub, not the '
              'pager');
      expect(find.text('This Week'), findsOneWidget);
    });

    testWidgets('paging stops at the oldest window the provider covers',
        (tester) async {
      await _pump(tester);

      for (var i = 0; i < 5; i++) {
        await tester.drag(find.byType(PageView), const Offset(600, 0));
        await tester.pumpAndSettle();
      }

      expect(_activeDot(tester), 0,
          reason: 'cannot page past 28 days of data');
      expect(find.text(_rangeLabel(3)), findsOneWidget);
    });

    testWidgets('cannot page forward past the current week', (tester) async {
      await _pump(tester);

      await tester.drag(find.byType(PageView), const Offset(-600, 0));
      await tester.pumpAndSettle();

      expect(_activeDot(tester), 3);
      expect(find.text('This Week'), findsOneWidget);
    });
  });
}
