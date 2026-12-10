import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';

import 'motion.dart';

/// iOS edge-swipe-back, wired to **the app's own** page transitions.
///
/// ## Why this file exists
///
/// On iOS the edge-swipe-back gesture is not a system behaviour applied to
/// every app. It ships *inside* `CupertinoPageRoute`, which installs a
/// private back-gesture detector alongside its horizontal slide. StepBattle
/// routes every page through [RouteTransitions], which returns a
/// `CustomTransitionPage` with the design system's own fade-through /
/// shared-axis-Y / scale-fade motion — so the gesture was dropped as a side
/// effect of giving the app a coherent motion identity.
///
/// Swapping back to `CupertinoPageRoute` would return the gesture for free
/// *and* replace every transition in the app with the iOS slide. That is not
/// acceptable. So this file re-implements the gesture on top of
/// `CustomTransitionPage` instead: the drag drives each route's **existing**
/// [AnimationController] backwards, 1 → 0, which means a screen rewinds using
/// its own transition. A `sharedAxisYPage` screen un-slides the way it slid
/// in. No transition changes appearance.
///
/// See `SWIPE_BACK_NAVIGATION_PLAN.md` for the full impact analysis.
///
/// ## What drives what
///
///   • [SwipeBackPage] is a drop-in subclass of `CustomTransitionPage` with
///     one extra flag, [SwipeBackPage.swipeBack]. [RouteTransitions] builds
///     these instead of plain `CustomTransitionPage`s, so every route opts in
///     by default and the handful of screens that must not be swiped away
///     pass `swipeBack: false`.
///
///   • The detector is installed **iOS-only**. Android keeps its system back
///     gesture, which already pops correctly; nothing on that code path
///     changes.
///
///   • [SwipeBackDetector] owns a [Listener] and a
///     [HorizontalDragGestureRecognizer], and accepts a drag starting
///     anywhere on the page.
///
///     Full-width only works because of *where* the Listener sits. It
///     wraps the page as an **ancestor**, not as a sibling painted on top.
///     A `RenderPointerListener` hit-tests its child before adding itself,
///     so dispatch runs deepest-first and every recognizer inside the page
///     registers ahead of this one. Whichever claims the drag first takes
///     the arena, so an inner carousel, `PageView`, map or `Dismissible`
///     row always wins and the back gesture fires only when nothing else
///     wants the drag — the Instagram behaviour.
///
///     Build 53 shipped this as a 20pt left-edge strip in a `Stack` painted
///     over the page. That ordering made the back gesture *win* every
///     contest, which is why it had to be edge-only; widening that strip
///     would have hijacked all seventeen horizontal surfaces. Moving the
///     Listener to an ancestor inverts the priority and makes the width
///     restriction unnecessary.
///
///   • [SwipeBackGestureController] drives the route controller and brackets
///     the drag with `didStartUserGesture()` / `didStopUserGesture()`. That
///     pairing is not optional — abandoning it leaks routes off the
///     Navigator's stack (popped visually but still in the history, or the
///     reverse).
///
/// The disable conditions come from Flutter's own `PageRoute.popGestureEnabled`
/// — first-in-navigator (so a tab root does nothing, because there is nothing
/// to pop), a vetoing `PopScope`, a fullscreen dialog, a transition already
/// animating, a gesture already in progress. Reusing the framework getter
/// instead of re-deriving those rules keeps this honest as Flutter evolves.
///
/// ## Linear tracking
///
/// One wrinkle that the analysis missed and the implementation forced: the
/// app's transitions map their animation through a curve
/// (`Motion.curves.emphasized` is `easeOutQuint`). Driven backwards by a
/// finger that mapping is almost dead — at drag progress 0.5, `easeOutQuint`
/// is still 0.97, so the page would not visibly move until the very end of
/// the swipe and would then appear to snap.
///
/// Flutter hits the same problem and solves it the same way: while a drag is
/// in flight, `CupertinoPageTransition` drops its curve and runs linearly so
/// the page tracks the finger. [SwipeBackPage.isDragging] exposes that state
/// to [RouteTransitions], which is why the three builders each pick between
/// the raw animation and their `CurvedAnimation`. Push transitions, tap-back
/// pops and the reduced-motion path are all unaffected: the switch only
/// happens while `swipeBack` is installed *and* a drag is underway, and the
/// two mappings agree exactly at 0.0 and 1.0, so entering and leaving linear
/// mode is never visible.

/// Minimum fling velocity to commit a pop regardless of drag distance,
/// expressed in screen widths per second. Matches `CupertinoPageRoute`.
const double _kMinFlingVelocity = 1.0;

/// A [CustomTransitionPage] whose route supports the iOS edge-swipe-back
/// gesture without changing its transition.
///
/// Returned by every [RouteTransitions] helper. Because it *extends*
/// `CustomTransitionPage`, call sites and return types are unchanged — the
/// helpers still advertise `CustomTransitionPage<T>`.
class SwipeBackPage<T> extends CustomTransitionPage<T> {
  const SwipeBackPage({
    required super.child,
    required super.transitionsBuilder,
    super.transitionDuration = const Duration(milliseconds: 300),
    super.reverseTransitionDuration = const Duration(milliseconds: 300),
    super.maintainState = true,
    super.fullscreenDialog = false,
    super.opaque = true,
    super.barrierDismissible = false,
    super.barrierColor,
    super.barrierLabel,
    super.key,
    super.name,
    super.arguments,
    super.restorationId,
    this.swipeBack = true,
  });

  /// Whether a left-edge drag may pop this page.
  ///
  /// `false` for screens where an accidental back is destructive or fights
  /// another gesture: the auth surfaces governed by the redirect gate,
  /// onboarding (whose `PageView` already owns horizontal drags), and the
  /// three Track screens that hold a live run or unsaved data.
  ///
  /// Has no effect off iOS.
  final bool swipeBack;

  @override
  Route<T> createRoute(BuildContext context) => _SwipeBackPageRoute<T>(this);

  /// True while an edge-swipe drag — or the animation that settles it — is
  /// driving the route that owns [context].
  ///
  /// Read by [RouteTransitions] so a transition can track the finger
  /// linearly instead of through its curve. Returns `false` for any route
  /// that is not a [SwipeBackPage], which is what keeps the non-iOS and
  /// opted-out paths byte-for-byte unchanged.
  static bool isDragging(BuildContext context) {
    final scope =
        context.dependOnInheritedWidgetOfExactType<_SwipeBackDragScope>();
    return scope?.dragging ?? false;
  }
}

/// Publishes "a back-swipe is in flight" down to the transitions builder.
class _SwipeBackDragScope extends InheritedWidget {
  const _SwipeBackDragScope({
    required this.dragging,
    required super.child,
  });

  final bool dragging;

  @override
  bool updateShouldNotify(_SwipeBackDragScope oldWidget) =>
      dragging != oldWidget.dragging;
}

/// Mirrors go_router's own (private) `_CustomTransitionPageRoute`, adding the
/// back-gesture detector and exposing the protected route controller to it.
///
/// Every getter below is a straight copy of go_router's so the route behaves
/// identically in every other respect.
class _SwipeBackPageRoute<T> extends PageRoute<T> {
  _SwipeBackPageRoute(SwipeBackPage<T> page) : super(settings: page);

  // Read live rather than cached: Navigator swaps `settings` for the newest
  // Page whenever GoRouter rebuilds the route match list.
  SwipeBackPage<T> get _page => settings as SwipeBackPage<T>;

  @override
  bool get barrierDismissible => _page.barrierDismissible;

  @override
  Color? get barrierColor => _page.barrierColor;

  @override
  String? get barrierLabel => _page.barrierLabel;

  @override
  Duration get transitionDuration => _page.transitionDuration;

  @override
  Duration get reverseTransitionDuration => _page.reverseTransitionDuration;

  @override
  bool get maintainState => _page.maintainState;

  @override
  bool get fullscreenDialog => _page.fullscreenDialog;

  @override
  bool get opaque => _page.opaque;

  /// Whether this route installs the gesture at all.
  ///
  /// `defaultTargetPlatform` rather than `Theme.of(context).platform` so the
  /// check is available outside build and can be overridden in tests via
  /// `debugDefaultTargetPlatformOverride`.
  bool get _swipeBackInstalled =>
      _page.swipeBack && defaultTargetPlatform == TargetPlatform.iOS;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) =>
      Semantics(
        scopesRoute: true,
        explicitChildNodes: true,
        child: _page.child,
      );

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (!_swipeBackInstalled) {
      // Identical to go_router's own route. Nothing added, nothing wrapped.
      return _page.transitionsBuilder(
        context,
        animation,
        secondaryAnimation,
        child,
      );
    }

    // The detector must wrap `child` *here* rather than inside [buildPage]:
    // `_ModalScope` wraps the page content in `IgnorePointer` for the
    // duration of a user gesture, so a Listener placed inside the page would
    // stop receiving pointers the moment the drag began. Flutter's own
    // Cupertino implementation sits at exactly this level for the same
    // reason.
    return _SwipeBackDragScope(
      dragging: popGestureInProgress,
      child: Builder(
        builder: (innerContext) => _page.transitionsBuilder(
          innerContext,
          animation,
          secondaryAnimation,
          SwipeBackDetector(
            enabledCallback: () => popGestureEnabled,
            onStartPopGesture: _startPopGesture,
            child: child,
          ),
        ),
      ),
    );
  }

  /// Null if the route stopped being swipeable between the pointer landing
  /// and the recognizer winning the arena.
  ///
  /// Cupertino asserts here instead. That window is real in this app — a
  /// realtime battle update can `go()` to another route while a finger is
  /// still inside the 18pt touch slop, which makes `secondaryAnimation`
  /// non-dismissed and would crash a debug build mid-gesture. Re-checking
  /// and bailing costs nothing and cannot crash.
  SwipeBackGestureController? _startPopGesture() {
    if (!popGestureEnabled) return null;
    return SwipeBackGestureController(
      navigator: navigator!,
      // `controller` is @protected on TransitionRoute; reading it from a
      // subclass is the sanctioned access, and is how CupertinoPageRoute
      // hands its own controller to its own gesture detector.
      controller: controller!,
      forwardDuration: transitionDuration,
      reverseDuration: reverseTransitionDuration,
      getIsCurrent: () => isCurrent,
      getIsActive: () => isActive,
    );
  }
}

/// Catches a horizontal drag anywhere on the page and hands it to a
/// controller that drives the route animation.
///
/// Public only so widget tests can assert on its presence. Do not use it
/// directly — [RouteTransitions] installs it.
class SwipeBackDetector extends StatefulWidget {
  const SwipeBackDetector({
    super.key,
    required this.enabledCallback,
    required this.onStartPopGesture,
    required this.child,
  });

  /// Evaluated on pointer-down, so it always reflects live route state.
  final ValueGetter<bool> enabledCallback;

  /// Returns null if the route is no longer swipeable, in which case the
  /// drag is simply ignored.
  final ValueGetter<SwipeBackGestureController?> onStartPopGesture;

  final Widget child;

  @override
  State<SwipeBackDetector> createState() => _SwipeBackDetectorState();
}

class _SwipeBackDetectorState extends State<SwipeBackDetector> {
  SwipeBackGestureController? _controller;
  late HorizontalDragGestureRecognizer _recognizer;

  @override
  void initState() {
    super.initState();
    _recognizer = HorizontalDragGestureRecognizer(debugOwner: this)
      ..onStart = _handleDragStart
      ..onUpdate = _handleDragUpdate
      ..onEnd = _handleDragEnd
      ..onCancel = _handleDragCancel;
  }

  @override
  void dispose() {
    _recognizer.dispose();
    // Disposed mid-drag — release the Navigator's gesture lock or it stays
    // held forever and every later gesture is refused.
    if (_controller != null) {
      final stranded = _controller;
      _controller = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (stranded!.navigator.mounted) {
          stranded.navigator.didStopUserGesture();
        }
      });
    }
    super.dispose();
  }

  void _handleDragStart(DragStartDetails details) {
    assert(_controller == null);
    _controller = widget.onStartPopGesture();
  }

  void _handleDragUpdate(DragUpdateDetails details) {
    final width = context.size?.width ?? 0;
    if (width == 0) return;
    _controller?.dragUpdate(_toLogical(details.primaryDelta! / width));
  }

  void _handleDragEnd(DragEndDetails details) {
    final width = context.size?.width ?? 0;
    final velocity = width == 0
        ? 0.0
        : _toLogical(details.velocity.pixelsPerSecond.dx / width);
    _controller?.dragEnd(velocity);
    _controller = null;
  }

  void _handleDragCancel() {
    // Fires paired with a pointer-down that never became a drag, so the
    // controller may legitimately be null.
    _controller?.dragEnd(0);
    _controller = null;
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (widget.enabledCallback()) {
      _recognizer.addPointer(event);
    }
  }

  double _toLogical(double value) => switch (Directionality.of(context)) {
        TextDirection.rtl => -value,
        TextDirection.ltr => value,
      };

  @override
  Widget build(BuildContext context) {
    // Ancestor, not overlay — this placement IS the feature. See the header
    // comment: hit-testing descends to `child` first and only then adds this
    // Listener, so anything inside the page registers its recognizer ahead
    // of ours and wins the drag. An overlay would reverse that and swallow
    // every carousel and map.
    //
    // `opaque` rather than the default `deferToChild`: a drag starting on a
    // bare patch of background with no hit-testable widget under it must
    // still reach us. Children are added to the hit-test result before this
    // Listener either way, so their priority is unaffected.
    //
    // No Stack and no layout wrapper, so this cannot alter any screen's
    // layout, and unlike the overlay it never sits between a tap and its
    // target.
    return Listener(
      onPointerDown: _handlePointerDown,
      behavior: HitTestBehavior.opaque,
      child: widget.child,
    );
  }
}

/// Drives one route's animation controller from a drag, then either commits
/// the pop or settles back.
///
/// Works entirely in the controller's logical range: 1.0 is "this page fully
/// on top", 0.0 is "this page gone".
class SwipeBackGestureController {
  SwipeBackGestureController({
    required this.navigator,
    required this.controller,
    required this.forwardDuration,
    required this.reverseDuration,
    required this.getIsCurrent,
    required this.getIsActive,
  }) {
    navigator.didStartUserGesture();
  }

  final NavigatorState navigator;
  final AnimationController controller;
  final Duration forwardDuration;
  final Duration reverseDuration;
  final ValueGetter<bool> getIsCurrent;
  final ValueGetter<bool> getIsActive;

  void dragUpdate(double delta) {
    controller.value -= delta;
  }

  /// [velocity] is a fraction of screen width per second.
  void dragEnd(double velocity) {
    final isCurrent = getIsCurrent();
    final bool settleForward;

    if (!isCurrent) {
      // Something popped this route programmatically while the finger was
      // still down. Direction is then decided by whether it is still on the
      // stack, not by the drag. (flutter#141268)
      settleForward = getIsActive();
    } else if (velocity.abs() >= _kMinFlingVelocity) {
      settleForward = velocity <= 0;
    } else {
      settleForward = controller.value > 0.5;
    }

    if (settleForward) {
      controller.animateTo(
        1.0,
        duration: forwardDuration,
        curve: Motion.curves.standard,
      );
    } else {
      if (isCurrent) {
        // Reuse the Navigator's own pop so GoRouter's match list, the
        // observers and any pop result all behave exactly as they do for a
        // tap on the back button.
        navigator.pop();
      }
      // `didPop` already started reversing the controller; retime it so the
      // remaining distance uses the route's reverse duration.
      if (controller.isAnimating) {
        controller.animateBack(
          0.0,
          duration: reverseDuration,
          curve: Motion.curves.decel,
        );
      }
    }

    // Hold the Navigator's gesture lock until the settle finishes, so the
    // transition keeps tracking linearly instead of flipping back to its
    // curve mid-flight. Releasing it is mandatory on every path.
    if (controller.isAnimating) {
      late AnimationStatusListener onSettled;
      onSettled = (status) {
        navigator.didStopUserGesture();
        controller.removeStatusListener(onSettled);
      };
      controller.addStatusListener(onSettled);
    } else {
      navigator.didStopUserGesture();
    }
  }
}
