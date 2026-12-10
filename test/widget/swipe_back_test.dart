import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:stepbattle/config/motion.dart';
import 'package:stepbattle/config/route_transitions.dart';
import 'package:stepbattle/config/swipe_back_page.dart';

/// Tests for the iOS edge-swipe-back gesture.
///
/// Two things here are load-bearing and easy to break silently:
///
///   1. **The transitions must not change.** The whole reason the gesture is
///      hand-rolled instead of borrowed from `CupertinoPageRoute` is that the
///      app's own fade / shared-axis / scale-fade motion has to survive
///      untouched. The first group pins the exact curved value each builder
///      produces mid-push, with the gesture installed, so any drift shows up
///      as a failing number rather than as "the app feels different".
///
///   2. **The Navigator's gesture lock must always be released.** An
///      unpaired `didStartUserGesture()` leaves `userGestureInProgress` true
///      forever, which silently refuses every later gesture and desyncs the
///      stack. Every drag path asserts it came back to false.
/// The gesture is iOS-only, and `debugDefaultTargetPlatformOverride`
/// has to be restored before the test body returns — so let the variant
/// machinery own it rather than setting it by hand.
final _iOS = TargetPlatformVariant.only(TargetPlatform.iOS);
final _android = TargetPlatformVariant.only(TargetPlatform.android);

void main() {
  group('transitions are unchanged by the gesture', () {
    // Each case pumps to the midpoint of the push and compares the live
    // animation value against the curve the design system specifies. If a
    // builder ever stops curving — e.g. because the drag's linear mode leaks
    // into the normal path — these fail.

    testWidgets('sharedAxisYPage still curves with emphasized', (tester) async {
      final host = await _pumpSettled(tester, [
        _page('home', RouteTransitions.sharedAxisYPage<void>),
      ]);
      host.push(_page('B', RouteTransitions.sharedAxisYPage<void>));
      // Motion.d.base is 220ms; stop at 110ms → raw animation 0.5.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 110));

      final expected = Motion.curves.emphasized.transform(0.5);
      expect(_opacityOf(tester, 'B'), closeTo(expected, 0.01));
      expect(
        _slideOf(tester, 'B').dy,
        closeTo(0.035 * (1 - expected), 0.001),
      );
      // Sanity: emphasized is nowhere near linear at the midpoint, so this
      // assertion genuinely distinguishes curved from linear.
      expect(expected, greaterThan(0.9));
      await tester.pumpAndSettle();
    }, variant: _iOS);

    testWidgets('fadeThroughPage still curves with standard', (tester) async {
      final host = await _pumpSettled(tester, [
        _page('home', RouteTransitions.fadeThroughPage<void>),
      ]);
      host.push(_page('B', RouteTransitions.fadeThroughPage<void>));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 110));

      expect(
        _opacityOf(tester, 'B'),
        closeTo(Motion.curves.standard.transform(0.5), 0.01),
      );
      await tester.pumpAndSettle();
    }, variant: _iOS);

    testWidgets('scaleFadePage still curves with emphasized', (tester) async {
      final host = await _pumpSettled(tester, [
        _page('home', RouteTransitions.scaleFadePage<void>),
      ]);
      host.push(_page('B', RouteTransitions.scaleFadePage<void>));
      // Motion.d.slow is 380ms; stop at 190ms → raw animation 0.5.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 190));

      final expected = Motion.curves.emphasized.transform(0.5);
      expect(_opacityOf(tester, 'B'), closeTo(expected, 0.01));
      expect(
        _scaleOf(tester, 'B'),
        closeTo(0.96 + 0.04 * expected, 0.001),
      );
      await tester.pumpAndSettle();
    }, variant: _iOS);

    testWidgets('Android keeps the same curved transition', (tester) async {
      // The standing constraint is that none of the iOS work may change
      // Android. On Android the gesture is never installed, so this pins the
      // transition on the platform that must not move.
      final host = await _pumpSettled(tester, [
        _page('home', RouteTransitions.sharedAxisYPage<void>),
      ]);
      host.push(_page('B', RouteTransitions.sharedAxisYPage<void>));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 110));

      expect(
        _opacityOf(tester, 'B'),
        closeTo(Motion.curves.emphasized.transform(0.5), 0.01),
      );
      await tester.pumpAndSettle();
    }, variant: _android);
  });

  group('where the detector is installed', () {
    testWidgets('present on iOS when swipeBack is left on', (tester) async {
      await _pumpSettled(tester, [
        _page('home', RouteTransitions.sharedAxisYPage<void>),
        _page('B', RouteTransitions.sharedAxisYPage<void>),
      ]);
      expect(find.byType(SwipeBackDetector), findsWidgets);
    }, variant: _iOS);

    testWidgets('absent on an excluded route', (tester) async {
      await _pumpSettled(tester, [
        _page('home', RouteTransitions.sharedAxisYPage<void>, swipeBack: false),
        _page('B', RouteTransitions.sharedAxisYPage<void>, swipeBack: false),
      ]);
      expect(find.byType(SwipeBackDetector), findsNothing);
    }, variant: _iOS);

    testWidgets('absent on Android — system back owns it', (tester) async {
      await _pumpSettled(tester, [
        _page('home', RouteTransitions.sharedAxisYPage<void>),
        _page('B', RouteTransitions.sharedAxisYPage<void>),
      ]);
      expect(find.byType(SwipeBackDetector), findsNothing);
    }, variant: _android);
  });

  group('the gesture', () {
    testWidgets('a long slow drag pops exactly one entry', (tester) async {
      final host = await _pumpSettled(tester, [
        _page('home', RouteTransitions.sharedAxisYPage<void>),
        _page('A', RouteTransitions.sharedAxisYPage<void>),
        _page('B', RouteTransitions.sharedAxisYPage<void>),
      ]);
      expect(host.pageCount, 3);

      await _dragFromEdge(tester, 560);
      await tester.pumpAndSettle();

      expect(host.pageCount, 2);
      expect(find.text('B'), findsNothing);
      expect(find.text('A'), findsOneWidget);
      expect(host.navigator.userGestureInProgress, isFalse);
    }, variant: _iOS);

    testWidgets('a short slow drag pops nothing', (tester) async {
      final host = await _pumpSettled(tester, [
        _page('home', RouteTransitions.sharedAxisYPage<void>),
        _page('A', RouteTransitions.sharedAxisYPage<void>),
        _page('B', RouteTransitions.sharedAxisYPage<void>),
      ]);

      await _dragFromEdge(tester, 60);
      await tester.pumpAndSettle();

      expect(host.pageCount, 3);
      expect(find.text('B'), findsOneWidget);
      // Risk #1: the lock has to be released on the abandoned path too.
      expect(host.navigator.userGestureInProgress, isFalse);
    }, variant: _iOS);

    testWidgets('tracks the finger linearly mid-drag', (tester) async {
      await _pumpSettled(tester, [
        _page('home', RouteTransitions.sharedAxisYPage<void>),
        _page('B', RouteTransitions.sharedAxisYPage<void>),
      ]);

      // Half the 800pt window, held down.
      final gesture = await tester.startGesture(const Offset(5, 300));
      for (var i = 0; i < 8; i++) {
        await gesture.moveBy(const Offset(50, 0));
        await tester.pump(const Duration(milliseconds: 100));
      }

      // Linear: opacity == the raw controller value. Were the curve still
      // applied, easeOutQuint(0.5) would read ~0.97 instead.
      expect(_opacityOf(tester, 'B'), closeTo(0.5, 0.02));

      await gesture.up();
      await tester.pumpAndSettle();
    }, variant: _iOS);

    testWidgets('does nothing on the first route in a navigator',
        (tester) async {
      final host = await _pumpSettled(tester, [
        _page('home', RouteTransitions.sharedAxisYPage<void>),
      ]);

      await _dragFromEdge(tester, 560);
      await tester.pumpAndSettle();

      expect(host.pageCount, 1);
      expect(find.text('home'), findsOneWidget);
      expect(host.navigator.userGestureInProgress, isFalse);
    }, variant: _iOS);

    testWidgets('a drag from the middle of the screen also pops',
        (tester) async {
      // Build 53 shipped a 20pt edge strip. Full-width was requested after
      // testing it on device, so starting 300pt in must now work too.
      final host = await _pumpSettled(tester, [
        _page('home', RouteTransitions.sharedAxisYPage<void>),
        _page('B', RouteTransitions.sharedAxisYPage<void>),
      ]);

      await _dragFromEdge(tester, 560, startX: 300);
      await tester.pumpAndSettle();

      expect(host.pageCount, 1);
      expect(find.text('home'), findsOneWidget);
    }, variant: _iOS);

    testWidgets('an inner horizontal PageView wins the drag', (tester) async {
      // The whole reason full-width is safe: the detector is an ancestor, so
      // the page's own recognizers register first and take the arena. If it
      // is ever moved back above the page, this must fail.
      //
      // Starting on page 1 matters. Dragging right from page 0 just
      // over-scrolls and springs back, so "the carousel kept its place"
      // would be indistinguishable from "no gesture happened at all" — the
      // first draft of this test passed against both implementations.
      final controller = PageController(initialPage: 1);
      addTearDown(controller.dispose);
      final host = await _pumpSettled(tester, [
        _page('home', RouteTransitions.sharedAxisYPage<void>),
        _page(
          'B',
          RouteTransitions.sharedAxisYPage<void>,
          body: PageView(
            controller: controller,
            children: const [
              Center(child: Text('carousel-1')),
              Center(child: Text('carousel-2')),
            ],
          ),
        ),
      ]);
      expect(controller.page, 1);

      // Drag right across the carousel. The carousel should take it and walk
      // back to page 0; the route should stay exactly where it is.
      //
      // 560 of the 800pt window, not 400: at exactly half a page the
      // carousel rounds back to where it started and the route sits on its
      // own 0.5 threshold, so neither outcome could be read.
      await _dragFromEdge(tester, 560, startX: 300);
      await tester.pumpAndSettle();

      expect(controller.page, 0, reason: 'the carousel should own this drag');
      expect(host.pageCount, 2, reason: 'and the route must not pop');
    }, variant: _iOS);

    testWidgets('an excluded route cannot be swiped away', (tester) async {
      final host = await _pumpSettled(tester, [
        _page('home', RouteTransitions.sharedAxisYPage<void>),
        _page('B', RouteTransitions.sharedAxisYPage<void>, swipeBack: false),
      ]);

      await _dragFromEdge(tester, 560);
      await tester.pumpAndSettle();

      expect(host.pageCount, 2);
      expect(find.text('B'), findsOneWidget);
    }, variant: _iOS);
  });
}

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

/// The shape of a [RouteTransitions] helper once instantiated for `void`.
typedef _PageFactory = CustomTransitionPage<void> Function({
  required LocalKey? key,
  required Widget child,
  Object? arguments,
  String? restorationId,
  String? name,
  bool swipeBack,
});

/// Builds one page through the real [RouteTransitions] helper, so the tests
/// exercise the production wiring rather than a hand-made [SwipeBackPage].
Page<void> _page(
  String label,
  _PageFactory factory, {
  bool swipeBack = true,
  Widget? body,
}) {
  return factory(
    key: ValueKey<String>(label),
    name: label,
    swipeBack: swipeBack,
    child: Scaffold(
      // `label` stays in the tree either way so the transition readers can
      // still find this page by its text. StackFit.expand so a Scrollable
      // body gets bounded constraints rather than collapsing.
      body: body == null
          ? Center(child: Text(label))
          : Stack(
              fit: StackFit.expand,
              children: [
                body,
                Align(alignment: Alignment.topCenter, child: Text(label)),
              ],
            ),
    ),
  );
}

/// Drags from `startX` by `distance` logical pixels, slowly enough that the
/// release velocity stays below the fling threshold — so each test exercises
/// the distance rule, not the velocity rule.
Future<void> _dragFromEdge(
  WidgetTester tester,
  double distance, {
  double startX = 5,
}) async {
  final gesture = await tester.startGesture(Offset(startX, 300));
  const steps = 8;
  for (var i = 0; i < steps; i++) {
    await gesture.moveBy(Offset(distance / steps, 0));
    await tester.pump(const Duration(milliseconds: 100));
  }
  await gesture.up();
}

Future<_HostState> _pumpHost(
  WidgetTester tester,
  List<Page<void>> pages,
) async {
  final key = GlobalKey<_HostState>();
  await tester.pumpWidget(MaterialApp(home: _Host(key: key, pages: pages)));
  return key.currentState!;
}

Future<_HostState> _pumpSettled(
  WidgetTester tester,
  List<Page<void>> pages,
) async {
  final host = await _pumpHost(tester, pages);
  await tester.pumpAndSettle();
  return host;
}

class _Host extends StatefulWidget {
  const _Host({super.key, required this.pages});

  final List<Page<void>> pages;

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  final GlobalKey<NavigatorState> _navKey = GlobalKey<NavigatorState>();
  late final List<Page<void>> _pages = List.of(widget.pages);

  int get pageCount => _pages.length;
  NavigatorState get navigator => _navKey.currentState!;

  void push(Page<void> page) => setState(() => _pages.add(page));

  @override
  Widget build(BuildContext context) {
    return Navigator(
      key: _navKey,
      pages: List.of(_pages),
      onDidRemovePage: (page) => setState(() => _pages.remove(page)),
    );
  }
}

// ---------------------------------------------------------------------------
// Readers — pull the live animation value out of the rendered transition
// ---------------------------------------------------------------------------

double _opacityOf(WidgetTester tester, String label) {
  return tester
      .widgetList<FadeTransition>(
        find.ancestor(
          of: find.text(label),
          matching: find.byType(FadeTransition),
        ),
      )
      .first
      .opacity
      .value;
}

Offset _slideOf(WidgetTester tester, String label) {
  return tester
      .widgetList<SlideTransition>(
        find.ancestor(
          of: find.text(label),
          matching: find.byType(SlideTransition),
        ),
      )
      .first
      .position
      .value;
}

double _scaleOf(WidgetTester tester, String label) {
  return tester
      .widgetList<ScaleTransition>(
        find.ancestor(
          of: find.text(label),
          matching: find.byType(ScaleTransition),
        ),
      )
      .first
      .scale
      .value;
}
