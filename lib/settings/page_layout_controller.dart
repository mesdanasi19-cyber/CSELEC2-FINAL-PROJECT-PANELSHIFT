import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// How a full page is framed in the reader viewport.
enum PageFitMode {
  fitScreen,
  fitWidth,
  fitHeight;

  String get title => switch (this) {
    PageFitMode.fitScreen => 'Fit screen',
    PageFitMode.fitWidth => 'Fit width',
    PageFitMode.fitHeight => 'Fit height',
  };

  String get description => switch (this) {
    PageFitMode.fitScreen =>
    'Fits the entire page inside the viewport without cropping.',
    PageFitMode.fitWidth =>
    'Scales the page to match the screen width (ideal for vertical '
        'scrolling/tall pages).',
    PageFitMode.fitHeight =>
    'Scales the page to match the screen height (ideal for horizontal '
        'panning/wide spreads).',
  };
}

/// Shape of the touch-and-hold magnifier loupe.
enum MagnifierShape {
  circle,
  roundedSquare,
  wideRectangle;

  String get title => switch (this) {
    MagnifierShape.circle => 'Circle',
    MagnifierShape.roundedSquare => 'Square',
    MagnifierShape.wideRectangle => 'Rectangle',
  };
}

/// Reader page-layout preferences (Settings > Reading > Page Layout).
///
/// Process-wide: created once in `main()`, handed down, never disposed. Setters
/// update the in-memory value and notify listeners at once; the write to
/// SharedPreferences happens afterwards and its failure never blocks the UI.
class PageLayoutController extends ChangeNotifier {
  PageLayoutController._(
      this._prefs, {
        required PageFitMode pageFitMode,
        required bool splitWideInPortrait,
        required bool splitTallInLandscape,
        required bool rememberZoomAcrossPages,
        required bool longPressMagnifier,
        required double magnifierScale,
        required MagnifierShape magnifierShape,
      }) : _pageFitMode = pageFitMode,
        _splitWideInPortrait = splitWideInPortrait,
        _splitTallInLandscape = splitTallInLandscape,
        _rememberZoomAcrossPages = rememberZoomAcrossPages,
        _longPressMagnifier = longPressMagnifier,
        _magnifierScale = magnifierScale,
        _magnifierShape = magnifierShape;

  static const String pageFitModeKey = 'panelshift.reader.pageFitMode.v1';
  static const String splitWideInPortraitKey =
      'panelshift.reader.splitWideInPortrait.v1';
  static const String splitTallInLandscapeKey =
      'panelshift.reader.splitTallInLandscape.v1';
  static const String rememberZoomAcrossPagesKey =
      'panelshift.reader.rememberZoomAcrossPages.v1';

  static const String longPressMagnifierKey =
      'panelshift.reader.longPressMagnifier.v1';
  static const String magnifierScaleKey =
      'panelshift.reader.magnifierScale.v1';
  static const String magnifierShapeKey =
      'panelshift.reader.magnifierShape.v1';

  /// Pre-split single setting. Read only once, as the starting value of both
  /// orientation-specific settings when neither of them has been saved yet.
  static const String legacySplitOversizedPanelsKey =
      'panelshift.reader.splitOversizedPanels.v1';

  static const PageFitMode defaultPageFitMode = PageFitMode.fitScreen;
  static const MagnifierShape defaultMagnifierShape = MagnifierShape.circle;

  /// Touch-and-hold magnifier loupe: magnification range and default.
  static const double minMagnifierScale = 1.5;
  static const double maxMagnifierScale = 4.0;
  static const double defaultMagnifierScale = 2.5;

  final SharedPreferences _prefs;

  PageFitMode _pageFitMode;
  bool _splitWideInPortrait;
  bool _splitTallInLandscape;
  bool _rememberZoomAcrossPages;
  bool _longPressMagnifier;
  double _magnifierScale;
  MagnifierShape _magnifierShape;

  static Future<PageLayoutController> load() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? storedMode = prefs.getString(pageFitModeKey);
    PageFitMode mode = defaultPageFitMode;
    for (final PageFitMode candidate in PageFitMode.values) {
      if (candidate.name == storedMode) {
        mode = candidate;
        break;
      }
    }

    String? storedShape;
    try {
      storedShape = prefs.getString(magnifierShapeKey);
    } catch (_) {}
    MagnifierShape shape = defaultMagnifierShape;
    for (final MagnifierShape candidate in MagnifierShape.values) {
      if (candidate.name == storedShape) {
        shape = candidate;
        break;
      }
    }

    // Migration: until either new key has been written, both start from the
    // old single "split oversized panels" switch.
    final bool? storedWide = _readBool(prefs, splitWideInPortraitKey);
    final bool? storedTall = _readBool(prefs, splitTallInLandscapeKey);
    final bool legacySplit = (storedWide == null && storedTall == null)
        ? (_readBool(prefs, legacySplitOversizedPanelsKey) ?? false)
        : false;

    return PageLayoutController._(
      prefs,
      pageFitMode: mode,
      splitWideInPortrait: storedWide ?? legacySplit,
      splitTallInLandscape: storedTall ?? legacySplit,
      rememberZoomAcrossPages:
      prefs.getBool(rememberZoomAcrossPagesKey) ?? false,
      longPressMagnifier: _readBool(prefs, longPressMagnifierKey) ?? false,
      magnifierScale: _sanitizeScale(_readDouble(prefs, magnifierScaleKey)),
      magnifierShape: shape,
    );
  }

  // A key holding a value of another type makes getBool throw; treat it as
  // unset rather than failing the whole load.
  static bool? _readBool(SharedPreferences prefs, String key) {
    try {
      return prefs.getBool(key);
    } catch (_) {
      return null;
    }
  }

  // Same guard for doubles: a stored value of another type is treated as unset.
  static double? _readDouble(SharedPreferences prefs, String key) {
    try {
      return prefs.getDouble(key);
    } catch (_) {
      return null;
    }
  }

  // Missing / non-finite values fall back to the default; everything else is
  // clamped into the supported range.
  static double _sanitizeScale(double? value) {
    if (value == null || !value.isFinite) return defaultMagnifierScale;
    return value.clamp(minMagnifierScale, maxMagnifierScale).toDouble();
  }

  PageFitMode get pageFitMode => _pageFitMode;
  bool get splitWideInPortrait => _splitWideInPortrait;
  bool get splitTallInLandscape => _splitTallInLandscape;
  bool get rememberZoomAcrossPages => _rememberZoomAcrossPages;
  bool get longPressMagnifier => _longPressMagnifier;
  double get magnifierScale => _magnifierScale;
  MagnifierShape get magnifierShape => _magnifierShape;

  Future<void> setPageFitMode(PageFitMode value) async {
    if (value == _pageFitMode) return;
    _pageFitMode = value;
    notifyListeners();
    await _persist(() => _prefs.setString(pageFitModeKey, value.name));
  }

  Future<void> setSplitWideInPortrait(bool value) async {
    if (value == _splitWideInPortrait) return;
    _splitWideInPortrait = value;
    notifyListeners();
    await _persist(() => _prefs.setBool(splitWideInPortraitKey, value));
  }

  Future<void> setSplitTallInLandscape(bool value) async {
    if (value == _splitTallInLandscape) return;
    _splitTallInLandscape = value;
    notifyListeners();
    await _persist(() => _prefs.setBool(splitTallInLandscapeKey, value));
  }

  Future<void> setRememberZoomAcrossPages(bool value) async {
    if (value == _rememberZoomAcrossPages) return;
    _rememberZoomAcrossPages = value;
    notifyListeners();
    await _persist(() => _prefs.setBool(rememberZoomAcrossPagesKey, value));
  }

  Future<void> setLongPressMagnifier(bool value) async {
    if (value == _longPressMagnifier) return;
    _longPressMagnifier = value;
    notifyListeners();
    await _persist(() => _prefs.setBool(longPressMagnifierKey, value));
  }

  Future<void> setMagnifierScale(double value) async {
    final double next = _sanitizeScale(value);
    if (next == _magnifierScale) return;
    _magnifierScale = next;
    notifyListeners();
    await _persist(() => _prefs.setDouble(magnifierScaleKey, next));
  }

  Future<void> setMagnifierShape(MagnifierShape value) async {
    if (value == _magnifierShape) return;
    _magnifierShape = value;
    notifyListeners();
    await _persist(() => _prefs.setString(magnifierShapeKey, value.name));
  }

  Future<void> _persist(Future<bool> Function() write) async {
    try {
      await write();
    } catch (e) {
      debugPrint('PageLayoutController: could not save setting: $e');
    }
  }
}
