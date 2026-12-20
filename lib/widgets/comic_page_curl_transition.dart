// comic_page_curl_transition.dart
//
// Touch-responsive page curl for the PanelShift reader.
//
// How it works
// ------------
// * The PageView keeps doing all scrolling, snapping and `onPageChanged`.
//   The curl is a pure visual layer driven by `PageController`'s scroll
//   position, so it plays for finger drags AND for programmatic
//   `animateToPage` calls (tap navigation), in both directions.
// * Pages are "stacked": every page is shifted back to x = 0. For a scroll
//   position between items k and k+1 one of them is the sheet being peeled
//   ("top") and the other is revealed underneath ("under").
// * The peeled sheet is a cylinder roll plus a flat flap showing the back of
//   the paper. The page widget itself is painted once (clipped with a path);
//   the roll, flap and shadows are canvas paths/gradients. InteractiveViewer /
//   panel overlays / TransformationController are untouched.
// * True edge-to-finger tracking (perpendicular bisector rule):
//   When the finger lands, its height picks the active corner on the sheet's
//   free edge ([_kCornerSnap]). As the finger moves, the fold line is placed
//   at the perpendicular bisector between that active corner and the finger:
//     - Midpoint M = (corner + finger) / 2 lies on the fold reflection axis.
//     - Normal = normalize(corner - finger).
//     - Accounting for the cylinder roll arc, fold = s(M) - pi * r / 2.
//   So the vertical free edge / grabbed corner lands directly under the finger
//   (instead of the fold itself sticking to the finger), and pulling diagonally
//   from the top or bottom snaps that corner to the finger with a natural fold
//   angle.
// * Early-release completion:
//   Releasing a swipe past [_kReleaseCompleteTravel] (or with forward flick
//   velocity) smoothly completes the page turn. The settle duration is the
//   reader's speed-scaled turn duration ([ComicCurlPageView.turnDuration])
//   times the fraction of the page still to travel, so users do not need a
//   full-width swipe to turn a page and the speed setting maps 1:1 onto it.
// * One turn per touch:
//   The first drag past a tiny deadzone locks the gesture to forward or
//   backward; from then on the scroll position is clamped to that single
//   page turn, so dragging back can only uncurl to the starting page.
// * Smooth fades:
//   Both the back face (flap + ghost/verso) and shadows/highlights dissolve
//   smoothly near the ends of a turn so landscape single-page curls never
//   linger on screen before abruptly vanishing.
// * Book leaves share the same smooth easing and duration as single pages,
//   honoring the reader's turn-speed setting for both drags and taps.
//
// Usage: replace `PageView.builder(` with `ComicCurlPageView.builder(`.
// Assumes viewportFraction == 1.0 (one page per viewport).

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// Returns the rect (in item/viewport coordinates) occupied by the paper of
/// the page at [index]. Return null to use the whole viewport.
typedef ComicCurlPaperRectBuilder = Rect? Function(int index, Size viewport);

/// Page rects (viewport coordinates) of a two-page spread. [left] and [right]
/// meet at the spine. A blank placeholder page still needs a rect.
@immutable
class ComicCurlLeaves {
  const ComicCurlLeaves({required this.left, required this.right});

  final Rect left;
  final Rect right;
}

/// Returns the leaves of the item at [index], or null when the item is not a
/// two-page spread (single page, wide page, zoomed in...). Null keeps the
/// whole-sheet curl for that item.
typedef ComicCurlLeavesBuilder = ComicCurlLeaves? Function(
    int index,
    Size viewport,
    );

// Fold orientation. Soft limit keeps extreme diagonal drags responsive without
// snapping to horizontal.
const double _kSoftTiltLimit = 1.25; // radians (~72 deg)
const double _kTiltRunFloorFraction = 0.08;
// Which point of the free edge is "the corner". The finger's landing height,
// measured from the sheet's centre, is multiplied by this and clamped to the
// edge: 1 = exact landing height, 2 = outer quarters snap to real corners.
const double _kCornerSnap = 2.0;
// Direction of the vertical response. 1 = natural paper physics where dragging
// a top corner downward folds diagonally downward.
const double _kSwipeTiltSign = 1.0;

// Touch filter: movements larger than [_kTouchJitterPx] are followed with no
// latency; only tiny tremor is low-pass filtered.
const double _kTouchMinFollow = 0.65;
const double _kTouchJitterPx = 5.0;

// Single-page and book curls finish at [_kCurlCompletionTravel] of travel; the
// last stretch is an eased, effect-free hand-off to the PageView.
const double _kCurlCompletionTravel = 0.98;
const double _kCompletionEaseStart = 0.85;
// Folds ease toward straight over the second half of the curl.
const double _kStraightFoldStart = 0.65;

// --- Direct finger tracking ----------------------------------------------------
const double _kFingerRampFraction = 0.06;
const double _kFingerRampMinPx = 8.0;
const double _kFingerTailStart = 0.92;

// --- Early-release completion --------------------------------------------------
// In both single-page and double-page views, releasing a drag past this
// fraction of the page travel smoothly finishes the turn to the next page
// unless the user is actively flicking back toward the start.
const double _kReleaseCompleteTravel = 0.15;
// Forward flick velocity (px/s) that always completes the turn even below the
// travel threshold.
const double _kForwardFlickVelocity = 120.0;
// Backward flick velocity (px/s) that intentionally cancels the turn.
const double _kCancelFlickVelocity = 220.0;

// Book leaf curl travel scale. 1.0 keeps double-page curls mapped 1:1 with the
// scroll progress so they flow through the full duration and honor speed.
const double _kBookTravelScaleMax = 1.0;

// --- One page turn per touch ---------------------------------------------------
// Movement (px) from the touch's origin page before the gesture is locked to
// forward or backward.
const double _kDragDirectionDeadzonePx = 2.0;

// --- Swipe margins -------------------------------------------------------------
const bool _kSwallowMarginSwipes = true;
const double _kRenderedBoundsSlopPx = 1.0;

// --- Programmatic turns & smooth release settles ------------------------------
// Durations are never derived or clamped here: tap/button turns use the exact
// duration the host passes to [PageController.curlTurnBy], and release settles
// scale [ComicCurlPageView.turnDuration] by the remaining travel.
// Fallback only for hosts that do not provide [ComicCurlPageView.turnDuration].
const Duration _kDefaultTurnDuration = Duration(milliseconds: 900);
// Grace added to a programmatic turn's duration before the completion future
// gives up waiting for the scroll position to stop (safety net only).
const Duration _kTurnCompletionGrace = Duration(seconds: 1);
const Curve _kTurnCurve = Cubic(0.42, 0.0, 0.8, 1.0);
// Release settle uses a gentler ease-out curve so
// letting go of a swipe glides smoothly into the next page. Tap turns ignore
// this curve.
const Curve _kReleaseCurve = Curves.easeOutQuart;

const Duration _kVelocityStale = Duration(milliseconds: 80);
const double _kDefaultTouchX = 0.5;
const double _kDefaultTouchY = 0.85;
const double _kDefaultRadiusFraction = 0.075;
const double _kDefaultGhostOpacity = 0.5;
const double _kDefaultGhostPaperOpacity = 1.0;

final Matrix4 _kMirrorX = Matrix4.diagonal3Values(-1.0, 1.0, 1.0);
final Matrix4 _kNoMirror = Matrix4.identity();

const double _kEdgeEps = 1e-4;
const double _kAnchorEps = 1e-4;
const double _kTextureHandoffWindow = 0.025;
// Dissolve window for shadows/highlights near both ends of a turn.
const double _kEffectFadeWindow = 0.08;
// Dissolve window for the back face (flap/ghost/verso) so it fades smoothly
// into the spine instead of lingering and disappearing abruptly.
const double _kBackFadeWindow = 0.12;
const double _kEffectEpsilon = 0.002;

// Snapshot (page texture) budget — capped for fast uploads on 60Hz devices
// without visible softness while the page is in motion.
const double _kSnapshotMaxDpr = 2.0;
const double _kSnapshotMaxPixels = 2.5 * 1024.0 * 1024.0;
const double _kSnapshotMaxDimension = 2048.0;
const double _kSpreadSnapshotMaxDpr = 2.25;
const double _kSpreadSnapshotMaxPixels = 4.0 * 1024.0 * 1024.0;
const double _kSpreadSnapshotMaxDimension = 2560.0;
const double _kSnapshotTotalPixelCap = 10.0 * 1024.0 * 1024.0;
const int _kSnapshotPaintRetries = 3;

const bool _kCaptureSnapshotOnTouchDown = false;
const double _kSnapshotMoveSlop = 10.0;
const Duration _kBuildRefreshDebounce = Duration(milliseconds: 320);
const Duration _kBuildRefreshMaxWait = Duration(milliseconds: 900);
const Duration _kSnapshotRefreshTimeout = Duration(milliseconds: 260);

double _clamp(double v, double lo, double hi) =>
    v < lo ? lo : (v > hi ? hi : v);

double _smoothStep(double edge0, double edge1, double value) {
  if (edge1 <= edge0) return value >= edge1 ? 1.0 : 0.0;
  final double t = _clamp((value - edge0) / (edge1 - edge0), 0.0, 1.0);
  return t * t * (3.0 - 2.0 * t);
}

double _softLimit(double x, double limit) {
  if (limit <= 0.0) return 0.0;
  final double e = math.exp(2.0 * _clamp(x, -20.0 * limit, 20.0 * limit) / limit);
  return limit * (e - 1.0) / (e + 1.0);
}

double _edgeEnvelope(double progress, {double window = _kEffectFadeWindow}) {
  return _smoothStep(0.0, window, math.min(progress, 1.0 - progress));
}

double _curlCompletion(double travel) {
  final double x = _clamp(travel / _kCurlCompletionTravel, 0.0, 1.0);
  if (x <= _kCompletionEaseStart) return x;
  final double u = (x - _kCompletionEaseStart) / (1.0 - _kCompletionEaseStart);
  return _kCompletionEaseStart +
      (1.0 - _kCompletionEaseStart) * (u + u * u - u * u * u);
}

double _bookTravelScale(double viewportWidth, double leafWidth) {
  return 1.0;
}

/// Smoothly finishes an in-flight page turn to the target page ([delta] > 0:
/// next page, < 0: previous page). The duration is [turnDuration] (already
/// scaled by the reader's speed setting) times the remaining travel, so it is
/// exactly proportional to the speed with no minimum or maximum clamp.
bool _finishPageTurn(
    PageController controller,
    int delta,
    Duration turnDuration,
    ) {
  if (delta == 0 ||
      !controller.hasClients ||
      controller.positions.length != 1) {
    return false;
  }
  final ScrollPosition position = controller.position;
  if (position is! ScrollPositionWithSingleContext ||
      !position.hasPixels ||
      !position.hasViewportDimension ||
      !position.hasContentDimensions) {
    return false;
  }
  final double extent =
      position.viewportDimension * controller.viewportFraction;
  if (extent <= 0.0) return false;
  final double page = position.pixels / extent;
  final double targetPage =
  delta > 0 ? page.floorToDouble() + 1.0 : page.ceilToDouble() - 1.0;
  final double target = _clamp(
    targetPage * extent,
    position.minScrollExtent,
    position.maxScrollExtent,
  );
  final double remainingFraction = _clamp(
    (target - position.pixels).abs() / extent,
    0.0,
    1.0,
  );
  if (remainingFraction <= 1e-3) return false;

  final Duration settle = Duration(
    microseconds: (turnDuration.inMicroseconds * remainingFraction).round(),
  );

  unawaited(
    position.animateTo(
      target,
      duration: settle,
      curve: _kReleaseCurve,
    ),
  );
  return true;
}

/// Starts a one-page turn from a settled page, taking exactly [duration].
bool _flingPageTurn(PageController controller, int delta, Duration duration) {
  if (delta == 0 ||
      !controller.hasClients ||
      controller.positions.length != 1) {
    return false;
  }
  final ScrollPosition position = controller.position;
  if (!position.hasPixels ||
      !position.hasViewportDimension ||
      !position.hasContentDimensions) {
    return false;
  }
  final double extent =
      position.viewportDimension * controller.viewportFraction;
  if (extent <= 0.0) return false;
  final double page = position.pixels / extent;
  if ((page - page.roundToDouble()).abs() > 1e-3) return false;
  final double direction = delta > 0 ? 1.0 : -1.0;
  final double target = (page.roundToDouble() + direction) * extent;
  if (target < position.minScrollExtent - 0.5 ||
      target > position.maxScrollExtent + 0.5) {
    return false;
  }
  unawaited(
    position.animateTo(
      target,
      duration: duration,
      curve: _kTurnCurve,
    ),
  );
  return position.isScrollingNotifier.value;
}

/// Programmatic page turns. The caller supplies the exact (speed-scaled)
/// [duration] of the curl.
extension ComicCurlPageControllerTurns on PageController {
  Future<bool> curlTurnBy(int delta, {required Duration duration}) {
    if (!_flingPageTurn(this, delta, duration)) {
      return Future<bool>.value(false);
    }
    final ValueNotifier<bool> scrolling = position.isScrollingNotifier;
    final Completer<bool> done = Completer<bool>();
    void onChanged() {
      if (!scrolling.value && !done.isCompleted) done.complete(true);
    }

    scrolling.addListener(onChanged);
    return done.future
        .timeout(duration + _kTurnCompletionGrace, onTimeout: () => true)
        .whenComplete(() => scrolling.removeListener(onChanged));
  }
}

// ---------------------------------------------------------------------------
// Public widgets
// ---------------------------------------------------------------------------

class ComicCurlSnapshotController {
  _ComicCurlPageViewState? _state;

  Future<void> refresh({
    Duration timeout = _kSnapshotRefreshTimeout,
  }) {
    final _ComicCurlPageViewState? state = _state;
    if (state == null) return Future<void>.value();
    return state._refreshSnapshotNow(timeout);
  }
}

class ComicCurlPageView extends StatefulWidget {
  const ComicCurlPageView.builder({
    super.key,
    required this.controller,
    required this.itemCount,
    required this.itemBuilder,
    this.backFaceBuilder,
    this.physics,
    this.turnDuration = _kDefaultTurnDuration,
    this.onPageChanged,
    this.onPageTurnStarted,
    this.isInteractionBlocked,
    this.paperRectBuilder,
    this.leavesBuilder,
    this.snapshotController,
    this.snapshotInvalidator,
    this.paperColor = const Color(0xFFF3EDE0),
    this.ghostBackFace = true,
    this.ghostOpacity = _kDefaultGhostOpacity,
    this.ghostPaperOpacity = _kDefaultGhostPaperOpacity,
    this.radiusFraction = _kDefaultRadiusFraction,
    this.enabled = true,
    this.reverse = false,
  });

  final PageController controller;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final IndexedWidgetBuilder? backFaceBuilder;
  final ScrollPhysics? physics;

  /// Speed-scaled duration of one full page turn. Release-settle turns use
  /// this times the remaining travel.
  final Duration turnDuration;
  final ValueChanged<int>? onPageChanged;
  final void Function(int fromIndex, int toIndex)? onPageTurnStarted;
  final bool Function()? isInteractionBlocked;
  final ComicCurlPaperRectBuilder? paperRectBuilder;
  final ComicCurlLeavesBuilder? leavesBuilder;
  final ComicCurlSnapshotController? snapshotController;
  final Listenable? snapshotInvalidator;
  final Color paperColor;
  final bool ghostBackFace;
  final double ghostOpacity;
  final double ghostPaperOpacity;
  final double radiusFraction;
  final bool enabled;
  final bool reverse;

  @override
  State<ComicCurlPageView> createState() => _ComicCurlPageViewState();
}

class _ComicCurlPageViewState extends State<ComicCurlPageView>
    with WidgetsBindingObserver {
  final ValueNotifier<Offset> _touchPosition = ValueNotifier<Offset>(
    const Offset(_kDefaultTouchX, _kDefaultTouchY),
  );
  final ValueNotifier<int> _snapshotRevision = ValueNotifier<int>(0);
  final Map<int, GlobalKey> _snapshotKeys = <int, GlobalKey>{};
  final Map<int, ui.Image> _snapshots = <int, ui.Image>{};
  final Map<int, Size> _snapshotSizes = <int, Size>{};
  final Set<int> _snapshotScheduled = <int>{};
  final Set<int> _snapshotCapturing = <int>{};
  final Set<int> _snapshotRecapture = <int>{};
  final Map<int, int> _snapshotPaintRetries = <int, int>{};
  final Map<int, List<Completer<void>>> _snapshotWaiters =
  <int, List<Completer<void>>>{};
  int _snapshotGeneration = 0;
  bool _snapshotRefreshPending = false;
  Size? _viewportSize;
  bool _viewportRefreshScheduled = false;
  late Listenable _repaint;
  late double _anchor;

  int? _activePointer;
  Offset _touchTarget = const Offset(_kDefaultTouchX, _kDefaultTouchY);
  bool _touchNeedsSnap = false;
  double _grabY = _kDefaultTouchY;
  bool _turnStartNotified = false;
  int? _lastNotifiedFrom;

  // Direct finger tracking
  double _dragWeight = 0.0;
  double _dragDone = 0.0;
  bool _handoffActive = false;
  double _handoffWeight = 0.0;
  double _handoffDone = 0.0;

  final Set<int> _downPointers = <int>{};

  // Pager velocity estimation
  final Stopwatch _clock = Stopwatch()..start();
  double _velocityPixels = 0.0;
  Duration _velocityAt = Duration.zero;
  double _pagerVelocity = 0.0;

  double _gestureDownX = 0.0;
  double? _dragOriginPage;
  // +1 forward / -1 backward once this touch has moved past the deadzone;
  // null until then. Reset on every pointer down/up/cancel.
  int? _dragDirection;
  bool _gestureCaptureRequested = false;
  final Set<int> _buildRefreshPending = <int>{};
  Timer? _buildRefreshTimer;
  DateTime? _buildRefreshFirstRequest;

  final Map<int, Widget> _backFaceWidgets = <int, Widget>{};
  final _CurlGeometryCache _geometryCache = _CurlGeometryCache();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _anchor = widget.controller.initialPage.toDouble();
    _repaint = Listenable.merge(<Listenable>[
      widget.controller,
      _touchPosition,
      _snapshotRevision,
    ]);
    widget.controller.addListener(_settleAnchor);
    widget.snapshotInvalidator?.addListener(_onSnapshotInvalidated);
    widget.snapshotController?._state = this;
    _scheduleSnapshot(_anchor.round());
  }

  @override
  void didUpdateWidget(ComicCurlPageView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_settleAnchor);
      widget.controller.addListener(_settleAnchor);
      _repaint = Listenable.merge(<Listenable>[
        widget.controller,
        _touchPosition,
        _snapshotRevision,
      ]);
      _anchor = _readPage(widget.controller);
    }

    if (oldWidget.snapshotInvalidator != widget.snapshotInvalidator) {
      oldWidget.snapshotInvalidator?.removeListener(_onSnapshotInvalidated);
      widget.snapshotInvalidator?.addListener(_onSnapshotInvalidated);
    }
    if (oldWidget.snapshotController != widget.snapshotController) {
      if (oldWidget.snapshotController?._state == this) {
        oldWidget.snapshotController!._state = null;
      }
      widget.snapshotController?._state = this;
    }

    if (oldWidget.itemCount != widget.itemCount ||
        (oldWidget.enabled && !widget.enabled)) {
      _turnStartNotified = false;
      _lastNotifiedFrom = null;
      _clearSnapshots();
      if (widget.enabled && widget.itemCount > 0) {
        _scheduleSnapshot(_readPage(widget.controller).round());
      }
    }

    if (oldWidget.reverse != widget.reverse) {
      _turnStartNotified = false;
      _lastNotifiedFrom = null;
      _backFaceWidgets.clear();
      _clearSnapshots();
      if (widget.enabled && widget.itemCount > 0) {
        _scheduleSnapshot(_readPage(widget.controller).round());
      }
    }

    if (!oldWidget.enabled && widget.enabled) {
      _anchor = _readPage(widget.controller);
      _scheduleSnapshot(_anchor.round());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _buildRefreshTimer?.cancel();
    _buildRefreshPending.clear();
    _backFaceWidgets.clear();
    widget.controller.removeListener(_settleAnchor);
    widget.snapshotInvalidator?.removeListener(_onSnapshotInvalidated);
    if (widget.snapshotController?._state == this) {
      widget.snapshotController!._state = null;
    }
    _completeSnapshotWaiters(null);
    for (final ui.Image image in _snapshots.values) {
      image.dispose();
    }
    _snapshots.clear();
    _snapshotSizes.clear();
    _snapshotRevision.dispose();
    _touchPosition.dispose();
    super.dispose();
  }

  @override
  void didHaveMemoryPressure() {
    if (!mounted || _snapshots.isEmpty) return;
    final int center = _anchor.round();
    final List<int> drop = _snapshots.keys
        .where((int index) => index != center)
        .toList();
    for (final int index in drop) {
      final ui.Image? image = _snapshots.remove(index);
      _snapshotSizes.remove(index);
      if (image != null) _disposeImageAfterFrame(image);
    }
    if (drop.isNotEmpty) _snapshotRevision.value++;
  }

  GlobalKey _snapshotKeyFor(int index) => _snapshotKeys.putIfAbsent(
    index,
        () => GlobalKey(debugLabel: 'comic-curl-page-$index'),
  );

  ui.Image? _snapshotFor(int index, Size size) {
    final ui.Image? image = _snapshots[index];
    if (image == null) return null;
    final Size? captured = _snapshotSizes[index];
    if (captured == null ||
        (captured.width - size.width).abs() > 0.5 ||
        (captured.height - size.height).abs() > 0.5) {
      return null;
    }
    return image;
  }

  void _disposeImageAfterFrame(ui.Image image) {
    WidgetsBinding.instance.addPostFrameCallback((_) => image.dispose());
  }

  void _completeSnapshotWaiters(int? index) {
    final List<int> keys = index == null
        ? _snapshotWaiters.keys.toList()
        : <int>[index];
    for (final int key in keys) {
      final List<Completer<void>>? waiters = _snapshotWaiters.remove(key);
      if (waiters == null) continue;
      for (final Completer<void> waiter in waiters) {
        if (!waiter.isCompleted) waiter.complete();
      }
    }
  }

  void _clearSnapshots() {
    _snapshotGeneration++;
    _snapshotRefreshPending = false;
    _snapshotRecapture.clear();
    _completeSnapshotWaiters(null);
    if (_snapshots.isEmpty) return;
    for (final ui.Image image in _snapshots.values) {
      _disposeImageAfterFrame(image);
    }
    _snapshots.clear();
    _snapshotSizes.clear();
    _snapshotRevision.value++;
  }

  void _pruneSnapshots(int center) {
    final List<int> staleImages = _snapshots.keys
        .where((int index) => (index - center).abs() > 1)
        .toList();
    for (final int index in staleImages) {
      final ui.Image? image = _snapshots.remove(index);
      _snapshotSizes.remove(index);
      if (image != null) _disposeImageAfterFrame(image);
    }
    final List<int> staleKeys = _snapshotKeys.keys
        .where((int index) => (index - center).abs() > 3)
        .toList();
    for (final int index in staleKeys) {
      _snapshotKeys.remove(index);
    }
    if (staleImages.isNotEmpty) _snapshotRevision.value++;
  }

  void _enforceSnapshotBudget(int center) {
    double total = 0.0;
    for (final ui.Image image in _snapshots.values) {
      total += image.width * image.height.toDouble();
    }
    if (total <= _kSnapshotTotalPixelCap) return;

    final List<int> candidates = _snapshots.keys
        .where((int index) => index != center)
        .toList()
      ..sort(
            (int a, int b) => (b - center).abs().compareTo((a - center).abs()),
      );
    bool evicted = false;
    for (final int index in candidates) {
      if (total <= _kSnapshotTotalPixelCap) break;
      final ui.Image? image = _snapshots.remove(index);
      _snapshotSizes.remove(index);
      if (image == null) continue;
      total -= image.width * image.height.toDouble();
      _disposeImageAfterFrame(image);
      evicted = true;
    }
    if (evicted) _snapshotRevision.value++;
  }

  void _scheduleSnapshot(int index) {
    if (!widget.enabled || index < 0 || index >= widget.itemCount) return;
    if (!_snapshotScheduled.add(index)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _snapshotScheduled.remove(index);
      if (mounted) _captureSnapshot(index);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  bool _hasFreshSnapshot(int index) {
    final Size? viewport = _viewportSize;
    final Size? captured = _snapshotSizes[index];
    if (viewport == null ||
        captured == null ||
        !_snapshots.containsKey(index)) {
      return false;
    }
    return (captured.width - viewport.width).abs() <= 0.5 &&
        (captured.height - viewport.height).abs() <= 0.5;
  }

  void _requestSnapshotFromBuild(int index) {
    if (!widget.enabled || index < 0 || index >= widget.itemCount) return;
    if (!_hasFreshSnapshot(index)) {
      _scheduleSnapshot(index);
      return;
    }
    _buildRefreshPending.add(index);
    final DateTime now = DateTime.now();
    final DateTime first = _buildRefreshFirstRequest ??= now;
    final bool overdue = now.difference(first) >= _kBuildRefreshMaxWait;
    _buildRefreshTimer?.cancel();
    _buildRefreshTimer = Timer(
      overdue ? Duration.zero : _kBuildRefreshDebounce,
      _flushBuildRefresh,
    );
  }

  void _flushBuildRefresh() {
    _buildRefreshTimer = null;
    if (!mounted || !widget.enabled) {
      _buildRefreshPending.clear();
      _buildRefreshFirstRequest = null;
      return;
    }
    if (_activePointer != null || _isTurning()) {
      _buildRefreshTimer = Timer(_kBuildRefreshDebounce, _flushBuildRefresh);
      return;
    }
    final List<int> pending = _buildRefreshPending.toList();
    _buildRefreshPending.clear();
    _buildRefreshFirstRequest = null;
    for (final int index in pending) {
      _scheduleSnapshot(index);
    }
  }

  double _snapshotPixelRatio(
      Size logicalSize, {
        double aggregateLeafWidth = 0.0,
      }) {
    if (logicalSize.isEmpty ||
        !logicalSize.width.isFinite ||
        !logicalSize.height.isFinite) {
      return 1.0;
    }
    final bool spread = aggregateLeafWidth > 0.0;
    final double deviceRatio =
        MediaQuery.maybeOf(context)?.devicePixelRatio ?? 1.0;
    final double dpr = deviceRatio
        .clamp(1.0, spread ? _kSpreadSnapshotMaxDpr : _kSnapshotMaxDpr)
        .toDouble();

    final double coverage = spread
        ? _clamp(aggregateLeafWidth / logicalSize.width, 0.0, 1.0)
        : 0.0;
    final double maxPixels = spread
        ? _kSnapshotMaxPixels +
        (_kSpreadSnapshotMaxPixels - _kSnapshotMaxPixels) * coverage
        : _kSnapshotMaxPixels;
    final double maxDimension = spread
        ? _kSpreadSnapshotMaxDimension
        : _kSnapshotMaxDimension;

    final double longestSide = math
        .max(logicalSize.width, logicalSize.height)
        .toDouble();
    final double pixelCount = logicalSize.width * logicalSize.height;
    final double dimensionLimit = maxDimension / longestSide;
    final double pixelLimit = math.sqrt(maxPixels / pixelCount);
    return math
        .max(0.1, math.min(dpr, math.min(dimensionLimit, pixelLimit)))
        .toDouble();
  }

  double _aggregateLeafWidth(int index, Size logicalSize) {
    try {
      final ComicCurlLeaves? leaves = _leaves(index, logicalSize);
      if (leaves == null) return 0.0;
      final double total = leaves.left.width + leaves.right.width;
      return total.isFinite && total > 0.0 ? total : 0.0;
    } catch (error) {
      debugPrint('Comic page curl leaf lookup failed for item $index: $error');
      return 0.0;
    }
  }

  Future<void> _captureSnapshot(int index) async {
    if (!mounted || !widget.enabled || index < 0 || index >= widget.itemCount) {
      _completeSnapshotWaiters(index);
      return;
    }
    if (_snapshotCapturing.contains(index)) {
      _snapshotRecapture.add(index);
      return;
    }
    final RenderObject? renderObject = _snapshotKeys[index]?.currentContext
        ?.findRenderObject();
    if (renderObject is! RenderRepaintBoundary ||
        !renderObject.attached ||
        !renderObject.hasSize ||
        renderObject.size.isEmpty) {
      _completeSnapshotWaiters(index);
      return;
    }

    bool needsPaint = false;
    assert(() {
      needsPaint = renderObject.debugNeedsPaint;
      return true;
    }());
    if (needsPaint) {
      final int retries = (_snapshotPaintRetries[index] ?? 0) + 1;
      if (retries <= _kSnapshotPaintRetries) {
        _snapshotPaintRetries[index] = retries;
        _scheduleSnapshot(index);
      } else {
        _snapshotPaintRetries.remove(index);
        _completeSnapshotWaiters(index);
      }
      return;
    }
    _snapshotPaintRetries.remove(index);

    _snapshotCapturing.add(index);
    final int generation = _snapshotGeneration;
    try {
      final Size logicalSize = renderObject.size;
      final double pixelRatio = _snapshotPixelRatio(
        logicalSize,
        aggregateLeafWidth: _aggregateLeafWidth(index, logicalSize),
      );
      final ui.Image image = await renderObject.toImage(
        pixelRatio: pixelRatio,
      );
      if (!mounted ||
          !widget.enabled ||
          generation != _snapshotGeneration ||
          index < 0 ||
          index >= widget.itemCount) {
        image.dispose();
        return;
      }
      final ui.Image? previous = _snapshots[index];
      _snapshots[index] = image;
      _snapshotSizes[index] = logicalSize;
      if (previous != null) _disposeImageAfterFrame(previous);
      final int center = _anchor.round();
      _pruneSnapshots(center);
      _enforceSnapshotBudget(center);
      _snapshotRevision.value++;
    } catch (error, stackTrace) {
      debugPrint(
        'Comic page curl snapshot failed for item $index: $error\n$stackTrace',
      );
    } finally {
      _snapshotCapturing.remove(index);
      final bool again = _snapshotRecapture.remove(index);
      if (mounted &&
          widget.enabled &&
          index >= 0 &&
          index < widget.itemCount &&
          (again || generation != _snapshotGeneration)) {
        _scheduleSnapshot(index);
      } else {
        _completeSnapshotWaiters(index);
      }
    }
  }

  Future<void> _refreshSnapshotNow(Duration timeout) {
    if (!mounted || !widget.enabled || widget.itemCount <= 0) {
      return Future<void>.value();
    }
    final int index = _anchor.round();
    if (index < 0 || index >= widget.itemCount) return Future<void>.value();
    final Completer<void> done = Completer<void>();
    _snapshotWaiters.putIfAbsent(index, () => <Completer<void>>[]).add(done);
    _scheduleSnapshot(index);
    return done.future.timeout(timeout, onTimeout: () {});
  }

  void _onSnapshotInvalidated() {
    if (!mounted || !widget.enabled) return;
    if (_isTurning()) {
      _snapshotRefreshPending = true;
      return;
    }
    _scheduleSnapshot(_anchor.round());
  }

  bool _isTurning() {
    final double page = _readPage(widget.controller);
    return (page - page.roundToDouble()).abs() > _kAnchorEps;
  }

  void _noteViewportSize(Size size) {
    if (!size.width.isFinite || !size.height.isFinite || size.isEmpty) return;
    final Size? previous = _viewportSize;
    _viewportSize = size;
    if (previous == null || previous == size || _viewportRefreshScheduled) {
      return;
    }
    _viewportRefreshScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _viewportRefreshScheduled = false;
      if (!mounted || !widget.enabled) return;
      _clearSnapshots();
      _scheduleSnapshot(_anchor.round());
    });
  }

  void _handlePointer(PointerEvent event, Size viewportSize) {
    if (event is PointerDownEvent) {
      _downPointers.add(event.pointer);
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      _downPointers.remove(event.pointer);
    }
    if (!viewportSize.width.isFinite ||
        !viewportSize.height.isFinite ||
        viewportSize.width <= 0.0 ||
        viewportSize.height <= 0.0) {
      return;
    }

    Offset normalized() => Offset(
      _clamp(event.localPosition.dx / viewportSize.width, 0.0, 1.0),
      _clamp(event.localPosition.dy / viewportSize.height, 0.0, 1.0),
    );

    if (event is PointerDownEvent) {
      _activePointer = event.pointer;
      _dragOriginPage = _readPage(widget.controller).roundToDouble();
      _dragDirection = null;
      _handoffActive = false;
      _dragWeight = 0.0;
      _dragDone = 0.0;
      final Offset target = normalized();
      if (!_isTurning()) _grabY = target.dy;
      _touchTarget = target;
      _touchNeedsSnap = false;
      _touchPosition.value = target;
      _gestureDownX = event.localPosition.dx;
      _gestureCaptureRequested = false;
      final int anchorIndex = _anchor.round();
      if (_kCaptureSnapshotOnTouchDown || !_hasFreshSnapshot(anchorIndex)) {
        _gestureCaptureRequested = true;
        _scheduleSnapshot(anchorIndex);
      }
      return;
    }

    if (event.pointer != _activePointer) return;

    if (event is PointerMoveEvent) {
      final Offset target = normalized();
      _touchTarget = target;
      if (!_gestureCaptureRequested &&
          (event.localPosition.dx - _gestureDownX).abs() >=
              _kSnapshotMoveSlop &&
          !_isTurning()) {
        _gestureCaptureRequested = true;
        _scheduleSnapshot(_anchor.round());
      }
      if (!_isTurning()) {
        _touchNeedsSnap = true;
        return;
      }
      final Offset current = _touchPosition.value;
      if (_touchNeedsSnap) {
        _touchNeedsSnap = false;
        _touchPosition.value = target;
        return;
      }
      final double dxPx = (target.dx - current.dx) * viewportSize.width;
      final double dyPx = (target.dy - current.dy) * viewportSize.height;
      final double distPx = math.sqrt(dxPx * dxPx + dyPx * dyPx);
      final double follow =
          _kTouchMinFollow +
              (1.0 - _kTouchMinFollow) * _smoothStep(0.0, _kTouchJitterPx, distPx);
      final Offset next = Offset(
        current.dx + (target.dx - current.dx) * follow,
        current.dy + (target.dy - current.dy) * follow,
      );
      if ((next - current).distanceSquared < 1e-12) return;
      _touchPosition.value = next;
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      if (_isTurning() && _touchPosition.value != _touchTarget) {
        _touchPosition.value = _touchTarget;
      }
      _handoffActive = _isTurning() && _dragWeight > 1e-3;
      _handoffWeight = _dragWeight;
      _handoffDone = _dragDone;
      _activePointer = null;
      _dragOriginPage = null;
      _dragDirection = null;
      if (event is PointerUpEvent) {
        _scheduleReleaseCompletion();
      }
    }
  }

  double _fingerWeight(
      double turnDone,
      double viewportWidth,
      double sheetWidth,
      ) {
    final double done = _clamp(turnDone, 0.0, 1.0);
    if (_activePointer != null) {
      final double rampPx = math.max(
        _kFingerRampMinPx,
        sheetWidth * _kFingerRampFraction,
      );
      final double movedPx =
      (_touchPosition.value.dx * viewportWidth - _gestureDownX).abs();
      final double tail = 1.0 - _smoothStep(_kFingerTailStart, 1.0, done);
      final double w = _smoothStep(0.0, rampPx, movedPx) * tail;
      _dragWeight = w;
      _dragDone = done;
      return w;
    }
    if (!_handoffActive) return 0.0;
    final double ref = _clamp(_handoffDone, 0.0, 1.0);
    final double remaining;
    if (done >= ref) {
      final double span = 1.0 - ref;
      if (span <= 1e-3) return 0.0;
      remaining = (1.0 - done) / span;
    } else {
      if (ref <= 1e-3) return 0.0;
      remaining = done / ref;
    }
    return _handoffWeight * _clamp(remaining, 0.0, 1.0);
  }

  /// Completes a released swipe smoothly in both single-page and double-page
  /// views once the drag crosses [_kReleaseCompleteTravel] (or has forward
  /// flick velocity), unless the user is actively flicking back to cancel.
  void _scheduleReleaseCompletion() {
    scheduleMicrotask(() {
      if (!mounted ||
          !widget.enabled ||
          _activePointer != null ||
          !_isTurning()) {
        return;
      }
      final double page = _readPage(widget.controller);
      final int lo = page.floor();
      final bool forward = _isForward(page);
      final double f = page - lo;
      final double travel = forward ? f : 1.0 - f;

      final double vel = _currentPagerVelocity();
      final double directedVel = forward ? vel : -vel;

      // User is actively flicking back to cancel the turn.
      if (directedVel < -_kCancelFlickVelocity) return;

      final bool shouldComplete =
          travel >= _kReleaseCompleteTravel ||
              directedVel >= _kForwardFlickVelocity;
      if (!shouldComplete) return;

      _finishPageTurn(
        widget.controller,
        forward ? 1 : -1,
        widget.turnDuration,
      );
    });
  }

  bool _isBlocked() => widget.isInteractionBlocked?.call() ?? false;

  bool _pagerAcceptsUserDrag() {
    final PageController controller = widget.controller;
    if (!controller.hasClients || controller.positions.length != 1) {
      return false;
    }
    final ScrollPosition position = controller.position;
    if (!position.hasPixels ||
        !position.hasViewportDimension ||
        !position.hasContentDimensions) {
      return false;
    }
    return position.physics.shouldAcceptUserOffset(position);
  }

  Rect? _renderedPageAt(int index, Offset point, Size viewport) {
    final ComicCurlLeaves? leaves = _leaves(index, viewport);
    if (leaves != null) {
      if (leaves.left.contains(point)) return leaves.left;
      if (leaves.right.contains(point)) return leaves.right;
      final Rect left = leaves.left.inflate(_kRenderedBoundsSlopPx);
      final Rect right = leaves.right.inflate(_kRenderedBoundsSlopPx);
      if (left.contains(point)) return leaves.left;
      if (right.contains(point)) return leaves.right;
      return null;
    }
    final Rect view = Offset.zero & viewport;
    final Rect page = (_paperRect(index, viewport) ?? view).intersect(view);
    if (page.isEmpty) return view;
    return page.inflate(_kRenderedBoundsSlopPx).contains(point) ? page : null;
  }

  _SwipeVerdict _swipeVerdict(int index, int pointer, Offset down) {
    if (_isBlocked()) return _SwipeVerdict.blocked;
    if (!_kSwallowMarginSwipes) return _SwipeVerdict.manual;
    final Size? size = _viewportSize;
    if (!widget.enabled ||
        size == null ||
        size.isEmpty ||
        index != _anchor.round() ||
        _isTurning() ||
        _downPointers.any((int other) => other != pointer) ||
        !_pagerAcceptsUserDrag()) {
      return _SwipeVerdict.manual;
    }
    try {
      return _renderedPageAt(index, down, size) == null
          ? _SwipeVerdict.blocked
          : _SwipeVerdict.manual;
    } catch (error) {
      debugPrint(
        'Comic page curl swipe margin lookup failed for item $index: $error',
      );
      return _SwipeVerdict.manual;
    }
  }

  void _samplePagerVelocity() {
    final PageController controller = widget.controller;
    if (!controller.hasClients || controller.positions.length != 1) return;
    final ScrollPosition position = controller.position;
    if (!position.hasPixels) return;
    final Duration now = _clock.elapsed;
    final double dt = (now - _velocityAt).inMicroseconds / 1e6;
    if (dt < 0.004) return;
    final double dp = position.pixels - _velocityPixels;
    _velocityPixels = position.pixels;
    _velocityAt = now;
    if (dt > 0.1) {
      _pagerVelocity = 0.0;
      return;
    }
    _pagerVelocity = _pagerVelocity * 0.35 + (dp / dt) * 0.65;
  }

  double _currentPagerVelocity() {
    if (_clock.elapsed - _velocityAt > _kVelocityStale) return 0.0;
    return _pagerVelocity;
  }

  Widget _orient(Widget child) => Transform(
    alignment: Alignment.center,
    transform: widget.reverse ? _kMirrorX : _kNoMirror,
    child: child,
  );

  Rect _mirrorRect(Rect r, double width) =>
      Rect.fromLTRB(width - r.right, r.top, width - r.left, r.bottom);

  Rect? _paperRect(int index, Size viewport) {
    final Rect? rect = widget.paperRectBuilder?.call(index, viewport);
    if (rect == null || !widget.reverse) return rect;
    return _mirrorRect(rect, viewport.width);
  }

  ComicCurlLeaves? _leaves(int index, Size viewport) {
    final ComicCurlLeaves? leaves = widget.leavesBuilder?.call(index, viewport);
    if (leaves == null || !widget.reverse) return leaves;
    return ComicCurlLeaves(
      left: _mirrorRect(leaves.right, viewport.width),
      right: _mirrorRect(leaves.left, viewport.width),
    );
  }

  Widget _buildItem(BuildContext context, int index) =>
      _orient(widget.itemBuilder(context, index));

  Widget _buildBackFaceItem(BuildContext context, int index) =>
      _backFaceWidgets.putIfAbsent(index, () {
        final Widget? custom = widget.backFaceBuilder?.call(context, index);
        return custom != null ? _orient(custom) : _buildItem(context, index);
      });

  bool _isPagerActivelyScrolling() {
    if (!widget.controller.hasClients ||
        widget.controller.positions.length != 1) {
      return false;
    }
    return widget.controller.position.isScrollingNotifier.value;
  }

  void _settleAnchor() {
    _samplePagerVelocity();
    final double page = _readPage(widget.controller);
    final double nearest = page.roundToDouble();

    if ((page - nearest).abs() >= _kAnchorEps) {
      if (widget.enabled &&
          _isPagerActivelyScrolling() &&
          widget.itemCount > 1) {
        final bool forward = page >= _anchor;
        final int fromIndex = forward ? page.floor() : page.ceil();
        final int toIndex = forward ? fromIndex + 1 : fromIndex - 1;
        if ((!_turnStartNotified || _lastNotifiedFrom != fromIndex) &&
            toIndex >= 0 &&
            toIndex < widget.itemCount) {
          _turnStartNotified = true;
          _lastNotifiedFrom = fromIndex;
          widget.onPageTurnStarted?.call(fromIndex, toIndex);
        }
      }
      return;
    }

    _turnStartNotified = false;
    _lastNotifiedFrom = null;
    _handoffActive = false;
    if (nearest != _anchor) {
      _anchor = nearest;
      _snapshotRefreshPending = false;
      _pruneSnapshots(nearest.toInt());
      _scheduleSnapshot(nearest.toInt());
    } else if (_snapshotRefreshPending) {
      _snapshotRefreshPending = false;
      _scheduleSnapshot(nearest.toInt());
    }
  }

  bool _isForward(double page) => page >= _anchor;

  @override
  Widget build(BuildContext context) {
    _backFaceWidgets.clear();
    return _CurlScope(
      controller: widget.controller,
      repaint: _repaint,
      touchPosition: _touchPosition,
      grabY: () => _grabY,
      fingerWeight: _fingerWeight,
      enabled: widget.enabled,
      paperColor: widget.paperColor,
      ghostBackFace: widget.ghostBackFace,
      ghostOpacity: widget.ghostOpacity,
      ghostPaperOpacity: widget.ghostPaperOpacity,
      radiusFraction: widget.radiusFraction,
      swipeVerdict: _swipeVerdict,
      isForward: _isForward,
      paperRect: _paperRect,
      leaves: _leaves,
      buildItem: _buildItem,
      buildBackFaceItem: _buildBackFaceItem,
      snapshot: _snapshotFor,
      geometryCache: _geometryCache,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final Size touchSize = constraints.biggest;
          _noteViewportSize(touchSize);
          return _orient(
            Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (PointerEvent event) =>
                  _handlePointer(event, touchSize),
              onPointerMove: (PointerEvent event) =>
                  _handlePointer(event, touchSize),
              onPointerUp: (PointerEvent event) =>
                  _handlePointer(event, touchSize),
              onPointerCancel: (PointerEvent event) =>
                  _handlePointer(event, touchSize),
              child: PageView.builder(
                controller: widget.controller,
                physics: _SingleTurnClampPhysics(
                  parent: widget.physics,
                  dragOriginPage: () => _dragOriginPage,
                  dragDirection: () => _dragDirection,
                  onLockDragDirection: (int direction) =>
                      _dragDirection ??= direction,
                  viewportFraction: widget.controller.viewportFraction,
                ),
                itemCount: widget.itemCount,
                onPageChanged: widget.onPageChanged,
                itemBuilder: (BuildContext context, int index) {
                  final GlobalKey snapshotKey = _snapshotKeyFor(index);
                  _requestSnapshotFromBuild(index);
                  return ComicPageCurlTransition(
                    index: index,
                    child: RepaintBoundary(
                      key: snapshotKey,
                      child: _buildItem(context, index),
                    ),
                  );
                },
              ),
            ),
          );
        },
      ),
    );
  }
}

class ComicPageCurlTransition extends StatelessWidget {
  const ComicPageCurlTransition({
    super.key,
    required this.index,
    required this.child,
  });

  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final _CurlScope? scope = context
        .dependOnInheritedWidgetOfExactType<_CurlScope>();
    if (scope == null || !scope.enabled) return child;

    return RawGestureDetector(
      behavior: HitTestBehavior.translucent,
      gestures: <Type, GestureRecognizerFactory>{
        _CurlSwipeGate:
        GestureRecognizerFactoryWithHandlers<_CurlSwipeGate>(
              () => _CurlSwipeGate(
            index: index,
            swipeVerdict: scope.swipeVerdict,
          ),
              (_CurlSwipeGate instance) {
            instance
              ..index = index
              ..swipeVerdict = scope.swipeVerdict
              ..onUpdate = _ignoreDrag;
          },
        ),
      },
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final Size size = constraints.biggest;
          return AnimatedBuilder(
            animation: scope.repaint,
            child: child,
            builder: (BuildContext context, Widget? built) {
              return _buildFrame(context, scope, size, built!);
            },
          );
        },
      ),
    );
  }

  Widget _buildFrame(
      BuildContext context,
      _CurlScope scope,
      Size size,
      Widget page,
      ) {
    Widget frame({
      required double dx,
      CustomPainter? shadowPainter,
      CustomPainter? texturePainter,
      CustomPainter? shadePainter,
      CustomClipper<Path>? clipper,
      Widget? backLayer,
    }) {
      return Transform.translate(
        offset: Offset(dx, 0.0),
        child: Stack(
          fit: StackFit.passthrough,
          clipBehavior: Clip.none,
          children: <Widget>[
            CustomPaint(
              foregroundPainter: shadowPainter,
              child: ClipPath(
                clipper: clipper,
                clipBehavior: clipper == null ? Clip.none : Clip.antiAlias,
                child: page,
              ),
            ),
            if (texturePainter != null)
              Positioned.fill(
                child: IgnorePointer(child: CustomPaint(painter: texturePainter)),
              ),
            Positioned.fill(
              child: IgnorePointer(child: backLayer ?? const SizedBox.shrink()),
            ),
            Positioned.fill(
              child: IgnorePointer(child: CustomPaint(painter: shadePainter)),
            ),
          ],
        ),
      );
    }

    if (!size.width.isFinite || !size.height.isFinite || size.isEmpty) {
      return frame(dx: 0.0);
    }

    final double pos = _readPage(scope.controller);
    final int lo = pos.floor();
    final double f = pos - lo;
    if (f <= _kEdgeEps ||
        f >= 1.0 - _kEdgeEps ||
        (index != lo && index != lo + 1)) {
      return frame(dx: 0.0);
    }

    final bool forward = scope.isForward(pos);
    final Rect view = Offset.zero & size;

    final ComicCurlLeaves? loLeaves = scope.leaves(lo, size);
    final ComicCurlLeaves? hiLeaves = scope.leaves(lo + 1, size);
    final bool book = loLeaves != null && hiLeaves != null;

    final int topIndex = (forward || !book) ? lo : lo + 1;
    final bool isTop = index == topIndex;

    final double travel = forward ? f : 1.0 - f;
    double progress;
    double completion = 0.0;
    if (book) {
      final double leafWidth = forward
          ? loLeaves.right.width
          : hiLeaves.left.width;
      completion = _curlCompletion(
        travel * _bookTravelScale(size.width, leafWidth),
      );
      progress = completion;
    } else {
      completion = _curlCompletion(travel);
      progress = forward ? completion : 1.0 - completion;
    }
    if (!progress.isFinite) return frame(dx: 0.0);

    Rect paper;
    Rect? underWindow;
    Rect? hingeWindow;
    Rect? versoRect;
    int versoIndex = lo;
    if (book && forward) {
      paper = loLeaves.right;
      hingeWindow = loLeaves.left;
      underWindow = hiLeaves.right;
      versoRect = hiLeaves.left;
      versoIndex = lo + 1;
    } else if (book) {
      paper = hiLeaves.left;
      hingeWindow = hiLeaves.right;
      underWindow = loLeaves.left;
      versoRect = loLeaves.right;
      versoIndex = lo;
    } else {
      paper = scope.paperRect(topIndex, size) ?? view;
      underWindow = scope.paperRect(lo + 1, size);
    }

    final double clampedProgress = _clamp(progress, 0.0, 1.0);
    final Rect weightPaper = paper.intersect(view);
    final double fingerWeight = scope.fingerWeight(
      completion,
      size.width,
      weightPaper.isEmpty ? size.width : weightPaper.width,
    );

    final _CurlGeometry geometry = scope.geometryCache.obtain(
      _CurlGeometryKey(
        size: size,
        paper: paper,
        progress: clampedProgress,
        touchPosition: scope.touchPosition.value,
        grabY: scope.grabY(),
        fingerWeight: fingerWeight,
        forwardTurn: forward,
        radiusFraction: scope.radiusFraction,
        book: book,
        mirrored: book && !forward,
        underWindow: underWindow,
        hingeWindow: hingeWindow,
        tiltScale: book
            ? 1.0
            : 1.0 - _smoothStep(_kStraightFoldStart, 1.0, completion),
      ),
    );

    final double visualProgress = geometry.foldProgress.isFinite
        ? _clamp(geometry.foldProgress, 0.0, 1.0)
        : clampedProgress;
    final double edgeDistance = math.min(
      visualProgress,
      1.0 - visualProgress,
    );
    final double textureOpacity = _smoothStep(
      0.0,
      _kTextureHandoffWindow,
      edgeDistance,
    );

    final double shadowOpacity = _edgeEnvelope(visualProgress);
    final double highlightOpacity = shadowOpacity * shadowOpacity;

    // Smoothly dissolve the back of the paper only in single-page view.
    // In double-page (book) view, keep it solid so the past page behind
    // it never flashes through as the new page settles.
    final double backOpacity = book
        ? 1.0
        : _smoothStep(0.0, _kBackFadeWindow, edgeDistance);

    final double dx = (pos - index) * size.width;
    final _CurlRole role = isTop ? _CurlRole.top : _CurlRole.under;
    final ui.Image? pageSnapshot =
    isTop ? scope.snapshot(topIndex, size) : null;
    final bool useTexturedCurl = pageSnapshot != null && geometry.hasBack;

    return frame(
      dx: dx,
      shadowPainter: _CurlPainter(
        layer: _CurlLayer.shadow,
        role: role,
        geometry: geometry,
        shadowOpacity: shadowOpacity,
        highlightOpacity: highlightOpacity,
      ),
      texturePainter: useTexturedCurl
          ? _CurlTexturePainter(
        image: pageSnapshot,
        logicalSize: size,
        geometry: geometry,
        opacity: textureOpacity,
        perLeafMapping: book,
      )
          : null,
      shadePainter: isTop
          ? _CurlPainter(
        layer: _CurlLayer.shade,
        role: role,
        geometry: geometry,
        shadowOpacity: shadowOpacity,
        highlightOpacity: highlightOpacity,
      )
          : null,
      clipper: _PathClipper(
        isTop ? geometry.frontClip : geometry.revealClip,
      ),
      backLayer: isTop
          ? _buildBackLayer(
        context: context,
        scope: scope,
        geometry: geometry,
        versoRect: versoRect,
        versoIndex: versoIndex,
        opacity: backOpacity,
      )
          : null,
    );
  }

  Widget? _buildBackLayer({
    required BuildContext context,
    required _CurlScope scope,
    required _CurlGeometry geometry,
    required Rect? versoRect,
    required int versoIndex,
    required double opacity,
  }) {
    if (!geometry.hasBack || opacity <= _kEffectEpsilon) return null;

    final List<Widget> layers = <Widget>[];
    if (versoRect != null) {
      layers
        ..add(ColoredBox(color: scope.paperColor))
        ..add(
          Transform(
            transform: geometry.flapMirror.multiplied(geometry.hingeMirror),
            child: ClipRect(
              clipper: _RectClipper(versoRect),
              child: scope.buildBackFaceItem(context, versoIndex),
            ),
          ),
        );
    } else if (scope.ghostBackFace) {
      layers
        ..add(
          ColoredBox(
            color: scope.paperColor.withOpacity(scope.ghostPaperOpacity),
          ),
        )
        ..add(
          ColorFiltered(
            colorFilter: ColorFilter.matrix(_ghostMatrix(scope.ghostOpacity)),
            child: Transform(
              transform: geometry.flapMirror,
              child: scope.buildBackFaceItem(context, versoIndex),
            ),
          ),
        );
    } else {
      layers.add(ColoredBox(color: scope.paperColor));
    }

    Widget content = ClipPath(
      clipper: _PathClipper(geometry.backFace),
      clipBehavior: Clip.antiAlias,
      child: ExcludeSemantics(
        child: Stack(
          fit: StackFit.expand,
          clipBehavior: Clip.none,
          children: layers,
        ),
      ),
    );

    if (opacity < 0.999) {
      content = Opacity(opacity: _clamp(opacity, 0.0, 1.0), child: content);
    }
    return content;
  }
}

List<double> _ghostMatrix(double opacity) => <double>[
  1, 0, 0, 0, 0,
  0, 1, 0, 0, 0,
  0, 0, 1, 0, 0,
  0, 0, 0, _clamp(opacity, 0.0, 1.0), 0,
];

Matrix4 _reflection(Offset point, Offset unitNormal) {
  final double nx = unitNormal.dx;
  final double ny = unitNormal.dy;
  final double k = 2.0 * (point.dx * nx + point.dy * ny);
  final Matrix4 m = Matrix4.identity();
  m.setEntry(0, 0, 1.0 - 2.0 * nx * nx);
  m.setEntry(0, 1, -2.0 * nx * ny);
  m.setEntry(1, 0, -2.0 * nx * ny);
  m.setEntry(1, 1, 1.0 - 2.0 * ny * ny);
  m.setEntry(0, 3, k * nx);
  m.setEntry(1, 3, k * ny);
  return m;
}

// ---------------------------------------------------------------------------
// Scope
// ---------------------------------------------------------------------------

enum _CurlRole { top, under }

enum _CurlLayer { shadow, shade }

class _CurlScope extends InheritedWidget {
  const _CurlScope({
    required this.controller,
    required this.repaint,
    required this.touchPosition,
    required this.grabY,
    required this.fingerWeight,
    required this.enabled,
    required this.paperColor,
    required this.ghostBackFace,
    required this.ghostOpacity,
    required this.ghostPaperOpacity,
    required this.radiusFraction,
    required this.swipeVerdict,
    required this.isForward,
    required this.paperRect,
    required this.leaves,
    required this.buildItem,
    required this.buildBackFaceItem,
    required this.snapshot,
    required this.geometryCache,
    required super.child,
  });

  final PageController controller;
  final Listenable repaint;
  final ValueListenable<Offset> touchPosition;
  final double Function() grabY;
  final double Function(
      double turnDone,
      double viewportWidth,
      double sheetWidth,
      )
  fingerWeight;
  final bool enabled;
  final Color paperColor;
  final bool ghostBackFace;
  final double ghostOpacity;
  final double ghostPaperOpacity;
  final double radiusFraction;
  final _SwipeVerdict Function(int index, int pointer, Offset down)
  swipeVerdict;
  final bool Function(double page) isForward;
  final Rect? Function(int index, Size viewport) paperRect;
  final ComicCurlLeaves? Function(int index, Size viewport) leaves;
  final Widget Function(BuildContext context, int index) buildItem;
  final Widget Function(BuildContext context, int index) buildBackFaceItem;
  final ui.Image? Function(int index, Size size) snapshot;
  final _CurlGeometryCache geometryCache;

  @override
  bool updateShouldNotify(_CurlScope old) {
    return controller != old.controller ||
        repaint != old.repaint ||
        enabled != old.enabled ||
        paperColor != old.paperColor ||
        ghostBackFace != old.ghostBackFace ||
        ghostOpacity != old.ghostOpacity ||
        ghostPaperOpacity != old.ghostPaperOpacity ||
        buildItem != old.buildItem ||
        buildBackFaceItem != old.buildBackFaceItem ||
        snapshot != old.snapshot ||
        radiusFraction != old.radiusFraction;
  }
}

double _readPage(PageController c) {
  final double fallback = c.initialPage.toDouble();
  if (c.positions.length != 1) return fallback;
  final ScrollPosition pos = c.position;
  if (!pos.hasPixels ||
      !pos.hasViewportDimension ||
      pos.viewportDimension <= 0.0) {
    return fallback;
  }
  double pixels = pos.pixels;
  if (pos.hasContentDimensions) {
    pixels = _clamp(pixels, pos.minScrollExtent, pos.maxScrollExtent);
  }
  return pixels / (pos.viewportDimension * c.viewportFraction);
}

class _SingleTurnClampPhysics extends ScrollPhysics {
  const _SingleTurnClampPhysics({
    super.parent,
    required this.dragOriginPage,
    required this.dragDirection,
    required this.onLockDragDirection,
    required this.viewportFraction,
  });

  final double? Function() dragOriginPage;
  final int? Function() dragDirection;
  final void Function(int direction) onLockDragDirection;
  final double viewportFraction;

  @override
  _SingleTurnClampPhysics applyTo(ScrollPhysics? ancestor) =>
      _SingleTurnClampPhysics(
        parent: buildParent(ancestor),
        dragOriginPage: dragOriginPage,
        dragDirection: dragDirection,
        onLockDragDirection: onLockDragDirection,
        viewportFraction: viewportFraction,
      );

  /// Scroll pixels always grow toward the next page (the curl view mirrors
  /// itself visually for RTL/manga instead of reversing the pager), so the
  /// same +1 / -1 convention and clamps hold in both reading directions.
  @override
  double applyBoundaryConditions(ScrollMetrics position, double value) {
    final double? origin = dragOriginPage();
    if (origin != null &&
        position.viewportDimension > 0.0 &&
        viewportFraction > 0.0) {
      final double extent = position.viewportDimension * viewportFraction;
      final double originPx = origin * extent;

      int? direction = dragDirection();
      if (direction == null) {
        final double moved = value - originPx;
        if (moved.abs() > _kDragDirectionDeadzonePx) {
          direction = moved > 0.0 ? 1 : -1;
          onLockDragDirection(direction);
        }
      }

      // Until locked: the loose two-sided window. Once locked: exactly one
      // page turn from the origin, so dragging back can only uncurl to it.
      final double minPx = direction == 1 ? originPx : originPx - extent;
      final double maxPx = direction == -1 ? originPx : originPx + extent;
      if (value < minPx && value < position.pixels) {
        return value - math.max(minPx, position.pixels);
      }
      if (value > maxPx && value > position.pixels) {
        return value - math.min(maxPx, position.pixels);
      }
    }
    return super.applyBoundaryConditions(position, value);
  }
}

// ---------------------------------------------------------------------------
// Drag gate
// ---------------------------------------------------------------------------

void _ignoreDrag(DragUpdateDetails details) {}

enum _SwipeVerdict { manual, blocked }

class _CurlSwipeGate extends HorizontalDragGestureRecognizer {
  _CurlSwipeGate({required this.index, required this.swipeVerdict});

  int index;
  _SwipeVerdict Function(int index, int pointer, Offset down) swipeVerdict;
  int? _tracked;

  @override
  bool isPointerAllowed(PointerEvent event) {
    if (_tracked != null) return false;
    return super.isPointerAllowed(event as PointerDownEvent);
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    final _SwipeVerdict verdict = swipeVerdict(
      index,
      event.pointer,
      event.localPosition,
    );
    if (verdict != _SwipeVerdict.blocked) return;
    _tracked = event.pointer;
    super.addAllowedPointer(event);
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _tracked = null;
    super.didStopTrackingLastPointer(pointer);
  }
}

// ---------------------------------------------------------------------------
// Per-frame geometry sharing
// ---------------------------------------------------------------------------

class _CurlGeometryKey {
  const _CurlGeometryKey({
    required this.size,
    required this.paper,
    required this.progress,
    required this.touchPosition,
    required this.grabY,
    required this.fingerWeight,
    required this.forwardTurn,
    required this.radiusFraction,
    required this.book,
    required this.mirrored,
    required this.underWindow,
    required this.hingeWindow,
    required this.tiltScale,
  });

  final Size size;
  final Rect paper;
  final double progress;
  final Offset touchPosition;
  final double grabY;
  final double fingerWeight;
  final bool forwardTurn;
  final double radiusFraction;
  final bool book;
  final bool mirrored;
  final Rect? underWindow;
  final Rect? hingeWindow;
  final double tiltScale;

  @override
  bool operator ==(Object other) =>
      other is _CurlGeometryKey &&
          other.size == size &&
          other.paper == paper &&
          other.progress == progress &&
          other.touchPosition == touchPosition &&
          other.grabY == grabY &&
          other.fingerWeight == fingerWeight &&
          other.forwardTurn == forwardTurn &&
          other.radiusFraction == radiusFraction &&
          other.book == book &&
          other.mirrored == mirrored &&
          other.underWindow == underWindow &&
          other.hingeWindow == hingeWindow &&
          other.tiltScale == tiltScale;

  @override
  int get hashCode => Object.hash(
    size,
    paper,
    progress,
    touchPosition,
    grabY,
    fingerWeight,
    forwardTurn,
    radiusFraction,
    book,
    mirrored,
    underWindow,
    hingeWindow,
    tiltScale,
  );
}

class _CurlGeometryCache {
  _CurlGeometryKey? _key;
  _CurlGeometry? _geometry;

  _CurlGeometry obtain(_CurlGeometryKey key) {
    final _CurlGeometry? cached = _geometry;
    if (cached != null && key == _key) return cached;
    final _CurlGeometry fresh = _CurlGeometry.compute(
      size: key.size,
      paper: key.paper,
      progress: key.progress,
      touchPosition: key.touchPosition,
      grabY: key.grabY,
      fingerWeight: key.fingerWeight,
      forwardTurn: key.forwardTurn,
      radiusFraction: key.radiusFraction,
      book: key.book,
      mirrored: key.mirrored,
      underWindow: key.underWindow,
      hingeWindow: key.hingeWindow,
      tiltScale: key.tiltScale,
    );
    _key = key;
    _geometry = fresh;
    return fresh;
  }
}

// ---------------------------------------------------------------------------
// Geometry
// ---------------------------------------------------------------------------

class _FoldSolution {
  const _FoldSolution({
    required this.sinT,
    required this.cosT,
    required this.minS,
    required this.maxS,
    required this.fold,
    required this.wanted,
    required this.reached,
  });

  final double sinT;
  final double cosT;
  final double minS;
  final double maxS;
  final double fold;
  final double wanted;
  final double reached;
}

double _kneeLimit(double x, double limit, {double knee = 0.6}) {
  if (limit <= 1e-6) return 0.0;
  final double a = x.abs();
  final double start = limit * knee;
  if (a <= start) return x;
  final double room = limit - start;
  return x.sign * (start + room * _softLimit((a - start) / room, 1.0));
}

class _CurlGeometry {
  _CurlGeometry._({
    required this.frontClip,
    required this.flatClip,
    required this.revealClip,
    required this.backFace,
    required this.hasBack,
    required this.sheet,
    required this.shadowArea,
    required this.fold,
    required this.radius,
    required this.normal,
    required this.axis,
    required this.origin,
    required this.mirrored,
    required this.width,
    required this.hingeX,
    required this.foldProgress,
  });

  final Path frontClip;
  final Path flatClip;
  final Path revealClip;
  final Path backFace;
  final bool hasBack;
  final Rect sheet;
  final Rect shadowArea;
  final double fold;
  final double radius;
  final Offset normal;
  final Offset axis;
  final Offset origin;
  final bool mirrored;
  final double width;
  final double hingeX;
  final double foldProgress;

  Offset at(double s, double t) => Offset(
    origin.dx + normal.dx * s + axis.dx * t,
    origin.dy + normal.dy * s + axis.dy * t,
  );

  Offset toScreen(Offset p) => mirrored ? Offset(width - p.dx, p.dy) : p;

  double sourceS(Offset screenPoint) {
    final Offset canonical = mirrored
        ? Offset(width - screenPoint.dx, screenPoint.dy)
        : screenPoint;
    return (canonical.dx - origin.dx) * normal.dx +
        (canonical.dy - origin.dy) * normal.dy;
  }

  Offset projectFrontPoint(Offset screenPoint) {
    final Offset canonical = mirrored
        ? Offset(width - screenPoint.dx, screenPoint.dy)
        : screenPoint;
    final double dx = canonical.dx - origin.dx;
    final double dy = canonical.dy - origin.dy;
    final double s = dx * normal.dx + dy * normal.dy;
    final double t = dx * axis.dx + dy * axis.dy;
    final double u = s - fold;
    final double projectedS = u <= 0.0
        ? s
        : fold + radius * math.sin(u / radius);
    return toScreen(at(projectedS, t));
  }

  double get frontTextureLimit => fold + math.pi * radius / 2.0;

  Matrix4 get flapMirror {
    final double sCenter = fold + math.pi * radius / 2.0;
    final Offset point = toScreen(at(sCenter, 0.0));
    final Offset n = mirrored ? Offset(-normal.dx, normal.dy) : normal;
    return _reflection(point, n);
  }

  Matrix4 get hingeMirror =>
      _reflection(Offset(hingeX, 0.0), const Offset(1.0, 0.0));

  factory _CurlGeometry.compute({
    required Size size,
    required Rect paper,
    required double progress,
    required Offset touchPosition,
    required double grabY,
    double fingerWeight = 0.0,
    required bool forwardTurn,
    required double radiusFraction,
    bool book = false,
    bool mirrored = false,
    Rect? underWindow,
    Rect? hingeWindow,
    double tiltScale = 1.0,
  }) {
    final double width = size.width;
    Rect canon(Rect r) => mirrored
        ? Rect.fromLTRB(width - r.right, r.top, width - r.left, r.bottom)
        : r;

    final Rect view = Offset.zero & size;
    Rect sheet = canon(paper).intersect(view);
    if (sheet.isEmpty) sheet = view;

    final Rect screenSheetRect = mirrored ? canon(sheet) : sheet;
    final bool physMirror = !forwardTurn;
    final Rect physSheet = physMirror
        ? Rect.fromLTRB(
      width - screenSheetRect.right,
      screenSheetRect.top,
      width - screenSheetRect.left,
      screenSheetRect.bottom,
    )
        : screenSheetRect;

    final Offset screenTouch = Offset(
      _clamp(touchPosition.dx, 0.0, 1.0) * width,
      _clamp(touchPosition.dy, 0.0, 1.0) * size.height,
    );
    final double fingerX = physMirror ? width - screenTouch.dx : screenTouch.dx;

    final double grabPx = grabY * size.height;
    final double cornerY = _clamp(
      physSheet.center.dy + (grabPx - physSheet.center.dy) * _kCornerSnap,
      physSheet.top,
      physSheet.bottom,
    );

    final double rise = cornerY - screenTouch.dy;
    final double runFloor = math.max(
      1.0,
      physSheet.width * _kTiltRunFloorFraction,
    );
    final double runToEdge = math.max(0.0, physSheet.right - fingerX);
    final double run = math.sqrt(runToEdge * runToEdge + runFloor * runFloor);

    double tiltRaw =
        _softLimit(math.atan2(rise, run), _kSoftTiltLimit) * _kSwipeTiltSign;
    if (!forwardTurn && !book) tiltRaw = -tiltRaw;

    if (book) {
      tiltRaw *= 1.0 - progress * progress;
    } else {
      tiltRaw *= _clamp(tiltScale, 0.0, 1.0);
    }

    final Offset origin = Offset(sheet.right, sheet.center.dy);

    final List<Offset> viewPoly = <Offset>[
      view.topLeft,
      view.topRight,
      view.bottomRight,
      view.bottomLeft,
    ];
    final List<Offset> sheetPoly = <Offset>[
      sheet.topLeft,
      sheet.topRight,
      sheet.bottomRight,
      sheet.bottomLeft,
    ];

    final double maxRadius = _clamp(
      view.shortestSide * radiusFraction,
      10.0,
      96.0,
    );
    final double grip = _clamp(fingerWeight, 0.0, 1.0);
    final double fingerCanonX = mirrored
        ? width - screenTouch.dx
        : screenTouch.dx;

    // Active corner on the canonical sheet's free edge (right edge).
    // When the finger pulls this corner to (fingerCanonX, screenTouch.dy),
    // the reflection bisector lies halfway between them so the free edge /
    // corner lands directly under the finger.
    final Offset canonCorner = Offset(sheet.right, cornerY);

    _FoldSolution solve(double angle) {
      final double sinA = math.sin(angle);
      final double cosA = math.cos(angle);
      double sAt(double x, double y) =>
          (x - origin.dx) * cosA + (y - origin.dy) * sinA;

      double minS = double.infinity;
      double maxS = -double.infinity;
      for (final Offset p in sheetPoly) {
        final double s = sAt(p.dx, p.dy);
        minS = math.min(minS, s);
        maxS = math.max(maxS, s);
      }
      final double foldStart = maxS;
      final double foldEnd = minS;
      final double span = foldEnd - foldStart;
      double fold = foldStart + span * progress;

      if (grip > 1e-4) {
        double radiusAt(double f) {
          final double raw = math.min(maxRadius, (maxS - f) / math.pi);
          if (raw > 0.5) return math.max(0.25, math.min(raw, f - minS));
          return raw;
        }

        // Perpendicular bisector between active corner and finger point:
        // sMid = (s(corner) + s(finger)) / 2 is the flap reflection line
        // (fold + pi * r / 2), so the grabbed free edge/corner lands ON the
        // finger instead of the fold sitting under the finger.
        final double sCorner = sAt(canonCorner.dx, canonCorner.dy);
        final double sFinger = sAt(fingerCanonX, screenTouch.dy);
        final double sMid = 0.5 * (sCorner + sFinger);
        double anchored = sMid;
        for (int i = 0; i < 4; i++) {
          final double r = math.max(0.0, radiusAt(anchored));
          anchored = sMid - 0.5 * math.pi * r;
        }
        anchored = _clamp(anchored, math.min(foldStart, foldEnd), foldStart);
        fold += (anchored - fold) * grip;
      }

      final double wanted = span.abs() > 1e-6
          ? _clamp((fold - foldStart) / span, 0.0, 1.0)
          : progress;

      // Hard spine guard: never allow the fold line to cross behind the spine.
      final double spineS = math.max(
        sAt(sheet.left, sheet.top),
        sAt(sheet.left, sheet.bottom),
      );
      if (fold < spineS) fold = spineS;
      final double reached = span.abs() > 1e-6
          ? _clamp((fold - foldStart) / span, 0.0, 1.0)
          : progress;

      return _FoldSolution(
        sinT: sinA,
        cosT: cosA,
        minS: minS,
        maxS: maxS,
        fold: fold,
        wanted: wanted,
        reached: reached,
      );
    }

    double angle = tiltRaw;
    _FoldSolution sol = solve(angle);
    if (sheet.height > 1e-6 && tiltRaw.abs() > 1e-6) {
      for (int i = 0; i < 3; i++) {
        final double p = sol.wanted;
        final double limit = p >= 1.0 - 1e-6
            ? 0.0
            : math.atan(
          (sheet.width / sheet.height) * (1.0 - p) / math.max(p, 1e-3),
        );
        final double next = _kneeLimit(tiltRaw, limit);
        if ((next - angle).abs() < 1e-4) break;
        angle = next;
        sol = solve(angle);
      }
    }

    final double sinT = sol.sinT;
    final double cosT = sol.cosT;
    final Offset normal = Offset(cosT, sinT);
    final Offset axis = Offset(sinT, -cosT);

    double sOf(Offset p) =>
        (p.dx - origin.dx) * normal.dx + (p.dy - origin.dy) * normal.dy;
    Offset at(double s, double t) => Offset(
      origin.dx + normal.dx * s + axis.dx * t,
      origin.dy + normal.dy * s + axis.dy * t,
    );

    final double sheetMinS = sol.minS;
    final double sheetMaxS = sol.maxS;
    final double fold = sol.fold;
    final double effectiveProgress = sol.reached;

    final double rawRadius = math.min(maxRadius, (sheetMaxS - fold) / math.pi);
    final bool hasBack = rawRadius > 0.5;
    final double radius = hasBack
        ? math.max(0.25, math.min(rawRadius, fold - sheetMinS))
        : rawRadius;

    Path frontClip = _polygonPath(
      _clipBySide(viewPoly, sOf, fold + radius, keepBelow: true),
    );
    // Tuck the revealed page slightly under the curled edge so the black
    // background cannot peek through the anti-aliased seam.
    Path revealClip = _polygonPath(
      _clipBySide(viewPoly, sOf, fold + radius - 2.5, keepBelow: false),
    );
    // Tuck the flat live page slightly under the curved mesh to seal the fold seam.
    Path flatClip = _polygonPath(
      _clipBySide(viewPoly, sOf, fold + 1.5, keepBelow: true),
    );

    if (!book) {
      final Path paperBounds = Path()..addRect(sheet.inflate(0.5));
      frontClip = Path.combine(
        ui.PathOperation.intersect,
        frontClip,
        paperBounds,
      );
      flatClip = Path.combine(
        ui.PathOperation.intersect,
        flatClip,
        paperBounds,
      );

      if (underWindow != null) {
        revealClip = Path.combine(
          ui.PathOperation.intersect,
          revealClip,
          Path()..addRect(canon(underWindow)),
        );
      }
    }

    if (book) {
      final Path leafBounds = Path()..addRect(sheet);
      frontClip = Path.combine(
        ui.PathOperation.intersect,
        frontClip,
        leafBounds,
      );
      flatClip = Path.combine(
        ui.PathOperation.intersect,
        flatClip,
        leafBounds,
      );

      final Rect? hinge = hingeWindow == null
          ? null
          : canon(hingeWindow).intersect(view);
      final Path hingeBounds = hinge != null && !hinge.isEmpty
          ? (Path()..addRect(hinge))
          : (Path()
        ..addRect(Rect.fromLTRB(0.0, 0.0, sheet.left, size.height)));
      frontClip = Path.combine(
        ui.PathOperation.union,
        frontClip,
        hingeBounds,
      );
      flatClip = Path.combine(
        ui.PathOperation.union,
        flatClip,
        hingeBounds,
      );

      if (underWindow != null) {
        revealClip = Path.combine(
          ui.PathOperation.intersect,
          revealClip,
          Path()..addRect(canon(underWindow)),
        );
      }
    }

    final Path backFace = Path();
    if (hasBack) {
      final double piR = math.pi * radius;
      final double sTop = fold + piR / 2.0;
      final double sFlat = fold + piR;
      final double sEnd = sheetMaxS - 1e-4;

      List<double>? interval(double s) {
        final double bx = origin.dx + normal.dx * s;
        final double by = origin.dy + normal.dy * s;
        double lo = -double.infinity;
        double hi = double.infinity;
        if (axis.dx.abs() < 1e-9) {
          if (bx < sheet.left || bx > sheet.right) return null;
        } else {
          final double t1 = (sheet.left - bx) / axis.dx;
          final double t2 = (sheet.right - bx) / axis.dx;
          lo = math.max(lo, math.min(t1, t2));
          hi = math.min(hi, math.max(t1, t2));
        }
        if (axis.dy.abs() < 1e-9) {
          if (by < sheet.top || by > sheet.bottom) return null;
        } else {
          final double t1 = (sheet.top - by) / axis.dy;
          final double t2 = (sheet.bottom - by) / axis.dy;
          lo = math.max(lo, math.min(t1, t2));
          hi = math.min(hi, math.max(t1, t2));
        }
        return lo > hi ? null : <double>[lo, hi];
      }

      double mapS(double s) {
        final double u = s - fold;
        if (u <= piR) return fold + radius * math.sin(u / radius);
        return 2.0 * fold + piR - s;
      }

      final List<double> samples = <double>[];
      const int rollSteps = 40;
      final double rollEnd = math.min(sFlat, sEnd);
      for (int i = 0; i <= rollSteps; i++) {
        final double t = i / rollSteps;
        samples.add(sTop + (rollEnd - sTop) * t);
      }
      for (final Offset c in sheetPoly) {
        final double s = sOf(c);
        if (s > sTop && s < sEnd) samples.add(s);
      }
      if (sEnd > sFlat) {
        samples
          ..add(sFlat)
          ..add(sEnd);
      }
      samples.sort();

      final List<Offset> left = <Offset>[];
      final List<Offset> right = <Offset>[];
      double previousS = double.negativeInfinity;
      for (final double s in samples) {
        if ((s - previousS).abs() < 1e-5) continue;
        previousS = s;
        final List<double>? iv = interval(s);
        if (iv == null) continue;
        final double sp = mapS(s);
        left.add(at(sp, iv[0]));
        right.add(at(sp, iv[1]));
      }
      if (left.length >= 2) {
        backFace.addPolygon(<Offset>[...left, ...right.reversed], true);
      }
    }

    final Matrix4 flip = Matrix4.identity()
      ..setEntry(0, 0, -1.0)
      ..setEntry(0, 3, width);
    Path toScreenPath(Path p) => mirrored ? p.transform(flip.storage) : p;

    final Rect screenSheet = canon(sheet);

    return _CurlGeometry._(
      frontClip: toScreenPath(frontClip),
      flatClip: toScreenPath(flatClip),
      revealClip: toScreenPath(revealClip),
      backFace: toScreenPath(backFace),
      hasBack: hasBack && !backFace.getBounds().isEmpty,
      sheet: screenSheet,
      shadowArea: book ? view : screenSheet,
      fold: fold,
      radius: radius,
      normal: normal,
      axis: axis,
      origin: origin,
      mirrored: mirrored,
      width: width,
      hingeX: mirrored ? screenSheet.right : screenSheet.left,
      foldProgress: effectiveProgress,
    );
  }

  ui.Shader backShadeShader({double opacity = 1.0}) {
    const int steps = 32;
    final List<Color> colors = <Color>[];
    final List<double> stops = <double>[];

    for (int i = 0; i <= steps; i++) {
      final double u = i / steps;
      final double nz = math.sqrt(math.max(0.0, 1.0 - u * u));
      final double diffuse = _clamp(0.18 + 0.92 * nz - 0.24 * u, 0.0, 1.0);
      final double ambient = 0.38;
      final double lit = ambient + (1.0 - ambient) * diffuse;
      final double bounce = (u - 0.30) / 0.19;
      final double brightness = _clamp(
        lit + 0.045 * math.exp(-bounce * bounce),
        0.0,
        1.0,
      );

      colors.add(
        Color.fromRGBO(0, 0, 0, _clamp((1.0 - brightness) * opacity, 0.0, 1.0)),
      );
      stops.add(u);
    }

    return ui.Gradient.linear(
      toScreen(at(fold, 0.0)),
      toScreen(at(fold + radius, 0.0)),
      colors,
      stops,
    );
  }

  ui.Shader rollHighlightShader({double opacity = 1.0}) {
    const List<double> stops = <double>[0.0, 0.24, 0.38, 0.48, 0.60, 0.78, 1.0];
    const List<double> alphas = <double>[
      0.00,
      0.015,
      0.075,
      0.13,
      0.055,
      0.012,
      0.00,
    ];
    final double k = _clamp(opacity, 0.0, 1.0);
    final List<Color> colors = <Color>[
      for (final double a in alphas) Color.fromRGBO(255, 255, 255, a * k),
    ];

    return ui.Gradient.linear(
      toScreen(at(fold, 0.0)),
      toScreen(at(fold + radius, 0.0)),
      colors,
      stops,
    );
  }

  ui.Shader underShadowShader({double opacity = 1.0}) {
    final double span = 40.0 + radius * 1.6;
    final double k = _clamp(opacity, 0.0, 1.0);
    return ui.Gradient.linear(
      toScreen(at(fold + radius, 0.0)),
      toScreen(at(fold + radius + span, 0.0)),
      <Color>[
        Color.fromARGB((0x70 * k).round(), 0, 0, 0),
        Color.fromARGB((0x22 * k).round(), 0, 0, 0),
        const Color(0x00000000),
      ],
      const <double>[0.0, 0.4, 1.0],
    );
  }

  ui.Shader flapShadowShader({double opacity = 1.0}) {
    final double k = _clamp(opacity, 0.0, 1.0);
    final double span = math.max(24.0, radius * 1.1);
    return ui.Gradient.linear(
      toScreen(at(fold + radius, 0.0)),
      toScreen(at(fold - span, 0.0)),
      <Color>[
        Color.fromRGBO(0, 0, 0, 0.26 * k),
        Color.fromRGBO(0, 0, 0, 0.10 * k),
        const Color(0x00000000),
      ],
      const <double>[0.0, 0.4, 1.0],
    );
  }

  Offset get shadowShift => mirrored
      ? Offset(normal.dx * 5.0, -normal.dy * 5.0)
      : Offset(-normal.dx * 5.0, -normal.dy * 5.0);
}

Path _polygonPath(List<Offset> poly) {
  final Path path = Path();
  if (poly.length >= 3) path.addPolygon(poly, true);
  return path;
}

List<Offset> _clipBySide(
    List<Offset> poly,
    double Function(Offset) sOf,
    double limit, {
      required bool keepBelow,
    }) {
  final List<Offset> out = <Offset>[];
  for (int i = 0; i < poly.length; i++) {
    final Offset cur = poly[i];
    final Offset next = poly[(i + 1) % poly.length];
    final double dc = keepBelow ? sOf(cur) - limit : limit - sOf(cur);
    final double dn = keepBelow ? sOf(next) - limit : limit - sOf(next);
    if (dc <= 0.0) out.add(cur);
    if ((dc < 0.0 && dn > 0.0) || (dc > 0.0 && dn < 0.0)) {
      final double k = dc / (dc - dn);
      out.add(
        Offset(
          cur.dx + (next.dx - cur.dx) * k,
          cur.dy + (next.dy - cur.dy) * k,
        ),
      );
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// Textured front-sheet mesh
// ---------------------------------------------------------------------------

class _TextureWindow {
  const _TextureWindow._({
    required this.originX,
    required this.originY,
    required this.texelLeft,
    required this.texelTop,
    required this.scaleX,
    required this.scaleY,
  });

  factory _TextureWindow.global(ui.Image image, Size logicalSize) {
    return _TextureWindow._(
      originX: 0.0,
      originY: 0.0,
      texelLeft: 0.0,
      texelTop: 0.0,
      scaleX: image.width / logicalSize.width,
      scaleY: image.height / logicalSize.height,
    );
  }

  factory _TextureWindow.leaf(ui.Image image, Size logicalSize, Rect leaf) {
    final double sx = image.width / logicalSize.width;
    final double sy = image.height / logicalSize.height;
    final double left = (leaf.left * sx).roundToDouble();
    final double top = (leaf.top * sy).roundToDouble();
    final double right = math.min(
      (leaf.right * sx).roundToDouble(),
      image.width.toDouble(),
    );
    final double bottom = math.min(
      (leaf.bottom * sy).roundToDouble(),
      image.height.toDouble(),
    );
    if (leaf.width <= 0.0 ||
        leaf.height <= 0.0 ||
        right - left < 1.0 ||
        bottom - top < 1.0) {
      return _TextureWindow.global(image, logicalSize);
    }
    return _TextureWindow._(
      originX: leaf.left,
      originY: leaf.top,
      texelLeft: left,
      texelTop: top,
      scaleX: (right - left) / leaf.width,
      scaleY: (bottom - top) / leaf.height,
    );
  }

  final double originX;
  final double originY;
  final double texelLeft;
  final double texelTop;
  final double scaleX;
  final double scaleY;

  double u(double x) => texelLeft + (x - originX) * scaleX;
  double v(double y) => texelTop + (y - originY) * scaleY;

  double snapX(double x) =>
      originX + ((x - originX) * scaleX).roundToDouble() / scaleX;
  double snapY(double y) =>
      originY + ((y - originY) * scaleY).roundToDouble() / scaleY;
}

class _CurlTexturePainter extends CustomPainter {
  const _CurlTexturePainter({
    required this.image,
    required this.logicalSize,
    required this.geometry,
    required this.opacity,
    this.perLeafMapping = false,
  });

  final ui.Image image;
  final Size logicalSize;
  final _CurlGeometry geometry;
  final double opacity;
  final bool perLeafMapping;

  static const int _columns = 24;
  static const int _rows = 18;

  @override
  void paint(Canvas canvas, Size size) {
    final Rect sourceRect = geometry.sheet.intersect(Offset.zero & size);
    if (sourceRect.isEmpty ||
        logicalSize.isEmpty ||
        geometry.radius <= 0.0 ||
        opacity <= 0.001) {
      return;
    }

    final _TextureWindow window = perLeafMapping
        ? _TextureWindow.leaf(image, logicalSize, sourceRect)
        : _TextureWindow.global(image, logicalSize);

    const int columns = _columns;
    const int rows = _rows;
    const int stride = columns + 1;
    const int gridCount = stride * (rows + 1);
    final double limit = geometry.frontTextureLimit;

    final double cellWidth = sourceRect.width / columns;
    final double cellHeight = sourceRect.height / rows;
    final Float64List xs = Float64List(stride);
    final Float64List ys = Float64List(rows + 1);
    for (int column = 0; column <= columns; column++) {
      final double rawX = sourceRect.left + cellWidth * column;
      xs[column] = column == 0 || column == columns
          ? rawX
          : window.snapX(rawX);
    }
    for (int row = 0; row <= rows; row++) {
      final double rawY = sourceRect.top + cellHeight * row;
      ys[row] = row == 0 || row == rows ? rawY : window.snapY(rawY);
    }

    final Float64List sValues = Float64List(gridCount);
    final Uint8List inside = Uint8List(gridCount);
    final Float32List gridPositions = Float32List(gridCount * 2);
    final Float32List gridUvs = Float32List(gridCount * 2);
    for (int row = 0; row <= rows; row++) {
      final double y = ys[row];
      for (int column = 0; column <= columns; column++) {
        final int i = row * stride + column;
        final Offset source = Offset(xs[column], y);
        final double s = geometry.sourceS(source);
        sValues[i] = s;
        if (s > limit) continue;
        inside[i] = 1;
        final Offset target = geometry.projectFrontPoint(source);
        gridPositions[2 * i] = target.dx;
        gridPositions[2 * i + 1] = target.dy;
        gridUvs[2 * i] = window.u(source.dx);
        gridUvs[2 * i + 1] = window.v(source.dy);
      }
    }

    final Uint16List indices = Uint16List(rows * columns * 12);
    int indexCount = 0;
    final List<double> extraPositions = <double>[];
    final List<double> extraUvs = <double>[];

    void addTriangle(int a, int b, int c) {
      final int insideCount = inside[a] + inside[b] + inside[c];
      if (insideCount == 0) return;
      if (insideCount == 3) {
        indices[indexCount++] = a;
        indices[indexCount++] = b;
        indices[indexCount++] = c;
        return;
      }

      final List<int> triangle = <int>[a, b, c];
      final List<int> polygon = <int>[];
      for (int k = 0; k < 3; k++) {
        final int current = triangle[k];
        final int next = triangle[(k + 1) % 3];
        final bool currentInside = inside[current] == 1;
        final bool nextInside = inside[next] == 1;

        if (currentInside) polygon.add(current);
        if (currentInside != nextInside) {
          final double denominator = sValues[next] - sValues[current];
          if (denominator.abs() > 1e-9) {
            final double t = (limit - sValues[current]) / denominator;
            final double currentX = xs[current % stride];
            final double currentY = ys[current ~/ stride];
            final Offset source = Offset(
              currentX + (xs[next % stride] - currentX) * t,
              currentY + (ys[next ~/ stride] - currentY) * t,
            );
            final Offset target = geometry.projectFrontPoint(source);
            polygon.add(gridCount + extraPositions.length ~/ 2);
            extraPositions
              ..add(target.dx)
              ..add(target.dy);
            extraUvs
              ..add(window.u(source.dx))
              ..add(window.v(source.dy));
          }
        }
      }
      for (int k = 1; k < polygon.length - 1; k++) {
        indices[indexCount++] = polygon[0];
        indices[indexCount++] = polygon[k];
        indices[indexCount++] = polygon[k + 1];
      }
    }

    for (int row = 0; row < rows; row++) {
      for (int column = 0; column < columns; column++) {
        final int topLeft = row * stride + column;
        final int topRight = topLeft + 1;
        final int bottomLeft = topLeft + stride;
        final int bottomRight = bottomLeft + 1;
        if (inside[topLeft] + inside[topRight] + inside[bottomLeft] +
            inside[bottomRight] ==
            0) {
          continue;
        }
        addTriangle(topLeft, topRight, bottomRight);
        addTriangle(topLeft, bottomRight, bottomLeft);
      }
    }

    if (indexCount == 0) return;

    final int extraCount = extraPositions.length ~/ 2;
    final int vertexCount = gridCount + extraCount;
    if (vertexCount > 0xFFFF) return;

    final Float32List positions = Float32List(vertexCount * 2)
      ..setRange(0, gridCount * 2, gridPositions);
    final Float32List textureCoordinates = Float32List(vertexCount * 2)
      ..setRange(0, gridCount * 2, gridUvs);
    for (int k = 0; k < extraPositions.length; k++) {
      positions[gridCount * 2 + k] = extraPositions[k];
      textureCoordinates[gridCount * 2 + k] = extraUvs[k];
    }

    final ui.Vertices vertices = ui.Vertices.raw(
      ui.VertexMode.triangles,
      positions,
      textureCoordinates: textureCoordinates,
      indices: Uint16List.sublistView(indices, 0, indexCount),
    );
    final ui.ImageShader shader = ui.ImageShader(
      image,
      ui.TileMode.clamp,
      ui.TileMode.clamp,
      Matrix4.identity().storage,
    );
    final Paint paint = Paint()
      ..isAntiAlias = true
      ..filterQuality = FilterQuality.low
      ..shader = shader;
    final double alpha = _clamp(opacity, 0.0, 1.0);
    if (alpha < 0.999) {
      paint.colorFilter = ColorFilter.mode(
        Color.fromRGBO(255, 255, 255, alpha),
        BlendMode.modulate,
      );
    }

    canvas.save();
    try {
      canvas.clipRect(Offset.zero & size);
      canvas.drawVertices(vertices, ui.BlendMode.srcOver, paint);
    } finally {
      canvas.restore();
      vertices.dispose();
      shader.dispose();
    }
  }

  @override
  bool shouldRepaint(covariant _CurlTexturePainter oldDelegate) =>
      !identical(oldDelegate.image, image) ||
          oldDelegate.logicalSize != logicalSize ||
          oldDelegate.opacity != opacity ||
          oldDelegate.perLeafMapping != perLeafMapping ||
          oldDelegate.geometry != geometry;
}

// ---------------------------------------------------------------------------
// Painting
// ---------------------------------------------------------------------------

class _PathClipper extends CustomClipper<Path> {
  _PathClipper(this.path);

  final Path path;

  @override
  Path getClip(Size size) => path;

  @override
  bool shouldReclip(covariant _PathClipper oldClipper) =>
      !identical(oldClipper.path, path);
}

class _RectClipper extends CustomClipper<Rect> {
  _RectClipper(this.rect);

  final Rect rect;

  @override
  Rect getClip(Size size) => rect;

  @override
  bool shouldReclip(covariant _RectClipper oldClipper) =>
      oldClipper.rect != rect;
}

class _CurlPainter extends CustomPainter {
  _CurlPainter({
    required this.layer,
    required this.role,
    required this.geometry,
    this.shadowOpacity = 1.0,
    this.highlightOpacity = 1.0,
  });

  final _CurlLayer layer;
  final _CurlRole role;
  final _CurlGeometry geometry;
  final double shadowOpacity;
  final double highlightOpacity;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    if (role == _CurlRole.top) {
      if (layer == _CurlLayer.shadow) {
        _paintFlapShadow(canvas);
      } else {
        _paintBackShading(canvas);
      }
    } else if (layer == _CurlLayer.shadow && shadowOpacity > _kEffectEpsilon) {
      canvas.clipPath(geometry.revealClip);
      canvas.drawPaint(
        Paint()..shader = geometry.underShadowShader(opacity: shadowOpacity),
      );
    }
    canvas.restore();
  }

  void _paintFlapShadow(Canvas canvas) {
    if (!geometry.hasBack || shadowOpacity <= _kEffectEpsilon) return;

    canvas.save();
    canvas.clipPath(geometry.frontClip);
    canvas.clipRect(geometry.shadowArea);
    canvas.drawPaint(
      Paint()..shader = geometry.flapShadowShader(opacity: shadowOpacity),
    );
    canvas.restore();
  }

  void _paintBackShading(Canvas canvas) {
    final Path back = geometry.backFace;
    if (!geometry.hasBack) return;

    final bool shade = shadowOpacity > _kEffectEpsilon;
    final bool glint = highlightOpacity > _kEffectEpsilon;

    if (shade) {
      canvas.drawPath(
        back,
        Paint()..shader = geometry.backShadeShader(opacity: shadowOpacity),
      );
    }
    if (glint) {
      canvas.drawPath(
        back,
        Paint()
          ..shader = geometry.rollHighlightShader(opacity: highlightOpacity)
          ..blendMode = BlendMode.screen,
      );
    }
    if (shade) {
      canvas.drawPath(
        back,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.8
          ..color = Color.fromRGBO(
            0,
            0,
            0,
            0.18 * _clamp(shadowOpacity, 0.0, 1.0),
          ),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _CurlPainter oldDelegate) =>
      !identical(oldDelegate.geometry, geometry) ||
          oldDelegate.layer != layer ||
          oldDelegate.role != role ||
          oldDelegate.shadowOpacity != shadowOpacity ||
          oldDelegate.highlightOpacity != highlightOpacity;
}