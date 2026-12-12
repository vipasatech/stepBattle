import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_design_icons_flutter/material_design_icons_flutter.dart';

import '../config/colors.dart';
import '../config/motion.dart';
import '../providers/run_session_provider.dart';
import '../sheets/add_friends_sheet.dart';
import '../sheets/new_battle_selection_sheet.dart';
import 'pressable.dart';

/// Speed-dial quick actions, anchored bottom-right ABOVE the shell's
/// floating nav pill.
///
/// Three actions, listed top → bottom the way the user reads them:
///
///   1. Add / Search friends — opens [AddFriendsSheet] on the Search
///      tab, the same sheet the Home / Clan app-bar Friends button
///      opens (manage mode).
///   2. New battle          — opens [NewBattleSelectionSheet], the same
///      sheet the Battles tab's "New Battle" button opens.
///   3. Start Track         — switches to the Track tab so the user
///      lands on the existing "Start run" card. If a session is
///      already live it jumps straight to `/track/live` instead.
///
/// Every action is a SHORTCUT to an entry point that already exists.
/// Nothing was moved or removed to make room for this — the Friends
/// app-bar button, the Battles "New Battle" button and the Track nav
/// tab all still work exactly as before.
///
/// ── Why this lives in the shell's Stack, not the Scaffold's FAB slot
///
/// The expanded state needs a full-screen scrim, which the Scaffold's
/// `floatingActionButton` slot can't paint (it's laid out tight to the
/// button). Rendering the whole dial as one Stack child instead keeps
/// the button, the scrim and the action column in a single widget with
/// one controller, so there's no second copy of the button to keep in
/// geometric sync. It sits BELOW [OnboardingTourOverlay] in that Stack,
/// so the tour still covers and blocks it — which matters, because
/// [NewBattleSelectionSheet] has a tour-only branch that hands off to
/// the BattlesScreen listener and would be stranded if this fired from
/// the Home tab mid-tour.
///
/// ── Geometry
///
/// Mirrors `_BottomNavBar`'s layout arithmetic rather than measuring it:
/// pill 62 + 12 vertical padding + `max(viewPadding.bottom, 8)` from its
/// SafeArea minimum. `viewInsets.bottom` is added on top so the button
/// rides above the keyboard the same way the Scaffold lifts the nav bar
/// when one opens. If `_BottomNavBar`'s constants change, the three
/// `_kNav*` values below have to change with them.
class QuickActionsFab extends ConsumerStatefulWidget {
  /// 0 = nav fully compressed, 1 = fully expanded. Fed straight from
  /// the shell's `_navExpand` controller so the button recedes with the
  /// bar on scroll-down instead of floating free of it.
  final double navExpandT;

  /// False on in-shell drill-downs (Profile, Settings, Health Setup,
  /// Discover, …) where a quick-action button is noise. The widget
  /// stays mounted and scales away, so returning to a tab root fades
  /// it back in rather than popping it.
  final bool visible;

  /// Branch switcher — `StatefulNavigationShell.goBranch`.
  final void Function(int branchIndex) onGoToBranch;

  const QuickActionsFab({
    super.key,
    required this.navExpandT,
    required this.visible,
    required this.onGoToBranch,
  });

  /// Track's branch index in the shell. Must match `_BottomNavBar._kTrack`.
  static const int kTrackBranch = 2;

  /// Finder handle for the main button. The glyph it paints is a custom
  /// shape rather than an [IconData], so there's no `find.byIcon` to
  /// reach it with — tests target this instead. Keeping it public means
  /// a future glyph change can't silently break them again.
  static const Key mainButtonKey = Key('quickActionsFab.main');

  @override
  ConsumerState<QuickActionsFab> createState() => _QuickActionsFabState();
}

// ── Layout constants ───────────────────────────────────────────────
// The three _kNav* values mirror `_BottomNavBar` in main_shell.dart.
const double _kNavPillHeight = 62;
const double _kNavVerticalPad = 12; // EdgeInsets.symmetric(vertical: 6)
const double _kNavSafeMinimum = 8; // SafeArea(minimum: bottom 8)

const double _kFabSize = 56;

/// Side of the glyph box inside the button. Unchanged from the `Icon`
/// this replaced, so the button's internal padding is identical. The
/// sparkle's big star fills 0.82 of its box (vs roughly 0.63 for the
/// Material `+` glyph), so it reads a little larger at the same number
/// — drop this to ~26 if it wants more air.
const double _kGlyphSize = 28;
const double _kMiniSize = 48;
const double _kFabRight = 16;

/// Gap between the main button and the first action row.
const double _kFirstRowGap = 16;

/// Gap between two action rows.
const double _kRowGap = 14;

/// Scale the button shrinks to when the nav bar is fully compressed.
/// Identical to `_BottomNavBar._scaleCompressed` so the two recede in
/// lockstep.
const double _kNavScaleCompressed = 0.78;

/// Opacity at fully-compressed. A slight recede — the bar itself
/// doesn't fade, but a lone button floating at full strength over
/// scrolling content reads as detached from it.
const double _kCompressedOpacity = 0.85;

/// Peak dim behind the open dial. The rows' labels sit on
/// [AppColors.surface] pills rather than bare on the scrim, so this can
/// go dark without costing legibility.
const double _kScrimOpacity = 0.78;

const Duration _kOpenDuration = Duration(milliseconds: 340);
const Duration _kCloseDuration = Duration(milliseconds: 240);

/// Fade/scale when the dial appears on a tab root or leaves for a
/// drill-down.
const Duration _kRevealDuration = Duration(milliseconds: 220);

/// Fraction of the open animation each successive row is delayed by.
const double _kStagger = 0.10;

class _QuickActionsFabState extends ConsumerState<QuickActionsFab>
    with TickerProviderStateMixin {
  late final AnimationController _open;

  /// 1 = on a tab root, 0 = on a drill-down. An explicit controller
  /// rather than AnimatedOpacity / AnimatedScale: those retarget on
  /// every value change, and the nav-sync factors below change EVERY
  /// frame while the bar is compressing, so an implicit animation
  /// would restart its 220 ms tween ~60 times a second and trail the
  /// bar instead of tracking it. One controller also means one
  /// multiplied Opacity and one Transform instead of nesting both.
  late final AnimationController _reveal;

  @override
  void initState() {
    super.initState();
    _open = AnimationController(
      vsync: this,
      duration: _kOpenDuration,
      reverseDuration: _kCloseDuration,
    );
    _reveal = AnimationController(
      vsync: this,
      duration: _kRevealDuration,
      value: widget.visible ? 1 : 0,
    );
  }

  @override
  void didUpdateWidget(covariant QuickActionsFab old) {
    super.didUpdateWidget(old);
    if (widget.visible != old.visible) {
      if (widget.visible) {
        _reveal.forward();
      } else {
        _reveal.reverse();
      }
    }
    // Drilling into Profile / Settings while the dial is open can't
    // normally happen (the scrim swallows the tap that would do it),
    // but a deep link or a notification tap can change route from
    // underneath us. Fold the menu away rather than leaving an
    // orphaned scrim over a screen with no button to close it.
    // Guarded no-op when already shut, so running on every rebuild is
    // free.
    if (!widget.visible) _close();
  }

  @override
  void dispose() {
    _open.dispose();
    _reveal.dispose();
    super.dispose();
  }

  bool get _isOpen =>
      _open.status == AnimationStatus.forward ||
      _open.status == AnimationStatus.completed;

  void _close() {
    if (_open.status != AnimationStatus.dismissed &&
        _open.status != AnimationStatus.reverse) {
      _open.reverse();
    }
  }

  /// Android back. Closes the menu before the press reaches the route.
  ///
  /// Returning false when the menu is shut lets the press fall straight
  /// through to the parent dispatcher and on to the Router, so
  /// sheet-dismiss and branch-pop keep working exactly as they do today.
  ///
  /// PopScope would NOT work here: go_router's `popRoute` calls
  /// `maybePop` on the INNERMOST branch navigator only and never falls
  /// back to the root one, and this widget lives outside that branch
  /// navigator in the shell route — so from a tab root the callback
  /// would never fire.
  Future<bool> _handleBack() async {
    if (!_isOpen) return false;
    _close();
    return true;
  }

  void _toggle() {
    HapticFeedback.lightImpact();
    // forward()/reverse() both resume from the CURRENT value, so a tap
    // part-way through either direction turns the motion around instead
    // of restarting it.
    if (_isOpen) {
      _open.reverse();
    } else {
      _open.forward();
    }
  }

  /// Fires [action] immediately and folds the menu away underneath it.
  /// Deliberately not awaited — waiting out the 240 ms close before
  /// opening a sheet reads as lag, and every action here puts a
  /// root-navigator surface over the dial anyway.
  void _run(VoidCallback action) {
    HapticFeedback.selectionClick();
    _open.reverse();
    action();
  }

  void _openFriends() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      // Root navigator so the sheet's bottom action area clears the
      // shell's floating nav (extendBody: true on the shell Scaffold).
      // Same as FriendsAppBarButton.
      useRootNavigator: true,
      backgroundColor: Colors.transparent,
      builder: (_) => const AddFriendsSheet(
        mode: FriendsSheetMode.manage,
        // Tab 1 = Search. The app-bar button lands on Friends (or
        // Requests when some are pending) because it's a "manage my
        // friends" entry point; this one is explicitly "add / search",
        // so it opens where you type a @username or #UserCode.
        initialTab: 1,
      ),
    );
  }

  void _newBattle() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useRootNavigator: true,
      backgroundColor: Colors.transparent,
      builder: (_) => const NewBattleSelectionSheet(),
    );
  }

  void _startTrack() {
    // A live session jumps straight to the recording screen; `push`
    // (not `go`, which the Track hub uses) so Android back returns to
    // whichever tab the user fired this from instead of exiting.
    if (ref.read(isTrackActiveProvider)) {
      context.push('/track/live');
    } else {
      widget.onGoToBranch(QuickActionsFab.kTrackBranch);
    }
  }

  @override
  Widget build(BuildContext context) {
    // Establishes the Theme dependency that makes this subtree rebuild
    // on a light/dark toggle. Everything below reads AppColors.*, which
    // are static getters off a global brightness flag — without this
    // they'd stay on the previous theme until the next touch event.
    Theme.of(context);

    // Honour the OS "reduce motion" toggle. Set here rather than in
    // initState because MediaQuery isn't available there, and the user
    // can flip the setting while the app is running.
    _open.duration = Motion.adaptDuration(context, _kOpenDuration);
    _open.reverseDuration = Motion.adaptDuration(context, _kCloseDuration);
    _reveal.duration = Motion.adaptDuration(context, _kRevealDuration);

    final mq = MediaQuery.of(context);
    final navSlot = _kNavPillHeight +
        _kNavVerticalPad +
        math.max(mq.padding.bottom, _kNavSafeMinimum);
    final fabBottom = navSlot + 16 + mq.viewInsets.bottom;

    // Top → bottom, the order the user listed them in.
    final actions = <_QuickAction>[
      _QuickAction(
        icon: Icons.person_add_alt_1,
        label: 'Add / Search friends',
        onTap: () => _run(_openFriends),
      ),
      _QuickAction(
        // Same glyph the Battles nav tab uses, so the shortcut and its
        // destination read as the same thing.
        icon: MdiIcons.swordCross,
        label: 'New battle',
        onTap: () => _run(_newBattle),
      ),
      _QuickAction(
        icon: Icons.directions_run,
        label: 'Start Track',
        onTap: () => _run(_startTrack),
      ),
    ];

    final navScale =
        _kNavScaleCompressed + (1 - _kNavScaleCompressed) * widget.navExpandT;
    final navOpacity =
        _kCompressedOpacity + (1 - _kCompressedOpacity) * widget.navExpandT;

    // BackButtonListener sits OUTSIDE the AnimatedBuilder, with a
    // method tear-off rather than an inline closure, on purpose. Its
    // didUpdateWidget re-registers and re-takes dispatcher priority
    // whenever the callback's identity changes — a fresh closure per
    // frame would do that ~60 times a second through every open and
    // every scroll-driven nav rebuild, and stomp on the priority of
    // any other listener in the tree while doing it. Instance method
    // tear-offs compare equal, so this registers exactly once.
    return BackButtonListener(
      onBackButtonPressed: _handleBack,
      child: AnimatedBuilder(
        animation: Listenable.merge([_open, _reveal]),
        builder: (context, _) {
          final t = _open.value;
          final open = t > 0;
          final revealT = Motion.curves.standard.transform(_reveal.value);

          // Opening restores full size even if the user had scrolled the
          // nav into its compressed state — the dial is the focus once
          // the scrim is up, so it shouldn't sit there shrunken. The
          // reveal factor multiplies in, so one Opacity and one
          // Transform carry both the nav sync and the route fade.
          final buttonScale =
              (navScale + (1 - navScale) * t) * (0.6 + 0.4 * revealT);
          final buttonOpacity = (navOpacity + (1 - navOpacity) * t) * revealT;

          return Stack(
            children: [
              Positioned.fill(
                child: IgnorePointer(
                  ignoring: !open,
                  child: GestureDetector(
                    onTap: _close,
                    behavior: HitTestBehavior.opaque,
                    // No BackdropFilter: it re-blurs every frame of the
                    // 340 ms open, which is the exact per-frame cost the
                    // nav bar was rewritten to avoid on Android. A flat
                    // dim does the job.
                    child: ColoredBox(
                      color: Colors.black.withValues(alpha: _kScrimOpacity * t),
                    ),
                  ),
                ),
              ),

              // Action column. Anchored by its BOTTOM edge so it grows
              // upward out of the button, and in its own Positioned so
              // it contributes no height when shut — a Column holding
              // both would push the button down as the rows appeared.
              Positioned(
                // Centres the 48 dp mini circles on the 56 dp button.
                right: _kFabRight + (_kFabSize - _kMiniSize) / 2,
                bottom: fabBottom + _kFabSize + _kFirstRowGap,
                // The rows stay mounted when the dial is shut (scaled
                // and faded to nothing), so ExcludeSemantics is what
                // keeps a screen reader from announcing three buttons
                // that aren't on screen. IgnorePointer only stops
                // touches.
                child: ExcludeSemantics(
                  excluding: !open,
                  child: IgnorePointer(
                    ignoring: !open,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        for (int i = 0; i < actions.length; i++) ...[
                          if (i > 0) const SizedBox(height: _kRowGap),
                          _ActionRow(
                            action: actions[i],
                            t: t,
                            // Stagger counts from the BUTTON outward, so
                            // the nearest row leads on open and the
                            // furthest leads on close — the list unrolls
                            // and re-rolls along the same path.
                            staggerIndex: actions.length - 1 - i,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),

              Positioned(
                right: _kFabRight,
                bottom: fabBottom,
                child: ExcludeSemantics(
                  excluding: !widget.visible,
                  child: IgnorePointer(
                    ignoring: !widget.visible,
                    child: Opacity(
                      // RenderOpacity skips its saveLayer at 1.0, so the
                      // common case — tab root, nav expanded, dial shut
                      // — costs nothing.
                      opacity: buttonOpacity.clamp(0.0, 1.0),
                      child: Transform.scale(
                        scale: buttonScale,
                        child: _MainButton(t: t, onTap: _toggle),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Descriptor for one row of the dial.
class _QuickAction {
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _QuickAction({
    required this.icon,
    required this.label,
    required this.onTap,
  });
}

/// The main button. [t] is the open controller's raw value.
class _MainButton extends StatelessWidget {
  final double t;
  final VoidCallback onTap;

  const _MainButton({required this.t, required this.onTap});

  @override
  Widget build(BuildContext context) {
    // `AppColors.*` resolves off a global brightness flag rather than an
    // InheritedWidget, so this button would keep painting the previous
    // theme's violet and amber after a light/dark toggle unless it
    // depends on Theme. The read IS the dependency; the value is unused.
    Theme.of(context);

    // 135° of rotation. On the old `+` this was the whole close
    // affordance — it became a `×` with no icon swap, so no crossfade
    // seam mid-rotation. The sparkle keeps it and keeps the trick: the
    // big star has 4-fold symmetry, so 135° lands it 45° off axis and
    // its points go from N/E/S/W to the diagonals — the same
    // plus-to-cross read. The small star swings a visible quarter of
    // the way round the glyph, which is the state change you actually
    // notice.
    final turns = Motion.curves.emphasized.transform(t) * (135 / 360);

    return Semantics(
      button: true,
      label: t > 0.5 ? 'Close quick actions' : 'Quick actions',
      // Pressable supplies the scale-on-press every other tappable in
      // the app has. `haptic: false` because _toggle / _run already
      // fire one — leaving it on would double up.
      child: Pressable(
        haptic: false,
        child: GestureDetector(
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: Container(
            key: QuickActionsFab.mainButtonKey,
            width: _kFabSize,
            height: _kFabSize,
            decoration: BoxDecoration(
              color: AppColors.primary,
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                  color: AppColors.primary.withValues(alpha: 0.38),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
                ),
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.22),
                  blurRadius: 10,
                  offset: const Offset(0, 3),
                ),
              ],
            ),
            child: Center(
              child: Transform.rotate(
                angle: turns * 2 * math.pi,
                child: const _SparkleTwin(size: _kGlyphSize),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// One label + mini-circle row.
class _ActionRow extends StatelessWidget {
  final _QuickAction action;
  final double t;
  final int staggerIndex;

  const _ActionRow({
    required this.action,
    required this.t,
    required this.staggerIndex,
  });

  @override
  Widget build(BuildContext context) {
    final start = staggerIndex * _kStagger;

    // Circle: rises, scales up past 1 and settles. The spring curve is
    // the app's existing overshoot token.
    final circleT =
        Interval(start, start + 0.70, curve: Motion.curves.spring).transform(t);
    // Fade on its own, gentler curve — an overshooting opacity clamps
    // flat at 1 and makes the row look like it arrives late.
    final fadeT = Interval(start, start + 0.45, curve: Motion.curves.standard)
        .transform(t);
    // Label trails the circle by a beat and slides out from behind it,
    // so the circle lands first and the name follows it out.
    final labelT =
        Interval(start + 0.12, start + 0.72, curve: Motion.curves.emphasized)
            .transform(t);

    return Semantics(
      button: true,
      label: action.label,
      child: Pressable(
        haptic: false,
        child: GestureDetector(
          onTap: action.onTap,
          behavior: HitTestBehavior.opaque,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Opacity(
                opacity: labelT.clamp(0.0, 1.0),
                child: Transform.translate(
                  offset: Offset(28 * (1 - labelT), 0),
                  child: _Label(text: action.label),
                ),
              ),
              const SizedBox(width: 12),
              Opacity(
                opacity: fadeT.clamp(0.0, 1.0),
                child: Transform.translate(
                  offset: Offset(0, 22 * (1 - circleT)),
                  child: Transform.scale(
                    scale: 0.5 + 0.5 * circleT,
                    child: Container(
                      width: _kMiniSize,
                      height: _kMiniSize,
                      decoration: BoxDecoration(
                        color: AppColors.primary,
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: AppColors.primary.withValues(alpha: 0.32),
                            blurRadius: 14,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: Center(
                        child: Icon(
                          action.icon,
                          size: 22,
                          color: AppColors.onPrimary,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Name pill beside a mini circle.
///
/// The reference design sets these as bare text on the scrim. A pill on
/// [AppColors.surface] instead keeps the label legible at any scrim
/// opacity and in both themes, and matches the pill vocabulary the app
/// already uses (nav bar, status pills, Pro badge).
class _Label extends StatelessWidget {
  final String text;

  const _Label({required this.text});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.outlineVariant, width: 1),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.18),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelMedium?.copyWith(
              color: AppColors.onSurface,
              fontWeight: FontWeight.w700,
            ),
      ),
    );
  }
}

/// The twin-star glyph on the main button.
///
/// Painted rather than loaded from `assets/icons/sparkle-twin.svg`,
/// which stays on disk as the design source. Three reasons: the asset
/// isn't registered under `flutter: assets:` and registering it would
/// pull `flutter_svg` into the shell's hot path for one 28 dp glyph; a
/// painter takes the live [AppColors] tokens directly instead of
/// needing a per-star `colorFilter`; and two filled paths cost less per
/// frame than a parsed picture, which matters on a button that repaints
/// through every open, close and scroll-driven nav compression.
///
/// ── The SVG's blink is deliberately not reproduced
///
/// The source blinks its two stars out of phase on a 2.2 s loop. That
/// is not here, and it isn't an oversight:
///
///   * This button is mounted on every tab root. An infinitely
///     repeating controller would hold a ticker — and so a 60 fps
///     frame request — open for the entire life of the app, on a
///     fitness app users leave in the foreground while walking. The
///     nav bar next to it was rewritten specifically to stop paying
///     per-frame costs on Android.
///   * It would hang `pumpAndSettle`, which never returns while an
///     animation is scheduled. Six existing tests in
///     `test/widget/quick_actions_fab_test.dart` call it.
///
/// If the shimmer is wanted, the cheap version is to drive the two
/// opacities off the existing `_open` controller so the glyph breathes
/// once as the dial opens and once as it shuts. That settles, so it
/// costs nothing at rest and keeps the tests green.
class _SparkleTwin extends StatelessWidget {
  final double size;

  const _SparkleTwin({required this.size});

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(
        painter: _SparkleTwinPainter(
          bigColor: AppColors.onPrimary,
          smallColor: AppColors.amber,
        ),
      ),
    );
  }
}

/// Transcribed 1:1 from the two `<path d="...">` in
/// `assets/icons/sparkle-twin.svg`. Coordinates are left in that file's
/// 38x38 viewBox and the canvas is scaled instead, so the numbers below
/// can be diffed against the SVG without arithmetic. Edit one, edit
/// both.
class _SparkleTwinPainter extends CustomPainter {
  /// Big centred star — carries the glyph. Sits on [AppColors.primary],
  /// so this is [AppColors.onPrimary] (white), exactly the colour the
  /// `+` it replaced was painted in.
  final Color bigColor;

  /// Small top-trailing star. [AppColors.amber] — the app's existing
  /// warm accent. Held slightly back in opacity so it reads as
  /// secondary to the big star rather than competing with it.
  final Color smallColor;

  const _SparkleTwinPainter({
    required this.bigColor,
    required this.smallColor,
  });

  /// The viewBox the path coordinates below are expressed in.
  static const double _box = 38;

  /// Matches `opacity` on the small star's path in the SVG.
  static const double _smallOpacity = 0.9;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.shortestSide / _box);

    final big = Path()
      ..moveTo(19, 3.42)
      ..cubicTo(20.71, 13.86, 24.14, 17.29, 34.58, 19)
      ..cubicTo(24.14, 20.71, 20.71, 24.14, 19, 34.58)
      ..cubicTo(17.29, 24.14, 13.86, 20.71, 3.42, 19)
      ..cubicTo(13.86, 17.29, 17.29, 13.86, 19, 3.42)
      ..close();

    final small = Path()
      ..moveTo(31.87, 2)
      ..cubicTo(32.43, 5.44, 33.56, 6.57, 37, 7.13)
      ..cubicTo(33.56, 7.69, 32.43, 8.82, 31.87, 12.26)
      ..cubicTo(31.31, 8.82, 30.18, 7.69, 26.74, 7.13)
      ..cubicTo(30.18, 6.57, 31.31, 5.44, 31.87, 2)
      ..close();

    canvas.drawPath(big, Paint()..color = bigColor);
    canvas.drawPath(
      small,
      Paint()..color = smallColor.withValues(alpha: _smallOpacity),
    );

    canvas.restore();
  }

  @override
  bool shouldRepaint(_SparkleTwinPainter old) =>
      old.bigColor != bigColor || old.smallColor != smallColor;
}
