import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import 'dart:typed_data';
import 'dart:ui' as ui;

import '../services/background_music_controller.dart';
import '../services/comic_cache_service.dart';
import '../services/comic_identity.dart';
import '../services/comic_page_source.dart';
import '../services/comic_parser_service.dart'
    show ComicParserService, LoadedComic, PageDimensionProbe;
import '../services/native_opencv_service.dart';
import '../services/panel_detection_service.dart';
import '../services/reading_progress_service.dart';
import '../services/reading_stats_service.dart';
import '../settings/page_layout_controller.dart';
import '../settings/reader_bar_controller.dart';
import '../settings/reader_gesture_controller.dart';
import '../services/page_turn_sound_controller.dart';
import '../home/shelf_decor_controller.dart';
import '../widgets/comic_panel_painter.dart';
import '../widgets/comic_page_curl_transition.dart';
import '../widgets/reader_bar_customizer_dialog.dart';


// These two enums now live with the settings that persist them; the export
// keeps every existing `import comic_reader_screen.dart` working.
export '../settings/reader_bar_controller.dart'
    show FullPageStepMode, PageTransitionMode, PanelOutlineOverlayMode;

// Native window-brightness methods live on the existing SAF picker channel:
//   getScreenBrightness            -> double in 0.0..1.0
//   setScreenBrightness {brightness: double} -> 0.01..1.0, or < 0 restores the
//                                     system brightness
const MethodChannel _kReaderChannel = MethodChannel('panelshift/saf_picker');

Future<void> _setWindowBrightness(double value) async {
  try {
    await _kReaderChannel.invokeMethod<void>(
      'setScreenBrightness',
      <String, Object>{'brightness': value},
    );
  } catch (e) {
    debugPrint('setScreenBrightness failed: $e');
  }
}

/// Claims a vertical drag that starts on the chosen screen edge so neither the
/// pager (page turn / curl) nor the zoom viewer sees it. Everything else - taps,
/// horizontal swipes, drags that start elsewhere - is left to them: the
/// recognizer rejects itself as soon as the movement turns out horizontal.
class _EdgeBrightnessDragRecognizer extends OneSequenceGestureRecognizer {
  _EdgeBrightnessDragRecognizer();

  BrightnessSwipeEdge edge = BrightnessSwipeEdge.none;
  double viewportWidth = 0;
  double edgeBand = 36.0;
  double captureSlop = 12.0;

  VoidCallback? onStart;

  /// Vertical distance moved since the gesture was captured (down = positive).
  ValueChanged<double>? onUpdate;
  VoidCallback? onEnd;

  int? _pointer;
  Offset _origin = Offset.zero;
  Offset _last = Offset.zero;
  double _anchorY = 0;
  bool _claiming = false;
  bool _captured = false;

  @override
  bool isPointerAllowed(PointerDownEvent event) {
    if (_pointer != null) return false; // one finger only
    final double x = event.localPosition.dx;
    final bool inBand;
    switch (edge) {
      case BrightnessSwipeEdge.none:
        inBand = false;
      case BrightnessSwipeEdge.left:
        inBand = x <= edgeBand;
      case BrightnessSwipeEdge.right:
        inBand = x >= viewportWidth - edgeBand;
    }
    return inBand && super.isPointerAllowed(event);
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    startTrackingPointer(event.pointer, event.transform);
    _pointer = event.pointer;
    _origin = event.position;
    _last = event.position;
    _claiming = false;
    _captured = false;
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _pointer) return;
    if (event is PointerMoveEvent) {
      _last = event.position;
      if (!_captured && !_claiming) {
        final Offset d = event.position - _origin;
        final double ax = d.dx.abs();
        final double ay = d.dy.abs();
        if (ax > captureSlop || ay > captureSlop) {
          if (ay > ax) {
            _claiming = true;
            resolve(GestureDisposition.accepted);
          } else {
            resolve(GestureDisposition.rejected);
          }
        }
      }
      if (_captured) onUpdate?.call(event.position.dy - _anchorY);
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      final bool wasCaptured = _captured;
      if (!wasCaptured && !_claiming) {
        resolve(GestureDisposition.rejected);
      }
      stopTrackingPointer(event.pointer);
      _reset();
      if (wasCaptured) onEnd?.call();
    }
  }

  @override
  void acceptGesture(int pointer) {
    // Winning the arena by default (a tap sweeps it) is not a drag.
    if (pointer != _pointer || !_claiming) return;
    _captured = true;
    _anchorY = _last.dy;
    onStart?.call();
  }

  @override
  void rejectGesture(int pointer) {
    if (pointer == _pointer) {
      stopTrackingPointer(pointer);
      _reset();
    }
  }

  @override
  void didStopTrackingLastPointer(int pointer) {}

  void _reset() {
    _pointer = null;
    _claiming = false;
    _captured = false;
  }

  @override
  String get debugDescription => 'edge brightness drag';
}

// Defines the available modes for showing full-page views before/after panel steps
// Explicit state tracking for full-page positions
enum FullPagePosition { none, beforeFirst, afterLast }

/// Page-snapping physics for the reader's pager (curl and swipe).
///
/// Identical to the framework's [PageScrollPhysics] except for a stiffer settle
/// spring. The framework default (mass 0.5, stiffness 100, damping ratio 1.1)
/// takes roughly 0.3 s to finish a released page; stiffness 150 at ratio 1.05
/// settles in roughly 20% less time while staying (near-)critically damped, so
/// it never overshoots a page boundary. A released swipe feels a beat more
/// immediate, and the curl - the most expensive thing the app draws - is on
/// screen for that much fewer frames. Fling thresholds are left at the platform
/// defaults, where any deliberate flick already turns the page.
class _ReaderPagerPhysics extends PageScrollPhysics {
  const _ReaderPagerPhysics({super.parent, this.turnSpeed = 1.0});

  final double turnSpeed;

  @override
  _ReaderPagerPhysics applyTo(ScrollPhysics? ancestor) =>
      _ReaderPagerPhysics(parent: buildParent(ancestor), turnSpeed: turnSpeed);

  @override
  SpringDescription get spring => SpringDescription.withDampingRatio(
    mass: 0.6,
    stiffness: 110.0 * turnSpeed * turnSpeed,
    ratio: 1.0,
  );
}

/// The bitmap provider currently handed out for one page, remembered with the
/// inputs it was built from (see _ComicReaderScreenState._pageImageProvider).
class _PageProvider {
  const _PageProvider(this.bytes, this.size, this.provider);

  final Uint8List bytes;
  final Size? size;
  final ImageProvider provider;
}

// Header title: strips the folder and any trailing archive/document extension
// (Batman_01.cbz -> Batman_01). Only known comic/archive types are removed, so
// titles like "Batman v1.5" keep their dot.
final RegExp _comicExtension = RegExp(
  r'\.(cbz|cbr|cb7|cbt|cba|zip|rar|7z|tar|pdf|epub)$',
  caseSensitive: false,
);

String _comicDisplayTitle(String? raw) {
  if (raw == null) return '';
  String name = raw.trim();
  final int slash = math.max(name.lastIndexOf('/'), name.lastIndexOf('\\'));
  if (slash >= 0) name = name.substring(slash + 1);
  String previous;
  do {
    previous = name;
    name = name.replaceFirst(_comicExtension, '');
  } while (name != previous);
  return name.trim();
}

// A single panel inside a spread: which physical page, and which panel on it
class _PanelRef {
  final int page;
  final int index;
  const _PanelRef(this.page, this.index);
}

// A zoom request that arrived while the pager was mid-turn (or the layout was
// being switched). The shared TransformationController must not change while a
// curl is peeling a snapshot of the page, so the request is parked and replayed
// once the pager settles - but only if the reader is still where it was.
class _DeferredZoom {
  const _DeferredZoom.focus(this.page, ComicPanel this.panel, this.epoch);
  const _DeferredZoom.fullPage(this.page, this.epoch) : panel = null;

  final int page; // physical page the request was made for
  final ComicPanel? panel; // null = zoom out to the full page
  final int epoch; // layout epoch the request was made in
}

// A predictive lookahead that was triggered while a page turn was still moving.
// It is parked here (instead of being polled for) and handed back to
// _runPredictiveLookahead by _flushParkedLookahead the moment the turn is over.
// It carries the same cancellation tokens the run itself checks, so a parked
// request that no longer matches the reader simply does nothing.
class _ParkedLookahead {
  const _ParkedLookahead({
    required this.generation,
    required this.epoch,
    required this.layout,
    required this.originVirtual,
    required this.pages,
  });

  final int generation; // _lookaheadGeneration at the time of the request
  final int epoch; // _layoutEpoch at the time of the request
  final List<List<int>> layout; // the effective layout it was computed for
  final int originVirtual; // spread the reader was on
  final List<int> pages; // pages of the next spread still to be detected
}

// ---------------------------------------------------------------------------
// Double-page layout rules (pure functions, no widget state)
// ---------------------------------------------------------------------------

// Google Books style pairing. Depends only on which pages are "wide", so it can
// run anywhere, including a background isolate.
//
// [manga] mirrors the pairing so the earlier page is on the RIGHT
// (index 0 = left half, index 1 = right half):
//   LTR  cover page: [null, i]   pair: [i, i + 1]   unpaired LAST page: [i, null]
//   RTL  cover page: [i, null]   pair: [i + 1, i]   unpaired LAST page: [null, i]
// The unpaired LAST page follows the physical book: in a left-to-right book it
// is the left leaf of the final spread (blank canvas on the right), in a
// right-to-left book it is the right leaf (blank canvas on the left). It always
// keeps a real page-sized slot, never the centred full-viewport layout.
// The grouping is identical in both modes, so the spread COUNT and the virtual
// index of every physical page never change when the direction flips.
List<List<int?>> _computeDoubleLayout(List<bool> wide, {bool manga = false}) {
  final int count = wide.length;
  final List<List<int?>> layout = <List<int?>>[];
  int i = 0;

  // A single (non-wide) page next to a blank half.
  List<int?> alone(int page) =>
      manga ? <int?>[page, null] : <int?>[null, page];

  // The unpaired last page of the book: the mirror image of alone().
  List<int?> lastAlone(int page) =>
      manga ? <int?>[null, page] : <int?>[page, null];

  while (i < count) {
    final bool isWide = wide[i];
    final bool isCover = (i == 0);

    if (isCover || isWide || i == count - 1) {
      if (isWide) {
        layout.add(<int?>[i]);
      } else if (!isCover && i == count - 1) {
        layout.add(lastAlone(i));
      } else {
        layout.add(alone(i));
      }
      i++;
    } else {
      if (i + 1 < count) {
        if (wide[i + 1]) {
          layout.add(alone(i));
          i++;
        } else {
          layout.add(manga ? <int?>[i + 1, i] : <int?>[i, i + 1]);
          i += 2;
        }
      } else {
        layout.add(alone(i));
        i++;
      }
    }
  }
  return layout;
}

// Short books are laid out inline (a few microseconds). Long ones are computed
// on a background isolate so the UI thread never stalls. The result crosses the
// isolate boundary as a flat int list ([first, second] per spread; -1 = blank
// half in EITHER slot, -2 in the second slot = single-page spread) so its
// element types are always exact.
Future<List<List<int?>>> _computeDoubleLayoutOffThread(
  List<bool> wide, {
  bool manga = false,
}) async {
  if (wide.length < 200) return _computeDoubleLayout(wide, manga: manga);
  try {
    final List<int> flat = await Isolate.run<List<int>>(() {
      final List<int> out = <int>[];
      for (final List<int?> spread in _computeDoubleLayout(wide, manga: manga)) {
        if (spread.length == 1) {
          out
            ..add(spread[0]!)
            ..add(-2);
        } else {
          out
            ..add(spread[0] ?? -1)
            ..add(spread[1] ?? -1);
        }
      }
      return out;
    });
    final List<List<int?>> layout = <List<int?>>[];
    for (int k = 0; k + 1 < flat.length; k += 2) {
      final int a = flat[k];
      final int b = flat[k + 1];
      layout.add(
        b == -2
            ? <int?>[a]
            : <int?>[a == -1 ? null : a, b == -1 ? null : b],
      );
    }
    return layout;
  } catch (e) {
    debugPrint('Background layout failed, computing inline: $e');
    return _computeDoubleLayout(wide, manga: manga);
  }
}
//v3.0.0
// Pure helper (no widget state, never mutates its input): orders panels the way
// manga is read. X is mirrored (1 - (x + width)) before sorting, so ascending
// mirrored-x == right-to-left. Rows run top-to-bottom; a panel joins the
// current row when it overlaps at least 50% of the smaller of the two heights.

//v.3.0.2
// Mirrors x (1 - (x + width)) and applies the same hybrid row-grouping +
// recursive XY-cut logic as panel_postprocess.h so vertical panel stacks beside
// tall panels are always read top-to-bottom before crossing a vertical gutter.
//
// Nested / inset panels are clustered as in panel_postprocess.h: a mother panel
// and its insets are ordered as one unit, then expanded. Only insets in the
// TOP-RIGHT entry position read before the mother panel (the mirror of the LTR
// top-left rule); all others read after it.
List<ComicPanel> _orderPanelsRightToLeft(List<ComicPanel> panels) {
  if (panels.length < 2) return panels;

  double mirroredX(ComicPanel p) => 1.0 - (p.x + p.width);
  double mirroredRight(ComicPanel p) => 1.0 - p.x;

  bool sharesRow(ComicPanel a, ComicPanel b) {
    final double minH = math.min(a.height, b.height);
    final double overlap =
        math.min(a.y + a.height, b.y + b.height) - math.max(a.y, b.y);
    return minH > 0.0 && overlap > 0.50 * minH;
  }

  List<List<ComicPanel>> groupRows(List<ComicPanel> items) {
    final List<ComicPanel> sorted = List<ComicPanel>.of(items)
      ..sort((ComicPanel a, ComicPanel b) => a.y.compareTo(b.y));
    final List<bool> used = List<bool>.filled(sorted.length, false);
    final List<List<ComicPanel>> rows = <List<ComicPanel>>[];

    for (int i = 0; i < sorted.length; i++) {
      if (used[i]) continue;
      final ComicPanel seed = sorted[i];
      final List<ComicPanel> row = <ComicPanel>[seed];
      used[i] = true;

      for (int j = i + 1; j < sorted.length; j++) {
        if (!used[j] && sharesRow(seed, sorted[j])) {
          row.add(sorted[j]);
          used[j] = true;
        }
      }

      // Insertion sort within row: right-to-left (mirroredX), then top-to-bottom
      for (int k = 1; k < row.length; k++) {
        final ComicPanel key = row[k];
        int m = k;
        while (m > 0) {
          final ComicPanel prev = row[m - 1];
          final double dx = (mirroredX(key) - mirroredX(prev)).abs();
          final bool before = dx > 0.03
              ? mirroredX(key) < mirroredX(prev)
              : key.y < prev.y;
          if (!before) break;
          row[m] = prev;
          m--;
        }
        row[m] = key;
      }
      rows.add(row);
    }
    return rows;
  }

  bool rowsConsistent(List<List<ComicPanel>> rows) {
    for (int r = 0; r < rows.length; r++) {
      for (int i = 0; i < rows[r].length; i++) {
        for (int j = i + 1; j < rows[r].length; j++) {
          if (!sharesRow(rows[r][i], rows[r][j])) return false;
        }
        for (int s = r + 1; s < rows.length; s++) {
          for (final ComicPanel other in rows[s]) {
            if (sharesRow(rows[r][i], other)) return false;
          }
        }
      }
    }
    return true;
  }

  bool splitAtGap(
    List<ComicPanel> items,
    bool byY,
    List<ComicPanel> first,
    List<ComicPanel> second,
  ) {
    final List<ComicPanel> sorted = List<ComicPanel>.of(items)
      ..sort(
        (ComicPanel a, ComicPanel b) =>
            byY ? a.y.compareTo(b.y) : mirroredX(a).compareTo(mirroredX(b)),
      );
    double reach = byY
        ? (sorted[0].y + sorted[0].height)
        : mirroredRight(sorted[0]);
    for (int k = 1; k < sorted.length; k++) {
      final double start = byY ? sorted[k].y : mirroredX(sorted[k]);
      if (start >= reach - 0.02) {
        first.addAll(sorted.sublist(0, k));
        second.addAll(sorted.sublist(k));
        return true;
      }
      reach = math.max(
        reach,
        byY ? (sorted[k].y + sorted[k].height) : mirroredRight(sorted[k]),
      );
    }
    return false;
  }

  void orderRegion(List<ComicPanel> items, List<ComicPanel> out) {
    if (items.length < 2) {
      out.addAll(items);
      return;
    }
    final List<List<ComicPanel>> rows = groupRows(items);
    if (rowsConsistent(rows)) {
      for (final List<ComicPanel> row in rows) {
        out.addAll(row);
      }
      return;
    }
    final List<ComicPanel> first = <ComicPanel>[];
    final List<ComicPanel> second = <ComicPanel>[];
    if (splitAtGap(items, true, first, second) ||
        splitAtGap(items, false, first, second)) {
      orderRegion(first, out);
      orderRegion(second, out);
      return;
    }
    for (final List<ComicPanel> row in rows) {
      out.addAll(row);
    }
  }

  // ---- nested / inset panels (mirrors panel_postprocess.h) ----------------
  const double nestContainment = 0.85;
  const double nestAreaRatio = 1.25;
  const double nestTopMaxCy = 0.38;
  const double nestTopEdgeMax = 0.12;
  const double nestRightMinCx = 0.60;
  const double nestBottomMinCy = 0.60;

  double area(ComicPanel p) =>
      p.width > 0.0 && p.height > 0.0 ? p.width * p.height : 0.0;

  bool isNestedIn(ComicPanel c, ComicPanel par) {
    final double ca = area(c);
    if (ca <= 0.0) return false;
    final double iw =
        math.min(c.x + c.width, par.x + par.width) - math.max(c.x, par.x);
    final double ih =
        math.min(c.y + c.height, par.y + par.height) - math.max(c.y, par.y);
    final double inter = iw > 0.0 && ih > 0.0 ? iw * ih : 0.0;
    return area(par) > nestAreaRatio * ca && inter >= nestContainment * ca;
  }

  bool insetAfterParent(ComicPanel c, ComicPanel par) {
    if (par.width <= 0.0 || par.height <= 0.0) return true;
    final double relCx = (c.x + 0.5 * c.width - par.x) / par.width;
    final double relCy = (c.y + 0.5 * c.height - par.y) / par.height;
    final double relTop = (c.y - par.y) / par.height;
    final double relRight = (par.x + par.width - (c.x + c.width)) / par.width;
    if (relCy >= nestBottomMinCy) return true;
    final bool atTop = relCy <= nestTopMaxCy || relTop <= nestTopEdgeMax;
    final bool atRight = relCx >= nestRightMinCx || relRight <= nestTopEdgeMax;
    return !(atTop && atRight);
  }

  // Parent = the smallest panel that encloses it (build_nest_forest).
  final int n = panels.length;
  final List<List<int>> kids = List<List<int>>.generate(n, (_) => <int>[]);
  final List<bool> isRoot = List<bool>.filled(n, true);
  for (int c = 0; c < n; c++) {
    int best = -1;
    for (int q = 0; q < n; q++) {
      if (q == c || !isNestedIn(panels[c], panels[q])) continue;
      if (best < 0 || area(panels[q]) < area(panels[best])) best = q;
    }
    if (best >= 0) {
      kids[best].add(c);
      isRoot[c] = false;
    }
  }

  final List<ComicPanel> ordered = <ComicPanel>[];
  if (isRoot.every((bool root) => root)) {
    orderRegion(panels, ordered);
    return ordered;
  }

  // Bounding box of a panel and all of its insets.
  ComicPanel spanOf(int i) {
    double left = panels[i].x;
    double top = panels[i].y;
    double right = left + panels[i].width;
    double bottom = top + panels[i].height;
    for (final int k in kids[i]) {
      final ComicPanel s = spanOf(k);
      left = math.min(left, s.x);
      top = math.min(top, s.y);
      right = math.max(right, s.x + s.width);
      bottom = math.max(bottom, s.y + s.height);
    }
    return ComicPanel(x: left, y: top, width: right - left, height: bottom - top);
  }

  // Orders clusters by their spans and returns their panel indices.
  List<int> orderClusters(List<int> indices) {
    final Map<ComicPanel, int> tags = Map<ComicPanel, int>.identity();
    for (final int i in indices) {
      tags[spanOf(i)] = i;
    }
    final List<ComicPanel> units = <ComicPanel>[];
    orderRegion(tags.keys.toList(), units);
    return <int>[for (final ComicPanel u in units) tags[u]!];
  }

  // Top-right insets, then the mother panel, then every other inset.
  void emitCluster(int i) {
    final List<int> before = <int>[];
    final List<int> after = <int>[];
    for (final int k in kids[i]) {
      (insetAfterParent(panels[k], panels[i]) ? after : before).add(k);
    }
    orderClusters(before).forEach(emitCluster);
    ordered.add(panels[i]);
    orderClusters(after).forEach(emitCluster);
  }

  orderClusters(<int>[
    for (int i = 0; i < n; i++)
      if (isRoot[i]) i,
  ]).forEach(emitCluster);
  return ordered;
}

// Result of splitting oversized panels of one page into overlapping 2/3 steps.
// [source] is the ordered list it was derived from (identity-validated);
// [origin] maps each step to the index of its panel in [source], so the
// outlines / dimming keep using the whole, unsplit panel.
class _SplitPanels {
  const _SplitPanels({
    required this.source,
    required this.steps,
    required this.origin,
    required this.manga,
    required this.landscape,
  });

  final List<ComicPanel> source;
  final List<ComicPanel> steps;
  final List<int> origin;
  final bool manga;
  final bool landscape;
}

// Memo of the right-to-left order of one page, validated by the identity of the
// cached source list (so a re-detection invalidates it automatically).
// _detectedPanelsCache itself is never touched.
class _RtlPanelOrder {
  const _RtlPanelOrder(this.source, this.ordered);

  final List<ComicPanel> source;
  final List<ComicPanel> ordered;
}

/// Opens [comic] for the reader's Previous / Next comic control. The reader
/// owns the returned [LoadedComic] and closes it when it moves on or exits.
typedef ReaderComicLoader = Future<LoadedComic> Function(ComicIdentity comic);

/// What one reader session touched, for the caller to act on after the reader
/// route is gone.
class ReaderSessionLog {
  /// Ids of every comic the session showed, including Previous / Next.
  final Set<String> comicIds = <String>{};

  final List<Future<void>> _pending = <Future<void>>[];

  /// Registers a progress write or source close. It must not complete with an
  /// error.
  void track(Future<void> work) => _pending.add(work);

  /// Completes when all tracked work has finished.
  Future<void> settle() async {
    await Future.wait<void>(List<Future<void>>.of(_pending));
  }
}

class ComicReaderScreen extends StatefulWidget {
  /// Pages are read from here one at a time, only when they are needed.
  ///
  /// The caller keeps owning this source and closes it after the reader is
  /// popped, exactly as before. Comics the reader opens itself (Previous /
  /// Next comic) are owned and closed by the reader.
  final ComicPageSource source;

  /// Identifies the comic for saving/restoring the reading position.
  /// When null, nothing is saved or restored.
  final ComicIdentity? comic;

  /// Name shown in the header. Pass the comic's title or file name; a file
  /// extension such as ".cbz" is removed for display.
  final String? title;

  /// The library shelf section [comic] was opened from, in the library's
  /// active sort order. With two or more comics the reader offers Previous /
  /// Next comic; empty (the default) hides the control.
  final List<ComicIdentity> sectionComics;

  /// Position of [comic] in [sectionComics]. Re-checked against the comic's
  /// id, so a stale index cannot point the switcher at the wrong comic.
  final int initialSectionIndex;

  /// Opens a neighbouring comic. Defaults to
  /// `ComicParserService.loadComic(path, retainCbrCache: retainCbrCache)`.
  final ReaderComicLoader? comicLoader;

  /// Tap zones and edge brightness swipe (edited in Settings > Gestures).
  /// Shared by every comic the session shows.
  final ReaderGestureController gestureController;

  /// Pinned bar tools and reading defaults (Settings > Toolbar & Defaults).
  /// The reader starts from these and writes every change back.
  final ReaderBarController readerBarController;

  /// Page fit mode, oversized-panel splitting and zoom carry-over
  /// (Settings > Reading > Page Layout). Shared by every comic of the session.
  final PageLayoutController pageLayoutController;

  /// Optional shelf decor controller (used for the reading break timer).
  final ShelfDecorController? shelfDecorController;

  /// Whether the default [comicLoader] keeps CBR extractions after closing.
  final bool retainCbrCache;

  /// Filled in while the session runs; null when the caller does not need it.
  final ReaderSessionLog? sessionLog;

  const ComicReaderScreen({
    super.key,
    required this.source,
    this.comic,
    this.title,
    this.sectionComics = const <ComicIdentity>[],
    this.initialSectionIndex = 0,
    this.comicLoader,
    required this.gestureController,
    required this.readerBarController,
    required this.pageLayoutController,
    this.shelfDecorController,
    this.retainCbrCache = false,
    this.sessionLog,
  });

  /// For callers that still hold every page in memory.
  factory ComicReaderScreen.fromBytes({
    Key? key,
    required List<Uint8List> pageBytes,
    ComicIdentity? comic,
    String? title,
    required ReaderGestureController gestureController,
    required ReaderBarController readerBarController,
    required PageLayoutController pageLayoutController,
    ShelfDecorController? shelfDecorController,
    ReaderSessionLog? sessionLog,
  }) => ComicReaderScreen(
      key: key,
      source: InMemoryPageSource(pageBytes),
      comic: comic,
      title: title,
      gestureController: gestureController,
      readerBarController: readerBarController,
    pageLayoutController: pageLayoutController,
    shelfDecorController: shelfDecorController,
    sessionLog: sessionLog,
  );

  @override
  State<ComicReaderScreen> createState() => _ComicReaderSessionState();
}

/// Reader preferences that live for the whole reading session (not per
/// comic) and are not persisted elsewhere, so switching to the previous /
/// next comic keeps the reader looking the way the user left it.
class _ReaderCarryOver {
  const _ReaderCarryOver({
    required this.transitionMode,
    required this.doublePage,
    required this.panelOutlineMode,
    required this.showPanelOverlays,
    required this.dimmingLevel,
    this.screenLocked = false,
    this.brightness,
  });

  /// Screen Lock is never persisted; it only follows the user from comic to
  /// comic inside one reading session.
  final bool screenLocked;

  /// Window brightness set by the edge swipe, kept while switching comics so
  /// it is not reset to the system value in between. Null: never adjusted.
  final double? brightness;

  final PageTransitionMode transitionMode;
  final bool doublePage;
  final PanelOutlineOverlayMode panelOutlineMode;
  final bool showPanelOverlays;
  final double dimmingLevel;
}

/// One comic opened by the session: its pages, identity and, when the session
/// opened it itself, the [LoadedComic] it has to close.
class _OpenedComic {
  const _OpenedComic({
    required this.source,
    required this.comic,
    required this.title,
    this.owned,
  });

  final ComicPageSource source;
  final ComicIdentity? comic;
  final String? title;
  final LoadedComic? owned;
}

/// Hosts one [_ComicReaderView] at a time and swaps comics within the shelf
/// section.
///
/// Every comic gets a brand-new reader State (keyed by a generation counter),
/// so page / panel / zoom / curl state, the lazy page window, the layout
/// epochs and the progress tracker all start clean and the new source is
/// bootstrapped exactly like a comic opened from the library - including the
/// saved-position restore. Nothing from the previous comic's async work can
/// write into the next comic's caches, because that work belongs to a State
/// that has already been disposed.
class _ComicReaderSessionState extends State<ComicReaderScreen>
    with WidgetsBindingObserver {
  // Shared with Settings (owned by ReaderBarController), so never disposed here.
  // Music keeps playing across Previous / Next comic.
  BackgroundMusicController get _backgroundMusic =>
      widget.readerBarController.backgroundMusic;
  late _OpenedComic _current;
  int? _sectionIndex;
  int _generation = 0;
  bool _switching = false;
  String? _switchingTitle;
  _ReaderCarryOver? _carryOver;

  @override
  void initState() {
    super.initState();
    _current = _OpenedComic(
      source: widget.source,
      comic: widget.comic,
      title: widget.title,
    );
    _sectionIndex = _resolveSectionIndex();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_backgroundMusic.initialize(autoPlay: false));
  }

  // The reader View handles lifecycle changes; this only covers the gap during
  // a comic switch, when no View is mounted.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_switching) return;
    unawaited(
      state == AppLifecycleState.resumed
          ? _backgroundMusic.resumeFromBackground()
          : _backgroundMusic.pauseForBackground(),
    );
  }

  @override
  void dispose() {
    // Children are unmounted first, so the reader View has already stopped
    // reading pages and flushed its progress by the time the source closes.
    final LoadedComic? owned = _current.owned;
    if (owned != null) {
      final Future<void> closing = _closeOwned(owned);
      widget.sessionLog?.track(closing);
      unawaited(closing);
    }
    // A comic switch that failed and closed the reader leaves the carried
    // brightness behind: hand the screen back to the system.
    if (_carryOver?.brightness != null) {
      unawaited(_setWindowBrightness(-1.0));
    }
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_backgroundMusic.setAutoPlayAllowed(false));
    super.dispose();
  }

  int? _resolveSectionIndex() {
    final List<ComicIdentity> section = widget.sectionComics;
    final ComicIdentity? comic = widget.comic;
    if (section.isEmpty || comic == null) return null;
    final int hint = widget.initialSectionIndex;
    if (hint >= 0 && hint < section.length && section[hint].id == comic.id) {
      return hint;
    }
    final int found = section.indexWhere((ComicIdentity c) => c.id == comic.id);
    return found >= 0 ? found : null;
  }

  /// Releases a comic this session opened. CBR temp folders and file handles
  /// are released according to the retention flag it was loaded with; the
  /// caller's own source is never closed here.
  static Future<void> _closeOwned(LoadedComic loaded) async {
    try {
      await loaded.close();
    } catch (e, st) {
      debugPrint('Closing previous comic failed: $e\n$st');
    }
  }

  Future<_OpenedComic> _open(ComicIdentity target) async {
    // The comic the reader was launched with is still open (its caller owns
    // it until the reader is popped): reuse it instead of loading it twice.
    final ComicIdentity? launched = widget.comic;
    if (launched != null && launched.id == target.id) {
      return _OpenedComic(
        source: widget.source,
        comic: launched,
        title: widget.title ?? launched.title,
      );
    }
    final ReaderComicLoader loader =
        widget.comicLoader ??
        ((ComicIdentity c) => ComicParserService.loadComic(
          c.sourcePath,
          retainCbrCache: widget.retainCbrCache,
        ));
    final LoadedComic loaded = await loader(target);
    if (loaded.source.pageCount <= 0) {
      await _closeOwned(loaded);
      throw StateError('No valid image pages found in "${target.title}".');
    }
    return _OpenedComic(
      source: loaded.source,
      comic: loaded.identity,
      title: loaded.identity.title,
      owned: loaded,
    );
  }

  void _notify(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
      );
  }

  /// A switch can outlive the session (back pressed while loading), so the
  /// session log waits for it too.
  Future<void> _switchAndTrack(int target, _ReaderCarryOver carryOver) {
    final Future<void> switching = _switchTo(target, carryOver);
    widget.sessionLog?.track(
      switching.catchError((Object e, StackTrace st) {
        debugPrint('Comic switch failed: $e\n$st');
      }),
    );
    return switching;
  }

  /// Steps 2 and 3 of a comic switch (the View has already flushed its
  /// progress and cancelled its panel detection):
  ///  * the current View leaves the tree (its dispose stops every timer and
  ///    page load and writes the final position),
  ///  * the previous comic's source is released,
  ///  * the target is loaded and a fresh View bootstraps it, restoring that
  ///    comic's saved position.
  /// If the target cannot be opened, the comic that was open is reopened (at
  /// the position just saved); if even that fails, the reader closes.
  Future<void> _switchTo(int target, _ReaderCarryOver carryOver) async {
    final List<ComicIdentity> section = widget.sectionComics;
    final int? from = _sectionIndex;
    if (_switching ||
        from == null ||
        target == from ||
        target < 0 ||
        target >= section.length) {
      return;
    }
    final ComicIdentity next = section[target];
    final _OpenedComic previous = _current;

    // Nothing queued for the comic being left (neighbour prefetch or
    // predictive lookahead) may start, or be handed to the next comic's
    // reader. The old View repeats this when it unmounts; its lookahead
    // triggers are already ignored (_comicSwitchStarted).
    PanelDetectionService.instance.cancelAll();

    setState(() {
      _switching = true;
      _switchingTitle = next.title;
      _carryOver = carryOver;
    });
    // Let the old View unmount before its source goes away.
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return; // dispose() closes what is still owned

    final LoadedComic? previousOwned = previous.owned;
    if (previousOwned != null) {
      _current = _OpenedComic(
        source: previous.source,
        comic: previous.comic,
        title: previous.title,
      );
      await _closeOwned(previousOwned);
    }

    _OpenedComic? opened;
    int landed = target;
    try {
      opened = await _open(next);
    } catch (e, st) {
      debugPrint('Opening "${next.title}" failed: $e\n$st');
      _notify(
        e is StateError ? e.message : 'Could not open "${next.title}".',
      );
      final ComicIdentity back = previous.comic ?? section[from];
      landed = from;
      try {
        opened = await _open(back);
      } catch (e2, st2) {
        debugPrint('Reopening "${back.title}" failed: $e2\n$st2');
      }
    }

    if (!mounted) {
      final LoadedComic? orphan = opened?.owned;
      if (orphan != null) await _closeOwned(orphan);
      return;
    }
    final _OpenedComic? ready = opened;
    if (ready == null) {
      await Navigator.of(context).maybePop();
      return;
    }
    setState(() {
      _current = ready;
      _sectionIndex = landed;
      _generation++;
      _switching = false;
      _switchingTitle = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_switching) {
      return Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black.withValues(alpha: 0.8),
          iconTheme: const IconThemeData(color: Colors.white),
        ),
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 16),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 32),
                child: Text(
                  'Opening ${_comicDisplayTitle(_switchingTitle)}...',
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white70),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final List<ComicIdentity> section = widget.sectionComics;
    final int? index = _sectionIndex;
    return _ComicReaderView(
      key: ValueKey<int>(_generation),
      source: _current.source,
      comic: _current.comic,
      title: _current.title,
      sectionPosition: index,
      sectionTotal: index == null ? 0 : section.length,
      previousComicTitle: index != null && index > 0
          ? section[index - 1].title
          : null,
      nextComicTitle: index != null && index + 1 < section.length
          ? section[index + 1].title
          : null,
      onSwitchComic: index == null ? null : _switchAndTrack,
      carryOver: _carryOver,
      gestureController: widget.gestureController,
      readerBarController: widget.readerBarController,
      pageLayoutController: widget.pageLayoutController,
      shelfDecorController: widget.shelfDecorController,
      sessionLog: widget.sessionLog,
      backgroundMusic: _backgroundMusic,
    );
  }
}

/// The reader for one comic. [_ComicReaderSessionState] creates a new one
/// (new State) for every comic it shows.
class _ComicReaderView extends StatefulWidget {
  const _ComicReaderView({
    super.key,
    required this.source,
    this.comic,
    this.title,
    this.sectionPosition,
    this.sectionTotal = 0,
    this.previousComicTitle,
    this.nextComicTitle,
    this.onSwitchComic,
    this.carryOver,
    required this.gestureController,
    required this.readerBarController,
    required this.pageLayoutController,
    this.shelfDecorController,
    this.sessionLog,
    required this.backgroundMusic,
  });

  /// Owned and disposed by the session.
  final BackgroundMusicController backgroundMusic;
  final ReaderGestureController gestureController;
  final ReaderBarController readerBarController;
  final PageLayoutController pageLayoutController;
  final ShelfDecorController? shelfDecorController;
  final ReaderSessionLog? sessionLog;
  final ComicPageSource source;
  final ComicIdentity? comic;
  final String? title;

  /// Index of this comic in its shelf section, or null when the reader was
  /// not opened from a section (no comic switcher then).
  final int? sectionPosition;
  final int sectionTotal;
  final String? previousComicTitle;
  final String? nextComicTitle;
  final Future<void> Function(int target, _ReaderCarryOver carryOver)?
  onSwitchComic;

  /// Session preferences from the previous comic (null for the first one).
  final _ReaderCarryOver? carryOver;

  @override
  State<_ComicReaderView> createState() => _ComicReaderScreenState();
}

class _ComicReaderScreenState extends State<_ComicReaderView>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  double _dimmingLevel = 0.90;

  // Page-turn audio is preloaded independently from navigation so play() never
  // blocks a gesture, the curl animation or a panel transition.
  // The controller is shared with Settings (it owns the saved on/off, volume
  // and custom file), so it is NOT disposed with this reader.
  PageTurnSoundController get _pageTurnSound =>
      widget.readerBarController.sound;
  bool _pageSoundEnabled = true;
  double _pageSoundVolume = 0.46;
  String? _customPageSoundName;

  // ... rest of your code ...
  // Virtual page the PageView opens on. Set by the progress restore before the
  // first build; the controller is created lazily so it can use it.
  int _initialVirtualPage = 0;
  // Not final: switching between the page curl and the plain PageView creates
  // a fresh controller (see _setTransitionMode).
  late PageController _pageController = PageController(
    initialPage: _initialVirtualPage,
  );
  late final TransformationController _transformationController;
  late final AnimationController _animationController;
  // One curve for every zoom animation. A CurvedAnimation registers a status
  // listener on its parent for as long as it lives, so creating a new one per
  // panel tap (as before) grew the controller's listener list for the whole
  // reading session. Only the tween changes between animations.
  late final CurvedAnimation _zoomCurve;
  Animation<Matrix4>? _zoomAnimation;

  // Caches for detected panels and original image dimensions per physical page
  final Map<int, List<ComicPanel>> _detectedPanelsCache = {};
  final Map<int, List<ComicBubble>> _detectedBubblesCache = {};
  final Map<int, Size> _imageSizesCache = {};
  // In-flight detection jobs (prevents running detection twice for one page)
  final Map<int, Future<List<ComicPanel>>> _panelJobs = {};

  // Lazy page window: encoded bytes of the pages near the reader. Sizes stay
  // in _imageSizesCache for every page once the background sweep has run.
  final Map<int, Uint8List> _pageBytes = {};
  final Map<int, Future<void>> _pageLoads = {};
  // Pages whose bytes were requested from build (see _requestPageBytes).
  final Set<int> _pageLoadRequested = <int>{};
  // Shown for a page whose panels are not detected yet: the whole page counts
  // as ONE panel. Taps and swipes read only the cache plus this fallback, so
  // they never wait for the worker; real panels replace it as soon as they land.
  static const List<ComicPanel> _fullPageFallback = <ComicPanel>[
    ComicPanel(x: 0.0, y: 0.0, width: 1.0, height: 1.0),
  ];

  // Spread whose arrival fix-up (_finishArrival) is still waiting for detection.
  int _pendingArrivalSpread = -1;

  // Ceiling for waits that run purely in the background, so they can never
  // dangle forever on a stalled worker. Nothing on the gesture path uses it.
  static const Duration _panelBackgroundCeiling = Duration(seconds: 15);

  // Page-turn timing. Everything is defined at a base speed of 1.0x and divided
  // by [_pageTurnSpeed], so 1.5x is 1.5 times faster and 0.5x twice as slow.
  // The 1.0x base is deliberately slow and relaxed, like turning a real page.
  static const Duration _baseSlideDuration = Duration(milliseconds: 900);
  // How long the slide is awaited before the code after it may continue. It
  // keeps the 60% proportion of the original 300 ms guard on a 500 ms slide;
  // the animation keeps running past it, and anything that needs a settled
  // pager is parked until then (_focusOnPanel / _resetZoomInstant).
  static const Duration _baseSlideGuard = Duration(milliseconds: 540);
  // Frame / snapshot waits, in milliseconds so the watchdog slack below can be
  // derived from them at compile time. These are SAFETY NETS, not delays: on a
  // healthy device each wait ends after one frame (~16 ms). They only matter
  // when a frame is late - a 60 Hz low-end GPU re-rasterising a big page, a
  // cold shader - and then they decide whether the next step (capturing the
  // curl snapshot, starting the slide) sees the zoom reset that was just
  // applied, or runs against a stale frame. 120 ms is only ~7 frames at 60 Hz,
  // which one slow raster of a full-resolution page can eat on its own.
  static const int _frameGuardMs = 200;
  static const int _snapshotRefreshTimeoutMs = 260;
  static const Duration _frameGuard = Duration(milliseconds: _frameGuardMs);
  static const Duration _snapshotRefreshTimeout = Duration(
    milliseconds: _snapshotRefreshTimeoutMs,
  );
  // Extra time the navigation watchdog allows beyond the slide guard. The worst
  // case before a slide can start is two frame guards (the footer jump waits
  // one frame itself, then _refreshCurlSnapshotForTurn waits another) plus the
  // snapshot wait, plus a margin. Derived, so retuning a guard cannot silently
  // break the invariant "the watchdog outlasts the waits it protects".
  static const Duration _navLockSlack = Duration(
    milliseconds: 2 * _frameGuardMs + _snapshotRefreshTimeoutMs + 140,
  );
  // Gentler than the old easeInOutCubic: slower start and stop.
  static const Curve _pageTurnCurve = Curves.easeInOutSine;

  static const List<double> _pageTurnSpeedOptions = kPageTurnSpeedOptions;
  double _pageTurnSpeed = 1.0;

  Duration _scaledByTurnSpeed(Duration base) => Duration(
    microseconds: (base.inMicroseconds / _pageTurnSpeed).round(),
  );
  Duration get _slideDuration => _scaledByTurnSpeed(_baseSlideDuration);
  Duration get _slideGuard => _scaledByTurnSpeed(_baseSlideGuard);

  // Hard upper bound for _navBusy. Whatever happens inside a transition, the
  // lock is released by a timer after this long. It covers the slide guard
  // plus the short wait for a fresh curl snapshot (_refreshCurlSnapshotForTurn).
  Duration get _navLockMax => _slideGuard + _navLockSlack;
  int _navToken = 0;
  Timer? _navWatchdog;

  // True once every page is measured and the spread layout is built.
  bool _layoutReady = false;
  int _lastSyncedPage = -1;
  bool _lastSyncedDouble = false;
  // Spread the detection focus was last reported for, and whether the reader's
  // last move between spreads went backwards. Only used to decide which spread
  // counts as "upcoming" (see _upcomingVirtualIndex).
  int _lastSyncedVirtual = -1;
  bool _travelBackward = false;

  // Layouts for single and double spread modes
  final List<List<int>> _singleLayout = [];
  List<List<int?>> _doubleLayout = [];

  // Reader state
  int _currentPage = 0; // physical page index
  int _currentPanelIndex = 0;
  bool _isEngineReady = false;

  // Reading-progress persistence (see "Reading progress" section below)
  ReadingProgressTracker? _progress;
  Future<ReadingProgress?>? _savedProgressFuture;
  bool _progressTrackingEnabled = false;

  // Reading-stats session tracking
  static const Duration _kStatsSessionDelay = Duration(seconds: 5);
  bool _statsSessionActive = false;
  bool _statsSessionCommitted = false;
  bool _lastStatsDouble = false;
  Timer? _statsStartTimer;
  Timer? _readingBreakTimer;
  List<int> _openingStatsPages = const <int>[];
  List<int> _lastStatsPages = const <int>[];

  // True while a programmatic page transition (or layout switch) is running.
  // Taps are ignored and onPageChanged is suppressed during this time.
  bool _navBusy = false;
  Timer? _prefetchTimer;

  // Display configuration toggles
  PanelOutlineOverlayMode _panelOutlineMode = PanelOutlineOverlayMode.off;
  bool _showPanelOverlays = true;
  bool _showUI = true;
  bool _isDoublePageView = false;

  // Manga / right-to-left reading order. Initialised from ReaderBarController
  // in initState (so it is known before the first layout build) and written
  // back on every toggle.
  bool _isMangaMode = false;
  // Direction the CURRENT _doubleLayout was built for. _getEffectiveLayout reads
  // this (not _isMangaMode) so a layout and its compaction can never disagree.
  bool _doubleLayoutIsManga = false;
  final Map<int, _RtlPanelOrder> _rtlPanelOrder = <int, _RtlPanelOrder>{};
  // Oversized-panel split steps per page (see _splitPanels).
  final Map<int, _SplitPanels> _splitMemo = <int, _SplitPanels>{};

  // Reader controls that stay the same across comics and app restarts. Same
  // scheme as the manga preference: loaded in _bootstrap (before the first
  // build) and saved on every change. A missing or unrecognised value falls
  // back to the default.

  // Panel outline style: false = default irregular polygons, true = regular
  // (orthogonal / rectangular) outlines. Global across comics and restarts;
  // loaded in _bootstrap before panel detection starts.
  bool _regularPanelShapes = false;

  // Sharpen / HD panel enhancement: false = off, true = CAS GPU fragment
  // shader + FilterQuality.high. Global across comics and restarts; loaded in
  // _bootstrap before the first frame.
  bool _sharpenPanels = false;
  ui.FragmentShader? _sharpenShader;

  // Reading transition: the custom page curl or a plain horizontal slide.
  PageTransitionMode _transitionMode = PageTransitionMode.curl;
  bool get _useCurl => _transitionMode == PageTransitionMode.curl;

  // Bottom control hub: the tools pinned to the bar (at most 9; "More" is
  // always added after them). Global across comics and restarts; loaded in
  // _bootstrap before the first frame and saved on every change.
  List<ReaderBarControlId> _pinnedControls = List<ReaderBarControlId>.of(
    kDefaultPinnedReaderControls,
  );

  // While the customizer dialog is open, every rebuild of this screen pokes
  // [_barCustomizerRefresh] (after the frame) so the dialog's icons, labels and
  // active states keep mirroring the live reader state.
  bool _barCustomizerOpen = false;
  final ValueNotifier<int> _barCustomizerRefresh = ValueNotifier<int>(0);

  // Previous / next comic of the shelf section (see _switchSectionComic).
  // Set once a switch has started: this State is about to be replaced.
  bool _comicSwitchStarted = false;
  // The previous comic was read in double-page view: switch this one to it
  // as soon as its spread layout exists (once).
  bool _wantsCarriedSpreadView = false;

  // Curl indices are layout-relative. Disable the curl layer while switching
  // between single-page and spread layouts, then re-enable it after the
  // PageController has been moved to the matching index in the new layout.
  bool _suspendCurlForLayoutSwitch = false;

  // --- curl <-> zoom coordination -------------------------------------------
  //
  // The curl peels a raster snapshot of the settled page. While a turn is in
  // flight nothing may change what that page looks like or where it sits:
  //  * the shared TransformationController is only reset, animated or handed
  //    to another page while the pager is settled (requests are deferred),
  //  * the curl geometry reads a frozen copy of "which spread is zoomed" that
  //    is only refreshed while settled, so the paper rect cannot flip mid-turn,
  //  * every async continuation of a layout switch carries an epoch and is
  //    dropped when a newer switch has started.
  final ComicCurlSnapshotController _curlSnapshot =
      ComicCurlSnapshotController();
  final ValueNotifier<int> _curlSnapshotTick = ValueNotifier<int>(0);
  int _curlSignature = 0;
  bool _curlSnapshotDirty = false;
  int _layoutEpoch = 0;
  bool _pagerListenerAttached = false;
  // Swipe mode only: the curl layer reports turn starts itself, the plain
  // PageView does not, so the page-turn sound follows the pager position.
  int? _lastSettledVirtual;
  bool _swipeTurnSoundFired = false;
  // Virtual index whose live content is zoomed, as the curl layer sees it.
  int? _curlZoomedVirtual;
  // Virtual index that owns the shared TransformationController.
  int? _zoomOwnerVirtual;
  bool _zoomResetPending = false;
  _DeferredZoom? _deferredZoom;
  Offset? _pointerDownAt;
  static const double _zoomFastForwardSlop = 9.0;

  // --- Instant edge taps --------------------------------------------------------
  // GestureDetector reports onTapUp only after its double-tap recogniser has
  // given up (kDoubleTapTimeout, 300 ms). With onDoubleTapDown registered,
  // EVERY tap - including the rapid left/right taps that step through panels -
  // therefore arrives 300 ms late. Edge-zone taps are recognised here instead,
  // on finger-up, straight from the pointer stream: zero added latency. The
  // centre zone keeps GestureDetector's tap / double-tap arbitration, so
  // double-tap-to-zoom (and the single tap that toggles the UI) work as before.
  // Trade-off: a quick double tap in a zone whose action is Back / Forward now
  // steps twice instead of zooming. Set to false to restore the original behaviour everywhere.
  static const bool _kInstantEdgeTaps = true;

  // Instant 0 ms edge taps apply only while actively zoomed into a panel.
// In full-page view, edge zones yield to GestureDetector so double-tapping
// any panel near the left/right edges jumps directly into it.
  bool get _useInstantEdgeTaps =>
      _kInstantEdgeTaps &&
          _fullPagePosition == FullPagePosition.none &&
          !_transformationController.value.isIdentity();
  // The platform touch slop (8 dp on Android): beyond it the PageView's drag
  // recogniser has taken the gesture, so it must not also count as a tap.
  static const double _kTapMoveSlop = 8.0;
  // GestureDetector has no upper bound either; this only filters out a finger
  // that was parked on the screen and forgotten.
  static const Duration _kTapMaxDuration = Duration(seconds: 2);
  final Set<int> _downPointers = <int>{};
  int? _tapPointer;
  Offset? _tapDownLocal;
  Duration? _tapDownTime;
  bool _edgeTapHandled = false;

  // --- Touch-and-hold magnifier loupe -------------------------------------------
  // Deliberately NOT a GestureDetector(onLongPress): a long-press recogniser
  // joins the gesture arena and would delay / steal the page-curl drag and the
  // taps. The hold is tracked from the raw pointer stream (the same Listener as
  // the instant edge taps) and only ever observes: moving past _kTapMoveSlop or
  // a second finger cancels the timer before the loupe appears, so the pager
  // and the InteractiveViewer see those gestures with zero added latency.
  static const Duration _kMagnifierHoldDelay = Duration(milliseconds: 340);
  static const double _kMagnifierDiameter = 250.0;
  // Gap between the finger and the loupe's nearest edge, so the thumb never
  // covers the zoomed view.
  static const double _kMagnifierFingerGap = 48.0;
  // Minimum distance kept between the loupe and the top of the viewport before
  // it flips below the finger.
  static const double _kMagnifierEdgeMargin = 8.0;
  Timer? _magnifierTimer;
  int? _magnifierPointer;
  Offset? _magnifierAnchorLocal;
  bool _magnifierActive = false;
  // The loupe follows the finger through this notifier, so a pointer move
  // rebuilds only the loupe, not the reader (and its page widgets).
  final ValueNotifier<Offset> _magnifierFocalLocal = ValueNotifier<Offset>(
    Offset.zero,
  );
  // GestureDetector.onTapUp arrives after the pointer-up (and up to 300 ms
  // later, after double-tap arbitration): releasing a magnifier hold must not
  // count as a tap. Cleared by the next first-finger touch-down.
  bool _suppressTapAfterMagnifier = false;

  // --- Edge-swipe brightness ----------------------------------------------------
  static const double _kBrightnessEdgeBand = 36.0;
  static const double _kBrightnessCaptureSlop = 12.0;
  // A drag over this fraction of the viewport height sweeps the full range.
  static const double _kBrightnessDragRange = 0.65;
  static const Duration _kBrightnessHudHold = Duration(milliseconds: 600);
  final ValueNotifier<double> _brightnessLevel = ValueNotifier<double>(0.5);
  final ValueNotifier<bool> _brightnessHudVisible = ValueNotifier<bool>(false);
  Timer? _brightnessHudTimer;
  double? _brightnessBase; // window brightness when the drag was captured
  double _brightnessDragDy = 0;
  double _brightnessViewportHeight = 1;
  double _lastSentBrightness = -2;
  int _brightnessSession = 0;
  bool _brightnessDragActive = false;
  // Brightness this reader has set (null: never touched, nothing to restore).
  double? _brightnessOverride;
  // True while a comic switch carries the override over to the next reader.
  bool _handingBrightnessOver = false;

  // Refreshes the curl snapshot once a zoom has settled (see _noteZoomSettled).
  Timer? _zoomSnapshotTimer;

  // The slider has its own notifier so pointer-move updates rebuild only the
  // footer, not the comic pages or their image/panel widgets.
  final ValueNotifier<double> _footerPageValue = ValueNotifier<double>(1.0);
  bool _isFooterScrubbing = false;

  FullPageStepMode _fullPageStepMode = FullPageStepMode.none;
  FullPagePosition _fullPagePosition = FullPagePosition.none;

  bool _isScreenLocked = false;
  Size? _lastViewportSize;

  bool get _wantsBefore =>
      _fullPageStepMode == FullPageStepMode.beforeFirst ||
      _fullPageStepMode == FullPageStepMode.both;
  bool get _wantsAfter =>
      _fullPageStepMode == FullPageStepMode.afterLast ||
      _fullPageStepMode == FullPageStepMode.both;

  // --- ADD THIS DIALOG METHOD ---
  void _showDimmingDialog() {
    showDialog(
      context: context,
      builder: (context) {
        double tempDimming = _dimmingLevel;
        return StatefulBuilder(
          builder: (context, setStateDialog) {
            return AlertDialog(
              title: const Text('Adjust Dimming Level'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('${(tempDimming * 100).toStringAsFixed(0)}%'),
                  Slider(
                    value: tempDimming,
                    min: 0.0,
                    max: 1.0,
                    divisions: 20,
                    label: '${(tempDimming * 100).toStringAsFixed(0)}%',
                    onChanged: (val) {
                      setStateDialog(() {
                        tempDimming = val;
                      });
                    },
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Cancel'),
                ),
                ElevatedButton(
                  onPressed: () {
                    setState(() {
                      _dimmingLevel = tempDimming;
                    });
                    unawaited(
                      widget.readerBarController.setDimLevel(tempDimming),
                    );
                    Navigator.pop(context);
                  },
                  child: const Text('Save'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  void _showBrightnessDialog() {
    final double? previousOverride = _brightnessOverride;
    final double previousLevel = _brightnessLevel.value;
    double tempBrightness =
    (previousOverride ?? previousLevel).clamp(0.01, 1.0).toDouble();
    bool userAdjusted = false;
    bool queriedPlatform = false;

    showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) {
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter setStateDialog) {
            if (!queriedPlatform && previousOverride == null) {
              queriedPlatform = true;
              unawaited(() async {
                try {
                  final double? current =
                  await _kReaderChannel.invokeMethod<double>(
                    'getScreenBrightness',
                  );
                  if (current != null &&
                      current.isFinite &&
                      !userAdjusted &&
                      dialogContext.mounted) {
                    final double clamped = current.clamp(0.01, 1.0).toDouble();
                    setStateDialog(() => tempBrightness = clamped);
                    _brightnessLevel.value = clamped;
                  }
                } catch (e) {
                  debugPrint('getScreenBrightness failed: $e');
                }
              }());
            }

            return AlertDialog(
              title: const Text('Screen Brightness'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _brightnessOverride == null && !userAdjusted
                        ? 'Auto (${(tempBrightness * 100).round()}%)'
                        : '${(tempBrightness * 100).round()}%',
                  ),
                  Slider(
                    value: tempBrightness,
                    min: 0.01,
                    max: 1.0,
                    divisions: 99,
                    label: '${(tempBrightness * 100).round()}%',
                    onChanged: (double val) {
                      userAdjusted = true;
                      setStateDialog(() => tempBrightness = val);
                      _brightnessSession++;
                      _brightnessOverride = val;
                      _brightnessLevel.value = val;
                      _lastSentBrightness = val;
                      unawaited(_setWindowBrightness(val));
                    },
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    _brightnessSession++;
                    setState(() {
                      _brightnessOverride = null;
                      _lastSentBrightness = -2;
                    });
                    unawaited(_setWindowBrightness(-1.0));
                    Navigator.of(dialogContext).pop();
                  },
                  child: const Text('Auto'),
                ),
                TextButton(
                  onPressed: () {
                    _brightnessSession++;
                    setState(() {
                      _brightnessOverride = previousOverride;
                      _brightnessLevel.value = previousLevel;
                      _lastSentBrightness = previousOverride ?? -2;
                    });
                    unawaited(_setWindowBrightness(previousOverride ?? -1.0));
                    Navigator.of(dialogContext).pop();
                  },
                  child: const Text('Cancel'),
                ),
                ElevatedButton(
                  onPressed: () {
                    if (userAdjusted || _brightnessOverride != null) {
                      _brightnessSession++;
                      setState(() {
                        _brightnessOverride = tempBrightness;
                        _brightnessLevel.value = tempBrightness;
                        _lastSentBrightness = tempBrightness;
                      });
                      unawaited(_setWindowBrightness(tempBrightness));
                    }
                    Navigator.of(dialogContext).pop();
                  },
                  child: const Text('Save'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  String _formatSpeed(double speed) => '${speed}x';

  void _showTurnSpeedDialog() {
    showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          title: const Text('Page-Turn Speed'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final double option in _pageTurnSpeedOptions)
                    ChoiceChip(
                      label: Text(_formatSpeed(option)),
                      selected: option == _pageTurnSpeed,
                      onSelected: (_) {
                        setState(() => _pageTurnSpeed = option);
                        unawaited(
                          widget.readerBarController.setTurnSpeed(option),
                        );
                        Navigator.of(dialogContext).pop();
                      },
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                '1.0x is a relaxed, book-like turn. Higher is faster, lower '
                'is slower. Applies to tap-zone and slider page turns.',
                style: Theme.of(dialogContext).textTheme.bodySmall,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Close'),
            ),
          ],
        );
      },
    );
  }
  bool _lastBgMusicEnabled = false;

  void _onBgMusicChanged() {
    if (!mounted) return;
    final bool now = widget.backgroundMusic.enabled;
    if (now != _lastBgMusicEnabled) {
      _lastBgMusicEnabled = now;
      setState(() {});
    }
  }
  @override
  void initState() {
    super.initState();
    // Session preferences from the previous comic of the section. Applied
    // before anything is built, so the first frame already matches; double
    // page view needs the spread layout and follows in _applyCarriedSpreadView.
    // Persistent reading defaults come straight from ReaderBarController
    // (loaded before runApp, so no async work is needed here). Screen lock and
    // brightness are session-local: they start unlocked / on system brightness
    // and only the carry-over below can set them.
    final ReaderBarController bar = widget.readerBarController;
    _pinnedControls = List<ReaderBarControlId>.of(bar.pinnedControls);
    _isMangaMode = bar.mangaMode;
    _doubleLayoutIsManga = bar.mangaMode;
    _fullPageStepMode = bar.fullPageStep;
    _pageTurnSpeed = bar.turnSpeed;
    _regularPanelShapes = bar.panelShapesRegular;
    _sharpenPanels = bar.sharpenHd;
    _transitionMode = bar.transitionMode;
    _showPanelOverlays = bar.panelDim;
    _panelOutlineMode = bar.panelOutlines;
    _dimmingLevel = bar.dimLevel;
    _wantsCarriedSpreadView = bar.spreadViewDouble;

    final _ReaderCarryOver? carry = widget.carryOver;
    if (carry != null) {
      _transitionMode = carry.transitionMode;
      _panelOutlineMode = carry.panelOutlineMode;
      _showPanelOverlays = carry.showPanelOverlays;
      _dimmingLevel = carry.dimmingLevel;
      _isScreenLocked = carry.screenLocked;
      _wantsCarriedSpreadView = carry.doublePage;
      _brightnessOverride = carry.brightness;
      if (carry.brightness != null) {
        _brightnessLevel.value = carry.brightness!;
      }
    }
    // (_pageController is created lazily, see its declaration)
    WidgetsBinding.instance.addObserver(this);
    _lastBgMusicEnabled = widget.backgroundMusic.enabled;
    widget.backgroundMusic.addListener(_onBgMusicChanged);
    unawaited(_loadPageSoundSettings());
    final AppLifecycleState? lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null) _syncMusicWithLifecycle(lifecycle);
    final comic = widget.comic;
    if (comic != null) {
      widget.sessionLog?.comicIds.add(comic.id);
      // Short debounce: the position reaches storage shortly after every
      // navigation change instead of only after 1.5 s of stillness.
      _progress = ReadingProgressTracker(
        comic: comic,
        debounce: const Duration(milliseconds: 500),
      );
      _savedProgressFuture = ReadingProgressService.load(comic.id);
      unawaited(ReadingProgressService.markOpened(comic));
    }
    _transformationController = TransformationController()
      ..addListener(_onZoomChanged);
    _pageLayout.addListener(_onPageLayoutChanged);
    _animationController =
        AnimationController(
            vsync: this,
            duration: const Duration(milliseconds: 500),
          )
          ..addListener(() {
            if (_zoomAnimation != null) {
              _transformationController.value = _zoomAnimation!.value;
            }
          })
          ..addStatusListener((AnimationStatus status) {
            if (status == AnimationStatus.completed) {
              _noteZoomSettled();
              // The zoom landed (also reached when a running zoom is
              // fast-forwarded to 1.0): put the CAS HD shader back onto the
              // settled panel right away.
              if (_sharpenPanels && mounted) _rebuildForSharpen();
            } else {
              // forward / dismissed: drop the shader as soon as motion starts.
              _syncSharpenWithMotion();
            }
          });
    _zoomCurve = CurvedAnimation(
      parent: _animationController,
      curve: Curves.easeInOutCubic,
    );

    for (int i = 0; i < _pageCount; i++) {
      _singleLayout.add([i]);
    }

    final Duration? maxTime = widget.shelfDecorController?.maxReadingTime;
    if (maxTime != null) {
      _readingBreakTimer = Timer(maxTime, () {
        if (!mounted) return;
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(
              content: Text('Time for a quick reading break!'),
              behavior: SnackBarBehavior.floating,
            ),
          );
      });
    }

    // Nothing heavy runs before the first frame: the spinner is drawn first,
    // then only the opening page is read, and everything else follows lazily
    // (see _bootstrap).
    WidgetsBinding.instance.addPostFrameCallback((_) => _bootstrap());
  }

  // Runs while the route is being removed, before the State is detached: the
  // write is started here (non-blocking) so it is already under way - usually
  // finished - by the time the previous screen shows "Continue reading".
  @override
  void deactivate() {
    final Future<void> flushing = _flushProgress();
    widget.sessionLog?.track(flushing);
    unawaited(flushing);
    final Future<void> statsFlushing = _flushReadingStats();
    widget.sessionLog?.track(statsFlushing);
    unawaited(statsFlushing);
    super.deactivate();
  }

  @override
  void dispose() {
    widget.backgroundMusic.removeListener(_onBgMusicChanged);
    WidgetsBinding.instance.removeObserver(this);
    final ReadingProgressTracker? tracker = _progress;
    _progress = null;
    _progressTrackingEnabled = false;
    if (tracker != null) {
      // Flush is allowed after close; it needs nothing from this State.
      final Future<void> closing = tracker.dispose().catchError((
          Object e,
          StackTrace st,
          ) {
        debugPrint('Final progress write failed: $e\n$st');
      });
      widget.sessionLog?.track(closing);
      unawaited(closing);
    }
    final Future<void> statsClosing = _endReadingStats();
    widget.sessionLog?.track(statsClosing);
    unawaited(statsClosing);
    _prefetchTimer?.cancel();
    _readingBreakTimer?.cancel();
    _navWatchdog?.cancel();
    _zoomSnapshotTimer?.cancel();
    _magnifierTimer?.cancel();
    _magnifierFocalLocal.dispose();
    // Any lookahead still waiting for a quiet pager becomes a no-op.
    _cancelPredictiveLookahead();
    PanelDetectionService.instance.cancelAll();
    _pageBytes.clear();
    _pageProviders.clear();
    _deferredZoom = null;
    _detachPagerListener();
    _pageLayout.removeListener(_onPageLayoutChanged);
    _zoomCurve.dispose();
    _animationController.dispose();
    _transformationController.removeListener(_onZoomChanged);
    _transformationController.dispose();
    _pageController.dispose();
    _footerPageValue.dispose();
    _curlSnapshotTick.dispose();
    _barCustomizerRefresh.dispose();
    _sharpenShader?.dispose();
    // Leaving the reader gives the screen back to the system brightness (a
    // comic switch hands the adjusted value to the next reader instead).
    _brightnessSession++;
    _brightnessHudTimer?.cancel();
    if (_brightnessOverride != null && !_handingBrightnessOver) {
      unawaited(_setWindowBrightness(-1.0));
    }
    _brightnessLevel.dispose();
    _brightnessHudVisible.dispose();
    super.dispose();
  }

  Future<void> _loadPageSoundSettings() async {
    try {
      await _pageTurnSound.initialize();
      if (!mounted) return;
      // Swipe turns are silent. `muted` is runtime-only, so the saved on/off
      // choice (shown in Settings) is untouched.
      _pageTurnSound.muted = !_useCurl;
      setState(() {
        _pageSoundEnabled = _useCurl && _pageTurnSound.enabled;
        _pageSoundVolume = _pageTurnSound.volume;
        _customPageSoundName = _pageTurnSound.customSoundName;
      });
    } catch (error, stackTrace) {
      // Audio is optional; never let a sound backend failure interrupt reading.
      debugPrint('Page-sound initialization failed: $error\n$stackTrace');
    }
  }

  void _showBackgroundMusicDialog() {
    final BackgroundMusicController music = widget.backgroundMusic;
    unawaited(
      music.initialize(autoPlay: false).then((_) {
        for (final BgMusicTrack track in music.customTracks) {
          if (track.durationMs == 0) {
            unawaited(music.loadTrackDuration(track.id));
          }
        }
      }),
    );
    String? error;
    bool importing = false;
    double? dragVolume;
    final Map<String, double> dragPositions = <String, double>{};
    showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) {
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter updateDialog) {
            void showError(String? message) {
              if (context.mounted) updateDialog(() => error = message);
            }

            String formatTime(int ms) {
              final int totalSeconds = (ms / 1000).floor();
              final int minutes = totalSeconds ~/ 60;
              final int seconds = totalSeconds % 60;
              return '$minutes:${seconds.toString().padLeft(2, '0')}';
            }

            Future<void> promptAddFlag(
                BgMusicTrack track,
                int positionMs,
                ) async {
              final String? flagName = await showDialog<String>(
                context: context,
                builder: (BuildContext ctx) => _AddBgMusicFlagDialog(
                  timeLabel: formatTime(positionMs),
                ),
              );
              if (flagName != null && flagName.isNotEmpty) {
                await music.addFlag(track.id, flagName, positionMs);
              }
            }

            Widget trackTile(BgMusicTrack track) {
              final bool selected = music.selectedTrackId == track.id;
              final bool isLoaded = music.loadedTrackId == track.id;

              final int maxMs = track.durationMs > 0 ? track.durationMs : 1;

              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                    selected: selected,
                    selectedTileColor: Theme.of(context)
                        .colorScheme
                        .primary
                        .withValues(alpha: 0.12),
                    leading: Icon(
                      selected ? Icons.radio_button_checked : Icons.music_note,
                    ),
                    title: Text(
                      track.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: track.isCustom
                        ? IconButton(
                      icon: const Icon(Icons.delete_outline),
                      tooltip: 'Delete',
                      onPressed: () async {
                        showError(null);
                        dragPositions.remove(track.id);
                        await music.deleteCustomTrack(track.id);
                      },
                    )
                        : null,
                    onTap: () async {
                      showError(null);
                      dragPositions.remove(track.id);
                      showError(await music.selectTrack(track.id));
                    },
                  ),
                  if (track.isCustom)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 8, 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          ValueListenableBuilder<int>(
                            valueListenable: music.positionMs,
                            builder: (
                                BuildContext context,
                                int liveMs,
                                Widget? _,
                                ) {
                              final double currentMs = dragPositions[track.id] ??
                                  (isLoaded ? liveMs.toDouble() : track.startMs.toDouble());
                              final int displayMs = currentMs < 0 ? 0 : currentMs.round();
                              final double sliderValue = currentMs.clamp(0, maxMs).toDouble();
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Text(
                                        '${isLoaded ? 'Time' : 'Start'}: '
                                            '${formatTime(displayMs)}'
                                            '${track.durationMs > 0 ? ' / ${formatTime(track.durationMs)}' : ''}',
                                        style: Theme.of(context).textTheme.bodySmall,
                                      ),
                                      const Spacer(),
                                      TextButton.icon(
                                        onPressed: () => unawaited(promptAddFlag(track, displayMs)),
                                        icon: const Icon(Icons.flag_outlined, size: 16),
                                        label: const Text('Add flag'),
                                      ),
                                    ],
                                  ),
                                  Slider(
                                    value: sliderValue,
                                    min: 0,
                                    max: maxMs.toDouble(),
                                    onChanged: track.durationMs > 0
                                        ? (double val) {
                                      updateDialog(() {
                                        dragPositions[track.id] = val;
                                      });
                                    }
                                        : null,
                                    onChangeEnd: track.durationMs > 0
                                        ? (double val) {
                                      updateDialog(() {
                                        dragPositions.remove(track.id);
                                      });
                                      unawaited(
                                        music.setTrackStart(
                                          track.id,
                                          val.round(),
                                        ),
                                      );
                                    }
                                        : null,
                                  ),
                                ],
                              );
                            },
                          ),
                          if (track.flags.isNotEmpty)
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              children: [
                                for (final BgMusicFlag flag in track.flags)
                                  InputChip(
                                    avatar: const Icon(Icons.flag, size: 14),
                                    label: Text(
                                      '${flag.name} (${formatTime(flag.positionMs)})',
                                    ),
                                    onPressed: () {
                                      dragPositions.remove(track.id);
                                      unawaited(
                                        music.jumpToFlag(track.id, flag),
                                      );
                                    },
                                    onDeleted: () => unawaited(
                                      music.deleteFlag(track.id, flag.id),
                                    ),
                                  ),
                              ],
                            ),
                        ],
                      ),
                    ),
                ],
              );
            }

            return AlertDialog(
              title: const Text('Background Music'),
              content: SizedBox(
                width: double.maxFinite,
                child: ListenableBuilder(
                  listenable: music,
                  builder: (BuildContext context, Widget? _) {
                    final TextTheme textTheme = Theme.of(context).textTheme;
                    return SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('Play background music'),
                            value: music.enabled,
                            onChanged: (bool value) async {
                              showError(null);
                              showError(await music.setEnabled(value));
                            },
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              const Text('Volume'),
                              const Spacer(),
                              Text(
                                '${((dragVolume ?? music.volume) * 100).round()}%',
                              ),
                            ],
                          ),
                          Slider(
                            value: dragVolume ?? music.volume,
                            divisions: 20,
                            onChanged: (double value) {
                              updateDialog(() => dragVolume = value);
                              unawaited(
                                music.setVolume(
                                  value,
                                  persist: false,
                                  notify: false,
                                ),
                              );
                            },
                            onChangeEnd: (double value) {
                              updateDialog(() => dragVolume = null);
                              unawaited(music.setVolume(value));
                            },
                          ),
                          if (error != null)
                            Text(
                              error!,
                              style: textTheme.bodySmall?.copyWith(
                                color: Theme.of(context).colorScheme.error,
                              ),
                            ),
                          const SizedBox(height: 8),
                          Text('Built-in', style: textTheme.titleSmall),
                          for (final BgMusicTrack track in kBuiltInBgTracks)
                            trackTile(track),
                          const SizedBox(height: 8),
                          Text('Custom Music', style: textTheme.titleSmall),
                          for (final BgMusicTrack track in music.customTracks)
                            trackTile(track),
                          if (music.customTracks.isEmpty)
                            Text(
                              'No imported music yet.',
                              style: textTheme.bodySmall,
                            ),
                          const SizedBox(height: 4),
                          Text(
                            'Supported formats: WAV, MP3 and M4A (up to 200 MB).',
                            style: textTheme.bodySmall,
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
              actions: [
                TextButton(
                  onPressed: importing
                      ? null
                      : () async {
                          updateDialog(() {
                            importing = true;
                            error = null;
                          });
                          try {
                            await music.importCustomTrack();
                          } on BgMusicException catch (e) {
                            showError(e.message);
                          } catch (e, st) {
                            debugPrint('Music import failed: $e\n$st');
                            showError('Could not import that file.');
                          } finally {
                            if (context.mounted) {
                              updateDialog(() => importing = false);
                            }
                          }
                        },
                  child: const Text('Import music'),
                ),
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('Done'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  void _showPageSoundDialog() {
    bool dialogEnabled = _pageTurnSound.enabled;
    showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) {
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter updateDialog) {
            return AlertDialog(
              title: const Text('Page Sound'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Play sound on page turns'),
                      subtitle: !_useCurl
                          ? const Text('Muted while Horizontal Swipe is active')
                          : null,
                      value: dialogEnabled,
                      onChanged: (bool value) {
                        updateDialog(() => dialogEnabled = value);
                        setState(() => _pageSoundEnabled = _useCurl && value);
                        unawaited(
                          widget.readerBarController.setPageSoundEnabled(value),
                        );
                      },
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        const Text('Volume'),
                        const Spacer(),
                        Text('${(_pageSoundVolume * 100).round()}%'),
                      ],
                    ),
                    Slider(
                      value: _pageSoundVolume.clamp(0.0, 1.0).toDouble(),
                      min: 0.0,
                      max: 1.0,
                      divisions: 20,
                      onChanged: (double value) {
                        updateDialog(() => _pageSoundVolume = value);
                      },
                      onChangeEnd: (double value) {
                        if (!mounted) return;
                        setState(() => _pageSoundVolume = value);
                        unawaited(
                          widget.readerBarController.setPageSoundVolume(value),
                        );
                      },
                    ),
                    const SizedBox(height: 8),
                    Text(
                      _customPageSoundName == null
                          ? 'Sound: Built-in paper rustle'
                          : 'Sound: $_customPageSoundName',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Supported custom formats: WAV, MP3 and M4A (up to 8 MB).',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () async {
                    try {
                      final String? name = await widget.readerBarController
                          .importCustomSound();
                      if (name == null || !mounted) return;
                      setState(() => _customPageSoundName = name);
                      if (dialogContext.mounted) {
                        updateDialog(() => _customPageSoundName = name);
                      }
                    } catch (error, stackTrace) {
                      debugPrint('Custom page-sound import failed: $error\n$stackTrace');
                      if (!mounted) return;
                      ScaffoldMessenger.of(this.context).showSnackBar(
                        SnackBar(content: Text('Could not import page sound: $error')),
                      );
                    }
                  },
                  child: const Text('Import custom'),
                ),
                if (_customPageSoundName != null)
                  TextButton(
                    onPressed: () async {
                      try {
                        await widget.readerBarController.useBundledSound();
                        if (!mounted) return;
                        setState(() => _customPageSoundName = null);
                        if (dialogContext.mounted) {
                          updateDialog(() => _customPageSoundName = null);
                        }
                      } catch (error, stackTrace) {
                        debugPrint('Could not restore bundled page sound: $error\n$stackTrace');
                        if (!mounted) return;
                        ScaffoldMessenger.of(this.context).showSnackBar(
                          SnackBar(content: Text('Could not restore default sound: $error')),
                        );
                      }
                    },
                    child: const Text('Use default'),
                  ),
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('Done'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  // Called by ComicCurlPageView at the first non-zero pager movement. This is
  // intentionally independent of _navBusy: tap-driven _goToSpread animations
  // hold that lock but are still real animated page turns. Layout remaps disable
  // the curl widget and instant jumpToPage calls do not emit the callback.
  void _onCurlPageTurnStarted(int fromVirtualIndex, int toVirtualIndex) {
    if (!mounted ||
        !_isEngineReady ||
        !_pageSoundEnabled ||
        _suspendCurlForLayoutSwitch ||
        fromVirtualIndex == toVirtualIndex) {
      return;
    }
    final List<List<int>> layout = _getEffectiveLayout();
    if (fromVirtualIndex < 0 ||
        fromVirtualIndex >= layout.length ||
        toVirtualIndex < 0 ||
        toVirtualIndex >= layout.length) {
      return;
    }
    _pageTurnSound.play();
  }

  // ---------------------------------------------------------------------------
  // Lazy page window (bytes, sizes, codecs, detection focus)
  // ---------------------------------------------------------------------------
  //
  // Before the first frame only the page the reader opens on is read and
  // measured. Pages within one spread of it are then loaded and their image
  // codecs warmed; every other page's size comes from a cheap header sweep in a
  // background isolate; panel detection is limited to the same window.

  int get _pageCount => widget.source.pageCount;

  // Extra pages kept in memory beyond the wanted window (current spread and one
  // spread each side), so a page the PageView is still building never loses its bytes.
  static const int _extraResidentPages = 2;

  Future<void> _loadSharpenShader() async {
    try {
      final ui.FragmentProgram program = await ui.FragmentProgram.fromAsset(
        'shaders/panel_sharpen.frag',
      );
      if (!mounted) return;

      _sharpenShader = program.fragmentShader();
      if (_sharpenPanels) setState(() {});
    } catch (e, st) {
      debugPrint('Panel sharpen shader load failed: $e\n$st');
    }
  }

  void _toggleSharpenPanels() {
    final bool next = !_sharpenPanels;
    setState(() => _sharpenPanels = next);
    unawaited(widget.readerBarController.setSharpenHd(next));
  }

  // Flips Irregular <-> Regular outlines. The detection service forgets its
  // finished pages and drops queued work, this screen forgets every cached
  // panel, and the current spread is detected again right away (panels pop in
  // from the background worker; nothing here waits on the gesture path).
  Future<void> _togglePanelShapeMode() async {
    if (!mounted) return;
    // Lookaheads queued in the old shape mode must not land in the new one.
    _cancelPredictiveLookahead();
    final bool next = !_regularPanelShapes;
    // Saves the choice and tells PanelDetectionService (cancelAll + forget
    // finished pages) before the first await.
    unawaited(widget.readerBarController.setPanelShapesRegular(next));

    // cancelAll() inside also resets the service's focus; restored below.
    PanelDetectionService.instance.setRegularShapes(next);
    _panelJobs.clear();
    setState(() {
      _regularPanelShapes = next;
      _detectedPanelsCache.clear();
      _detectedBubblesCache.clear();
      _rtlPanelOrder.clear();
      _splitMemo.clear();
      // The cover is always one full-page panel (see _detectPanels).
      if (_pageCount > 0) {
        _detectedPanelsCache[0] = const <ComicPanel>[
          ComicPanel(x: 0.0, y: 0.0, width: 1.0, height: 1.0),
        ];
        _detectedBubblesCache[0] = const <ComicBubble>[];
      }
    });
    if (!_isEngineReady) return;

    // The curl texture shows the old outlines / dimming cut-outs.
    _curlSnapshotDirty = true;
    if (_transformationController.value.isIdentity()) {
      _curlSnapshotTick.value++;
    }

    final List<List<int>> layout = _getEffectiveLayout();
    if (layout.isEmpty) return;
    final int v = _findVirtualPageIndex(_currentPage)
        .clamp(0, layout.length - 1)
        .toInt();

    // Re-report the detection focus (the cancel above cleared it), then queue
    // the current spread and its neighbours.
    _lastSyncedPage = -1;
    _syncFocus();
    _schedulePrefetch(v);
    await _ensureSpreadPanels(layout[v]);

    if (!mounted || next != _regularPanelShapes) return;
    _curlSnapshotDirty = true;
    if (_transformationController.value.isIdentity()) {
      _curlSnapshotTick.value++;
    }
  }

  // Session-local on purpose: never saved, so a comic cannot open locked.
  void _toggleScreenLock() {
    setState(() => _isScreenLocked = !_isScreenLocked);
  }

  // --- Reader bar customization ------------------------------------------------

  // Called by the customizer on every checkbox: the bar updates at once.
  void _setPinnedControls(List<ReaderBarControlId> ids) {
    final List<ReaderBarControlId> next = sanitizePinnedReaderControls(ids);
    if (mounted) setState(() => _pinnedControls = next);
    unawaited(widget.readerBarController.setPinnedControls(next));
  }

  // All 14 tools in their current state. Used by the bar (pinned ones only)
  // and by the customizer dialog (all of them), so both always agree.
  List<ReaderBarControlItem> _buildReaderBarItems() {
    return <ReaderBarControlItem>[
      ReaderBarControlItem(
        id: ReaderBarControlId.spreadView,
        icon: _isDoublePageView ? Icons.menu_book : Icons.chrome_reader_mode,
        label: _isDoublePageView ? 'Double' : 'Single',
        tooltip: _layoutReady
            ? 'Toggle single / double page view'
            : 'Preparing spread layout',
        isActive: _isDoublePageView,
        // Spreads need every page's size, which is measured in the
        // background right after the first frame.
        enabled: _layoutReady,
        onTrigger: () => unawaited(_toggleSpreadView()),
      ),
      ReaderBarControlItem(
        id: ReaderBarControlId.panelDim,
        icon: _showPanelOverlays ? Icons.layers : Icons.layers_outlined,
        label: 'Panel dim',
        tooltip: 'Toggle panel dimming',
        isActive: _showPanelOverlays,
        enabled: true,
        onTrigger: () {
          final bool next = !_showPanelOverlays;
          setState(() => _showPanelOverlays = next);
          unawaited(widget.readerBarController.setPanelDim(next));
        },
      ),
      ReaderBarControlItem(
        id: ReaderBarControlId.transitionMode,
        icon: _useCurl ? Icons.auto_stories : Icons.swipe,
        label: _useCurl ? 'Curl' : 'Swipe',
        tooltip: _useCurl
            ? 'Page curl (tap for horizontal swipe)'
            : 'Horizontal swipe (tap for page curl)',
        isActive: false,
        enabled: true,
        onTrigger: () => unawaited(
          _setTransitionMode(
            _useCurl ? PageTransitionMode.swipe : PageTransitionMode.curl,
          ),
        ),
      ),
      ReaderBarControlItem(
        id: ReaderBarControlId.pageSound,
        icon: _pageSoundEnabled ? Icons.volume_up : Icons.volume_off,
        label: 'Sound',
        tooltip: 'Page sound',
        isActive: _pageSoundEnabled,
        enabled: true,
        onTrigger: _showPageSoundDialog,
      ),
      ReaderBarControlItem(
        id: ReaderBarControlId.dimLevel,
        icon: Icons.brightness_6,
        label: 'Dim: ${(_dimmingLevel * 100).round()}%',
        tooltip: 'Adjust dimming level',
        isActive: false,
        enabled: true,
        onTrigger: _showDimmingDialog,
      ),
      ReaderBarControlItem(
        id: ReaderBarControlId.fullPageStep,
        icon: switch (_fullPageStepMode) {
          FullPageStepMode.none => Icons.fullscreen_exit,
          FullPageStepMode.afterLast => Icons.vertical_align_bottom,
          FullPageStepMode.beforeFirst => Icons.vertical_align_top,
          FullPageStepMode.both => Icons.unfold_more,
        },
        label: switch (_fullPageStepMode) {
          FullPageStepMode.none => 'Full: Off',
          FullPageStepMode.afterLast => 'Full: After',
          FullPageStepMode.beforeFirst => 'Full: Before',
          FullPageStepMode.both => 'Full: Both',
        },
        tooltip: 'Full-page step: ${_fullPageStepMode.name}',
        isActive: _fullPageStepMode != FullPageStepMode.none,
        enabled: true,
        onTrigger: _cycleFullPageStepMode,
      ),
      ReaderBarControlItem(
        id: ReaderBarControlId.turnSpeed,
        icon: Icons.speed,
        label: 'Speed ${_formatSpeed(_pageTurnSpeed)}',
        tooltip: 'Page-turn speed',
        isActive: _pageTurnSpeed != 1.0,
        enabled: true,
        onTrigger: _showTurnSpeedDialog,
      ),
      ReaderBarControlItem(
        id: ReaderBarControlId.panelShapes,
        icon: _regularPanelShapes ? Icons.crop_square : Icons.pentagon_outlined,
        label: _regularPanelShapes ? 'Regular' : 'Irregular',
        tooltip: _regularPanelShapes
            ? 'Regular panel shapes (tap for irregular)'
            : 'Irregular panel shapes (tap for regular rectangles)',
        isActive: _regularPanelShapes,
        enabled: true,
        onTrigger: () => unawaited(_togglePanelShapeMode()),
      ),
      ReaderBarControlItem(
        id: ReaderBarControlId.sharpenHd,
        icon: _sharpenPanels ? Icons.hd : Icons.hd_outlined,
        label: 'HD',
        tooltip: _sharpenPanels
            ? 'Sharpen / HD enabled (tap to disable)'
            : 'Sharpen / HD panel enhancement',
        isActive: _sharpenPanels,
        enabled: true,
        onTrigger: _toggleSharpenPanels,
      ),
      ReaderBarControlItem(
        id: ReaderBarControlId.screenLock,
        icon: _isScreenLocked ? Icons.lock : Icons.lock_open,
        label: _isScreenLocked ? 'Locked' : 'Unlocked',
        tooltip: _isScreenLocked
            ? 'Screen locked (swiping disabled)'
            : 'Screen unlocked (swiping enabled)',
        isActive: _isScreenLocked,
        enabled: true,
        onTrigger: _toggleScreenLock,
      ),
      ReaderBarControlItem(
        id: ReaderBarControlId.panelOutlines,
        icon: switch (_panelOutlineMode) {
          PanelOutlineOverlayMode.off => Icons.border_clear,
          PanelOutlineOverlayMode.outlinesOnly => Icons.border_outer,
          PanelOutlineOverlayMode.bubblesOnly => Icons.chat_bubble_outline,
          PanelOutlineOverlayMode.both => Icons.dashboard_customize,
        },
        label: switch (_panelOutlineMode) {
          PanelOutlineOverlayMode.off => 'Outlines',
          PanelOutlineOverlayMode.outlinesOnly => 'Panels',
          PanelOutlineOverlayMode.bubblesOnly => 'Bubbles',
          PanelOutlineOverlayMode.both => 'Both',
        },
        tooltip: switch (_panelOutlineMode) {
          PanelOutlineOverlayMode.off => 'Overlay: Off (tap for panel outlines)',
          PanelOutlineOverlayMode.outlinesOnly => 'Overlay: Panels only (tap for bubbles)',
          PanelOutlineOverlayMode.bubblesOnly => 'Overlay: Bubbles only (tap for both)',
          PanelOutlineOverlayMode.both => 'Overlay: Panels & bubbles (tap to turn off)',
        },
        isActive: _panelOutlineMode != PanelOutlineOverlayMode.off,
        enabled: true,
        onTrigger: () {
          final PanelOutlineOverlayMode next = _panelOutlineMode.next;
          setState(() => _panelOutlineMode = next);
          unawaited(widget.readerBarController.setPanelOutlines(next));
        },
      ),
      ReaderBarControlItem(
        id: ReaderBarControlId.mangaMode,
        icon: _isMangaMode
            ? Icons.format_textdirection_r_to_l
            : Icons.format_textdirection_l_to_r,
        label: 'Manga',
        tooltip: _isMangaMode
            ? 'Manga order: right-to-left (tap for left-to-right)'
            : 'Left-to-right (tap for manga right-to-left)',
        isActive: _isMangaMode,
        enabled: true,
        onTrigger: () => unawaited(_toggleMangaMode()),
      ),
      ReaderBarControlItem(
        id: ReaderBarControlId.brightness,
        icon: _brightnessOverride != null
            ? Icons.brightness_high
            : Icons.brightness_auto,
        label: _brightnessOverride != null
            ? 'Bright: ${(_brightnessOverride! * 100).round()}%'
            : 'Bright: Auto',
        tooltip: _brightnessOverride != null
            ? 'Screen brightness: ${(_brightnessOverride! * 100).round()}%'
            : 'Screen brightness (Auto / edge swipe)',
        isActive: _brightnessOverride != null,
        enabled: true,
        onTrigger: _showBrightnessDialog,
      ),
      ReaderBarControlItem(
        id: ReaderBarControlId.backgroundMusic,
        icon: widget.backgroundMusic.enabled
            ? Icons.music_note
            : Icons.music_off,
        label: 'Music',
        tooltip: 'Background music',
        isActive: widget.backgroundMusic.enabled,
        enabled: true,
        onTrigger: _showBackgroundMusicDialog,
      ),
    ];
  }

  // Opened by the permanent "More" button on the bar.
  Future<void> _showReaderBarCustomizer() async {
    if (_barCustomizerOpen || !mounted) return;
    _barCustomizerOpen = true;
    try {
      await showDialog<void>(
        context: context,
        builder: (BuildContext dialogContext) => ReaderBarCustomizerDialog(
          itemsBuilder: _buildReaderBarItems,
          initialPinned: _pinnedControls,
          onPinnedChanged: _setPinnedControls,
          refresh: _barCustomizerRefresh,
        ),
      );
    } finally {
      _barCustomizerOpen = false;
    }
  }

  Future<void> _bootstrap() async {
    try {
      // Reading direction, lock, full-page step, speed, pinned tools, panel
      // shapes and HD all come from ReaderBarController (see initState), so
      // they are known before any layout is built. The detection service is
      // told the outline style again here; it is a no-op when unchanged.
      PanelDetectionService.instance.setRegularShapes(_regularPanelShapes);

      // GPU shader compilation for Sharpen / HD.
      unawaited(_loadSharpenShader());

      unawaited(NativeOpenCvService.initializeEngine().catchError((Object e, StackTrace st) {
        debugPrint('YOLO engine init failed: $e\n$st');
      }));

      if (_pageCount > 0) {
        _detectedPanelsCache[0] = const [ComicPanel(x: 0.0, y: 0.0, width: 1.0, height: 1.0)];
        _detectedBubblesCache[0] = const <ComicBubble>[];
      }

      final ReadingProgress? saved = await _savedProgressFuture;
      if (saved != null && _pageCount > 0) {
        _currentPage = saved.page.clamp(0, _pageCount - 1);
        _currentPanelIndex = saved.panelIndex < 0 ? 0 : saved.panelIndex;
        _initialVirtualPage = _findVirtualPageIndex(_currentPage);
      }

      // Warm path: every page's size (and so the double-page layout) comes from
      // the index cache - zero image-header I/O. A cold cache falls through to
      // _loadRemainingLayoutData below.
      final bool dimsFromCache = await _applyCachedDimensions();

      // Load the first page with safety fallback
      try {
        await _ensurePageLoaded(_currentPage).timeout(const Duration(seconds: 8));
      } catch (e) {
        debugPrint('Warning: First page load timed out or failed, showing blank fallback: $e');
      }

      if (!mounted) return;

      // _initialVirtualPage is final by now, so the lazily created controller
      // gets the restored page; hook the settle detection to it.
      _attachPagerListener();
      setState(() {
        _isEngineReady = true; // Guarantees the loading screen dismisses
        if (dimsFromCache) _layoutReady = true; // Spread mode usable at once
        // Open on the full-page view only at the start of a page. A saved
        // mid-page position keeps its panel (see _finishProgressRestore).
        if ((_wantsBefore || _autoFitOnArrival) && _currentPanelIndex == 0) {
          _fullPagePosition = FullPagePosition.beforeFirst;
        }
      });
      unawaited(widget.backgroundMusic.setAutoPlayAllowed(true));
      // The viewport is measured by the next frame; then apply the page fit.
      WidgetsBinding.instance.addPostFrameCallback((_) => _applyFullPageFit());

      // Start tracking as soon as the saved page is applied. It used to wait for
      // the saved page's panel detection, so leaving (or turning pages) before
      // that finished silently lost the new position.
      _progress?.seed(saved?.page ?? 0, saved?.panelIndex ?? 0);
      _progressTrackingEnabled = true;
      _reportProgress();
      _startReadingStats();

      if (!dimsFromCache) unawaited(_loadRemainingLayoutData());
      _schedulePrefetch(_initialVirtualPage);
      await _finishProgressRestore(saved);
      // Warm path: the spread layout came from the cache, so a double-page
      // view carried over from the previous comic can be applied right away.
      if (dimsFromCache) unawaited(_applyCarriedSpreadView());

    } catch (e, stackTrace) {
      debugPrint('FATAL: Error in reader bootstrap: $e\n$stackTrace');
      if (mounted && !_isEngineReady) {
        _attachPagerListener();
        setState(() => _isEngineReady = true); // Forces spinner to stop on fatal error
        unawaited(widget.backgroundMusic.setAutoPlayAllowed(true));
      }
    }
  }

  // Makes sure the bytes and the size of [page] are available. Concurrent
  // callers share one load.
  Future<void> _ensurePageLoaded(int page) {
    if (page < 0 || page >= _pageCount) return Future<void>.value();
    if (_pageBytes.containsKey(page) && _imageSizesCache.containsKey(page)) {
      return Future<void>.value();
    }
    final Future<void>? running = _pageLoads[page];
    if (running != null) return running;

    final Future<void> load = _loadPage(page)
        .whenComplete(() => _pageLoads.remove(page));
    _pageLoads[page] = load;
    return load;
  }

  // Called from build when a page's bytes are not resident yet (e.g. the right
  // half of a spread whose read is slower than the left half). Starts the load
  // after the frame; _loadPage calls setState the moment the bytes land, so the
  // picture appears by itself without any further user action.
  void _requestPageBytes(int page) {
    if (page < 0 || page >= _pageCount) return;
    if (_pageBytes.containsKey(page) || _pageLoads.containsKey(page)) return;
    if (!_pageLoadRequested.add(page)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pageLoadRequested.remove(page);
      if (!mounted) return;
      unawaited(_ensurePageLoaded(page));
    });
  }

  Future<void> _loadPage(int page) async {
    Uint8List? bytes = _pageBytes[page];
    if (bytes == null) {
      // One quick retry: a single slow or failed read must not leave the
      // page black for the rest of the session.
      for (int attempt = 0; attempt < 2 && bytes == null; attempt++) {
        try {
          // 5-second timeout safeguard so page reading never hangs indefinitely
          bytes = await widget.source
              .readPage(page)
              .timeout(
                const Duration(seconds: 5),
                onTimeout: () =>
                    throw TimeoutException('Page read timed out for page $page'),
              );
        } catch (e, st) {
          debugPrint('Error reading page $page (attempt ${attempt + 1}): $e\n$st');
          if (!mounted) return;
          if (attempt == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
        }
      }
      if (bytes == null) return; // exit cleanly without locking the UI
    }
    if (!mounted) return;
    _pageBytes[page] = bytes;

    // Show the picture as soon as its bytes exist; measuring can take longer.
    if (_isEngineReady) setState(() {});

    if (!_imageSizesCache.containsKey(page)) {
      final Size? size = await _measurePage(bytes);
      if (!mounted) return;
      if (size != null) {
        _imageSizesCache[page] = size;
        if (_isEngineReady) setState(() {});
      }
    }
    // A page may have been loaded by the UI after its earlier detection
    // attempt found no bytes. Make sure it gets another detection request.
    if (mounted &&
        _isPageInCurrentSpread(page) &&
        !_detectedPanelsCache.containsKey(page)) {
      unawaited(_ensurePanels(page));
    }

  }

  // Width/height without decoding pixels: header parse first, then Flutter's
  // ImageDescriptor (which also only reads the header). Null if neither works.
  Future<Size?> _measurePage(Uint8List bytes) async {
    final PageDimensions? quick = ImageHeaderSniffer.sniff(bytes);
    if (quick != null)
      return Size(quick.width.toDouble(), quick.height.toDouble());

    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      return Size(descriptor.width.toDouble(), descriptor.height.toDouble());
    } catch (e) {
      debugPrint('Could not measure page: $e');
      return null;
    } finally {
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  // --- Page bitmap budget ------------------------------------------------------
  // A comic scan is often far larger than the screen (a 3000 x 4500 JPEG is
  // 54 MB once decoded to RGBA) and the resident window keeps up to three
  // spreads decoded in the ImageCache at once. Decoding every page at full
  // resolution is the app's largest memory consumer and the usual cause of
  // out-of-memory kills on 3-4 GB phones. Pages are therefore decoded at no
  // more than [_kMaxDecodedPagePixels] pixels (~24 MB) and
  // [_kMaxDecodedPageSide] on the long side. Wide pages (the same
  // width > height * 1.15 test as _wideFlags()) get the larger
  // [_kMaxDecodedWidePagePixels] / [_kMaxDecodedWidePageSide] budget: a wide
  // spread replaces two single pages, so the resident memory stays equal to a
  // normal two-page spread while panel zoom is no longer fed a pre-downscaled
  // bitmap. Panel detection (it reads the
  // original bytes) and the panel rectangles (normalised coordinates) are
  // unaffected, zoom stays sharp up to roughly twice the full-screen scale for
  // typical scans, and a page at or under the budget is not resized at all.
  // Every site that touches a page's bitmap (build, precache, evict) must go
  // through [_pageImageProvider]: the ImageCache key depends on the target size.
  static const int _kMaxDecodedPagePixels = 6 * 1024 * 1024;
  static const int _kMaxDecodedPageSide = 4096;
  static const int _kMaxDecodedWidePagePixels = 12 * 1024 * 1024;
  static const int _kMaxDecodedWidePageSide = 4800;

  // The provider handed to an Image widget must be the SAME instance while the
  // bytes and the measured size are unchanged: ResizeImage has no value
  // equality (MemoryImage has), so a fresh instance on every build would make
  // every Image re-resolve its stream on every rebuild of the reader.
  final Map<int, _PageProvider> _pageProviders = <int, _PageProvider>{};

  ImageProvider _pageImageProvider(int page, Uint8List bytes) {
    final Size? size = _imageSizesCache[page];
    final _PageProvider? cached = _pageProviders[page];
    if (cached != null &&
        identical(cached.bytes, bytes) &&
        cached.size == size) {
      return cached.provider;
    }
    final ImageProvider provider = _boundedPageProvider(bytes, size);
    _pageProviders[page] = _PageProvider(bytes, size, provider);
    return provider;
  }

  ImageProvider _boundedPageProvider(Uint8List bytes, Size? size) {
    final ImageProvider source = MemoryImage(bytes);
    if (size == null || size.width <= 0 || size.height <= 0) return source;

    // Same test as _wideFlags(): a wide spread gets the doubled budget.
    final bool isWide = size.width > size.height * 1.15;
    final int maxPixels = isWide
        ? _kMaxDecodedWidePagePixels
        : _kMaxDecodedPagePixels;
    final int maxSide = isWide
        ? _kMaxDecodedWidePageSide
        : _kMaxDecodedPageSide;

    final double scale = math.min(
      1.0,
      math.min(
        math.sqrt(maxPixels / (size.width * size.height)),
        maxSide / math.max(size.width, size.height),
      ),
    );
    if (scale >= 1.0) return source;

    return ResizeImage(
      source,
      width: math.max(1, (size.width * scale).floor()),
      height: math.max(1, (size.height * scale).floor()),
      policy: ResizeImagePolicy.fit,
    );
  }

  // Loads [pages] (current page first) and instantiates their image codecs
  // now, in the engine's background threads, so a page turn finds the decoded
  // image already in the ImageCache. A newer call supersedes an older one: when
  // the user flips through pages quickly, the stale windows stop at their next
  // page instead of piling decode work (and decoded bitmaps) on top of the
  // current one.
  int _warmGeneration = 0;

  Future<void> _warmWindow(List<int> pages) async {
    final int generation = ++_warmGeneration;
    for (final int page in pages) {
      if (generation != _warmGeneration) return;
      try {
        await _ensurePageLoaded(page);
        if (generation != _warmGeneration) return;
        final Uint8List? bytes = _pageBytes[page];
        if (!mounted || bytes == null) continue;
        await precacheImage(_pageImageProvider(page, bytes), context);
      } catch (e) {
        debugPrint('Could not warm up page $page: $e');
      }
    }
  }

  // Drops the bytes (and the decoded image) of pages far from the reader.
  void _trimWindow(Set<int> wanted) {
    if (wanted.isEmpty) return;
    final int lo = wanted.reduce(math.min) - _extraResidentPages;
    final int hi = wanted.reduce(math.max) + _extraResidentPages;
    final List<int> far = _pageBytes.keys
        .where((int p) => p < lo || p > hi)
        .toList();
    for (final int page in far) {
      final Uint8List? bytes = _pageBytes.remove(page);
      if (bytes != null) unawaited(_pageImageProvider(page, bytes).evict());
      _pageProviders.remove(page); // must not keep the bytes alive
    }
  }

  // Called from setState: when the current page (or the spread mode) changed,
  // moves the lazy window and the detection focus to the new spread +-1.
  void _syncFocus() {
    if (!_isEngineReady || !mounted) return;
    if (_currentPage == _lastSyncedPage &&
        _isDoublePageView == _lastSyncedDouble)
      return;

    final List<List<int>> layout = _getEffectiveLayout();
    if (layout.isEmpty) return;
    final bool modeChanged = _isDoublePageView != _lastSyncedDouble;
    _lastSyncedPage = _currentPage;
    _lastSyncedDouble = _isDoublePageView;

    final int v = _findVirtualPageIndex(_currentPage);

    // Which way is the reader travelling? Only a real move to an earlier spread
    // counts as "backward"; stepping between the two pages of one spread keeps
    // the previous answer, and a spread / single switch starts over (forward).
    if (modeChanged || _lastSyncedVirtual < 0) {
      _travelBackward = false;
    } else if (v < _lastSyncedVirtual) {
      _travelBackward = true;
    } else if (v > _lastSyncedVirtual) {
      _travelBackward = false;
    }
    _lastSyncedVirtual = v;

    // Detection only cares about the spread the reader is on and the one it is
    // about to turn to. Pages outside this set that are still waiting for
    // detection are cancelled immediately (a queued job at once, a job that is
    // still decoding as soon as its decode returns); nothing new starts until
    // the page stops changing. Both pages of the current spread share the top
    // priority.
    final Set<int> wanted = _focusWindowPages(layout, v).toSet();
    PanelDetectionService.instance.updateFocus(
      _currentPage,
      wanted,
      activePages: layout[v].toSet(),
    );

    // The picture window is wider on purpose: the previous spread keeps its
    // bytes and decoded image so turning BACK is as instant as turning forward.
    // That costs no detection work.
    final List<int> resident = _residentWindowPages(layout, v);
    _trimWindow(resident.toSet());
    unawaited(_warmWindow(resident));
  }

  // The spread the reader is about to turn to: the next one in reading order
  // (the effective layout is always in reading order, so this follows manga
  // right-to-left as well), or the previous one while the reader is actually
  // travelling backwards through the comic.
  int _upcomingVirtualIndex(int v) => _travelBackward ? v - 1 : v + 1;

  // The pages panel detection cares about while the reader is on spread [v]:
  // the current spread and the upcoming one, nothing else. An already-read
  // spread is never queued for detection while the reader moves forward.
  List<int> _focusWindowPages(List<List<int>> layout, int v) {
    final List<int> ordered = <int>[]; // current spread, then upcoming
    for (final int spread in <int>[v, _upcomingVirtualIndex(v)]) {
      if (spread < 0 || spread >= layout.length) continue;
      ordered.addAll(layout[spread]);
    }
    return ordered;
  }

  // The pages whose image bytes / decoded bitmaps stay ready for page turns:
  // current, upcoming, then the spread on the other side.
  List<int> _residentWindowPages(List<List<int>> layout, int v) {
    final int upcoming = _upcomingVirtualIndex(v);
    final int other = _travelBackward ? v + 1 : v - 1;
    final List<int> ordered = <int>[];
    for (final int spread in <int>[v, upcoming, other]) {
      if (spread < 0 || spread >= layout.length) continue;
      ordered.addAll(layout[spread]);
    }
    return ordered;
  }

  // ---------------------------------------------------------------------------
  // Predictive pre-detection (lookahead)
  // ---------------------------------------------------------------------------
  //
  // While the reader steps through a spread panel by panel, the NEXT spread in
  // the reading direction is detected in the background as soon as the reader
  // is within the last [_kLookaheadRemainingPanels] panels of the current view
  // (or the view has that few panels in total), so the next page turn finds its
  // panels cached instead of falling back to the full page.
  //
  //  * Gate: only while panel-by-panel navigation is active, i.e. the reader is
  //    zoomed on a panel (_fullPagePosition == none). In a full-page view (a
  //    fit-width / fit-height arrival, a Full-Page Step stop) nobody is
  //    stepping through panels, so nothing is looked ahead from there.
  //  * "Next" is layout[v + 1] of the EFFECTIVE layout, which is always in
  //    reading order (see _getEffectiveLayout), so it already follows manga
  //    (RTL) vs. LTR. In single-page mode that is the next page. In spread
  //    mode it is the next spread exactly as _buildDoubleLayout composed it
  //    (cover alignment, wide pages isolated): both of its pages, or the one
  //    page of a one-page spread.
  //  * Nothing here is awaited by a gesture or an animation. The work only
  //    starts while no turn is running (no nav lock, no layout switch, pager at
  //    rest). If a turn IS running when the lookahead is triggered, the request
  //    is parked (_parkedLookahead) - no timer, no polling - and handed back by
  //    _flushParkedLookahead from the places that end a turn: _unlockNav (and
  //    its watchdog), _onPagerSettled. Every continuation re-checks the
  //    generation / layout-epoch tokens, so _cancelPredictiveLookahead() (comic
  //    switch, scrubber jump, layout switch, shape-mode toggle, dispose) turns
  //    every pending or parked trigger into a no-op.
  //  * It shares the "who is already preparing this page?" bookkeeping with the
  //    350 ms prefetch (_schedulePrefetch): see _needsBackgroundDetection. A
  //    page that either system has queued, parked or is detecting is skipped by
  //    the other one, so the upcoming spread is never queued or decoded twice.

  // The reader counts as "within the end of the view" when this many panels,
  // the current one included, are left in it (2 = the last two panels).
  static const int _kLookaheadRemainingPanels = 2;

  int _lookaheadGeneration = 0;
  // Fingerprint of the state the last evaluation looked at; see
  // _syncPredictiveLookahead. Null forces the next setState to evaluate.
  int? _lookaheadSignature;
  // Pages a lookahead run is already waiting to queue (no duplicate runs).
  // Pages of a parked lookahead stay in here until it runs or is dropped.
  final Set<int> _lookaheadQueued = <int>{};
  // A lookahead that was triggered mid-turn and waits for the turn to end.
  _ParkedLookahead? _parkedLookahead;
  // Pages the neighbour prefetch (_schedulePrefetch) is detecting right now,
  // and a token that makes a cancelled prefetch release nothing of a newer one.
  final Set<int> _prefetchClaims = <int>{};
  int _prefetchGeneration = 0;

  // Panel-by-panel navigation is active while the reader is zoomed on a panel.
  bool get _isPanelNavigationActive =>
      _isEngineReady && _fullPagePosition == FullPagePosition.none;

  // Makes every pending lookahead a no-op. Idempotent, synchronous and safe to
  // call from dispose (it never calls setState).
  //
  // The 350 ms neighbour prefetch belongs to the same plan and is cancelled
  // with it (timer, claims and a prefetch loop that is already running); every
  // caller schedules a fresh prefetch for its new position afterwards.
  void _cancelPredictiveLookahead() {
    _lookaheadGeneration++;
    _lookaheadSignature = null;
    _lookaheadQueued.clear();
    _parkedLookahead = null;
    _prefetchGeneration++;
    _prefetchClaims.clear();
    _prefetchTimer?.cancel();
  }

  // True while nothing is turning: no nav lock, no layout switch, pager at rest.
  // A zoom that arrives mid-turn is itself parked until the pager settles, so
  // "pager at rest" covers it too.
  bool get _isTurnQuiet =>
      !_navBusy && !_suspendCurlForLayoutSwitch && _isPagerSettled;

  // True when nobody has detected, queued, parked or started [page] yet, i.e.
  // a background system may claim it. Shared by the predictive lookahead and
  // the neighbour prefetch so they never prepare the same page twice.
  bool _needsBackgroundDetection(int page) =>
      page >= 0 &&
      page < _pageCount &&
      !_detectedPanelsCache.containsKey(page) &&
      !_panelJobs.containsKey(page) &&
      !_lookaheadQueued.contains(page) &&
      !_prefetchClaims.contains(page);

  // Runs from setState (see the override below), like _syncFocus. The cheap
  // fingerprint keeps it to one real evaluation per position change; the
  // arrival of a page's panels asks again through _onPanelsArrived.
  void _syncPredictiveLookahead() {
    if (!mounted || !_isEngineReady) return;
    final int signature = Object.hash(
      _currentPage,
      _currentPanelIndex,
      _fullPagePosition,
      _isDoublePageView,
      _isMangaMode,
      _layoutEpoch,
      identityHashCode(_getEffectiveLayout()),
    );
    if (signature == _lookaheadSignature) return;
    _lookaheadSignature = signature;
    _considerPredictiveLookahead();
  }

  // Pages to pre-detect for the spread [spread] (already in reading order).
  List<int> _lookaheadPagesOf(List<int> spread) {
    if (spread.isEmpty) return const <int>[];
    if (!_isDoublePageView || spread.length == 1) {
      // Single-page mode, or a one-page spread (the cover, a wide page or an
      // odd last page that _buildDoubleLayout keeps on its own).
      final int nextPageIndex = spread.first;
      return <int>[nextPageIndex];
    }
    // Spread mode: warm BOTH halves. `spread` is in reading order, so the
    // first entry is read first: the right page in manga (RTL) mode, the left
    // page otherwise.
    final bool rtl = _doubleLayoutIsManga;
    final int nextSpreadRightPage = rtl ? spread.first : spread.last;
    final int nextSpreadLeftPage = rtl ? spread.last : spread.first;
    // Queued in reading order: the page the reader sees first goes first.
    return <int>[
      rtl ? nextSpreadRightPage : nextSpreadLeftPage,
      rtl ? nextSpreadLeftPage : nextSpreadRightPage,
    ];
  }

  // Synchronous and cheap: decides whether the next spread should be warmed
  // now and, if so, hands the work to _runPredictiveLookahead.
  void _considerPredictiveLookahead() {
    if (!mounted || !_isEngineReady || _comicSwitchStarted) return;
    // Panel-mode gate: no lookahead while the reader is on a full-page view.
    if (!_isPanelNavigationActive) return;

    final List<List<int>> layout = _getEffectiveLayout();
    if (layout.isEmpty) return;
    // A spread layout built for the other reading direction (manga mode was
    // just flipped) is about to be replaced; its "next spread" would be wrong.
    if (_isDoublePageView && _isMangaMode != _doubleLayoutIsManga) return;

    final int v = _findVirtualPageIndex(_currentPage);
    final int nextVirtual = _upcomingVirtualIndex(v);
    if (v < 0 ||
        v >= layout.length ||
        nextVirtual < 0 ||
        nextVirtual >= layout.length) {
      return;
    }

    // Panels can only be counted once every page of the view is detected (a
    // page still being detected counts as one full-page panel). When the
    // missing page lands, _onPanelsArrived asks again.
    final List<int> viewPages = layout[v];
    if (!_allDetected(viewPages)) return;
    final List<_PanelRef> seq = _cachedSequence(viewPages);
    final int pos = _currentSeqPos(seq);
    if (pos < 0) return;
    // Panels left in this view, the current one included.
    final int remainingPanels = seq.length - pos;
    if (remainingPanels > _kLookaheadRemainingPanels) return;

    final List<int> pages = _lookaheadPagesOf(
      layout[nextVirtual],
    ).where(_needsBackgroundDetection).toList();
    if (pages.isEmpty) return;

    unawaited(
      _runPredictiveLookahead(
        generation: _lookaheadGeneration,
        epoch: _layoutEpoch,
        layout: layout,
        originVirtual: v,
        pages: pages,
      ),
    );
  }

  // Re-reports the detection window of spread [v] (same focus, same active
  // spread, current + upcoming wanted) with the pages about to be queued added.
  // The service ignores a repeat of its own focus, so this only guarantees that
  // [extraPages] are inside the window and are not cancelled as stale. The next
  // position change reports the plain window again, which drops them if the
  // reader has moved on.
  void _reassertDetectionFocus(
    List<List<int>> layout,
    int v, {
    List<int> extraPages = const <int>[],
  }) {
    if (v < 0 || v >= layout.length) return;
    PanelDetectionService.instance.updateFocus(
      _currentPage,
      <int>{..._focusWindowPages(layout, v), ...extraPages},
      activePages: layout[v].toSet(),
    );
  }

  Future<void> _runPredictiveLookahead({
    required int generation,
    required int epoch,
    required List<List<int>> layout,
    required int originVirtual,
    required List<int> pages,
  }) async {
    // True when this run no longer matches the reader: another comic, a
    // scrubber jump, a shape-mode toggle, a layout switch, a left screen, or a
    // reader that has already left the spread this was started for.
    bool stale() =>
        !mounted ||
        _comicSwitchStarted ||
        generation != _lookaheadGeneration ||
        epoch != _layoutEpoch ||
        !identical(layout, _getEffectiveLayout()) ||
        _findVirtualPageIndex(_currentPage) != originVirtual;

    if (stale()) return;

    // 1. Never compete with a page turn. If something is still moving, park the
    //    request and stop: no timer, no polling. _flushParkedLookahead calls
    //    this method again from _unlockNav / _onPagerSettled, when the turn is
    //    over, and the checks above then decide whether it still applies.
    if (!_isTurnQuiet) {
      _releaseParkedLookahead(); // an older parked request is obsolete
      _lookaheadQueued.addAll(pages);
      _parkedLookahead = _ParkedLookahead(
        generation: generation,
        epoch: epoch,
        layout: layout,
        originVirtual: originVirtual,
        pages: pages,
      );
      return;
    }

    _lookaheadQueued.addAll(pages);
    try {
      // 2. Pre-load the encoded bytes of every page (concurrently).
      await Future.wait(pages.map(_ensurePageLoaded));
      if (stale()) return;

      // 3. Keep the lookahead inside the detection window, then queue every
      //    page back to back: the service ranks them as one spread and, when
      //    the settle delay has passed, runs them behind the active spread.
      _reassertDetectionFocus(layout, originVirtual, extraPages: pages);
      for (final int page in pages) {
        unawaited(_ensurePanels(page));
      }
    } catch (e, st) {
      debugPrint('Predictive pre-detection failed: $e\n$st');
    } finally {
      if (generation == _lookaheadGeneration) _lookaheadQueued.removeAll(pages);
    }
  }

  // Forgets a parked lookahead and gives its pages back.
  void _releaseParkedLookahead() {
    final _ParkedLookahead? parked = _parkedLookahead;
    if (parked == null) return;
    _parkedLookahead = null;
    if (parked.generation == _lookaheadGeneration) {
      _lookaheadQueued.removeAll(parked.pages);
    }
  }

  // Called whenever a turn may have just ended (_unlockNav, its watchdog,
  // _onPagerSettled). Cheap when nothing is parked. While something is still
  // moving it keeps the request parked: whichever of those events comes last
  // finds everything quiet and starts it. A request that was cancelled
  // (generation) or no longer matches the reader (layout epoch, spread) is
  // dropped by the checks inside _runPredictiveLookahead.
  void _flushParkedLookahead() {
    final _ParkedLookahead? parked = _parkedLookahead;
    if (parked == null) return;
    if (!mounted) {
      _parkedLookahead = null;
      return;
    }
    if (!_isTurnQuiet) return;
    _releaseParkedLookahead();
    if (parked.generation != _lookaheadGeneration) return;
    unawaited(
      _runPredictiveLookahead(
        generation: parked.generation,
        epoch: parked.epoch,
        layout: parked.layout,
        originVirtual: parked.originVirtual,
        pages: parked.pages,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Page dimensions: index cache + throttled cold probing
  // ---------------------------------------------------------------------------

  // Cold-cache probing. The pages around the reading position are measured
  // first (current spread, curl snapshots and the neighbours YOLOv8 works on
  // never wait for a sweep); the rest follows in small batches with a pause in
  // between, and a batch is held back (briefly) while a page turn, a pager
  // scroll or a panel-detection job is running.
  static const int _kDimsPriorityBefore = 2;
  static const int _kDimsPriorityAfter = 6;
  static const int _kDimsBatchPages = 8;
  static const Duration _kDimsBatchYield = Duration(milliseconds: 32);
  static const Duration _kDimsBusyPoll = Duration(milliseconds: 60);
  static const int _kDimsMaxBusyPolls = 8; // At most ~480 ms of waiting per batch.

  // Fills _imageSizesCache for EVERY page from the stored index and builds the
  // double-page layout, all before the first frame. Returns false (leaving the
  // caches untouched or partially filled) on a miss; the cold path then only
  // probes what is still unknown.
  Future<bool> _applyCachedDimensions() async {
    final ComicIdentity? comic = widget.comic;
    final int count = _pageCount;
    if (comic == null || count <= 0) return false;
    try {
      final Map<String, dynamic>? index = await ComicCacheService.instance
          .readIndexCache(comic.id);
      final Object? raw = index?['dimensions'];
      if (raw is! List || raw.length != count) return false;

      int known = 0;
      for (int i = 0; i < count; i++) {
        final Object? pair = raw[i];
        if (pair is! List || pair.length < 2) continue;
        final Object? w = pair[0];
        final Object? h = pair[1];
        if (w is int && h is int && w > 0 && h > 0) {
          _imageSizesCache[i] = Size(w.toDouble(), h.toDouble());
          known++;
        }
      }
      if (known != count) return false;

      await _buildDoubleLayout();
      return mounted;
    } catch (e, st) {
      debugPrint('Cached page dimensions unusable: $e\n$st');
      return false;
    }
  }

  // Stores every known page size next to the archive index, keyed by comic id.
  // Unknown pages are stored as [0, 0] and measured again next time.
  Future<void> _persistDimensionsToIndex() async {
    final ComicIdentity? comic = widget.comic;
    final int count = _pageCount;
    if (comic == null || count <= 0) return;

    final List<List<int>> dimensions = <List<int>>[];
    for (int i = 0; i < count; i++) {
      final Size? size = _imageSizesCache[i];
      dimensions.add(
        size == null
            ? <int>[0, 0]
            : <int>[size.width.round(), size.height.round()],
      );
    }
    await ComicCacheService.instance.mergeIndexCache(
      comic.id,
      <String, dynamic>{'pageCount': count, 'dimensions': dimensions},
    );
  }

  bool get _isPagerMoving {
    try {
      return _pageController.hasClients &&
          _pageController.position.isScrollingNotifier.value;
    } catch (_) {
      return false;
    }
  }

  // Lets an active page turn / scroll / detection job finish before the next
  // probe batch touches the disk. Bounded, so probing always makes progress.
  Future<void> _waitForQuietMoment() async {
    for (int i = 0; i < _kDimsMaxBusyPolls; i++) {
      if (!mounted) return;
      final bool busy =
          _navBusy ||
          _panelJobs.isNotEmpty ||
          _animationController.isAnimating ||
          _isPagerMoving;
      if (!busy) return;
      await Future<void>.delayed(_kDimsBusyPoll);
    }
  }

  // Probes [start, start + count) unless every page in it is already known.
  // Returns false once the screen is gone. A failed probe leaves its pages
  // unknown; the slow per-page fallback in _loadRemainingLayoutData covers them.
  Future<bool> _probeDimensionRange(
    PageDimensionProbe probe,
    int start,
    int count, {
    required bool throttle,
  }) async {
    if (!mounted) return false;
    bool needed = false;
    for (int i = start; i < start + count && !needed; i++) {
      needed = !_imageSizesCache.containsKey(i);
    }

    if (needed) {
      if (throttle) {
        await _waitForQuietMoment();
        if (!mounted) return false;
      }
      try {
        final List<PageDimensions?> part = await probe.probeDimensions(
          start,
          count,
        );
        if (!mounted) return false;
        for (int k = 0; k < part.length; k++) {
          final int page = start + k;
          final PageDimensions? d = part[k];
          if (d != null && !_imageSizesCache.containsKey(page)) {
            _imageSizesCache[page] = Size(
              d.width.toDouble(),
              d.height.toDouble(),
            );
          }
        }
      } catch (e, st) {
        debugPrint('Dimension probe [$start, ${start + count}) failed: $e\n$st');
      }
    }

    if (throttle) await Future<void>.delayed(_kDimsBatchYield);
    return mounted;
  }

  // 1) the priority window around the reading position in one call, 2) the
  // rest in micro-batches (forward to the last page, then backward to the
  // first), each preceded by a quiet-moment check and followed by a yield.
  Future<void> _probeAllDimensionsThrottled(PageDimensionProbe probe) async {
    final int count = _pageCount;
    final int lo = math.max(0, _currentPage - _kDimsPriorityBefore);
    final int hi = math.min(count - 1, _currentPage + _kDimsPriorityAfter);

    if (!await _probeDimensionRange(probe, lo, hi - lo + 1, throttle: false)) {
      return;
    }
    for (int s = hi + 1; s < count; s += _kDimsBatchPages) {
      final int n = math.min(_kDimsBatchPages, count - s);
      if (!await _probeDimensionRange(probe, s, n, throttle: true)) return;
    }
    for (int e = lo; e > 0; e -= _kDimsBatchPages) {
      final int s = math.max(0, e - _kDimsBatchPages);
      if (!await _probeDimensionRange(probe, s, e - s, throttle: true)) return;
    }
  }

  // Cold path: measures the pages that are still unknown (priority window
  // first, then throttled batches), then builds the double-page layout (it
  // needs every page's aspect ratio) and stores the sizes in the index cache.
  // Spread mode stays disabled until this has finished.
  Future<void> _loadRemainingLayoutData() async {
    try {
      final Object source = widget.source;
      if (source is PageDimensionProbe) {
        await _probeAllDimensionsThrottled(source);
      } else {
        // Sources without range probing (in-memory pages) keep the old sweep.
        final List<PageDimensions?> dims = await widget.source
            .readAllDimensions();
        if (!mounted) return;
        for (int i = 0; i < dims.length && i < _pageCount; i++) {
          final PageDimensions? d = dims[i];
          if (d != null && !_imageSizesCache.containsKey(i)) {
            _imageSizesCache[i] = Size(d.width.toDouble(), d.height.toDouble());
          }
        }
      }
      if (!mounted) return;

      // Rare: a header the sniffer could not parse. Measure those the slow way.
      for (int i = 0; i < _pageCount; i++) {
        if (_imageSizesCache.containsKey(i)) continue;
        try {
          final Uint8List bytes =
              _pageBytes[i] ?? await widget.source.readPage(i);
          final Size? size = await _measurePage(bytes);
          if (size != null) _imageSizesCache[i] = size;
        } catch (e) {
          debugPrint('Could not measure page $i: $e');
        }
        if (!mounted) return;
      }

      await _buildDoubleLayout();
      if (!mounted) return;
      setState(() => _layoutReady = true);
      // Cold path: the spread layout exists only now.
      unawaited(_applyCarriedSpreadView());

      // Fire and forget: the next open of this comic skips all of the above.
      unawaited(_persistDimensionsToIndex());
    } catch (e, st) {
      debugPrint('Error measuring pages: $e\n$st');
    }
  }

  // ---------------------------------------------------------------------------
  // Layout helpers
  // ---------------------------------------------------------------------------

  // Builds the double-page layout. The pairing rules only depend on which pages
  // are wide, so long books are computed on a background isolate and the UI
  // thread just receives the finished list. Toggling spread view never calls
  // this: it only switches between two layouts that already exist.
  List<bool> _wideFlags() => List<bool>.generate(_pageCount, (int i) {
    final Size? size = _imageSizesCache[i];
    return size != null && size.width > size.height * 1.15;
  }, growable: false);

  // Builds for the current reading direction. If the user flipped it while the
  // (possibly isolate-based) computation was running, it is computed again.
  Future<void> _buildDoubleLayout() async {
    final List<bool> wide = _wideFlags();
    bool manga;
    do {
      manga = _isMangaMode;
      final List<List<int?>> layout = await _computeDoubleLayoutOffThread(
        wide,
        manga: manga,
      );
      if (!mounted) return;
      _doubleLayout = layout;
      _doubleLayoutIsManga = manga;
    } while (manga != _isMangaMode);
  }

  // Used by _toggleMangaMode: computes a layout without assigning anything.
  Future<List<List<int?>>> _computeDoubleLayoutFor(bool manga) =>
      _computeDoubleLayoutOffThread(_wideFlags(), manga: manga);

  // Active layout (null placeholders removed). The compacted double layout is
  // built once per assignment of _doubleLayout instead of on every call: this
  // getter sits on the build path, the tap handlers and the per-frame curl
  // callbacks, and allocating a list per spread (~150 for a 300-page comic) each
  // time is pure garbage. Callers only read the result.
  List<List<int>>? _compactDoubleLayout;
  List<List<int?>>? _compactDoubleLayoutSource;

  List<List<int>> _getEffectiveLayout() {
    if (_isDoublePageView) {
      final List<List<int?>> source = _doubleLayout;
      final List<List<int>>? cached = _compactDoubleLayout;
      if (cached != null && identical(_compactDoubleLayoutSource, source)) {
        return cached;
      }
      // The effective layout is always in READING order. Manga spreads are
      // stored [left, right] = [later, earlier], so they are reversed here:
      // [i + 1, i] -> [i, i + 1] and [i, null] -> [i]. pages.first is always
      // the first page read (right side), pages.last the second (left side).
      final bool manga = _doubleLayoutIsManga;
      final List<List<int>> compact = source.map((spread) {
        final List<int> pages = spread.whereType<int>().toList();
        return manga ? pages.reversed.toList() : pages;
      }).toList();
      _compactDoubleLayoutSource = source;
      _compactDoubleLayout = compact;
      return compact;
    }
    return _singleLayout;
  }

  int _findVirtualPageIndex(int targetPhysicalPage) {
    final layout = _getEffectiveLayout();
    for (int i = 0; i < layout.length; i++) {
      if (layout[i].contains(targetPhysicalPage)) {
        return i;
      }
    }
    return 0;
  }

  bool _allDetected(List<int> pages) =>
      pages.every(_detectedPanelsCache.containsKey);

  // Panels of one page for navigation: the detected ones, or the full-page
  // fallback while detection is still running. Never waits.
  //
  // In manga mode the detected panels come back right-to-left (see
  // _orderPanelsRightToLeft). _detectedPanelsCache is not mutated or
  // invalidated: the ordered copy is memoised per page against the identity of
  // the cached list. Every consumer of a panel INDEX must go through this.
  List<ComicPanel> _panelsOf(int page) => _splitPanels(page, _panelsOfBase(page));

  // Ratio by which a panel must be more extreme than the viewport to be split.
  static const double _kSplitAspectRatio = 1.35;
  // Each step shows 2/3 of the panel; the two steps overlap by 1/3.
  static const double _kSplitSpan = 0.67;
  // A panel must cover at least this share of the page along its long axis
  // (width in portrait, height in landscape) to be split.
  static const double _kSplitMinPageSpan = 0.85;

  // Whether panel splitting applies in the current screen orientation:
  // portrait splits wide panels, landscape splits tall ones, each behind its
  // own setting.
  bool get _splitActiveForOrientation {
    final Size? vp = _lastViewportSize;
    if (vp == null || vp.isEmpty) return false;
    return vp.width > vp.height
        ? _pageLayout.splitTallInLandscape
        : _pageLayout.splitWideInPortrait;
  }

  // Splits oversized panels into two overlapping 2/3 steps, after the reading
  // order is final:
  //  portrait  (splitWideInPortrait): only wide panels that span almost the
  //            full page width -> left/right steps (right/left in manga mode).
  //  landscape (splitTallInLandscape): only tall panels that span almost the
  //            full page height -> top/bottom steps.
  // Steps are plain focus rects: outlines and dimming keep using the unsplit
  // panel through _panelsForPainting / _overlayActiveIndex. Memoised per page;
  // the memo is tied to the ordered source list, manga mode and the screen
  // orientation so panel indices stay stable while the viewport only jitters.
  // _onPageLayoutChanged clears the memo when either setting changes.
  List<ComicPanel> _splitPanels(int page, List<ComicPanel> base) {
    if (!_splitActiveForOrientation ||
        base.isEmpty ||
        identical(base, _fullPageFallback)) {
      return base;
    }
    final Size? vp = _lastViewportSize;
    final Size? img = _imageSizesCache[page];
    if (vp == null || img == null || vp.isEmpty || img.isEmpty) return base;

    final bool landscape = vp.width > vp.height;
    final _SplitPanels? memo = _splitMemo[page];
    if (memo != null &&
        identical(memo.source, base) &&
        memo.manga == _isMangaMode &&
        memo.landscape == landscape) {
      return memo.steps;
    }

    final double vpTall = vp.height / vp.width; // viewport height / width
    final double vpWide = vp.width / vp.height; // viewport width / height
    final List<ComicPanel> steps = <ComicPanel>[];
    final List<int> origin = <int>[];
    bool anySplit = false;

    for (int i = 0; i < base.length; i++) {
      final ComicPanel p = base[i];
      final double pw = p.width * img.width;
      final double ph = p.height * img.height;
      if (pw <= 0 || ph <= 0) {
        steps.add(p);
        origin.add(i);
        continue;
      }
      if (landscape &&
          p.height >= _kSplitMinPageSpan &&
          (ph / pw) >= _kSplitAspectRatio * vpTall) {
        // Tall panel (landscape only): top 0..0.67, then bottom 0.33..1.0
        // (full width).
        steps
          ..add(ComicPanel(
            x: p.x,
            y: p.y,
            width: p.width,
            height: p.height * _kSplitSpan,
          ))
          ..add(ComicPanel(
            x: p.x,
            y: p.y + p.height * (1.0 - _kSplitSpan),
            width: p.width,
            height: p.height * _kSplitSpan,
          ));
        origin..add(i)..add(i);
        anySplit = true;
      } else if (!landscape &&
          p.width >= _kSplitMinPageSpan &&
          (pw / ph) >= _kSplitAspectRatio * vpWide) {
        // Wide panel (portrait only): left 0..0.67 and right 0.33..1.0 (full
        // height); manga mode reads the right step first.
        final ComicPanel left = ComicPanel(
          x: p.x,
          y: p.y,
          width: p.width * _kSplitSpan,
          height: p.height,
        );
        final ComicPanel right = ComicPanel(
          x: p.x + p.width * (1.0 - _kSplitSpan),
          y: p.y,
          width: p.width * _kSplitSpan,
          height: p.height,
        );
        if (_isMangaMode) {
          steps..add(right)..add(left);
        } else {
          steps..add(left)..add(right);
        }
        origin..add(i)..add(i);
        anySplit = true;
      } else {
        steps.add(p);
        origin.add(i);
      }
    }

    final List<ComicPanel> result = anySplit ? steps : base;
    _splitMemo[page] = _SplitPanels(
      source: base,
      steps: result,
      origin: anySplit ? origin : List<int>.generate(base.length, (int i) => i),
      manga: _isMangaMode,
      landscape: landscape,
    );
    return result;
  }

  // Index into the unsplit (painting) panel list for a navigation step index.
  int _overlayActiveIndex(int page) {
    final _SplitPanels? memo = _splitMemo[page];
    final Size? vp = _lastViewportSize;
    if (!_splitActiveForOrientation ||
        memo == null ||
        vp == null ||
        memo.landscape != (vp.width > vp.height) ||
        !identical(memo.source, _panelsOfBase(page)) ||
        memo.origin.isEmpty) {
      return _currentPanelIndex;
    }
    return memo.origin[_currentPanelIndex.clamp(0, memo.origin.length - 1)];
  }

  // First navigation step of the unsplit panel [baseIndex] of [page].
  int _firstStepOf(int page, int baseIndex) {
    _panelsOf(page); // makes sure the memo is current
    final _SplitPanels? memo = _splitMemo[page];
    if (!_splitActiveForOrientation ||
        memo == null ||
        !identical(memo.source, _panelsOfBase(page))) {
      return baseIndex;
    }
    final int step = memo.origin.indexOf(baseIndex);
    return step < 0 ? baseIndex : step;
  }

  List<ComicPanel> _panelsOfBase(int page) {
    final List<ComicPanel>? detected = _detectedPanelsCache[page];
    if (detected == null) return _fullPageFallback;
    if (!_isMangaMode || detected.length < 2) return detected;
    final _RtlPanelOrder? memo = _rtlPanelOrder[page];
    if (memo != null && identical(memo.source, detected)) return memo.ordered;
    final List<ComicPanel> ordered = _orderPanelsRightToLeft(detected);
    _rtlPanelOrder[page] = _RtlPanelOrder(detected, ordered);
    return ordered;
  }

  // For painters: "nothing detected yet" stays an empty list (no fallback box),
  // otherwise the same order as navigation so outlines/active panel agree.
  List<ComicPanel> _panelsForPainting(int page) =>
      _detectedPanelsCache.containsKey(page)
      ? _panelsOfBase(page)
      : const <ComicPanel>[];

  List<ComicBubble> _bubblesForPainting(int page) {
    final List<ComicBubble>? rawBubbles = _detectedBubblesCache[page];
    if (rawBubbles == null || rawBubbles.isEmpty) {
      return const <ComicBubble>[];
    }
    if (!_isMangaMode) return rawBubbles;

    final List<ComicPanel>? rawPanels = _detectedPanelsCache[page];
    if (rawPanels == null || rawPanels.length < 2) return rawBubbles;

    final List<ComicPanel> displayedPanels = _panelsOfBase(page);
    return List<ComicBubble>.generate(rawBubbles.length, (int i) {
      final ComicBubble b = rawBubbles[i];
      if (b.ownerPanel < 0 || b.ownerPanel >= rawPanels.length) return b;
      final ComicPanel ownerObj = rawPanels[b.ownerPanel];
      final int mappedIndex = displayedPanels.indexOf(ownerObj);
      if (mappedIndex < 0 || mappedIndex == b.ownerPanel) return b;
      return ComicBubble(bounds: b.bounds, ownerPanel: mappedIndex);
    }, growable: false);
  }
  // Every panel of a spread, left page first, then right. Cache only: a page
  // still being detected counts as one full-page panel, so stepping through a
  // spread never skips a page and never waits.
  List<_PanelRef> _cachedSequence(List<int> pages) {
    final out = <_PanelRef>[];
    for (final p in pages) {
      final panels = _panelsOf(p);
      for (int i = 0; i < panels.length; i++) {
        out.add(_PanelRef(p, i));
      }
    }
    return out;
  }

  // BACKGROUND ONLY (never from a gesture handler): starts detection of every
  // page in [pages] together and waits for them, up to [budget]. A timeout does
  // not cancel the detection; its result still arrives through setState.
  Future<bool> _waitForPanels(List<int> pages, Duration budget) async {
    if (_allDetected(pages)) return true;
    try {
      await Future.wait(
        pages
            .where((int p) => !_detectedPanelsCache.containsKey(p))
            .map(_ensurePanels),
      ).timeout(budget, onTimeout: () => const <List<ComicPanel>>[]);
    } catch (e, st) {
      debugPrint('Waiting for panel detection failed: $e\n$st');
    }
    return _allDetected(pages);
  }

  Future<void> _ensureSpreadPanels(List<int> pages) async {
    if (!mounted || pages.isEmpty) return;

    final List<int> validPages = pages
        .where((int page) => page >= 0 && page < _pageCount)
        .toList();

    // Get both pages' bytes first, concurrently.
    await Future.wait(
      validPages.map(_ensurePageLoaded),
    );

    if (!mounted) return;

    final List<int> readyPages = validPages
        .where((int page) => _pageBytes.containsKey(page))
        .toList();

    final List<int> missingPages = validPages
        .where((int page) => !_pageBytes.containsKey(page))
        .toList();

    if (missingPages.isNotEmpty) {
      debugPrint(
        '[SpreadDetection] Pages still missing bytes: $missingPages',
      );
    }

    // Queue detection for every page whose bytes are available.
    if (readyPages.isNotEmpty) {
      await _waitForPanels(
        readyPages,
        _panelBackgroundCeiling,
      );
    }
  }
  

  int _currentSeqPos(List<_PanelRef> seq) {
    for (int i = 0; i < seq.length; i++) {
      if (seq[i].page == _currentPage && seq[i].index == _currentPanelIndex)
        return i;
    }
    return -1;
  }

  // Where a physical page is drawn inside the viewport (mirrors the widgets in build)
  Rect? _pageRect(int virtualIndex, int page, Size vp) {
    final imgSize = _imageSizesCache[page];
    if (imgSize == null) return null;

    final double cw = vp.width;
    final double ch = vp.height;

    // Called from the curl layer and from async continuations; a virtual
    // index from another layout must yield "unknown", never a RangeError.
    final List<int?> spread;
    if (_isDoublePageView) {
      if (virtualIndex < 0 || virtualIndex >= _doubleLayout.length) {
        return null;
      }
      spread = _doubleLayout[virtualIndex];
      if (spread.isEmpty) return null;
    } else {
      spread = <int?>[page];
    }

    if (spread.length == 1) {
      final double fit = math.min(cw / imgSize.width, ch / imgSize.height);
      final double w = imgSize.width * fit;
      final double h = imgSize.height * fit;
      return Rect.fromLTWH((cw - w) / 2.0, (ch - h) / 2.0, w, h);
    }

    final int? a = spread[0];
    final int? b = spread[1];
    final Size? sizeA = a != null ? _imageSizesCache[a] : null;
    final Size? sizeB = b != null ? _imageSizesCache[b] : null;

    double wB = sizeB != null ? ch * (sizeB.width / sizeB.height) : cw / 2;
    final double wA = sizeA != null ? ch * (sizeA.width / sizeA.height) : wB;
    // Unpaired page [i, null] (LTR last page, manga cover): the blank RIGHT
    // half takes the page's width, so the page keeps its exact left-slot rect
    // (the [null, i] case already does this via wA = wB).
    if (b == null && sizeA != null) wB = wA;

    double scale = 1.0;
    if ((wA + wB) > cw) {
      scale = cw / (wA + wB);
    }

    final double totalW = (wA + wB) * scale;
    final double totalH = ch * scale;
    final double baseX = (cw - totalW) / 2.0;
    final double baseY = (ch - totalH) / 2.0;

    if (page == a) {
      return Rect.fromLTWH(baseX, baseY, wA * scale, totalH);
    }
    return Rect.fromLTWH(baseX + wA * scale, baseY, wB * scale, totalH);
  }

  // ---------------------------------------------------------------------------
  // Panel detection (cached, de-duplicated, prefetched)
  // ---------------------------------------------------------------------------

  Future<List<ComicPanel>> _ensurePanels(int index) {
    final cached = _detectedPanelsCache[index];
    if (cached != null) return Future.value(cached);

    final running = _panelJobs[index];
    if (running != null) return running;

    final job = _detectPanels(index)
        .whenComplete(() => _panelJobs.remove(index));
    _panelJobs[index] = job;
    return job;
  }

  bool _isPageInCurrentSpread(int page) {
    final layout = _getEffectiveLayout();
    if (layout.isEmpty) return false;

    final int virtualIndex = _findVirtualPageIndex(_currentPage);

    return virtualIndex >= 0 &&
        virtualIndex < layout.length &&
        layout[virtualIndex].contains(page);
  }

  Future<List<ComicPanel>> _detectPanels(int index) async {
    if (index == 0) {
      const cover = <ComicPanel>[
        ComicPanel(x: 0.0, y: 0.0, width: 1.0, height: 1.0),
      ];
      _detectedPanelsCache[0] = cover;
      _detectedBubblesCache[0] = const <ComicBubble>[];
      return cover;
    }

    List<ComicPanel>? detected;
    try {
      // The page may have been trimmed out of the resident window meanwhile.
      await _ensurePageLoaded(index);
      final Uint8List? bytes = _pageBytes[index];
      if (bytes == null) return const <ComicPanel>[];

      // Decoding (engine threads) and inference (worker isolate) both happen
      // off the UI isolate. Completes with null when the user flung past this
      // page before its turn came.
      detected = await PanelDetectionService.instance.detect(index, bytes);
    } catch (e, st) {
      debugPrint(
        'Error running OpenCV panel detection on page $index: $e\n$st',
      );
      detected =
          const <
            ComicPanel
          >[]; // as before: a failed page is cached as "no panels"
    }

    // Cancelled: do NOT cache anything, so the page is detected normally the
    // next time it becomes relevant.
    if (detected == null) return const <ComicPanel>[];
    final List<ComicPanel> panels = detected;
    final List<ComicBubble> bubbles =
    PanelDetectionService.instance.bubblesForPage(index);

    if (!mounted) return panels;
    setState(() {
      _detectedPanelsCache[index] = panels;
      _detectedBubblesCache[index] = bubbles;
    });
    _onPanelsArrived(index, panels);
    return panels;
  }

  // Detection of [page] just finished. If the reader is sitting on that page
  // (on the full-page fallback), swap the fallback for the real panel: clamp the
  // index and zoom onto it. Runs entirely on the back of the worker's result;
  // no gesture ever waited for it.
  void _onPanelsArrived(int page, List<ComicPanel> rawPanels) {
    if (!mounted) return;
    // The panels of the view the reader is on just became known: if that view
    // is short (<= 2 panels) or the reader already sits in its last panels,
    // the next spread is warmed now. Synchronous and cheap; the work itself
    // runs in the background once nothing is turning (see the lookahead block).
    if (_isPageInCurrentSpread(page)) _considerPredictiveLookahead();
    if (rawPanels.isEmpty) return;
    if (page != _currentPage || _fullPagePosition != FullPagePosition.none) {
      return;
    }
    // Panel indices follow the reading order (right-to-left in manga mode).
    final List<ComicPanel> panels = _panelsOf(page);
    // An arrival fix-up for this spread is pending; it positions the reader.
    if (_pendingArrivalSpread != -1 &&
        _findVirtualPageIndex(page) == _pendingArrivalSpread) {
      return;
    }
    final Size? vp = _lastViewportSize;
    if (vp == null || _navBusy || _suspendCurlForLayoutSwitch) return;

    final int idx = _currentPanelIndex < panels.length
        ? _currentPanelIndex
        : panels.length - 1;
    if (idx != _currentPanelIndex) {
      setState(() => _currentPanelIndex = idx);
    }
    _focusOnPanel(panels[idx], vp);
  }

  // Detects the spread the reader is on and the one it is about to turn to, in
  // the background, so page turns never have to wait for (or freeze on)
  // detection while animating. Already-read spreads are not detected here: the
  // upcoming spread is the next one in reading order (the previous one only
  // while the reader is travelling backwards, see _upcomingVirtualIndex).
  //
  // The predictive lookahead prepares the same upcoming spread when the reader
  // nears the end of a view. Both go through _needsBackgroundDetection, so a
  // page one of them has queued, parked or started is skipped by the other.
  void _schedulePrefetch(int virtualIndex) {
    // A late call for a spread the user has already flung past must not
    // replace the timer of the spread they are really on.
    if (_getEffectiveLayout().isNotEmpty &&
        virtualIndex != _findVirtualPageIndex(_currentPage))
      return;
    _prefetchTimer?.cancel();
    final int generation = _prefetchGeneration;
    _prefetchTimer = Timer(const Duration(milliseconds: 350), () async {
      if (!mounted || _navBusy || _suspendCurlForLayoutSwitch) return;
      final List<List<int>> layout = _getEffectiveLayout();
      // The reader moved on while the timer ran: whoever moved them has
      // scheduled the prefetch for the new spread.
      if (layout.isEmpty || _findVirtualPageIndex(_currentPage) != virtualIndex) {
        return;
      }
      for (final int v in <int>[virtualIndex, _upcomingVirtualIndex(virtualIndex)]) {
        if (v < 0 || v >= layout.length) continue;
        if (!mounted ||
            generation != _prefetchGeneration ||
            _navBusy ||
            _suspendCurlForLayoutSwitch) {
          return;
        }
        // Only what nobody else is already preparing.
        final List<int> todo = layout[v]
            .where(_needsBackgroundDetection)
            .toList();
        if (todo.isEmpty) continue;
        _prefetchClaims.addAll(todo);
        try {
          await _ensureSpreadPanels(todo);
        } finally {
          if (generation == _prefetchGeneration) {
            _prefetchClaims.removeAll(todo);
          }
        }
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Zoom helpers
  // ---------------------------------------------------------------------------
  //
  // Rule: the shared TransformationController is only reset, animated or
  // handed to another page while the pager is settled and no layout switch is
  // running. Anything else is parked ([_deferredZoom], [_zoomResetPending]) and
  // applied by [_onPagerSettled]. A curl that is peeling a snapshot of the page
  // therefore never sees the page change under it.

  // Pager threshold for "at rest". Same value the curl layer uses to hand the
  // sheet back to the settled page.
  static const double _pagerSettleEps = 1e-4;

  // Page position without the asserts of PageController.page, which fire while
  // content dimensions are not established (e.g. in the frame an itemCount
  // change is applied). Null when there is no usable position.
  double? _safePagerPage() {
    // Before the pager listener is attached the controller may not exist yet
    // (it is created lazily with the restored page); never create it here.
    if (!_pagerListenerAttached ||
        !_pageController.hasClients ||
        _pageController.positions.length != 1) {
      return null;
    }
    final ScrollPosition position = _pageController.position;
    if (!position.hasPixels ||
        !position.hasViewportDimension ||
        position.viewportDimension <= 0.0) {
      return null;
    }
    double pixels = position.pixels;
    if (position.hasContentDimensions) {
      pixels = pixels
          .clamp(position.minScrollExtent, position.maxScrollExtent)
          .toDouble();
    }
    return pixels /
        (position.viewportDimension * _pageController.viewportFraction);
  }

  bool get _isPagerSettled {
    final double? page = _safePagerPage();
    if (page == null) return true; // nothing can be scrolling
    return (page - page.roundToDouble()).abs() < _pagerSettleEps;
  }

  bool get _canChangeZoom => !_suspendCurlForLayoutSwitch && _isPagerSettled;

  void _attachPagerListener() {
    if (_pagerListenerAttached) return;
    _pagerListenerAttached = true;
    _pageController.addListener(_onPagerTick);
  }

  void _detachPagerListener() {
    if (!_pagerListenerAttached) return;
    _pagerListenerAttached = false;
    _pageController.removeListener(_onPagerTick);
  }

  bool _settleCallbackScheduled = false;

  // Swipe mode: announces the first movement away from a settled page, the
  // same moment ComicCurlPageView calls onPageTurnStarted in curl mode.
  void _trackSwipeTurnForSound() {
    final double? page = _safePagerPage();
    if (page == null) return;
    final double nearest = page.roundToDouble();
    if ((page - nearest).abs() < _pagerSettleEps) {
      _lastSettledVirtual = nearest.toInt();
      _swipeTurnSoundFired = false;
      return;
    }
    if (_swipeTurnSoundFired) return;
    final int from = _lastSettledVirtual ?? _currentVirtualOrNull() ?? 0;
    _swipeTurnSoundFired = true;
    _onCurlPageTurnStarted(from, page > from ? from + 1 : from - 1);
  }

  void _onPagerTick() {
    if (!mounted) return;
    _syncSharpenWithMotion();
    if (!_useCurl) _trackSwipeTurnForSound();
    if (!_isPagerSettled) return;
    // The controller also notifies from inside layout (viewport resize).
    // State may only be touched outside build/layout/paint.
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      if (_settleCallbackScheduled) return;
      _settleCallbackScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _settleCallbackScheduled = false;
        if (mounted && _isPagerSettled) _onPagerSettled();
      });
      return;
    }
    _onPagerSettled();
  }

  // The pager is at rest on a page: apply everything that had to wait for it.
  void _onPagerSettled() {
    if (!mounted || _suspendCurlForLayoutSwitch) return;

    // 1. A zoom reset that was requested mid-turn (swipe arrival).
    if (_zoomResetPending) _resetZoomInstant();

    // 2. The curl's frozen view of the zoom state, and who owns the shared
    //    controller, now follow the settled page.
    _refreshCurlZoomState();
    final List<List<int>> layout = _getEffectiveLayout();
    if (layout.isNotEmpty &&
        _zoomOwnerVirtual != _findVirtualPageIndex(_currentPage)) {
      // build() re-derives the owner now that the pager is settled.
      setState(() {});
    }

    // 3. A panel zoom (or zoom-out) that arrived mid-turn.
    _flushDeferredZoom();

    // 4. A predictive lookahead that was waiting for the pager to come to rest.
    _flushParkedLookahead();
  }

  void _flushDeferredZoom() {
    final _DeferredZoom? pending = _deferredZoom;
    if (pending == null || !_canChangeZoom) return;
    _deferredZoom = null;
    // Replay only if the reader is exactly where the request was made.
    if (pending.epoch != _layoutEpoch || pending.page != _currentPage) return;

    final ComicPanel? panel = pending.panel;
    if (panel == null) {
      if (_fullPagePosition != FullPagePosition.none) _animateToFullPage();
      return;
    }
    final Size? viewport = _lastViewportSize;
    if (viewport == null || _fullPagePosition != FullPagePosition.none) return;
    _focusOnPanel(panel, viewport);
  }

  int? _currentVirtualOrNull() {
    final List<List<int>> layout = _getEffectiveLayout();
    return layout.isEmpty ? null : _findVirtualPageIndex(_currentPage);
  }

  void _onZoomChanged() => _refreshCurlZoomState();

  // What the curl geometry reads (see _curlPaperRect / _curlLeaves). Frozen
  // while a turn is in flight so the sheet's paper rect cannot flip from
  // "whole viewport" to "fitted page" halfway through a turn.
  void _refreshCurlZoomState() {
    if (_suspendCurlForLayoutSwitch || !_isPagerSettled) return;
    _curlZoomedVirtual = _transformationController.value.isIdentity()
        ? null
        : _currentVirtualOrNull();
  }

  // Cheap signature of everything that changes how the SETTLED page looks at
  // identity zoom. A change marks the curl snapshot dirty and, when the page
  // is not zoomed, asks the curl layer to re-capture it right away.
  void _syncCurlSignature() {
    final int signature = Object.hash(
      _currentPage,
      _currentPanelIndex,
      _fullPagePosition,
      _panelOutlineMode,
      _showPanelOverlays,
      _dimmingLevel,
      _isDoublePageView,
      _layoutEpoch,
      _transitionMode,
      _isMangaMode,
      _sharpenPanels,
      _pageLayout.pageFitMode,
      _pageLayout.splitWideInPortrait,
      _pageLayout.splitTallInLandscape,
      _pageLayout.rememberZoomAcrossPages,
    );
    if (signature == _curlSignature) return;
    _curlSignature = signature;
    _curlSnapshotDirty = true;
    if (!_suspendCurlForLayoutSwitch &&
        _transformationController.value.isIdentity()) {
      _curlSnapshotTick.value++;
    }
  }

  // Before a PROGRAMMATIC turn that starts from a zoomed (or changed) page the
  // stored snapshot no longer matches the page the turn will draw: the zoom is
  // reset to identity first, the panel dimming moved on, and a tap's
  // touch-down capture may even have caught the zoomed look. Give the reset one
  // frame to reach the screen, then wait (bounded) for a fresh capture.
  Future<void> _refreshCurlSnapshotForTurn(int epoch) async {
    // Swipe mode has no curl layer and therefore no snapshot to refresh.
    if (!_useCurl) return;
    try {
      await WidgetsBinding.instance.endOfFrame.timeout(
        _frameGuard,
        onTimeout: () {},
      );
      if (!mounted || epoch != _layoutEpoch || _suspendCurlForLayoutSwitch) {
        return;
      }
      await _curlSnapshot.refresh(timeout: _snapshotRefreshTimeout);
      _curlSnapshotDirty = false;
    } catch (e, st) {
      debugPrint('Curl snapshot refresh failed: $e\n$st');
    }
  }

  // A drag that starts while an automatic panel zoom is still running: land
  // the zoom now, so the touch-down snapshot, the curl paper rect and the live
  // page all agree on the final zoom. Taps are not affected (a tap never moves
  // far enough), so rapid panel tapping keeps its smooth retargeting.
  void _onReaderPointerMove(PointerMoveEvent event) {
    _trackMagnifierMove(event);
    final Offset? tapOrigin = _tapDownLocal;
    if (_tapPointer == event.pointer &&
        tapOrigin != null &&
        (event.localPosition - tapOrigin).distance > _kTapMoveSlop) {
      _tapPointer = null; // it is a drag, not a tap
    }
    final Offset? origin = _pointerDownAt;
    if (origin == null || !_animationController.isAnimating) return;
    if ((event.position - origin).distance < _zoomFastForwardSlop) return;
    if (!_canChangeZoom) return;
    _pointerDownAt = null;
    _animationController.value = 1.0;
    _curlSnapshotTick.value++;
  }

  void _onReaderPointerDown(PointerDownEvent event) {
    _pointerDownAt = event.position;
    _downPointers.add(event.pointer);
    if (_downPointers.length == 1) {
      _tapPointer = event.pointer;
      _tapDownLocal = event.localPosition;
      _tapDownTime = event.timeStamp;
      _edgeTapHandled = false;
      _suppressTapAfterMagnifier = false;
      _armMagnifier(event);
    } else {
      _tapPointer = null; // a second finger: pinch or catch, not a tap
      // A second finger is a pinch / catch: no loupe, and an open one closes
      // so the InteractiveViewer gets the pinch.
      _cancelMagnifier();
    }
  }

  // Edge-zone taps fire here, on finger-up (see _kInstantEdgeTaps).
  void _onReaderPointerUp(PointerUpEvent event, Size viewportSize) {
    _pointerDownAt = null;
    _downPointers.remove(event.pointer);
    if (_magnifierPointer == event.pointer) _cancelMagnifier();
    final Duration? downTime = _tapDownTime;
    final bool isTap =
        _useInstantEdgeTaps &&
        _tapPointer == event.pointer &&
        downTime != null &&
        event.timeStamp - downTime <= _kTapMaxDuration;
    _tapPointer = null;
    if (!isTap || _suspendCurlForLayoutSwitch) return;

    // Back / Forward zones fire here, on finger-up, with no added latency.
    // Show Controls and None zones stay with the GestureDetector.
    final TapZoneAction action = _tapActionAt(event.localPosition, viewportSize);
    if (_isStepAction(action)) {
      _edgeTapHandled = true;
      _performTapAction(action, viewportSize);
    }
  }

  bool _isStepAction(TapZoneAction action) =>
      action == TapZoneAction.back || action == TapZoneAction.forward;

  // [local] is in viewport coordinates; the controller works in 0..1.
  TapZoneAction _tapActionAt(Offset local, Size viewportSize) {
    if (viewportSize.width <= 0 || viewportSize.height <= 0) {
      return TapZoneAction.showControls;
    }
    return widget.gestureController.actionForNormalizedOffset(
      Offset(local.dx / viewportSize.width, local.dy / viewportSize.height),
    );
  }

  // One place decides what a tap zone means. Back / Forward are literal:
  // reading direction is expressed by the zone layout (see the Manga preset).
  void _performTapAction(TapZoneAction action, Size viewportSize) {
    switch (action) {
      case TapZoneAction.back:
        _prevPanel(viewportSize);
      case TapZoneAction.forward:
        _nextPanel(viewportSize);
      case TapZoneAction.showControls:
        _toggleChrome();
      case TapZoneAction.none:
        break;
    }
  }

  void _toggleChrome() {
    setState(() {
      _showUI = !_showUI;

      // Instant system UI toggle for tablet bars
      if (_showUI) {
        // Show system status and navigation bars normally
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      } else {
        // Hide system status and navigation bars completely for true full-screen
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      }
    });
  }

  void _onReaderPointerCancel(PointerCancelEvent event) {
    _pointerDownAt = null;
    _downPointers.remove(event.pointer);
    if (_magnifierPointer == event.pointer) _cancelMagnifier();
    if (_tapPointer == event.pointer) {
      _tapPointer = null;
      _edgeTapHandled = false;
    }
  }

  // ---------------------------------------------------------------------------
  // Touch-and-hold magnifier loupe
  // ---------------------------------------------------------------------------

  bool get _magnifierEligible =>
      _pageLayout.longPressMagnifier &&
          !_isScreenLocked &&
          !_suspendCurlForLayoutSwitch &&
          !_navBusy &&
          !_brightnessDragActive;

  // Single-finger touch-down: remember where, and start the hold timer.
  void _armMagnifier(PointerDownEvent event) {
    _magnifierTimer?.cancel();
    _magnifierTimer = null;
    _magnifierPointer = null;
    _magnifierAnchorLocal = null;
    if (!_magnifierEligible) return;
    _magnifierPointer = event.pointer;
    _magnifierAnchorLocal = event.localPosition;
    _magnifierTimer = Timer(_kMagnifierHoldDelay, _onMagnifierHoldElapsed);
  }

  // The finger has stayed put for the whole hold delay.
  void _onMagnifierHoldElapsed() {
    _magnifierTimer = null;
    final int? pointer = _magnifierPointer;
    final Offset? anchor = _magnifierAnchorLocal;
    if (!mounted || pointer == null || anchor == null) return;
    if (!_magnifierEligible ||
        _downPointers.length != 1 ||
        !_downPointers.contains(pointer)) {
      _cancelMagnifier();
      return;
    }
    HapticFeedback.selectionClick();
    // The release of this hold must not act as a tap (instant edge taps read
    // _tapPointer; the GestureDetector's onTapUp reads the flag).
    _tapPointer = null;
    _edgeTapHandled = false;
    _suppressTapAfterMagnifier = true;
    _magnifierFocalLocal.value = anchor;
    setState(() => _magnifierActive = true);
  }

  void _trackMagnifierMove(PointerMoveEvent event) {
    if (_magnifierPointer != event.pointer) return;
    if (_magnifierActive) {
      if (!_magnifierEligible) {
        _cancelMagnifier();
        return;
      }
      _magnifierFocalLocal.value = event.localPosition;
      return;
    }
    final Offset? anchor = _magnifierAnchorLocal;
    if (anchor != null &&
        (event.localPosition - anchor).distance > _kTapMoveSlop) {
      // A swipe / drag: drop the hold at once so the pager owns the gesture.
      _cancelMagnifier();
    }
  }

  // Stops a pending hold and closes an open loupe.
  void _cancelMagnifier({bool rebuild = true}) {
    _magnifierTimer?.cancel();
    _magnifierTimer = null;
    _magnifierPointer = null;
    _magnifierAnchorLocal = null;
    if (!_magnifierActive) return;
    _magnifierActive = false;
    if (rebuild && mounted) setState(() {});
  }

  // Centre of the loupe for a finger at [focal] (both in viewport
  // coordinates): above the finger, flipped below it near the top edge, and
  // kept fully inside the viewport horizontally and vertically.
  Size _magnifierSizeFor(MagnifierShape shape) => switch (shape) {
    MagnifierShape.circle => const Size(
      _kMagnifierDiameter,
      _kMagnifierDiameter,
    ),
    MagnifierShape.roundedSquare => const Size(
      _kMagnifierDiameter,
      _kMagnifierDiameter,
    ),
    MagnifierShape.wideRectangle => const Size(260.0, 160.0),
  };

  // Centre of the loupe for a finger at [focal] (both in viewport
  // coordinates): above the finger, flipped below it near the top edge, and
  // kept fully inside the viewport horizontally and vertically.
  Offset _magnifierCenterFor(Offset focal, Size viewport, Size loupeSize) {
    final double rx = loupeSize.width / 2;
    final double ry = loupeSize.height / 2;
    double cy = focal.dy - ry - _kMagnifierFingerGap;
    if (cy - ry < _kMagnifierEdgeMargin) {
      cy = focal.dy + ry + _kMagnifierFingerGap;
    }
    final double maxX = math.max(rx, viewport.width - rx);
    final double maxY = math.max(ry, viewport.height - ry);
    return Offset(
      focal.dx.clamp(rx, maxX).toDouble(),
      cy.clamp(ry, maxY).toDouble(),
    );
  }

  // The floating camera. It draws the current spread a second time - the same
  // widget tree the pager shows (so panel overlays and, via
  // _buildSinglePageWidget / _buildSpreadHalf, the HD sharpen filter come
  // along) - under the matrix
  //   translate(loupe centre) * scale(magnifierScale) * translate(-focal)
  //   * _transformationController.value
  // i.e. what is on screen right now (including any pinch zoom / pan),
  // magnified about the exact point under the finger.
  Widget _buildMagnifierLoupe(Size viewport, int virtualIndex) {
    final MagnifierShape shape = _pageLayout.magnifierShape;
    final Size loupeSize = _magnifierSizeFor(shape);
    final double rx = loupeSize.width / 2;
    final double ry = loupeSize.height / 2;
    final double scale = _pageLayout.magnifierScale;
    final bool isCircle = shape == MagnifierShape.circle;
    final BorderRadius? borderRadius = isCircle
        ? null
        : BorderRadius.circular(
      shape == MagnifierShape.roundedSquare ? 24.0 : 20.0,
    );

    final Widget page = SizedBox(
      width: viewport.width,
      height: viewport.height,
      child: Center(child: _buildVirtualPageContent(virtualIndex)),
    );
    return Positioned.fill(
      child: IgnorePointer(
        child: ListenableBuilder(
          listenable: Listenable.merge(<Listenable>[
            _magnifierFocalLocal,
            _transformationController,
          ]),
          child: page,
          builder: (BuildContext context, Widget? child) {
            final Offset focal = _magnifierFocalLocal.value;
            final Offset center = _magnifierCenterFor(
              focal,
              viewport,
              loupeSize,
            );
            final Matrix4 matrix = Matrix4.identity()
              ..translateByDouble(rx, ry, 0.0, 1.0)
              ..scaleByDouble(scale, scale, 1.0, 1.0)
              ..translateByDouble(-focal.dx, -focal.dy, 0.0, 1.0)
              ..multiply(_transformationController.value);

            final Widget content = ColoredBox(
              color: Colors.black,
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  OverflowBox(
                    alignment: Alignment.topLeft,
                    minWidth: viewport.width,
                    maxWidth: viewport.width,
                    minHeight: viewport.height,
                    maxHeight: viewport.height,
                    child: Transform(
                      transform: matrix,
                      alignment: Alignment.topLeft,
                      child: child,
                    ),
                  ),
                  const CustomPaint(
                    painter: _MagnifierCrosshairPainter(),
                  ),
                ],
              ),
            );

            return Stack(
              clipBehavior: Clip.none,
              children: <Widget>[
                Positioned(
                  left: center.dx - rx,
                  top: center.dy - ry,
                  width: loupeSize.width,
                  height: loupeSize.height,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: isCircle ? BoxShape.circle : BoxShape.rectangle,
                      borderRadius: borderRadius,
                      boxShadow: <BoxShadow>[
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.5),
                          blurRadius: 16,
                          offset: const Offset(0, 5),
                        ),
                      ],
                    ),
                    child: DecoratedBox(
                      position: DecorationPosition.foreground,
                      decoration: BoxDecoration(
                        shape: isCircle ? BoxShape.circle : BoxShape.rectangle,
                        borderRadius: borderRadius,
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.9),
                          width: 2.5,
                        ),
                      ),
                      child: isCircle
                          ? ClipOval(child: content)
                          : ClipRRect(
                        borderRadius: borderRadius!,
                        child: content,
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  // A zoom (animated panel focus, pinch or pan) has ended. The curl layer no
  // longer captures its snapshot at touch-down (see _kCaptureSnapshotOnTouchDown
  // in comic_page_curl_transition.dart), so it is refreshed here once the
  // picture has stopped moving: the reader is looking at the panel right now,
  // the cheapest moment for a full-page raster, and the next swipe then starts
  // from a texture that matches the screen.
  void _noteZoomSettled() {
    if (!_useCurl) return;
    _zoomSnapshotTimer?.cancel();
    _zoomSnapshotTimer = Timer(const Duration(milliseconds: 280), () {
      if (!mounted ||
          !_useCurl ||
          _suspendCurlForLayoutSwitch ||
          !_isPagerSettled) {
        return;
      }
      // Another zoom animation started meanwhile; its completion re-arms this.
      if (_animationController.isAnimating) return;
      _curlSnapshotTick.value++;
    });
  }

  // ---------------------------------------------------------------------------
  // Page layout (Settings > Reading > Page Layout)
  // ---------------------------------------------------------------------------

  PageLayoutController get _pageLayout => widget.pageLayoutController;

  void _onPageLayoutChanged() {
    if (!mounted) return;
    if (!_pageLayout.longPressMagnifier) _cancelMagnifier(rebuild: false);
    _splitMemo.clear();
    setState(() {
      // Re-frame the full-page view for the (possibly new) fit mode. Going
      // back to fit screen animates the old fit back to identity, which
      // _applyFullPageFit alone would skip. A manual zoom is left alone.
      if (_fullPagePosition != FullPagePosition.none && !_holdsManualZoom) {
        _animateToFullPage(instant: true);
      }
    });
  }

  // Where the current spread (one page, or both halves) is drawn at identity
  // zoom, in viewport coordinates.
  Rect? _spreadRect(Size vp) {
    final List<List<int>> layout = _getEffectiveLayout();
    if (layout.isEmpty) return null;
    final int v = _findVirtualPageIndex(_currentPage);
    if (v < 0 || v >= layout.length) return null;
    Rect? out;
    for (final int page in layout[v]) {
      final Rect? r = _pageRect(v, page, vp);
      if (r == null) continue;
      out = out == null ? r : out.expandToInclude(r);
    }
    return out;
  }

  // The resting transform of the full-page view for the chosen fit mode.
  //  fitScreen: identity (BoxFit.contain, the layout's own fit).
  //  fitWidth : page width = viewport width; if the page is taller than the
  //             viewport its top edge is aligned to the top.
  //  fitHeight: page height = viewport height; the page/spread is always
  //             centred horizontally, also when it is wider than the viewport.
  // Otherwise an axis on which the scaled page fits inside the viewport stays
  // centred, so a page that is already fully visible never gets pushed
  // off-centre.
  Matrix4 _fullPageMatrix(Size vp) {
    final PageFitMode mode = _pageLayout.pageFitMode;
    if (_wantsAfter || mode == PageFitMode.fitScreen || vp.isEmpty) {
      return Matrix4.identity();
    }
    final Rect? r = _spreadRect(vp);
    if (r == null || r.width <= 0 || r.height <= 0) return Matrix4.identity();

    final double scale =
        (mode == PageFitMode.fitWidth
                ? vp.width / r.width
                : vp.height / r.height)
            .clamp(1.0, 5.0)
            .toDouble();
    final double sw = r.width * scale;
    final double sh = r.height * scale;

    final double tx;
    if (mode == PageFitMode.fitHeight || sw <= vp.width + 0.5) {
      tx = (vp.width - sw) / 2.0 - r.left * scale;
    } else if (_isMangaMode) {
      tx = vp.width - r.right * scale; // right edge
    } else {
      tx = -r.left * scale; // left edge
    }
    final double ty = sh <= vp.height + 0.5
        ? (vp.height - sh) / 2.0 - r.top * scale
        : -r.top * scale; // top edge

    return Matrix4.identity()
      ..translateByDouble(tx, ty, 0.0, 1.0)
      ..scaleByDouble(scale, scale, 1.0, 1.0);
  }

  // The last resting transform _animateToFullPage aimed for. A controller
  // value equal to it is a page fit, not a manual zoom.
  Matrix4? _lastFitMatrix;

  bool _sameMatrix(Matrix4 a, Matrix4 b) {
    for (int i = 0; i < 16; i++) {
      if ((a.storage[i] - b.storage[i]).abs() > 0.01) return false;
    }
    return true;
  }

  // Remember Zoom is on and the current transform is the reader's own zoom
  // (pinch, pan or panel focus), not identity and not an automatic page fit.
  // Only such a zoom is carried across page turns.
  bool get _holdsManualZoom {
    if (!_pageLayout.rememberZoomAcrossPages) return false;
    final Matrix4 current = _transformationController.value;
    if (current.isIdentity()) return false;
    final Matrix4? fit = _lastFitMatrix;
    return fit == null || !_sameMatrix(current, fit);
  }

  // Fit width / fit height are applied on every page arrival, also with the
  // full-page step turned off (except when Full: After / Full: Both is active,
  // where full-page stops stay at true full-screen identity so double-page
  // back-to-back leaf curling works).
  bool get _autoFitOnArrival =>
      !_wantsAfter &&
          _pageLayout.pageFitMode != PageFitMode.fitScreen &&
          !_holdsManualZoom;

  // Puts a freshly arrived full-page view (no zoom animation ran for it) onto
  // the chosen fit. A carried-over manual zoom is left alone.
  void _applyFullPageFit() {
    if (!mounted || _fullPagePosition == FullPagePosition.none) return;
    if (_holdsManualZoom) return;
    if (_pageLayout.pageFitMode == PageFitMode.fitScreen) return;
    _animateToFullPage(instant: true);
  }

  void _resetZoomInstant({bool force = false}) {
    // Keep a manual zoom across page turns whenever Remember Zoom is turned
    // on. An automatic page fit is reset; the arrival re-fits the new page.
    if (!force && _holdsManualZoom) {
      _zoomResetPending = false;
      return;
    }
    if (!force && !_canChangeZoom) {
      // Mid-turn: the curl is peeling a snapshot of the zoomed page. The reset
      // is applied by _onPagerSettled; it also supersedes a parked panel zoom.
      _zoomResetPending = true;
      _deferredZoom = null;
      return;
    }
    _zoomResetPending = false;
    _animationController.stop();
    _syncSharpenWithMotion(); // stop() fires no status event
    _zoomAnimation = null;
    _transformationController.value = Matrix4.identity();
  }

  void _animateToFullPage({bool instant = false}) {
    if (!_canChangeZoom) {
      _deferredZoom = _DeferredZoom.fullPage(_currentPage, _layoutEpoch);
      return;
    }
    if (_zoomResetPending) _resetZoomInstant();
    _deferredZoom = null;
    final Size? viewport = _lastViewportSize;
    final Matrix4 beginMatrix = _transformationController.value;
    final Matrix4 endMatrix = viewport == null
        ? Matrix4.identity()
        : _fullPageMatrix(viewport);
    _lastFitMatrix = endMatrix.clone();

    if (instant) {
      _animationController.stop();
      _syncSharpenWithMotion(); // stop() fires no status event
      _zoomAnimation = null;
      _transformationController.value = endMatrix;
      _noteZoomSettled();
      return;
    }

    _zoomAnimation = Matrix4Tween(
      begin: beginMatrix,
      end: endMatrix,
    ).animate(_zoomCurve);

    _animationController.forward(from: 0.0);
  }

  // Zooms onto a panel of [_currentPage]
  void _focusOnPanel(ComicPanel panel, Size viewportSize) {
    if (viewportSize.width == 0 ||
        viewportSize.height == 0 ||
        _fullPagePosition != FullPagePosition.none)
      return;

    if (!_canChangeZoom) {
      // A turn is in flight (or the layout is being switched): zooming now
      // would change the page under a curl that is peeling its snapshot. Park
      // the request; _onPagerSettled replays it if the reader is still here.
      _deferredZoom = _DeferredZoom.focus(_currentPage, panel, _layoutEpoch);
      return;
    }
    // A reset that was parked mid-turn must land BEFORE this zoom starts, or
    // _onPagerSettled would reset it again right after it began.
    if (_zoomResetPending) _resetZoomInstant();
    _deferredZoom = null;

    final layout = _getEffectiveLayout();
    if (layout.isEmpty) return;
    final virtualIndex = _findVirtualPageIndex(_currentPage);
    final Rect? rect = _pageRect(virtualIndex, _currentPage, viewportSize);
    if (rect == null) return;

    final double containerW = viewportSize.width;
    final double containerH = viewportSize.height;

    final double panelScreenX = rect.left + (panel.x * rect.width);
    final double panelScreenY = rect.top + (panel.y * rect.height);
    final double panelScreenW = panel.width * rect.width;
    final double panelScreenH = panel.height * rect.height;

    final double scaleX = containerW / panelScreenW;
    final double scaleY = containerH / panelScreenH;

    double targetScale = (scaleX < scaleY ? scaleX : scaleY);
    targetScale = targetScale.clamp(1.0, 5.0);

    final double panelCenterX = panelScreenX + (panelScreenW / 2.0);
    final double panelCenterY = panelScreenY + (panelScreenH / 2.0);

    final double targetX = (containerW / 2.0) - (panelCenterX * targetScale);
    final double targetY = (containerH / 2.0) - (panelCenterY * targetScale);

    final Matrix4 beginMatrix = _transformationController.value;
    final Matrix4 endMatrix = Matrix4.identity()
      ..translateByDouble(targetX, targetY, 0.0, 1.0)
      ..scaleByDouble(targetScale, targetScale, 1.0, 1.0);

    _zoomAnimation = Matrix4Tween(
      begin: beginMatrix,
      end: endMatrix,
    ).animate(_zoomCurve);

    _animationController.forward(from: 0.0);
  }

  // ---------------------------------------------------------------------------
  // Navigation
  // ---------------------------------------------------------------------------

  // Shows a specific panel (possibly on the other page of the same spread)
  void _showPanel(_PanelRef ref, Size vp) {
    if (_navBusy || _suspendCurlForLayoutSwitch) return;
    setState(() {
      _currentPage = ref.page;
      _currentPanelIndex = ref.index;
      _fullPagePosition = FullPagePosition.none;
    });
    final panels = _panelsOf(ref.page);
    if (ref.index < panels.length) {
      _focusOnPanel(panels[ref.index], vp);
    }
  }

  // --- navigation lock --------------------------------------------------------
  //
  // _navBusy is released by whoever took the lock OR by a watchdog after
  // _navLockMax, whichever comes first. The token makes sure a late release from
  // an old transition can never clear the lock of a newer one.
  int _lockNav() {
    _navBusy = true;
    final int token = ++_navToken;
    _navWatchdog?.cancel();
    _navWatchdog = Timer(_navLockMax, () {
      if (_navToken != token) return;
      _navBusy = false;
      // The lock ran out on its own: a parked lookahead may go now.
      _flushParkedLookahead();
    });
    return token;
  }

  void _unlockNav(int token) {
    if (_navToken != token) return;
    _navWatchdog?.cancel();
    _navWatchdog = null;
    _navBusy = false;
    // The turn is over: hand a lookahead that was waiting for it back.
    _flushParkedLookahead();
  }

  /// Jumps to a physical comic page selected by the footer scrubber. The
  /// physical page is translated to the active virtual page/spread first.
  Future<void> _jumpToPhysicalPage(int requestedPage) async {
    if (_navBusy || _suspendCurlForLayoutSwitch || _pageCount <= 0) return;
    final int page = requestedPage.clamp(0, _pageCount - 1).toInt();
    final List<List<int>> layout = _getEffectiveLayout();
    if (layout.isEmpty) return;
    final int target = _findVirtualPageIndex(page)
        .clamp(0, layout.length - 1)
        .toInt();
    if (page == _currentPage && _safePagerPage()?.round() == target) {
      _footerPageValue.value = (page + 1).toDouble();
      return;
    }

    // The old position's lookahead is obsolete. The setState below moves the
    // detection focus, which drops its queued jobs from the service at once.
    _cancelPredictiveLookahead();
    _pendingArrivalSpread = -1;
    final int epoch = _layoutEpoch;
    final bool wasZoomed =
        !_transformationController.value.isIdentity() ||
        _animationController.isAnimating;
    // Decided before the zoom reset, which clears an automatic fit.
    final bool autoFit = _autoFitOnArrival;
    final int lock = _lockNav();
    try {
      _resetZoomInstant();
      if (mounted) {
        setState(() {
          _currentPage = page;
          _currentPanelIndex = 0;
          _fullPagePosition = autoFit
              ? FullPagePosition.beforeFirst
              : FullPagePosition.none;
        });
      }
      await WidgetsBinding.instance.endOfFrame.timeout(
        _frameGuard,
        onTimeout: () {},
      );
      if (!mounted || epoch != _layoutEpoch) return;
      if (_pageController.hasClients) {
        final int currentIndex = _safePagerPage()?.round() ?? target;
        final int distance = (currentIndex - target).abs();

        // If jumping far, use an instant jump to avoid cascading page curls.
        // If close by (1-2 spreads away), keep the smooth animation.
        if (distance > 2) {
          _pageController.jumpToPage(target);
        } else {
          // The curl peels a snapshot of the page the turn starts from; make
          // sure it is the un-zoomed page, not the zoomed panel it replaced.
          if (wasZoomed || _curlSnapshotDirty) {
            await _refreshCurlSnapshotForTurn(epoch);
            if (!mounted || epoch != _layoutEpoch) return;
          }
          if (_useCurl && distance == 1) {
            await _pageController
                .curlTurnBy(target - currentIndex, duration: _slideDuration)
                .timeout(_slideGuard, onTimeout: () => true);
          } else {
            await _pageController
                .animateToPage(
              target,
              duration: _slideDuration,
              curve: _pageTurnCurve,
            )
                .timeout(_slideGuard, onTimeout: () {});
          }
        }
      }
    } catch (e, st) {
      debugPrint('Footer page navigation failed: $e\n$st');
    } finally {
      _unlockNav(lock);
    }

    if (!mounted) return;
    _footerPageValue.value = (page + 1).toDouble();
    _schedulePrefetch(target);
    unawaited(_ensureSpreadPanels(layout[target]));
    // Fit width / fit height: land on the fitted full page instead of
    // auto-focusing the first panel. Parked until the pager settles.
    if (_fullPagePosition != FullPagePosition.none) {
      _applyFullPageFit();
      return;
    }
    final Size? viewport = _lastViewportSize;
    final List<ComicPanel> panels = _panelsOf(page);
    if (viewport != null && panels.isNotEmpty) {
      _focusOnPanel(panels[0], viewport);
    }
  }

  // Moves to another spread.
  //  atEnd == false -> arrive at the start (beforeFirst view or first panel)
  //  atEnd == true  -> arrive at the end (afterLast view or LAST panel; in a
  //                    double spread that is the last panel of the RIGHT page)
  //
  // The slide starts IMMEDIATELY from whatever is cached (plus the full-page
  // fallback). Detection of the new spread runs in the background; its result
  // arrives through setState and _finishArrival / _onPanelsArrived.
  Future<void> _goToSpread(
    int target, {
    required bool atEnd,
    required Size vp,
  }) async {
    if (_navBusy || _suspendCurlForLayoutSwitch) return;
    final layout = _getEffectiveLayout();
    if (target < 0 || target >= layout.length) return;

    final List<int> pages = layout[target];
    _pendingArrivalSpread = -1;

    // Everything that continues after an await belongs to this layout; a
    // layout switch in between must not be answered with indices of the old one.
    final int epoch = _layoutEpoch;
    final bool wasZoomed =
        !_transformationController.value.isIdentity() ||
        _animationController.isAnimating;

    int page = pages.first;
    int panelIdx = 0;
    FullPagePosition position = FullPagePosition.none;
    final bool panelsKnown = _allDetected(pages);
    // Decided before the zoom reset below, which clears an automatic fit.
    final bool autoFit = _autoFitOnArrival;

    final int lock = _lockNav();
    try {
      if (atEnd) {
        if (_wantsAfter || autoFit) {
          position = FullPagePosition.afterLast;
          page = pages.last;
          final panels = _panelsOf(page);
          panelIdx = panels.isEmpty ? 0 : panels.length - 1;
        } else {
          position = FullPagePosition.none;
          final seq = _cachedSequence(pages);
          if (seq.isEmpty) {
            page = pages.last;
            panelIdx = 0;
          } else {
            page = seq.last.page;
            panelIdx = seq.last.index;
          }
        }
      } else {
        position = (_wantsBefore || autoFit)
            ? FullPagePosition.beforeFirst
            : FullPagePosition.none;
        page = pages.first;
        panelIdx = 0;
      }

      _resetZoomInstant();
      setState(() {
        _currentPage = page;
        _currentPanelIndex = panelIdx;
        _fullPagePosition = position;
      });

      if (_pageController.hasClients) {
        // The curl peels a snapshot of the page the turn starts from. The zoom
        // was just reset to identity (and the panel dimming may have moved on),
        // so refresh the snapshot first instead of curling a stale picture.
        if (wasZoomed || _curlSnapshotDirty) {
          await _refreshCurlSnapshotForTurn(epoch);
          if (!mounted || epoch != _layoutEpoch) return;
        }
        final int currentIndex = _safePagerPage()?.round() ?? target;
        final int delta = target - currentIndex;
        if (_useCurl && delta.abs() == 1) {
          await _pageController
              .curlTurnBy(delta, duration: _slideDuration)
              .timeout(_slideGuard, onTimeout: () => true);
        } else {
          await _pageController
              .animateToPage(
            target,
            duration: _slideDuration,
            curve: _pageTurnCurve,
          )
              .timeout(_slideGuard, onTimeout: () {});
        }
      }
      if (!mounted || epoch != _layoutEpoch) return;

      final bool keepManualZoom = _holdsManualZoom;
      if (position == FullPagePosition.none && !keepManualZoom) {
        final panels = _panelsOf(page);
        if (panelIdx < panels.length) {
          // Gated: parked until the pager is settled if the slide guard fired
          // while the curl was still finishing.
          _focusOnPanel(panels[panelIdx], _lastViewportSize ?? vp);
        }
      }
      // beforeFirst / afterLast: identity is the full page for fit screen;
      // fit width / fit height (also forced by autoFit with the full-page step
      // off) and a carried manual zoom are handled here.
      if (position != FullPagePosition.none) _applyFullPageFit();
    } finally {
      _unlockNav(lock);
    }

    if (!mounted || epoch != _layoutEpoch) return;
    _schedulePrefetch(target);

    if (!panelsKnown) {
      _pendingArrivalSpread = target;
      // Both halves are queued together (equal priority in the service) ...
      unawaited(_ensureSpreadPanels(pages));
      // ... and the arrival is corrected as soon as the page that decides it
      // (first page going forward, last page going back) is detected.
      unawaited(
        _finishArrival(
          target: target,
          atEnd: atEnd,
          page: page,
          panelIdx: panelIdx,
          position: position,
          vp: vp,
          epoch: epoch,
        ),
      );
    }
  }

  // Corrects an arrival that used the full-page fallback: waits in the
  // background for the page that decides where the reader should be, then - only
  // if the reader is still exactly where the arrival left them - fixes the
  // panel index and zooms onto the real panel.
  Future<void> _finishArrival({
    required int target,
    required bool atEnd,
    required int page,
    required int panelIdx,
    required FullPagePosition position,
    required Size vp,
    required int epoch,
  }) async {
    try {
      if (epoch != _layoutEpoch) return;
      final layout = _getEffectiveLayout();
      if (target < 0 || target >= layout.length) return;
      final List<int> pages = layout[target];

      await _waitForPanels(<int>[
        atEnd ? pages.last : pages.first,
      ], _panelBackgroundCeiling);
      // This wait can be long. If the layout was switched meanwhile, `target`
      // is an index of the other layout: leave the new state alone.
      if (!mounted || epoch != _layoutEpoch) return;

      // The user moved on (tap, swipe, view toggle): leave their state alone.
      if (_findVirtualPageIndex(_currentPage) != target ||
          _currentPage != page ||
          _currentPanelIndex != panelIdx ||
          _fullPagePosition != position) {
        return;
      }

      int newPage = page;
      int newIdx = panelIdx;
      if (atEnd) {
        if (position == FullPagePosition.afterLast) {
          final panels = _panelsOf(page);
          newIdx = panels.isEmpty ? 0 : panels.length - 1;
        } else {
          final seq = _cachedSequence(pages);
          if (seq.isNotEmpty) {
            newPage = seq.last.page;
            newIdx = seq.last.index;
          }
        }
      }

      if (newPage != page || newIdx != panelIdx) {
        setState(() {
          _currentPage = newPage;
          _currentPanelIndex = newIdx;
        });
      }

      if (position == FullPagePosition.none) {
        final List<ComicPanel>? panels = _detectedPanelsCache.containsKey(newPage)
            ? _panelsOf(newPage)
            : null;
        if (panels != null && newIdx < panels.length) {
          _focusOnPanel(panels[newIdx], _lastViewportSize ?? vp);
        }
      }
    } finally {
      if (_pendingArrivalSpread == target) _pendingArrivalSpread = -1;
    }
  }

  // Gesture handlers below are synchronous and read ONLY the cache (plus the
  // full-page fallback). They never await detection.
  void _nextPanel(Size vp) {
    if (_navBusy || _suspendCurlForLayoutSwitch) return;
    final layout = _getEffectiveLayout();
    if (layout.isEmpty) return;

    final v = _findVirtualPageIndex(_currentPage);
    final seq = _cachedSequence(layout[v]);

    if (_fullPagePosition == FullPagePosition.beforeFirst) {
      // Leave the full-page view and enter the first panel
      if (seq.isNotEmpty) {
        _showPanel(seq.first, vp);
        return;
      }
    } else if (_fullPagePosition == FullPagePosition.afterLast) {
      // Leave the full-page view and go on to the next spread
      unawaited(_goToSpread(v + 1, atEnd: false, vp: vp));
      return;
    } else {
      final pos = _currentSeqPos(seq);
      if (seq.isNotEmpty && pos < seq.length - 1) {
        _showPanel(seq[pos + 1], vp);
        return;
      }
      // At the last panel of the spread
      if (_wantsAfter) {
        setState(() {
          _fullPagePosition = FullPagePosition.afterLast;
        });
        _animateToFullPage();
        return;
      }
    }

    unawaited(_goToSpread(v + 1, atEnd: false, vp: vp));
  }

  void _prevPanel(Size vp) {
    if (_navBusy || _suspendCurlForLayoutSwitch) return;
    final layout = _getEffectiveLayout();
    if (layout.isEmpty) return;

    final v = _findVirtualPageIndex(_currentPage);
    final pages = layout[v];
    final seq = _cachedSequence(pages);

    if (_fullPagePosition == FullPagePosition.afterLast) {
      // Leave the full-page view and return to the last panel
      if (seq.isNotEmpty) {
        _showPanel(seq.last, vp);
        return;
      }
    } else if (_fullPagePosition == FullPagePosition.beforeFirst) {
      // fall through: go to the previous spread
    } else {
      final pos = _currentSeqPos(seq);
      if (pos > 0) {
        _showPanel(seq[pos - 1], vp);
        return;
      }
      // At the first panel of the spread
      if (_wantsBefore) {
        setState(() {
          _currentPage = pages.first;
          _currentPanelIndex = 0;
          _fullPagePosition = FullPagePosition.beforeFirst;
        });
        _animateToFullPage();
        return;
      }
    }

    unawaited(_goToSpread(v - 1, atEnd: true, vp: vp));
  }

  // Called only for real user swipes on the PageView. Synchronous: the page is
  // on screen at once; panels that are not detected yet pop in later through
  // _onPanelsArrived.
  //
  // PageView reports the new page when the turn is HALF done, so the pager is
  // still moving here. The zoom reset and the panel zoom below are therefore
  // parked by _resetZoomInstant / _focusOnPanel and applied by
  // _onPagerSettled; the curl keeps peeling an unchanged page until then.
  void _arriveBySwipe(int virtualIndex) {
    final layout = _getEffectiveLayout();
    if (virtualIndex < 0 || virtualIndex >= layout.length) return;
    final pages = layout[virtualIndex];

    _pendingArrivalSpread = -1;
    // Decided before the zoom reset, which clears an automatic fit.
    final bool autoFit = _autoFitOnArrival;
    _resetZoomInstant();
    setState(() {
      _currentPage = pages.first;
      _currentPanelIndex = 0;
      _fullPagePosition = (_wantsBefore || autoFit)
          ? FullPagePosition.beforeFirst
          : FullPagePosition.none;
    });
    // Parked until the pager settles if the turn is still in flight.
    _applyFullPageFit();

    _schedulePrefetch(virtualIndex);

    // Already detected (e.g. prefetched): zoom immediately.
    final Size? vp = _lastViewportSize;
    final List<ComicPanel>? cached =
        _detectedPanelsCache.containsKey(pages.first)
        ? _panelsOf(pages.first)
        : null;
    final bool keepManualZoom = _holdsManualZoom;
    if (_fullPagePosition == FullPagePosition.none &&
        !keepManualZoom &&
        vp != null &&
        cached != null &&
        cached.isNotEmpty) {
      _focusOnPanel(cached.first, vp);
    }

    // Queue both halves together; results arrive via setState.
    unawaited(_ensureSpreadPanels(pages));
  }

  Future<void> _toggleSpreadView({bool preservePanel = false}) async {
    if (_navBusy || _suspendCurlForLayoutSwitch || !_layoutReady) return;
    // Nothing to switch to until the spread layout exists.
    if (!_isDoublePageView && _doubleLayout.isEmpty) return;

    _cancelPredictiveLookahead();
    _pendingArrivalSpread = -1;
    final int physicalPageToKeep = _currentPage;
    final int lock = _lockNav();
    try {
      // The layout switch outranks every pending zoom request: stop the zoom
      // animation, reset the controller even if a drag is still settling (the
      // jump below cancels it), and forget everything keyed to the old layout.
      _resetZoomInstant(force: true);
      _deferredZoom = null;
      _zoomResetPending = false;
      setState(() {
        // PageView indices are layout-relative. Freeze both curl painting and
        // user scrolling until the same physical page has a valid new index.
        _suspendCurlForLayoutSwitch = true;
        // Invalidates every async continuation that captured the old layout.
        _layoutEpoch++;
        _curlZoomedVirtual = null;
        // Null = "follow the current page" until the pager is settled again.
        _zoomOwnerVirtual = null;
        _isDoublePageView = !_isDoublePageView;
        unawaited(
          widget.readerBarController.setSpreadViewDouble(_isDoublePageView),
        );
        if (!preservePanel) {
          _currentPanelIndex = 0;
          _fullPagePosition = FullPagePosition.beforeFirst;
        }
      });

      // Do not continue after an arbitrary short timeout: doing so can expose
      // the new layout while PageController still points at the old index.
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;

      final List<List<int>> newLayout = _getEffectiveLayout();
      if (newLayout.isNotEmpty) {
        final int targetVirtual = _findVirtualPageIndex(physicalPageToKeep)
            .clamp(0, newLayout.length - 1)
            .toInt();
        bool positioned = false;

        // A PageView can need an extra frame to apply new itemCount/metrics.
        // Retry only frame/position synchronization; never animate through an
        // obsolete virtual index.
        for (int attempt = 0; attempt < 3 && mounted; attempt++) {
          if (!_pageController.hasClients) {
            await WidgetsBinding.instance.endOfFrame;
            continue;
          }

          final ScrollPosition position = _pageController.position;
          if (!position.hasViewportDimension || !position.hasContentDimensions) {
            await WidgetsBinding.instance.endOfFrame;
            continue;
          }

          _pageController.jumpToPage(targetVirtual);
          await WidgetsBinding.instance.endOfFrame;
          if (!mounted || !_pageController.hasClients) break;

          final double? actualPage = _safePagerPage();
          if (actualPage != null &&
              (actualPage - targetVirtual).abs() < 0.001) {
            positioned = true;
            break;
          }
        }

        if (!positioned && _pageController.hasClients) {
          // Last-resort PageController path: jumpToPage also records the
          // requested page when viewport dimensions are not ready yet.
          _pageController.jumpToPage(targetVirtual);
          await WidgetsBinding.instance.endOfFrame;
          final double? actualPage = _safePagerPage();
          positioned = actualPage != null &&
              (actualPage - targetVirtual).abs() < 0.001;
        }

        if (!positioned) {
          debugPrint(
            'Spread toggle: PageController could not confirm index '
            '$targetVirtual after frame synchronization.',
          );
        }
      }

      if (mounted && _currentPage != physicalPageToKeep) {
        setState(() {
          _currentPage = physicalPageToKeep;
          if (!preservePanel) _currentPanelIndex = 0;
        });
      }
    } catch (e, st) {
      debugPrint('Spread toggle failed: $e\n$st');
    } finally {
      if (mounted && _suspendCurlForLayoutSwitch) {
        // The curl widget resets its anchor and invalidates the old layout's
        // snapshots on this false -> true transition.
        setState(() => _suspendCurlForLayoutSwitch = false);
      }
      _unlockNav(lock);
    }
    if (!mounted) return;

    // The layout is live again: let the curl see the (identity) zoom state of
    // the new layout, hand the controller to the right page, and replay
    // nothing from the old layout (the epoch bump already dropped it).
    _onPagerSettled();

    final List<List<int>> layout = _getEffectiveLayout();
    if (layout.isEmpty) return;
    final int v = _findVirtualPageIndex(_currentPage)
        .clamp(0, layout.length - 1)
        .toInt();
    _schedulePrefetch(v);
    unawaited(_ensureSpreadPanels(layout[v]));
  }

  // Flips the reading direction without moving the reader: _currentPage and
  // _currentPanelIndex are never written here, so ReadingProgressTracker sees no
  // change and never records a reset or corrupted position.
  Future<void> _toggleMangaMode() async {
    if (_navBusy || _suspendCurlForLayoutSwitch) return;

    final bool next = !_isMangaMode;
    _cancelPredictiveLookahead();
    unawaited(widget.readerBarController.setMangaMode(next)); // saved at once

    // Layout still being measured: just flip the flag. _buildDoubleLayout
    // notices and builds for the new direction.
    if (!_layoutReady) {
      setState(() => _isMangaMode = next);
      return;
    }

    _pendingArrivalSpread = -1;
    final int keepPage = _currentPage;
    final int keepPanel = _currentPanelIndex;
    final int lock = _lockNav();
    try {
      // Same protocol as _toggleSpreadView: zoom to identity, drop parked work,
      // freeze curl + scrolling, invalidate async continuations of the old
      // layout.
      _resetZoomInstant(force: true);
      _deferredZoom = null;
      _zoomResetPending = false;
      setState(() {
        _suspendCurlForLayoutSwitch = true;
        _layoutEpoch++;
        _curlZoomedVirtual = null;
        _zoomOwnerVirtual = null;
      });

      // Compute first (isolate for long books), then swap flag + layout in ONE
      // setState so no frame ever sees a half-switched state.
      final List<List<int?>> newDouble = await _computeDoubleLayoutFor(next);
      if (!mounted) return;
      setState(() {
        _isMangaMode = next;
        _doubleLayout = newDouble;
        _doubleLayoutIsManga = next;
      });

      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;

      // Keep the pager on the same physical page. The curl is suspended, so
      // onPageChanged is ignored while jumping.
      final List<List<int>> newLayout = _getEffectiveLayout();
      if (newLayout.isNotEmpty) {
        final int targetVirtual = _findVirtualPageIndex(keepPage)
            .clamp(0, newLayout.length - 1)
            .toInt();
        bool positioned = false;

        for (int attempt = 0; attempt < 3 && mounted; attempt++) {
          if (!_pageController.hasClients) {
            await WidgetsBinding.instance.endOfFrame;
            continue;
          }

          final ScrollPosition position = _pageController.position;
          if (!position.hasViewportDimension || !position.hasContentDimensions) {
            await WidgetsBinding.instance.endOfFrame;
            continue;
          }

          _pageController.jumpToPage(targetVirtual);
          await WidgetsBinding.instance.endOfFrame;
          if (!mounted || !_pageController.hasClients) break;

          final double? actualPage = _safePagerPage();
          if (actualPage != null &&
              (actualPage - targetVirtual).abs() < 0.001) {
            positioned = true;
            break;
          }
        }

        if (!positioned && _pageController.hasClients) {
          _pageController.jumpToPage(targetVirtual);
          await WidgetsBinding.instance.endOfFrame;
        }
      }

      // Belt and braces: restore progress only if something moved it.
      if (mounted &&
          (_currentPage != keepPage || _currentPanelIndex != keepPanel)) {
        setState(() {
          _currentPage = keepPage;
          _currentPanelIndex = keepPanel;
        });
      }
    } catch (e, st) {
      debugPrint('Manga mode toggle failed: $e\n$st');
    } finally {
      if (mounted && _suspendCurlForLayoutSwitch) {
        // The curl widget re-anchors and drops old-direction textures on this
        // false -> true transition.
        setState(() => _suspendCurlForLayoutSwitch = false);
      }
      _unlockNav(lock);
    }
    if (!mounted) return;

    _onPagerSettled();

    // Snapshots were taken in the old direction: refresh the curl texture.
    _curlSnapshotDirty = true;
    if (_transformationController.value.isIdentity()) {
      _curlSnapshotTick.value++;
    }

    final List<List<int>> layout = _getEffectiveLayout();
    if (layout.isEmpty) return;
    final int v = _findVirtualPageIndex(_currentPage)
        .clamp(0, layout.length - 1)
        .toInt();
    _schedulePrefetch(v);
    unawaited(_ensureSpreadPanels(layout[v]));

    // The zoom was reset for the switch: put the camera back on the current
    // panel (looked up in the new order). Full-page views stay at identity.
    final Size? viewport = _lastViewportSize;
    if (viewport != null && _fullPagePosition == FullPagePosition.none) {
      final List<ComicPanel> panels = _panelsOf(_currentPage);
      if (_currentPanelIndex < panels.length) {
        _focusOnPanel(panels[_currentPanelIndex], viewport);
      }
    }
  }

  // Switches between the page curl and the plain horizontal swipe. The two
  // pagers are different widgets and a ScrollController must never be attached
  // to two scroll views at once, so each switch gives the new pager a fresh
  // PageController that opens on the current spread; the old controller is
  // disposed once its widget has left the tree. Reading position, panel and
  // zoom are untouched. Ignored while a turn, a drag or a layout switch runs.
  Future<void> _setTransitionMode(PageTransitionMode mode) async {
    if (mode == _transitionMode) return;
    if (_navBusy || _suspendCurlForLayoutSwitch || !_isPagerSettled) return;

    final int lock = _lockNav();
    PageController? retired;
    try {
      final int? virtual = _currentVirtualOrNull();
      final PageController old = _pageController;
      _detachPagerListener();
      _pageController = PageController(initialPage: virtual ?? 0);
      retired = old;
      _attachPagerListener();
      _lastSettledVirtual = virtual;
      _swipeTurnSoundFired = false;

      setState(() {
        _transitionMode = mode;
        unawaited(widget.readerBarController.setTransitionMode(mode));

        // Swipe turns are silent. `muted` is runtime-only, so the user's saved
        // sound on/off choice is never overwritten by switching transitions.
        if (mode == PageTransitionMode.swipe) {
          _pageSoundEnabled = false;
          _pageTurnSound.muted = true;
        } else {
          _pageTurnSound.muted = false;
          _pageSoundEnabled = _pageTurnSound.enabled;
        }
      });
      await WidgetsBinding.instance.endOfFrame;
    } catch (e, st) {
      debugPrint('Transition switch failed: $e\n$st');
    } finally {
      retired?.dispose();
      _unlockNav(lock);
    }
    if (!mounted) return;

    // A freshly built curl layer has no snapshot of the page yet.
    if (_useCurl) {
      _curlSnapshotDirty = true;
      if (_transformationController.value.isIdentity()) {
        _curlSnapshotTick.value++;
      }
    }
    _onPagerSettled();
  }

  // 6-zone tap handler (2 rows x 3 columns, actions from Settings > Gestures)
  void _handleScreenTap(TapUpDetails details, Size viewportSize) {
    if (_suspendCurlForLayoutSwitch) return;
    if (_edgeTapHandled) {
      _edgeTapHandled = false;
      return;
    }
    final TapZoneAction action = _tapActionAt(
      details.localPosition,
      viewportSize,
    );

    // Back / Forward zones are handled on finger-up (see _onReaderPointerUp).
    if (_useInstantEdgeTaps && _isStepAction(action)) return;

    _performTapAction(action, viewportSize);
  }

  // ---------------------------------------------------------------------------
  // Edge-swipe brightness
  // ---------------------------------------------------------------------------

  void _onBrightnessDragStart(double viewportHeight) {
    _brightnessViewportHeight = viewportHeight <= 0 ? 1 : viewportHeight;
    _brightnessDragDy = 0;
    _brightnessBase = null;
    _brightnessDragActive = true;
    _brightnessHudTimer?.cancel();
    _brightnessHudVisible.value = true;
    final int session = ++_brightnessSession;
    unawaited(_beginBrightnessDrag(session));
  }

  // The starting value comes from the window; until it arrives the drag
  // distance is only accumulated, so no movement is lost.
  Future<void> _beginBrightnessDrag(int session) async {
    double base = _brightnessOverride ?? 0.5;
    try {
      final double? current = await _kReaderChannel.invokeMethod<double>(
        'getScreenBrightness',
      );
      if (current != null && current.isFinite) {
        base = current.clamp(0.0, 1.0).toDouble();
      }
    } catch (e) {
      debugPrint('getScreenBrightness failed: $e');
    }
    if (!mounted || session != _brightnessSession) return;
    _brightnessBase = base;
    _brightnessLevel.value = base;
    _applyBrightnessDrag();
  }

  void _onBrightnessDragUpdate(double dy) {
    _brightnessDragDy = dy;
    _applyBrightnessDrag();
  }

  void _applyBrightnessDrag() {
    final double? base = _brightnessBase;
    if (base == null) return;
    // Up (negative dy) brightens.
    final double value =
        (base - _brightnessDragDy / (_brightnessViewportHeight * _kBrightnessDragRange))
            .clamp(0.01, 1.0)
            .toDouble();
    _brightnessLevel.value = value;
    if ((value - _lastSentBrightness).abs() < 0.004 &&
        value > 0.01 &&
        value < 1.0) {
      return;
    }
    _lastSentBrightness = value;
    _brightnessOverride = value;
    unawaited(_setWindowBrightness(value));
  }

  void _onBrightnessDragEnd() {
    _brightnessDragActive = false;
    if (mounted) setState(() {});
    _brightnessHudTimer?.cancel();
    _brightnessHudTimer = Timer(_kBrightnessHudHold, () {
      if (mounted) _brightnessHudVisible.value = false;
    });
  }

  Widget _buildBrightnessHud() {
    return Positioned.fill(
      child: IgnorePointer(
        child: Align(
          alignment: const Alignment(0, -0.55),
          child: ValueListenableBuilder<bool>(
            valueListenable: _brightnessHudVisible,
            builder: (BuildContext context, bool visible, Widget? _) {
              return AnimatedOpacity(
                opacity: visible ? 1.0 : 0.0,
                duration: const Duration(milliseconds: 250),
                child: ValueListenableBuilder<double>(
                  valueListenable: _brightnessLevel,
                  builder: (BuildContext context, double level, Widget? _) {
                    return DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.6),
                        borderRadius: BorderRadius.circular(28),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 12,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            const Icon(
                              Icons.brightness_6_rounded,
                              color: Colors.white,
                              size: 22,
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: 44,
                              child: Text(
                                '${(level * 100).round()}%',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 15,
                                  fontWeight: FontWeight.w600,
                                  decoration: TextDecoration.none,
                                ),
                              ),
                            ),
                            SizedBox(
                              width: 120,
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(4),
                                child: LinearProgressIndicator(
                                  value: level,
                                  minHeight: 6,
                                  backgroundColor: Colors.white24,
                                  valueColor: const AlwaysStoppedAnimation<Color>(
                                    Colors.white,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  // Double-tap: zoom into the tapped panel, or return to the full page view
  void _handleDoubleTap(Offset localPos, Size viewportSize) {
    if (_navBusy || _suspendCurlForLayoutSwitch) return;

    // Taps in Back / Forward zones are navigation taps (see
    // _onReaderPointerUp); a quick second tap there steps on again instead of
    // zooming.
    if (_useInstantEdgeTaps &&
        _isStepAction(_tapActionAt(localPos, viewportSize))) {
      return;
    }

    // Consume Tap 2's pointer so its upcoming PointerUpEvent does not fire
    // _onReaderPointerUp after _showPanel switches out of full-page mode, and
    // cancel any pending magnifier hold started by Tap 2's pointer-down.
    _tapPointer = null;
    _cancelMagnifier(rebuild: false);

    // Zoomed in (pinch or panel): double-tap returns to the full page. A page
    // already resting on its fit width / fit height is not "zoomed in"; a
    // double-tap there falls through and focuses the tapped panel instead of
    // re-applying the same fit forever.
    final Matrix4 current = _transformationController.value;
    final Matrix4? fit = _lastFitMatrix;
    final bool restingOnFit = fit != null && _sameMatrix(current, fit);
    if (_fullPagePosition == FullPagePosition.none &&
        current != Matrix4.identity() &&
        !restingOnFit) {
      setState(() {
        _fullPagePosition =
        (_wantsBefore || _pageLayout.pageFitMode != PageFitMode.fitScreen)
            ? FullPagePosition.beforeFirst
            : FullPagePosition.none;
      });
      _animateToFullPage();
      return;
    }

    final layout = _getEffectiveLayout();
    if (layout.isEmpty) return;
    final virtualIndex = _findVirtualPageIndex(_currentPage);

    for (final page in layout[virtualIndex]) {
      final Rect? rect = _pageRect(virtualIndex, page, viewportSize);
      if (rect == null || !rect.contains(localPos)) continue;

      final double nx = (localPos.dx - rect.left) / rect.width;
      final double ny = (localPos.dy - rect.top) / rect.height;

      final List<ComicPanel> panels = _panelsForPainting(page);
      for (int i = 0; i < panels.length; i++) {
        final p = panels[i];
        if (nx >= p.x &&
            nx <= p.x + p.width &&
            ny >= p.y &&
            ny <= p.y + p.height) {
          _showPanel(_PanelRef(page, _firstStepOf(page, i)), viewportSize);
          return;
        }
      }
      return;
    }
  }

  // ---------------------------------------------------------------------------
  // Page curl
  // ---------------------------------------------------------------------------

  // Paper rect of a spread/page inside the viewport, for the page-curl effect.
  // Read-only: only calls _pageRect / _getEffectiveLayout, never changes state.
  // While a panel is zoomed in, the zoomed content fills the viewport, so the
  // whole viewport is the sheet.
  Rect? _curlPaperRect(int virtualIndex, Size vp) {
    final layout = _getEffectiveLayout();
    if (virtualIndex < 0 || virtualIndex >= layout.length) return null;

    // _curlZoomedVirtual is frozen while a turn is in flight (see
    // _refreshCurlZoomState), so this answer cannot change halfway through a
    // turn when the swipe arrival resets the zoom or moves _currentPage.
    final bool isZoomedNow = _isPagerSettled &&
        virtualIndex == _currentVirtualOrNull() &&
        !_transformationController.value.isIdentity();
    if (virtualIndex == _curlZoomedVirtual || isZoomedNow) {
      return Offset.zero & vp;
    }

    Rect? paper;
    for (final page in layout[virtualIndex]) {
      final Rect? r = _pageRect(virtualIndex, page, vp);
      if (r == null) continue;
      paper = paper == null ? r : paper.expandToInclude(r);
    }
    return paper;
  }

  // Per-page rects of a two-page spread, so the curl can peel ONE page like a
  // book leaf instead of the whole spread. Read-only: only calls _pageRect and
  // the layout helpers, never changes state.
  // Returns null (-> whole-sheet curl via _curlPaperRect) for single-page mode,
  // wide single-page spreads, and while a panel is zoomed in.
  ComicCurlLeaves? _curlLeaves(int virtualIndex, Size vp) {
    if (!_isDoublePageView) return null;
    if (virtualIndex < 0 || virtualIndex >= _doubleLayout.length) {
      return null;
    }

    // Preserve whole-viewport curling while the active spread is zoomed (frozen
    // while a turn is in flight, see _curlPaperRect).
    final bool isZoomedNow = _isPagerSettled &&
        virtualIndex == _currentVirtualOrNull() &&
        !_transformationController.value.isIdentity();
    if (virtualIndex == _curlZoomedVirtual || isZoomedNow) {
      return null;
    }

    final List<int?> spread = _doubleLayout[virtualIndex];

    // Wide single-page spread: virtually split the fitted page into
    // two balanced leaves, with the hinge at the page's center.
    if (spread.length == 1) {
      final int? page = spread.single;
      if (page == null) return null;

      final Rect? pageRect = _pageRect(virtualIndex, page, vp);
      if (pageRect == null || pageRect.isEmpty) return null;

      // Align the shared virtual spine to the device-pixel grid. A fractional
      // centre can quantize differently in the two half-leaf meshes and show
      // up as a seam that shakes during wide-page curls.
      final double dpr =
          (MediaQuery.maybeOf(context)?.devicePixelRatio ?? 1.0)
              .clamp(1.0, 4.0)
              .toDouble();
      final double spineInset =
          math.min(1.0 / dpr, pageRect.width / 4.0);
      final double minSpine = pageRect.left + spineInset;
      final double maxSpine = pageRect.right - spineInset;
      final double alignedSpine =
          (pageRect.center.dx * dpr).roundToDouble() / dpr;
      final double spineX = alignedSpine.clamp(minSpine, maxSpine).toDouble();

      final Rect left = Rect.fromLTRB(
        pageRect.left,
        pageRect.top,
        spineX,
        pageRect.bottom,
      );

      final Rect right = Rect.fromLTRB(
        spineX,
        pageRect.top,
        pageRect.right,
        pageRect.bottom,
      );

      if (left.isEmpty || right.isEmpty) return null;

      return ComicCurlLeaves(left: left, right: right);
    }

    // Standard two-page spread: retain the existing per-page geometry.
    if (spread.length != 2) return null;

    final int? a = spread[0];
    final int? b = spread[1];
    // Unpaired page [i, null] (LTR last page, manga cover): real page on the
    // left, blank placeholder leaf of equal size on the right.
    if (b == null) {
      if (a == null) return null;
      final Rect? pageLeft = _pageRect(virtualIndex, a, vp);
      if (pageLeft == null || pageLeft.isEmpty) return null;
      return ComicCurlLeaves(
        left: pageLeft,
        right: Rect.fromLTRB(
          pageLeft.right,
          pageLeft.top,
          pageLeft.right + pageLeft.width,
          pageLeft.bottom,
        ),
      );
    }

    final Rect? right = _pageRect(virtualIndex, b, vp);
    if (right == null || right.isEmpty) return null;

    // Preserve the blank left-page placeholder behavior.
    final Rect left =
        (a != null ? _pageRect(virtualIndex, a, vp) : null) ??
            Rect.fromLTRB(
              right.left - right.width,
              right.top,
              right.left,
              right.bottom,
            );

    if (left.isEmpty) return null;

    return ComicCurlLeaves(left: left, right: right);
  }

  // ---------------------------------------------------------------------------
  // Reading progress (save / restore)
  // ---------------------------------------------------------------------------

  // Every navigation path (_showPanel, _goToSpread, _arriveBySwipe, ...) changes
  // _currentPage / _currentPanelIndex inside setState, so hooking setState
  // catches all of them without touching any navigation code. The tracker
  // ignores calls where nothing changed and debounces the actual write.
  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    _reportProgress();
    _reportReadingStats();
    // Same trick for the lazy window: whenever the page changes, move the
    // detection focus and the resident-page window with it.
    _syncFocus();
    // And for the curl: anything that changes how the settled page looks
    // invalidates the raster snapshot the curl peels.
    _syncCurlSignature();
    // And for the predictive pre-detection: stepping to a panel near the end
    // of the view (or landing on a short view) warms the next spread. It only
    // schedules background work; nothing here waits.
    _syncPredictiveLookahead();
  }

  void _reportProgress() {
    if (!_progressTrackingEnabled) return;
    _progress?.update(_currentPage, _currentPanelIndex);
  }

  List<int> _currentStatsPages() {
    final List<List<int>> layout = _getEffectiveLayout();
    if (layout.isEmpty) return const <int>[];
    final int v = _findVirtualPageIndex(_currentPage);
    if (v < 0 || v >= layout.length) return const <int>[];
    return List<int>.of(layout[v]);
  }

  void _armStatsStartTimer() {
    _statsStartTimer?.cancel();
    _statsStartTimer = Timer(_kStatsSessionDelay, _commitOpeningStats);
  }

  void _commitOpeningStats() {
    _statsStartTimer = null;
    if (!mounted ||
        !_statsSessionActive ||
        _statsSessionCommitted ||
        !_isEngineReady ||
        _comicSwitchStarted ||
        _pageCount <= 0) {
      return;
    }
    if (_suspendCurlForLayoutSwitch) {
      _statsStartTimer = Timer(
        const Duration(milliseconds: 250),
        _commitOpeningStats,
      );
      return;
    }
    final AppLifecycleState? lifecycle =
        WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      return;
    }
    final ComicIdentity? comic = widget.comic;
    final ReadingStatsService? stats = ReadingStatsService.maybeInstance;
    if (comic == null || stats == null) return;

    final List<int> pages = _currentStatsPages();
    if (pages.isEmpty) return;

    _statsSessionCommitted = true;
    _lastStatsDouble = _isDoublePageView;
    _lastStatsPages = pages;
    _recordStatsPages(stats, comic, pages);
  }

  void _recordStatsPages(
      ReadingStatsService stats,
      ComicIdentity comic,
      List<int> pages,
      ) {
    stats.recordPagesRead(pages.length, pageIndexes: pages);

    if (pages.contains(_pageCount - 1)) {
      final String cleanTitle = _comicDisplayTitle(widget.title ?? comic.title);
      stats.recordCompletion(
        comicId: comic.id,
        title: cleanTitle.isEmpty ? comic.title : cleanTitle,
        pageCount: _pageCount,
      );
    }
  }

  void _startReadingStats() {
    final ComicIdentity? comic = widget.comic;
    final ReadingStatsService? stats = ReadingStatsService.maybeInstance;
    if (comic == null || stats == null || _pageCount <= 0) return;

    final String cleanTitle = _comicDisplayTitle(widget.title ?? comic.title);
    stats.startSession(
      comicId: comic.id,
      title: cleanTitle.isEmpty ? comic.title : cleanTitle,
      pageCount: _pageCount,
    );
    _statsSessionActive = true;
    _statsSessionCommitted = false;
    _lastStatsDouble = _isDoublePageView;
    final List<int> opening = _currentStatsPages();
    _openingStatsPages = opening;
    _lastStatsPages = opening;

    final AppLifecycleState? lifecycle =
        WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      stats.pauseSession();
    } else {
      _armStatsStartTimer();
    }
  }

  bool _samePageSet(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (final int page in a) {
      if (!b.contains(page)) return false;
    }
    return true;
  }

  void _reportReadingStats() {
    if (!_statsSessionActive ||
        !_isEngineReady ||
        _suspendCurlForLayoutSwitch ||
        _comicSwitchStarted ||
        _pageCount <= 0) {
      return;
    }
    final ComicIdentity? comic = widget.comic;
    final ReadingStatsService? stats = ReadingStatsService.maybeInstance;
    if (comic == null || stats == null) return;

    final List<int> pages = _currentStatsPages();
    if (pages.isEmpty) return;

    if (!_statsSessionCommitted) {
      // Ignore carried spread-view or manual Single/Double layout switches on
      // the opening page before reading has started.
      if (_openingStatsPages.isEmpty || _isDoublePageView != _lastStatsDouble) {
        _lastStatsDouble = _isDoublePageView;
        _openingStatsPages = pages;
        _lastStatsPages = pages;
        return;
      }
      if (_samePageSet(pages, _openingStatsPages)) return;
      _statsStartTimer?.cancel();
      _statsStartTimer = null;
      _statsSessionCommitted = true;
    } else {
      _lastStatsDouble = _isDoublePageView;
      if (_samePageSet(pages, _lastStatsPages)) return;
    }

    _lastStatsPages = pages;
    _recordStatsPages(stats, comic, pages);
  }

  Future<void> _flushReadingStats() async {
    if (!_statsSessionActive) return;
    final ReadingStatsService? stats = ReadingStatsService.maybeInstance;
    if (stats == null) return;
    try {
      await stats.flushSession();
    } catch (e, st) {
      debugPrint('Reading stats flush failed: $e\n$st');
    }
  }

  Future<void> _endReadingStats() async {
    _statsStartTimer?.cancel();
    _statsStartTimer = null;
    if (!_statsSessionActive) return;
    _statsSessionActive = false;
    _statsSessionCommitted = false;
    _openingStatsPages = const <int>[];
    _lastStatsPages = const <int>[];
    final ReadingStatsService? stats = ReadingStatsService.maybeInstance;
    if (stats == null) return;
    try {
      await stats.endSession();
    } catch (e, st) {
      debugPrint('Reading stats end failed: $e\n$st');
    }
  }

  // Non-blocking: starts the write and returns. Safe to call repeatedly (the
  // tracker coalesces overlapping flushes and skips them when nothing changed).
  Future<void> _flushProgress() async {
    final ReadingProgressTracker? tracker = _progress;
    if (tracker == null) return;
    try {
      await tracker.flush();
    } catch (e, st) {
      debugPrint('Progress flush failed: $e\n$st');
    }
  }

  void _syncMusicWithLifecycle(AppLifecycleState state) {
    unawaited(
      state == AppLifecycleState.resumed
          ? widget.backgroundMusic.resumeFromBackground()
          : widget.backgroundMusic.pauseForBackground(),
    );
  }

  // Android may kill a backgrounded app without calling dispose(), so write now.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _syncMusicWithLifecycle(state);
    if (state == AppLifecycleState.resumed) {
      if (_statsSessionActive) {
        ReadingStatsService.maybeInstance?.resumeSession();
        if (!_statsSessionCommitted) _armStatsStartTimer();
      }
    } else {
      unawaited(_progress?.flush());
      if (_statsSessionActive) {
        _statsStartTimer?.cancel();
        _statsStartTimer = null;
        final ReadingStatsService? stats = ReadingStatsService.maybeInstance;
        if (stats != null) {
          stats.pauseSession();
          unawaited(stats.flushSession());
        }
      }
      // A pointer-up that never arrives must not leave a stale finger behind.
      _downPointers.clear();
      _tapPointer = null;
      _cancelMagnifier();
    }
  }

  // The OS is short of memory: release everything that can be rebuilt. The
  // framework already clears the ImageCache; this also drops the encoded bytes
  // of every page outside the current spread (they are re-read on demand when
  // their page is built again).
  @override
  void didHaveMemoryPressure() {
    if (!mounted || !_isEngineReady) return;
    final List<List<int>> layout = _getEffectiveLayout();
    if (layout.isEmpty) return;
    final int virtual = _findVirtualPageIndex(_currentPage);
    if (virtual < 0 || virtual >= layout.length) return;
    final Set<int> keep = layout[virtual].toSet();
    final List<int> drop = _pageBytes.keys
        .where((int page) => !keep.contains(page))
        .toList();
    for (final int page in drop) {
      final Uint8List? bytes = _pageBytes.remove(page);
      if (bytes != null) unawaited(_pageImageProvider(page, bytes).evict());
      _pageProviders.remove(page);
    }
  }

  // Second half of the restore (the page itself was applied before the first
  // build): validates the panel index and zooms onto the saved panel.
  // Progress tracking is already on (see _bootstrap); a clamped panel index
  // below is reported through setState like any other change.
  Future<void> _finishProgressRestore(ReadingProgress? saved) async {
    try {
      if (saved != null && _pageCount > 0) {
        final int page = _currentPage;
        await _ensurePanels(page);
        if (!mounted) return;
        // Saved panel indices refer to the current reading order.
        final List<ComicPanel> panels = _panelsOf(page);

        // Panel count may differ from when the position was saved
        if (panels.isNotEmpty && _currentPanelIndex >= panels.length) {
          setState(() => _currentPanelIndex = panels.length - 1);
        }

        await WidgetsBinding
            .instance
            .endOfFrame; // viewport is measured by then
        if (!mounted) return;

        final Size? vp = _lastViewportSize;
        if (vp != null &&
            !_navBusy &&
            _currentPage == page &&
            _fullPagePosition == FullPagePosition.none &&
            _currentPanelIndex < panels.length) {
          _focusOnPanel(panels[_currentPanelIndex], vp);
        }
      }
    } catch (e, st) {
      debugPrint('Error restoring reading position: $e\n$st');
    }
    // (Tracking was already switched on in _bootstrap; a clamped panel index
    // above went through setState and is reported like any other change.)
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    // The customizer dialog lives in its own route: tell it (after this frame)
    // that the reader's state may have changed.
    if (_barCustomizerOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _barCustomizerOpen) _barCustomizerRefresh.value++;
      });
    }

    final effectiveLayout = _getEffectiveLayout();
    final int currentVirtual = effectiveLayout.isEmpty
        ? 0
        : _findVirtualPageIndex(_currentPage);

    // The shared TransformationController belongs to the page the pager is
    // settled on. While a turn is in flight it stays with the page being
    // peeled (the field keeps the last settled owner), so the curl never sees
    // that page's live content lose its zoom halfway through the turn.
    if (!_suspendCurlForLayoutSwitch && _isPagerSettled) {
      _zoomOwnerVirtual = currentVirtual;
    }
    final int zoomOwner = _zoomOwnerVirtual ?? currentVirtual;

    return PopScope(
      canPop: true,
      // Back button, back gesture or AppBar arrow: start saving before the
      // route animates away.
      onPopInvokedWithResult: (bool didPop, Object? result) {
        unawaited(_flushProgress());
      },
      child: Scaffold(
      backgroundColor: Colors.black,
      body: !_isEngineReady
          ? const Center(child: CircularProgressIndicator())
          : LayoutBuilder(
              builder: (context, constraints) {
                _lastViewportSize = constraints.biggest;
                return Stack(
                  children: [
                    RawGestureDetector(
                      behavior: HitTestBehavior.translucent,
                      gestures: (widget.gestureController.brightnessEdge ==
                                  BrightnessSwipeEdge.none ||
                              _magnifierActive)
                          ? const <Type, GestureRecognizerFactory>{}
                          : <Type, GestureRecognizerFactory>{
                              _EdgeBrightnessDragRecognizer:
                                  GestureRecognizerFactoryWithHandlers<
                                    _EdgeBrightnessDragRecognizer
                                  >(
                                    () => _EdgeBrightnessDragRecognizer(),
                                    (_EdgeBrightnessDragRecognizer g) {
                                      g
                                        ..edge = widget
                                            .gestureController
                                            .brightnessEdge
                                        ..viewportWidth = constraints.maxWidth
                                        ..edgeBand = _kBrightnessEdgeBand
                                        ..captureSlop = _kBrightnessCaptureSlop
                                        ..onStart = () {
                                          _onBrightnessDragStart(
                                            constraints.maxHeight,
                                          );
                                        }
                                        ..onUpdate = _onBrightnessDragUpdate
                                        ..onEnd = _onBrightnessDragEnd;
                                    },
                                  ),
                            },
                      child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapUp: (details) {
                        // The release of a magnifier hold is not a tap.
                        if (_suppressTapAfterMagnifier) {
                          _suppressTapAfterMagnifier = false;
                          return;
                        }
                        _handleScreenTap(details, constraints.biggest);
                      },
                      onDoubleTapDown: (details) => _handleDoubleTap(
                        details.localPosition,
                        constraints.biggest,
                      ),
                      child: Listener(
                        behavior: HitTestBehavior.translucent,
                        onPointerDown: _onReaderPointerDown,
                        onPointerMove: _onReaderPointerMove,
                        onPointerUp: (PointerUpEvent event) =>
                            _onReaderPointerUp(event, constraints.biggest),
                        onPointerCancel: _onReaderPointerCancel,
                        child: _useCurl
                            ? ComicCurlPageView.builder(
                                controller: _pageController,
                                reverse: _isMangaMode,
                                snapshotController: _curlSnapshot,
                                snapshotInvalidator: _curlSnapshotTick,
                                enabled: !_suspendCurlForLayoutSwitch,
                                // Drags that start while a programmatic transition is running are swallowed
                                isInteractionBlocked: () =>
                                    _navBusy ||
                                    _suspendCurlForLayoutSwitch ||
                                    _brightnessDragActive ||
                                    _magnifierActive,
                                paperRectBuilder: _curlPaperRect,
                                leavesBuilder: _curlLeaves,
                                // A layout-relative index must not change while the
                                // controller is being remapped to the new layout.
                                physics: _pagerPhysics,
                                // Speed-scaled turn time for taps and swipe-release settles.
                                turnDuration: _slideDuration,
                                // In spread mode, never show the single-page mirrored
                                // ghost if a transient geometry lookup misses a leaf.
                                // A plain paper fallback is preferable to the wrong art.
                                ghostBackFace: !_isDoublePageView,
                                backFaceBuilder: (context, virtualIndex) {
                                  if (virtualIndex < 0 ||
                                      virtualIndex >= effectiveLayout.length) {
                                    return const SizedBox.shrink();
                                  }
                                  // This is a static duplicate of the adjacent spread:
                                  // it must not attach the reader's shared zoom
                                  // TransformationController to a second viewer.
                                  return Center(
                                    child: _buildVirtualPageContent(
                                      virtualIndex,
                                      forCurlBackFace: true,
                                    ),
                                  );
                                },
                                itemCount: effectiveLayout.length,
                                onPageTurnStarted: _onCurlPageTurnStarted,
                                onPageChanged: _onPagerPageChanged,
                                itemBuilder: (context, virtualIndex) =>
                                    _buildPagerItem(virtualIndex, zoomOwner),
                              )
                            // Plain horizontal slide: same controller type, same
                            // physics, same page content and zoom ownership.
                            : PageView.builder(
                                controller: _pageController,
                                reverse: _isMangaMode,
                                physics: _pagerPhysics,
                                itemCount: effectiveLayout.length,
                                onPageChanged: _onPagerPageChanged,
                                itemBuilder: (context, virtualIndex) =>
                                    _buildPagerItem(virtualIndex, zoomOwner),
                              ),
                      ),
                    ),
                    ),
                    if (_magnifierActive && effectiveLayout.isNotEmpty)
                      _buildMagnifierLoupe(
                        constraints.biggest,
                        currentVirtual,
                      ),
                    _buildBrightnessHud(),
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: _buildHeader(),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: _buildBottomBar(),
                    ),
                  ],
                );
              },
            ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Pager helpers shared by the page curl and the horizontal swipe
  // ---------------------------------------------------------------------------

  ScrollPhysics get _pagerPhysics =>
      (_isScreenLocked || _suspendCurlForLayoutSwitch || _magnifierActive)
          ? const NeverScrollableScrollPhysics()
          : _ReaderPagerPhysics(
        parent: const BouncingScrollPhysics(),
        turnSpeed: _pageTurnSpeed,
      );

  void _onPagerPageChanged(int virtualIndex) {
    // Programmatic navigation and layout remapping already own the reader
    // state; ignore transient indices.
    if (_navBusy || _suspendCurlForLayoutSwitch) return;
    if (_findVirtualPageIndex(_currentPage) == virtualIndex) return;
    _arriveBySwipe(virtualIndex);
  }

  Widget _buildPagerItem(int virtualIndex, int zoomOwner) {
    // Only the interactive foreground page owns the shared controller. The
    // curl's backFaceBuilder renders a separate static copy without an
    // InteractiveViewer.
    final TransformationController? controller = virtualIndex == zoomOwner
        ? _transformationController
        : null;
    final Key key = ValueKey('${_isDoublePageView ? 'd' : 's'}$virtualIndex');
    return Center(
      child: InteractiveViewer(
        key: key,
        transformationController: controller,
        minScale: 1.0,
        maxScale: 5.0,
        // The loupe owns the finger while it is up.
        panEnabled: !_magnifierActive,
        scaleEnabled: !_magnifierActive,
        // Pinch / pan finished: refresh the curl snapshot once it settles.
        onInteractionEnd: controller == null
            ? null
            : (ScaleEndDetails details) => _noteZoomSettled(),
        child: Center(child: _buildVirtualPageContent(virtualIndex)),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Header (title only) and bottom control hub
  // ---------------------------------------------------------------------------

  // The comic's name without its file extension (Batman_01.cbz -> Batman_01).
  // If ComicIdentity carries a name or file name, use it as the fallback here:
  //   _comicDisplayTitle(widget.title ?? widget.comic?.<field>)
  String get _headerTitle {
    final String name = _comicDisplayTitle(widget.title);
    return name.isEmpty ? 'PanelShift Reader' : name;
  }

  Widget _buildHeader() {
    return IgnorePointer(
      ignoring: !_showUI,
      child: AnimatedSlide(
        offset: _showUI ? Offset.zero : const Offset(0, -1),
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeInOut,
        child: AnimatedOpacity(
          opacity: _showUI ? 1.0 : 0.0,
          duration: const Duration(milliseconds: 200),
          // Actions live in the bottom control hub; the music button is here
          // only until it gets a ReaderBarControlId.
          child: AppBar(
            backgroundColor: Colors.black.withValues(alpha: 0.8),
            iconTheme: const IconThemeData(color: Colors.white),
            title: Text(
              _headerTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 17,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBottomBar() {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return IgnorePointer(
      ignoring: !_showUI,
      child: AnimatedSlide(
        offset: _showUI ? Offset.zero : const Offset(0, 1),
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeInOut,
        child: AnimatedOpacity(
          opacity: _showUI ? 1.0 : 0.0,
          duration: const Duration(milliseconds: 200),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            // Absorb taps/drags at the overlay boundary; the slider below owns
            // its horizontal drag gesture.
            onTap: () {},
            child: SafeArea(
              top: false,
              child: Container(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
                decoration: BoxDecoration(
                  color: scheme.surface.withValues(alpha: 0.94),
                  border: Border(top: BorderSide(color: scheme.outlineVariant)),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Top tier: previous / next comic of the shelf section.
                    if (_hasComicSwitcher) ...[
                      Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 560),
                          child: _buildComicSwitcher(),
                        ),
                      ),
                      const SizedBox(height: 4),
                    ],
                    // Middle tier: page scrubber.
                    _buildPageSlider(),
                    const SizedBox(height: 2),
                    // Bottom tier: pinned tools + "More" in a 5-column grid.
                    _buildControlGrid(),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // Page counter + slider. Has its own notifier so scrubbing rebuilds only
  // this part of the bar, not the comic pages or the control buttons.
  Widget _buildPageSlider() {
    return ValueListenableBuilder<double>(
      valueListenable: _footerPageValue,
      builder: (context, scrubValue, _) {
        final ColorScheme scheme = Theme.of(context).colorScheme;
        final TextTheme textTheme = Theme.of(context).textTheme;
        final double displayedPage = _isFooterScrubbing
            ? scrubValue
            : (_currentPage + 1).toDouble();
        final int pageCount = math.max(1, _pageCount).toInt();
        final double sliderValue = displayedPage.clamp(
          1.0,
          pageCount.toDouble(),
        );
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Row(
                children: [
                  Icon(
                    Icons.menu_book,
                    color: scheme.onSurfaceVariant,
                    size: 17,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    'Page ${sliderValue.round()} of $_pageCount',
                    style: textTheme.labelLarge?.copyWith(
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    _isDoublePageView ? 'Double Page' : 'Single Page',
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                activeTrackColor: scheme.primary,
                inactiveTrackColor: scheme.surfaceContainerHighest,
                thumbColor: scheme.primary,
                overlayColor: scheme.primary.withValues(alpha: 0.12),
                valueIndicatorColor: scheme.primary,
                valueIndicatorTextStyle: TextStyle(color: scheme.onPrimary),
              ),
              // Manga (right-to-left): an RTL Directionality makes the Slider
              // put its minimum (page 1) on the far RIGHT and its maximum on
              // the far LEFT. Dragging or tapping leftward raises the page,
              // rightward lowers it, and the active track fill grows from the
              // right edge. The value stays the plain page number, so
              // _footerPageValue / _jumpToPhysicalPage are untouched. Only the
              // Slider is wrapped: the page counter above keeps its layout.
              // Left-to-right keeps the standard Slider behaviour.
              child: Directionality(
                textDirection:
                    _isMangaMode ? TextDirection.rtl : TextDirection.ltr,
                child: Slider(
                  min: 1,
                  max: math.max(1, _pageCount).toDouble(),
                  divisions: _pageCount > 1 ? _pageCount - 1 : null,
                  value: sliderValue,
                  label: 'Page ${sliderValue.round()}',
                  onChangeStart: _pageCount <= 1
                      ? null
                      : (value) {
                          _isFooterScrubbing = true;
                          _footerPageValue.value = value;
                        },
                  onChanged: _pageCount <= 1
                      ? null
                      : (value) {
                          _footerPageValue.value = value;
                        },
                  onChangeEnd: _pageCount <= 1
                      ? null
                      : (value) {
                          _isFooterScrubbing = false;
                          _footerPageValue.value = value;
                          unawaited(_jumpToPhysicalPage(value.round() - 1));
                        },
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  // Bottom tier: the pinned tools (canonical order, 0-9) followed by the
  // permanent "More" button (1-10 buttons in total). At most two rows of five
  // equal slots; each row is centered, so unpinning tools empties the slots
  // from the end of row 2 backwards and the rows stay symmetric.
  Widget _buildControlGrid() {
    final Map<ReaderBarControlId, ReaderBarControlItem> byId =
        <ReaderBarControlId, ReaderBarControlItem>{
          for (final ReaderBarControlItem item in _buildReaderBarItems())
            item.id: item,
        };

    final List<Widget> buttons = <Widget>[
      for (final ReaderBarControlId id in ReaderBarControlId.values)
        if (_pinnedControls.contains(id) && byId[id] != null)
          _buildHubButtonFor(byId[id]!),
      _HubButton(
        icon: Icons.tune,
        label: 'More',
        tooltip: 'Customize reader bar buttons',
        onPressed: () => unawaited(_showReaderBarCustomizer()),
      ),
    ];

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // Uniform slot width: a fifth of the bar, never wider than 560 / 5.
        final double slotWidth = math.min(constraints.maxWidth / 5, 560.0 / 5);

        Widget buildRow(Iterable<Widget> row) {
          return Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (final Widget button in row)
                SizedBox(width: slotWidth, child: button),
            ],
          );
        }

        final List<Widget> rowTwo = buttons.skip(5).toList();
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            buildRow(buttons.take(5)),
            if (rowTwo.isNotEmpty) ...[
              const SizedBox(height: 4),
              buildRow(rowTwo),
            ],
          ],
        );
      },
    );
  }

  Widget _buildHubButtonFor(ReaderBarControlItem item) {
    return _HubButton(
      icon: item.icon,
      label: item.label,
      tooltip: item.tooltip ?? item.label,
      active: item.isActive,
      onPressed: item.enabled ? item.onTrigger : null,
    );
  }

  // ---------------------------------------------------------------------------
  // Previous / next comic of the shelf section
  // ---------------------------------------------------------------------------

  bool get _hasComicSwitcher =>
      widget.onSwitchComic != null && widget.sectionPosition != null;

  bool _canSwitchComic(int delta) {
    final int? position = widget.sectionPosition;
    if (!_hasComicSwitcher || position == null || _comicSwitchStarted) {
      return false;
    }
    if (widget.sectionTotal <= 1) return false;
    final int target = position + delta;
    return target >= 0 && target < widget.sectionTotal;
  }

  /// Step 1 of a comic switch, done here because only this State knows the
  /// reading position and owns the detection jobs: write this comic's
  /// position and stop its panel detection. The session host then retires
  /// this State, releases the source and bootstraps the target comic (with
  /// its own saved position) in a fresh State.
  Future<void> _switchSectionComic(int delta) async {
    if (!_canSwitchComic(delta)) return;
    final int target = widget.sectionPosition! + delta;
    final Future<void> Function(int, _ReaderCarryOver)? switchComic =
        widget.onSwitchComic;
    if (switchComic == null) return;

    setState(() => _comicSwitchStarted = true);

    await _flushProgress();
    // Nothing after this point may move the saved position of this comic.
    _progressTrackingEnabled = false;
    await _endReadingStats();
    _cancelPredictiveLookahead();
    PanelDetectionService.instance.cancelAll();
    _prefetchTimer?.cancel();
    _deferredZoom = null;

    final _ReaderCarryOver carryOver = _ReaderCarryOver(
      transitionMode: _transitionMode,
      doublePage: _isDoublePageView,
      panelOutlineMode: _panelOutlineMode,
      showPanelOverlays: _showPanelOverlays,
      dimmingLevel: _dimmingLevel,
      screenLocked: _isScreenLocked,
      brightness: _brightnessOverride,
    );
    _handingBrightnessOver = _brightnessOverride != null;
    try {
      await switchComic(target, carryOver);
    } catch (e, st) {
      debugPrint('Comic switch failed: $e\n$st');
    }

    // Normally this State is gone by now. Still mounted means the host did not
    // take the switch: carry on reading this comic.
    if (!mounted) return;
    _handingBrightnessOver = false;
    _progressTrackingEnabled = true;
    _startReadingStats();
    setState(() => _comicSwitchStarted = false);
    _schedulePrefetch(_findVirtualPageIndex(_currentPage));
  }

  /// Re-applies a double-page view carried over from the previous comic, once
  /// this comic's spread layout exists. Same path as tapping "Double".
  Future<void> _applyCarriedSpreadView() async {
    if (!_wantsCarriedSpreadView) return;
    // Give a restore zoom (or any running turn) up to one nav lock to finish.
    for (int attempt = 0; attempt < 3; attempt++) {
      if (!mounted || !_wantsCarriedSpreadView) return;
      if (_isDoublePageView) {
        _wantsCarriedSpreadView = false;
        return;
      }
      if (_isEngineReady &&
          _layoutReady &&
          _doubleLayout.isNotEmpty &&
          !_navBusy &&
          !_suspendCurlForLayoutSwitch &&
          _isPagerSettled) {
        _wantsCarriedSpreadView = false;
        await _toggleSpreadView(preservePanel: true);
        if (mounted && _fullPagePosition == FullPagePosition.none) {
          await _ensurePanels(_currentPage);
          final Size? vp = _lastViewportSize;
          final List<ComicPanel> panels = _panelsOf(_currentPage);
          if (mounted && vp != null && _currentPanelIndex < panels.length) {
            _focusOnPanel(panels[_currentPanelIndex], vp);
          }
        }
        return;
      }
      await Future<void>.delayed(_navLockMax);
    }
    _wantsCarriedSpreadView = false;
  }

  /// "<  3 / 12  >" row on top of the bottom bar: previous comic, position in
  /// the shelf section, next comic.
  Widget _buildComicSwitcher() {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final int position = widget.sectionPosition ?? 0;
    final int total = widget.sectionTotal;
    final bool canPrev = _canSwitchComic(-1);
    final bool canNext = _canSwitchComic(1);
    final String? prevTitle = widget.previousComicTitle;
    final String? nextTitle = widget.nextComicTitle;

    return Row(
      children: [
        Expanded(
          flex: 2,
          child: _HubButton(
            icon: Icons.skip_previous,
            label: 'Prev Comic',
            tooltip: prevTitle == null
                ? 'No previous comic in this section'
                : 'Previous comic: ${_comicDisplayTitle(prevTitle)}',
            onPressed: canPrev
                ? () => unawaited(_switchSectionComic(-1))
                : null,
          ),
        ),
        Expanded(
          flex: 3,
          child: Tooltip(
            message: 'Comic ${position + 1} of $total in this section',
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_comicSwitchStarted)
                  SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: scheme.primary,
                    ),
                  )
                else
                  Icon(
                    Icons.collections_bookmark_outlined,
                    size: 20,
                    color: scheme.onSurfaceVariant,
                  ),
                const SizedBox(height: 2),
                Text(
                  '${position + 1}/$total',
                  maxLines: 1,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
        Expanded(
          flex: 2,
          child: _HubButton(
            icon: Icons.skip_next,
            label: 'Next Comic',
            tooltip: nextTitle == null
                ? 'No next comic in this section'
                : 'Next comic: ${_comicDisplayTitle(nextTitle)}',
            onPressed: canNext
                ? () => unawaited(_switchSectionComic(1))
                : null,
          ),
        ),
      ],
    );
  }

  void _cycleFullPageStepMode() {
    final FullPageStepMode next = switch (_fullPageStepMode) {
      FullPageStepMode.none => FullPageStepMode.afterLast,
      FullPageStepMode.afterLast => FullPageStepMode.beforeFirst,
      FullPageStepMode.beforeFirst => FullPageStepMode.both,
      FullPageStepMode.both => FullPageStepMode.none,
    };
    setState(() => _fullPageStepMode = next);
    unawaited(widget.readerBarController.setFullPageStep(next));
  }

  // Content for a layout-relative PageView item. The regular item is wrapped
  // in an InteractiveViewer by the caller; a curl back face uses this same
  // content without a second viewer or the active-page panel dimming overlay.
  Widget _buildVirtualPageContent(
    int virtualIndex, {
    bool forCurlBackFace = false,
  }) {
    if (_isDoublePageView) {
      if (virtualIndex < 0 || virtualIndex >= _doubleLayout.length) {
        return const SizedBox.shrink();
      }
      final List<int?> spread = _doubleLayout[virtualIndex];
      return spread.length == 1
          ? _buildSinglePageWidget(
              spread[0]!,
              forCurlBackFace: forCurlBackFace,
            )
          : _buildDoublePageWidget(
              spread[0],
              spread[1],
              forCurlBackFace: forCurlBackFace,
            );
    }

    if (virtualIndex < 0 || virtualIndex >= _singleLayout.length) {
      return const SizedBox.shrink();
    }
    return _buildSinglePageWidget(
      _singleLayout[virtualIndex][0],
      forCurlBackFace: forCurlBackFace,
    );
  }

  // True while the picture is moving (an animated panel zoom or a pager
  // scroll). The HD sharpen shader is bypassed then: ImageFiltered allocates an
  // offscreen SaveLayer every frame, which is what made panel-to-panel
  // transitions lag. The Image still uses FilterQuality.high while HD is on.
  bool get _sharpenBypassedForMotion =>
      _animationController.isAnimating || !_isPagerSettled;

  // What the last build did, so motion start/stop only rebuilds on a change.
  bool _sharpenWasBypassed = false;

  // Rebuilds when the bypass state differs from what was last drawn.
  void _syncSharpenWithMotion() {
    if (!_sharpenPanels || !mounted) return;
    if (_sharpenBypassedForMotion == _sharpenWasBypassed) return;
    _rebuildForSharpen();
  }

  // setState that is safe from the pager listener (may fire inside layout).
  void _rebuildForSharpen() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
      return;
    }
    setState(() {});
  }

  // ui.ImageFilter.shader binds the filtered layer's pixel size to the
  // shader's first vec2 uniform itself, so no LayoutBuilder / setFloat here.
  Widget _wrapWithSharpenFilter(Widget child) {
    if (!_sharpenPanels || !ui.ImageFilter.isShaderFilterSupported) {
      return child;
    }
    final ui.FragmentShader? shader = _sharpenShader;
    if (shader == null) return child;
    final bool bypass = _sharpenBypassedForMotion;
    _sharpenWasBypassed = bypass;
    if (bypass) return child;
    return ImageFiltered(
      imageFilter: ui.ImageFilter.shader(shader),
      child: child,
    );
  }

  // Renders a single comic page with optional panel outlines and dimming overlays
  Widget _buildSinglePageWidget(
    int pageIndex, {
    bool forCurlBackFace = false,
  }) {
    final List<ComicPanel> panels = _panelsForPainting(pageIndex);
    final imgSize = _imageSizesCache[pageIndex];
    final Uint8List? bytes = _pageBytes[pageIndex];
    // Outside the resident window (or still being read): nothing to draw yet.
    // The load is (re)started and setState redraws this page when it lands.
    if (bytes == null) {
      _requestPageBytes(pageIndex);
      return const SizedBox.shrink();
    }
    final FilterQuality quality =
        _sharpenPanels ? FilterQuality.high : FilterQuality.medium;

    return imgSize == null
        ? _wrapWithSharpenFilter(
          Image(
              image: _pageImageProvider(pageIndex, bytes),
              fit: BoxFit.contain,
              filterQuality: quality,
            ),
          )
        : AspectRatio(
            aspectRatio: imgSize.width / imgSize.height,
            child: Stack(
              fit: StackFit.passthrough,
              children: [
                _wrapWithSharpenFilter(
                  Image(
                    image: _pageImageProvider(pageIndex, bytes),
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                    filterQuality: quality,
                  ),
                ),
                if (!forCurlBackFace &&
                    _panelOutlineMode != PanelOutlineOverlayMode.off)
                  CustomPaint(
                    painter: ComicPanelPainter(
                      panels: panels,
                      bubbles: _bubblesForPainting(pageIndex),
                      activeIndex:
                      (_currentPage == pageIndex &&
                          _fullPagePosition == FullPagePosition.none)
                          ? _overlayActiveIndex(pageIndex)
                          : -1,
                      showOutlines: _panelOutlineMode.showsOutlines,
                      showBubbles: _panelOutlineMode.showsBubbles,
                      showDimming: false,
                      dimmingOpacity: _dimmingLevel,
                    ),
                  ),
                if (!forCurlBackFace &&
                    _showPanelOverlays &&
                    _fullPagePosition == FullPagePosition.none)
                  CustomPaint(
                    painter: ComicPanelPainter(
                      panels: (_currentPage == pageIndex) ? panels : [],
                      activeIndex: (_currentPage == pageIndex)
                          ? _overlayActiveIndex(pageIndex)
                          : -99,
                      showOutlines: false,
                      showDimming: true,
                      dimmingOpacity: _dimmingLevel,
                    ),
                  ),
              ],
            ),
          );
  }

  // Renders a double-page spread with right-aligned placeholder sizing and spread dimming
  Widget _buildDoublePageWidget(
    int? pageA,
    int? pageB, {
    bool forCurlBackFace = false,
  }) {
    final sizeA = pageA != null ? _imageSizesCache[pageA] : null;
    final sizeB = pageB != null ? _imageSizesCache[pageB] : null;

    return LayoutBuilder(
      builder: (context, constraints) {
        final double maxHeight = constraints.maxHeight;
        final double maxWidth = constraints.maxWidth;

        double wB = sizeB != null
            ? maxHeight * (sizeB.width / sizeB.height)
            : maxWidth / 2;
        final double wA = sizeA != null
            ? maxHeight * (sizeA.width / sizeA.height)
            : wB;
        // Unpaired page [i, null] (LTR last page, manga cover): the blank RIGHT
        // half takes the page's width, so the page stays in its left slot.
        if (pageB == null && sizeA != null) wB = wA;

        double scale = 1.0;
        if ((wA + wB) > maxWidth) {
          scale = maxWidth / (wA + wB);
        }

        return Center(
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: wA * scale,
                height: maxHeight * scale,
                child: pageA != null
                    ? _buildSpreadHalf(pageA, forCurlBackFace: forCurlBackFace)
                    : Container(color: Colors.black),
              ),
              SizedBox(
                width: wB * scale,
                height: maxHeight * scale,
                child: pageB != null
                    ? _buildSpreadHalf(pageB, forCurlBackFace: forCurlBackFace)
                    : Container(color: Colors.black),
              ),
            ],
          ),
        );
      },
    );
  }

  // One half (page) of a double spread
  Widget _buildSpreadHalf(int page, {bool forCurlBackFace = false}) {
    final List<ComicPanel> panels = _panelsForPainting(page);
    final Uint8List? bytes = _pageBytes[page];
    // Bytes not here yet (this half is slower than its neighbour): start/join
    // the load. _loadPage calls setState as soon as they arrive, which rebuilds
    // this widget with the Image.memory below.
    if (bytes == null) _requestPageBytes(page);
    return Stack(
      fit: StackFit.expand,
      children: [
        if (bytes != null)
          _wrapWithSharpenFilter(
          Image(
            image: _pageImageProvider(page, bytes),
            fit: BoxFit.fill,
            gaplessPlayback: true,
            filterQuality:
              _sharpenPanels ? FilterQuality.high : FilterQuality.medium,
            ),
          )
        else
          const Center(
            child: SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
        if (!forCurlBackFace &&
            _panelOutlineMode != PanelOutlineOverlayMode.off)
          CustomPaint(
            painter: ComicPanelPainter(
              panels: panels,
              bubbles: _bubblesForPainting(page),
              activeIndex:
              (_currentPage == page &&
                  _fullPagePosition == FullPagePosition.none)
                  ? _overlayActiveIndex(page)
                  : -1,
              showOutlines: _panelOutlineMode.showsOutlines,
              showBubbles: _panelOutlineMode.showsBubbles,
              showDimming: false,
              dimmingOpacity: _dimmingLevel,
            ),
          ),
        if (!forCurlBackFace &&
            _showPanelOverlays &&
            _fullPagePosition == FullPagePosition.none)
          CustomPaint(
            painter: ComicPanelPainter(
              panels: (_currentPage == page) ? panels : [],
              activeIndex: (_currentPage == page)
                  ? _overlayActiveIndex(page)
                  : -99,
              showOutlines: false,
              showDimming: true,
              dimmingOpacity: _dimmingLevel,
            ),
          ),
        if (!forCurlBackFace &&
            _showPanelOverlays &&
            _fullPagePosition == FullPagePosition.none &&
            _currentPage != page)
          Container(color: Colors.black.withValues(alpha: _dimmingLevel)),
      ],
    );
  }
}

// Centre crosshair of the magnifier loupe: four short arms around an open
// centre (so the exact focal pixel stays visible), dark halo under a light
// line to read on both white paper and dark art.
class _MagnifierCrosshairPainter extends CustomPainter {
  const _MagnifierCrosshairPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final Offset c = size.center(Offset.zero);
    const double gap = 4.0;
    const double arm = 10.0;
    final Paint halo = Paint()
      ..color = Colors.black.withValues(alpha: 0.55)
      ..strokeWidth = 3.2
      ..strokeCap = StrokeCap.round;
    final Paint line = Paint()
      ..color = Colors.white.withValues(alpha: 0.95)
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round;
    for (final Paint paint in <Paint>[halo, line]) {
      canvas.drawLine(c.translate(-gap - arm, 0), c.translate(-gap, 0), paint);
      canvas.drawLine(c.translate(gap, 0), c.translate(gap + arm, 0), paint);
      canvas.drawLine(c.translate(0, -gap - arm), c.translate(0, -gap), paint);
      canvas.drawLine(c.translate(0, gap), c.translate(0, gap + arm), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _MagnifierCrosshairPainter oldDelegate) => false;
}

class _AddBgMusicFlagDialog extends StatefulWidget {
  const _AddBgMusicFlagDialog({required this.timeLabel});

  final String timeLabel;

  @override
  State<_AddBgMusicFlagDialog> createState() => _AddBgMusicFlagDialogState();
}

class _AddBgMusicFlagDialogState extends State<_AddBgMusicFlagDialog> {
  final TextEditingController _nameController = TextEditingController();

  void _submit() {
    Navigator.of(context).pop(_nameController.text.trim());
  }

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Add time flag'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Time: ${widget.timeLabel}'),
          const SizedBox(height: 8),
          TextField(
            controller: _nameController,
            autofocus: true,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submit(),
            decoration: const InputDecoration(
              labelText: 'Flag name',
              hintText: 'e.g. Battle scene, Calm intro',
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: _submit,
          child: const Text('Save'),
        ),
      ],
    );
  }
}

// One control of the bottom hub: icon over a short caption, as a rounded

// One control of the bottom hub: icon over a short caption, as a rounded
// Material ink button. Uses the app's ColorScheme: tinted container while the
// feature it controls is on, muted when off, faded when it has no action.
class _HubButton extends StatelessWidget {
  const _HubButton({
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onPressed,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback? onPressed;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final bool enabled = onPressed != null;
    final Color foreground = !enabled
        ? scheme.onSurface.withValues(alpha: 0.38)
        : (active ? scheme.onPrimaryContainer : scheme.onSurfaceVariant);
    return Tooltip(
      message: tooltip,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Material(
          color: active ? scheme.primaryContainer : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            splashColor: scheme.primary.withValues(alpha: 0.16),
            highlightColor: scheme.primary.withValues(alpha: 0.08),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 22, color: foreground),
                  const SizedBox(height: 2),
                  Text(
                    label,
                    maxLines: 1,
                    softWrap: false,
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: foreground,
                      fontSize: 10.5,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
