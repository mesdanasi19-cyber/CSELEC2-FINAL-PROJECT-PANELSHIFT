import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/background_music_controller.dart';
import '../services/page_turn_sound_controller.dart';
import '../services/panel_detection_service.dart';
import '../widgets/reader_bar_customizer_dialog.dart';

/// How far the reader steps into a page's full-page view. Stored by `.name`.
enum FullPageStepMode { none, afterLast, beforeFirst, both }

/// How pages change: the custom page curl, or a plain horizontal PageView
/// slide. Stored by `.name`.
enum PageTransitionMode { curl, swipe }

/// Which detection overlays are drawn on the page. Stored by `.name`.
enum PanelOutlineOverlayMode {
  off,
  outlinesOnly,
  bubblesOnly,
  both;

  bool get showsOutlines =>
      this == PanelOutlineOverlayMode.outlinesOnly ||
          this == PanelOutlineOverlayMode.both;

  bool get showsBubbles =>
      this == PanelOutlineOverlayMode.bubblesOnly ||
          this == PanelOutlineOverlayMode.both;

  PanelOutlineOverlayMode get next => switch (this) {
    PanelOutlineOverlayMode.off => PanelOutlineOverlayMode.outlinesOnly,
    PanelOutlineOverlayMode.outlinesOnly => PanelOutlineOverlayMode.bubblesOnly,
    PanelOutlineOverlayMode.bubblesOnly => PanelOutlineOverlayMode.both,
    PanelOutlineOverlayMode.both => PanelOutlineOverlayMode.off,
  };
}

/// Page-turn speed multipliers offered by the reader and by Settings.
const List<double> kPageTurnSpeedOptions = <double>[0.5, 0.75, 1.0, 1.5, 2.0];

const double kDefaultPageTurnSpeed = 1.0;
const double kDefaultDimLevel = 0.90;

/// ==========================================
/// Reader bar + reading defaults
/// ==========================================
///
/// One store for everything the reader remembers across comics and restarts,
/// editable from Settings > Reading > Toolbar & Defaults and from inside the
/// reader. The reader reads its initial state from here and writes every
/// change back, so both places always agree.
///
/// Persisted here:
///  * [pinnedControls] (at most [kMaxPinnedReaderControls]);
///  * the auto-open-last-read launch toggle;
///  * the 11 reading defaults: spread view, manga mode, full-page step, page
///    transition, turn speed, panel dim, dim level, panel shapes, HD sharpen,
///    panel outlines and page sound (the sound itself lives in [sound]).
///
/// Deliberately NOT here: Screen Lock and Brightness. They stay session-local
/// in the reader, so a comic never opens into a locked screen or a stuck
/// brightness override.
///
/// Like the other settings controllers this is created once in `main()` and
/// lives for the whole process, so nothing needs to dispose it.
class ReaderBarController extends ChangeNotifier {
  ReaderBarController._(this._prefs, this.sound, this.backgroundMusic) {
    backgroundMusic.addListener(_onBackgroundMusicChanged);
  }

  void _onBackgroundMusicChanged() => notifyListeners();

  // --- SharedPreferences keys ------------------------------------------------
  // The first group are the keys comic_reader_screen.dart and
  // PageTurnSoundController already used, so existing preferences carry over.
  static const String pinnedControlsKey = 'reader.bar.pinnedControls.v1';
  static const String mangaModeKey = 'reader_manga_mode';
  static const String fullPageStepKey = 'reader_full_page_step_mode';
  static const String turnSpeedKey = 'reader_page_turn_speed';
  static const String panelShapesRegularKey = 'reader.panelShapes.regular';
  static const String sharpenHdKey = 'reader.image.sharpen';
  // (page sound: 'reader.pageSound.enabled' / '.volume' / '.customPath' are
  // owned by PageTurnSoundController.)

  // These four were session-only before; they get new keys.
  static const String spreadViewDoubleKey = 'reader.spreadView.double';
  static const String transitionModeKey = 'reader.transitionMode';
  static const String panelDimKey = 'reader.panelDim.enabled';
  static const String dimLevelKey = 'reader.dimLevel';
  static const String panelOutlinesKey = 'reader.panelOutlines.show';
  static const String autoOpenLastReadKey = 'reader.autoOpenLastRead';

  // Old builds persisted Screen Lock under this key. It is no longer read.
  static const String _legacyScreenLockKey = 'reader_screen_locked';

  final SharedPreferences? _prefs;

  /// The page-turn sound, shared with the reader so a sound imported in
  /// Settings is the one the reader plays. Nothing is loaded at startup: the
  /// audio pool is built the first time [ensureSoundReady] runs (Settings pane
  /// or reader), so launching the app stays free of audio work.
  final PageTurnSoundController sound;
  /// Shared with the reader so changes made in Settings apply immediately.
  /// Loaded lazily when [ensureBackgroundMusicReady] runs.
  final BackgroundMusicController backgroundMusic;

  List<ReaderBarControlId> _pinned = List<ReaderBarControlId>.of(
    kDefaultPinnedReaderControls,
  );
  bool _spreadViewDouble = false;
  bool _mangaMode = false;
  FullPageStepMode _fullPageStep = FullPageStepMode.none;
  PageTransitionMode _transitionMode = PageTransitionMode.curl;
  double _turnSpeed = kDefaultPageTurnSpeed;
  bool _panelDim = true;
  double _dimLevel = kDefaultDimLevel;
  bool _panelShapesRegular = false;
  bool _sharpenHd = false;
  PanelOutlineOverlayMode _panelOutlines = PanelOutlineOverlayMode.off;
  bool _autoOpenLastRead = false;

  /// Reads every value once. Each entry is validated on its own: a missing,
  /// wrongly typed or unrecognised value (or a storage error) keeps its default.
  static Future<ReaderBarController> load() async {
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (e, st) {
      debugPrint('Reader bar prefs unavailable: $e\n$st');
    }
    final ReaderBarController c = ReaderBarController._(
      prefs,
      PageTurnSoundController(),
      BackgroundMusicController(),
    );
    if (prefs != null) {
      try {
        c._readAll(prefs);
      } catch (e, st) {
        debugPrint('Reader bar prefs load failed: $e\n$st');
      }
      unawaited(c.forgetLegacyScreenLock());
    }
    // The detection service must know the saved outline style before the first
    // page is queued.
    PanelDetectionService.instance.setRegularShapes(c._panelShapesRegular);
    return c;
  }

  void _readAll(SharedPreferences prefs) {
    final Object? rawPinned = prefs.get(pinnedControlsKey);
    final List<String>? names = rawPinned is List
        ? rawPinned.whereType<String>().toList()
        : null;
    _pinned =
        readerControlsFromNames(names) ??
        List<ReaderBarControlId>.of(kDefaultPinnedReaderControls);

    _spreadViewDouble = _boolPref(prefs, spreadViewDoubleKey, false);
    _mangaMode = _boolPref(prefs, mangaModeKey, false);
    _panelDim = _boolPref(prefs, panelDimKey, true);
    _panelShapesRegular = _boolPref(prefs, panelShapesRegularKey, false);
    _sharpenHd = _boolPref(prefs, sharpenHdKey, false);
    final Object? rawOutlines = prefs.get(panelOutlinesKey);
    if (rawOutlines is String) {
      _panelOutlines =
          PanelOutlineOverlayMode.values.asNameMap()[rawOutlines] ??
              PanelOutlineOverlayMode.off;
    } else if (rawOutlines is bool) {
      _panelOutlines = rawOutlines
          ? PanelOutlineOverlayMode.outlinesOnly
          : PanelOutlineOverlayMode.off;
    } else {
      _panelOutlines = PanelOutlineOverlayMode.off;
    }
    _autoOpenLastRead = _boolPref(prefs, autoOpenLastReadKey, false);

    final Object? rawStep = prefs.get(fullPageStepKey);
    _fullPageStep = rawStep is String
        ? (FullPageStepMode.values.asNameMap()[rawStep] ??
              FullPageStepMode.none)
        : FullPageStepMode.none;

    final Object? rawTransition = prefs.get(transitionModeKey);
    _transitionMode = rawTransition is String
        ? (PageTransitionMode.values.asNameMap()[rawTransition] ??
              PageTransitionMode.curl)
        : PageTransitionMode.curl;

    final Object? rawSpeed = prefs.get(turnSpeedKey);
    _turnSpeed =
        rawSpeed is num && kPageTurnSpeedOptions.contains(rawSpeed.toDouble())
        ? rawSpeed.toDouble()
        : kDefaultPageTurnSpeed;

    final Object? rawDim = prefs.get(dimLevelKey);
    _dimLevel = rawDim is num
        ? rawDim.toDouble().clamp(0.0, 1.0).toDouble()
        : kDefaultDimLevel;
  }

  static bool _boolPref(SharedPreferences prefs, String key, bool fallback) {
    final Object? raw = prefs.get(key);
    return raw is bool ? raw : fallback;
  }

  // --- Getters ---------------------------------------------------------------

  /// Tools pinned to the reader bar, in the bar's canonical order.
  List<ReaderBarControlId> get pinnedControls =>
      List<ReaderBarControlId>.unmodifiable(_pinned);
  int get pinnedCount => _pinned.length;
  bool get isBarFull => _pinned.length >= kMaxPinnedReaderControls;
  bool get isPinnedDefault => listEquals(_pinned, kDefaultPinnedReaderControls);
  bool isPinned(ReaderBarControlId id) => _pinned.contains(id);

  bool get spreadViewDouble => _spreadViewDouble;
  bool get mangaMode => _mangaMode;
  FullPageStepMode get fullPageStep => _fullPageStep;
  PageTransitionMode get transitionMode => _transitionMode;
  double get turnSpeed => _turnSpeed;
  bool get panelDim => _panelDim;
  double get dimLevel => _dimLevel;
  bool get panelShapesRegular => _panelShapesRegular;
  bool get sharpenHd => _sharpenHd;
  PanelOutlineOverlayMode get panelOutlines => _panelOutlines;

  /// When true, launching the app reopens the most recently read comic
  /// (subject to the home screen's safety and progress checks).
  bool get autoOpenLastRead => _autoOpenLastRead;

  // Page sound (valid after [ensureSoundReady]).
  bool get pageSoundEnabled => sound.enabled;
  double get pageSoundVolume => sound.volume;
  String? get customSoundName => sound.customSoundName;
  // Background music (valid after [ensureBackgroundMusicReady]).
  bool get bgMusicEnabled => backgroundMusic.enabled;
  double get bgMusicVolume => backgroundMusic.volume;
  String? get bgMusicTrackId => backgroundMusic.selectedTrackId;
  List<BgMusicTrack> get bgMusicTracks => kBuiltInBgTracks;

  // --- Pinned bar ------------------------------------------------------------

  /// Stores [ids] (deduplicated, at most 9, canonical order).
  Future<void> setPinnedControls(Iterable<ReaderBarControlId> ids) {
    final List<ReaderBarControlId> next = sanitizePinnedReaderControls(ids);
    if (listEquals(next, _pinned)) return Future<void>.value();
    _pinned = next;
    notifyListeners();
    return _write(
      'pinned controls',
      (SharedPreferences p) => p.setStringList(pinnedControlsKey, <String>[
        for (final ReaderBarControlId id in next) id.name,
      ]),
    );
  }

  /// Pins or unpins one tool. Pinning is ignored once the bar is full.
  Future<void> setPinned(ReaderBarControlId id, bool pin) {
    final List<ReaderBarControlId> next = List<ReaderBarControlId>.of(_pinned);
    if (pin) {
      if (next.contains(id) || next.length >= kMaxPinnedReaderControls) {
        return Future<void>.value();
      }
      next.add(id);
    } else {
      next.remove(id);
    }
    return setPinnedControls(next);
  }

  Future<void> resetPinnedControls() =>
      setPinnedControls(kDefaultPinnedReaderControls);

  // --- Reading defaults ------------------------------------------------------

  Future<void> setSpreadViewDouble(bool value) {
    if (value == _spreadViewDouble) return Future<void>.value();
    _spreadViewDouble = value;
    notifyListeners();
    return _write(
      'spread view',
      (SharedPreferences p) => p.setBool(spreadViewDoubleKey, value),
    );
  }

  Future<void> setMangaMode(bool value) {
    if (value == _mangaMode) return Future<void>.value();
    _mangaMode = value;
    notifyListeners();
    return _write(
      'manga mode',
      (SharedPreferences p) => p.setBool(mangaModeKey, value),
    );
  }

  Future<void> setFullPageStep(FullPageStepMode value) {
    if (value == _fullPageStep) return Future<void>.value();
    _fullPageStep = value;
    notifyListeners();
    return _write(
      'full-page step',
      (SharedPreferences p) => p.setString(fullPageStepKey, value.name),
    );
  }

  Future<void> setTransitionMode(PageTransitionMode value) {
    if (value == _transitionMode) return Future<void>.value();
    _transitionMode = value;
    notifyListeners();
    return _write(
      'page transition',
      (SharedPreferences p) => p.setString(transitionModeKey, value.name),
    );
  }

  /// Snaps to the nearest entry of [kPageTurnSpeedOptions].
  Future<void> setTurnSpeed(double value) {
    double best = kPageTurnSpeedOptions.first;
    for (final double option in kPageTurnSpeedOptions) {
      if ((option - value).abs() < (best - value).abs()) best = option;
    }
    if (best == _turnSpeed) return Future<void>.value();
    _turnSpeed = best;
    notifyListeners();
    return _write(
      'turn speed',
      (SharedPreferences p) => p.setDouble(turnSpeedKey, best),
    );
  }

  Future<void> setPanelDim(bool value) {
    if (value == _panelDim) return Future<void>.value();
    _panelDim = value;
    notifyListeners();
    return _write(
      'panel dim',
      (SharedPreferences p) => p.setBool(panelDimKey, value),
    );
  }

  Future<void> setDimLevel(double value) {
    final double next = value.clamp(0.0, 1.0).toDouble();
    if (next == _dimLevel) return Future<void>.value();
    _dimLevel = next;
    notifyListeners();
    return _write(
      'dim level',
      (SharedPreferences p) => p.setDouble(dimLevelKey, next),
    );
  }

  /// Regular (rectangular) vs irregular panel outlines. Keeps the detection
  /// service in step: it forgets its finished pages and drops queued work when
  /// the style changes. That runs synchronously, before the preference write.
  Future<void> setPanelShapesRegular(bool value) {
    if (value == _panelShapesRegular) return Future<void>.value();
    _panelShapesRegular = value;
    PanelDetectionService.instance.setRegularShapes(value);
    notifyListeners();
    return _write(
      'panel shapes',
      (SharedPreferences p) => p.setBool(panelShapesRegularKey, value),
    );
  }

  Future<void> setSharpenHd(bool value) {
    if (value == _sharpenHd) return Future<void>.value();
    _sharpenHd = value;
    notifyListeners();
    return _write(
      'sharpen / HD',
      (SharedPreferences p) => p.setBool(sharpenHdKey, value),
    );
  }

  Future<void> setPanelOutlines(PanelOutlineOverlayMode value) {
    if (value == _panelOutlines) return Future<void>.value();
    _panelOutlines = value;
    notifyListeners();
    return _write(
      'panel outlines',
          (SharedPreferences p) => p.setString(panelOutlinesKey, value.name),
    );
  }

  Future<void> setAutoOpenLastRead(bool value) {
    if (value == _autoOpenLastRead) return Future<void>.value();
    _autoOpenLastRead = value;
    notifyListeners();
    return _write(
      'auto-open last read',
      (SharedPreferences p) => p.setBool(autoOpenLastReadKey, value),
    );
  }

  // --- Page sound (delegates to PageTurnSoundController) ----------------------

  /// Loads the sound's saved settings and builds its audio pool (once).
  Future<void> ensureSoundReady() async {
    try {
      await sound.initialize();
    } catch (e, st) {
      // Audio is optional; never let a backend failure block settings or reading.
      debugPrint('Page-sound initialization failed: $e\n$st');
    }
    notifyListeners();
  }

  Future<void> setPageSoundEnabled(bool value) async {
    await sound.setEnabled(value);
    notifyListeners();
  }

  Future<void> setPageSoundVolume(double value) async {
    await sound.setVolume(value);
    notifyListeners();
  }

  /// Opens the file picker; returns the stored file name, or null when the
  /// user cancelled. Throws [FormatException] / other errors for the caller to
  /// show.
  Future<String?> importCustomSound() async {
    try {
      return await sound.importCustomSound();
    } finally {
      notifyListeners();
    }
  }

  Future<void> useBundledSound() async {
    try {
      await sound.useBundledSound();
    } finally {
      notifyListeners();
    }
  }

  // --- Background music (delegates to BackgroundMusicController) ------------

  /// Loads saved music settings once without keeping audio playing in Settings.
  Future<void> ensureBackgroundMusicReady() async {
    try {
      await backgroundMusic.initialize(autoPlay: false);
    } catch (e, st) {
      debugPrint('Background music initialization failed: $e\n$st');
    }
    notifyListeners();
  }

  Future<void> setBgMusicEnabled(bool value) async {
    await backgroundMusic.setEnabled(value);
    notifyListeners();
  }

  Future<void> setBgMusicVolume(double value) async {
    await backgroundMusic.setVolume(value);
    notifyListeners();
  }

  Future<void> setBgMusicTrack(String trackId) async {
    await backgroundMusic.selectTrack(trackId);
    notifyListeners();
  }

  // --- Plumbing --------------------------------------------------------------

  /// Settings are optional: a failed write is logged and the in-memory value
  /// stays active for this session.
  Future<void> _write(
    String what,
    Future<bool> Function(SharedPreferences prefs) op,
  ) async {
    try {
      final SharedPreferences? prefs =
          _prefs ?? await SharedPreferences.getInstance();
      if (prefs == null) return;
      await op(prefs);
    } catch (e, st) {
      debugPrint('Reader $what save failed: $e\n$st');
    }
  }

  /// Drops the Screen Lock value written by older builds, so it can never be
  /// mistaken for a setting. Safe to call repeatedly.
  Future<void> forgetLegacyScreenLock() async {
    try {
      await _prefs?.remove(_legacyScreenLockKey);
    } catch (_) {
      // Harmless: the key is simply never read.
    }
  }
}
