import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:stepbattle/sheets/calendar_picker_sheet.dart';

/// The 28-day window usually spans two months and the sheet lists them
/// oldest-first, so the current month — holding today and most of the
/// selectable days — opened below the fold.
///
/// NOTE on how these assert: `tester.getRect` returns a widget's LAYOUT
/// rect, which ignores clipping. A tile scrolled out of the list is
/// still "on screen" by that measure, which is how an earlier version of
/// this file passed against the unfixed code. Everything here is
/// therefore measured against the scroll viewport's own rect.
void main() {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final thisMonth = DateTime(today.year, today.month);
  final windowStart = today.subtract(const Duration(days: 27));
  final prevMonth = DateTime(windowStart.year, windowStart.month);
  final spansTwoMonths = thisMonth != prevMonth;

  String label(DateTime m) => DateFormat('MMMM yyyy').format(m);

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CalendarPickerSheet(
          initialSelection: List.generate(
            7,
            (i) => today.subtract(Duration(days: 6 - i)),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  /// The month-list viewport — the only region actually painted.
  Rect viewport(WidgetTester tester) =>
      tester.getRect(find.byType(Scrollable).first);

  ScrollableState listState(WidgetTester tester) =>
      tester.state<ScrollableState>(find.byType(Scrollable).first);

  /// The current month's whole grid (header + weekday row + dates).
  Finder currentMonthGrid() => find
      .ancestor(
        of: find.text(label(thisMonth)),
        matching: find.byType(Column),
      )
      .first;

  testWidgets('opens with the current month fully inside the viewport',
      (tester) async {
    await pump(tester);
    if (!spansTwoMonths) return; // nothing to scroll past

    final vp = viewport(tester);
    final grid = tester.getRect(currentMonthGrid());

    expect(grid.top, greaterThanOrEqualTo(vp.top - 1),
        reason: 'current month starts above the viewport');
    expect(grid.bottom, lessThanOrEqualTo(vp.bottom + 1),
        reason: 'current month (${label(thisMonth)}) is cut off at the '
            'bottom — grid=${grid.top.toStringAsFixed(1)}..'
            '${grid.bottom.toStringAsFixed(1)} '
            'viewport=${vp.top.toStringAsFixed(1)}..'
            '${vp.bottom.toStringAsFixed(1)}. This is the bug.');
  });

  testWidgets("today's tile is painted, not clipped below the fold",
      (tester) async {
    await pump(tester);

    final vp = viewport(tester);
    final tile = find
        .descendant(
          of: currentMonthGrid(),
          matching: find.text('${today.day}'),
        )
        .first;
    final r = tester.getRect(tile);

    expect(r.top, greaterThanOrEqualTo(vp.top - 1));
    expect(r.bottom, lessThanOrEqualTo(vp.bottom + 1),
        reason: "today (${today.day}) sits at ${r.top.toStringAsFixed(1)} "
            "but the viewport ends at ${vp.bottom.toStringAsFixed(1)}");
  });

  testWidgets('the scroll is one-shot — a rebuild must not re-scroll',
      (tester) async {
    await pump(tester);
    final before = listState(tester).position.pixels;

    await tester.tap(
      find
          .descendant(
            of: currentMonthGrid(),
            matching: find.text('${today.day}'),
          )
          .first,
      warnIfMissed: false,
    );
    await tester.pumpAndSettle();

    expect(listState(tester).position.pixels, closeTo(before, 1.0),
        reason: 'selecting a day yanked the list');
  });

  testWidgets('the older month is still reachable by scrolling up',
      (tester) async {
    await pump(tester);
    if (!spansTwoMonths) return;

    // We scrolled down, so there must be room to go back up.
    expect(listState(tester).position.pixels, greaterThan(0.0));
    expect(find.text(label(prevMonth)), findsOneWidget,
        reason: 'the previous month must still exist in the list');
  });

  testWidgets('renders fine when the window sits inside one month',
      (tester) async {
    await pump(tester);
    expect(find.text('Select 3 – 7 days'), findsOneWidget);
    expect(find.text(label(thisMonth)), findsOneWidget);
  });
}
