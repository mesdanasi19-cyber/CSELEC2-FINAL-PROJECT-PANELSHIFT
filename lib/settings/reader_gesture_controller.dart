import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// What a tap on one of the reader's six screen zones does.
///
/// The declaration order is the order [GesturesSettingsPane] cycles through.
enum TapZoneAction {
  back('Back', Icons.chevron_left_rounded),
  showControls('Show Controls', Icons.tune_rounded),
  forward('Forward', Icons.chevron_right_rounded),
  none('None', Icons.block_rounded);

  const TapZoneAction(this.label, this.icon);

  final String label;
  final IconData icon;
}

/// Which screen edge, if any, adjusts brightness with a vertical swipe.
enum BrightnessSwipeEdge {
  none('Off'),
  left('Left edge'),
  right('Right edge');

  const BrightnessSwipeEdge(this.label);

  final String label;
}

/// Reader gestures: the six tap zones and the brightness edge swipe.
///
/// The reader screen is a 2-row x 3-column grid. Zones are indexed in reading
/// order:
///
/// ```
///   0 Top Left     1 Top Center     2 Top Right
///   3 Bottom Left  4 Bottom Center  5 Bottom Right
/// ```
///
/// Created once in `main()` (like `LibraryDisplayController`), handed down to
/// the Settings screen and the reader, and never disposed: it lives as long as
/// the process.
class ReaderGestureController extends ChangeNotifier {
  ReaderGestureController._(this._zones, this._brightnessEdge);

  static const int rows = 2;
  static const int columns = 3;
  static const int zoneCount = rows * columns;

  static const String tapZonesKey = 'panelshift.reader.tapZones.v1';
  static const String brightnessEdgeKey = 'panelshift.reader.brightnessEdge.v1';

  /// Left column back, center column controls, right column forward: what the
  /// reader did before tap zones became configurable.
  static const List<TapZoneAction> defaultTapZones = <TapZoneAction>[
    TapZoneAction.back,
    TapZoneAction.showControls,
    TapZoneAction.forward,
    TapZoneAction.back,
    TapZoneAction.showControls,
    TapZoneAction.forward,
  ];

  /// Short position names, indexed like the zones.
  static const List<String> zoneLabels = <String>[
    'Top Left',
    'Top Center',
    'Top Right',
    'Bottom Left',
    'Bottom Center',
    'Bottom Right',
  ];

  List<TapZoneAction> _zones;
  BrightnessSwipeEdge _brightnessEdge;

  /// Reads both settings once. Missing, short or unknown values fall back to
  /// the defaults, so a damaged preference can never break the reader.
  static Future<ReaderGestureController> load() async {
    List<TapZoneAction> zones = List<TapZoneAction>.of(defaultTapZones);
    BrightnessSwipeEdge edge = BrightnessSwipeEdge.none;
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final List<String>? storedZones = prefs.getStringList(tapZonesKey);
      if (storedZones != null && storedZones.length == zoneCount) {
        final List<TapZoneAction> parsed = <TapZoneAction>[];
        for (final String name in storedZones) {
          TapZoneAction? match;
          for (final TapZoneAction action in TapZoneAction.values) {
            if (action.name == name) match = action;
          }
          if (match == null) break;
          parsed.add(match);
        }
        if (parsed.length == zoneCount) zones = parsed;
      }
      final String? storedEdge = prefs.getString(brightnessEdgeKey);
      for (final BrightnessSwipeEdge candidate in BrightnessSwipeEdge.values) {
        if (candidate.name == storedEdge) edge = candidate;
      }
    } catch (e, st) {
      debugPrint('Reader gesture settings load failed: $e\n$st');
    }
    return ReaderGestureController._(zones, edge);
  }

  /// A read-only copy of the six actions, indexed by zone.
  List<TapZoneAction> get tapZones =>
      List<TapZoneAction>.unmodifiable(_zones);

  BrightnessSwipeEdge get brightnessEdge => _brightnessEdge;

  bool get isDefaultTapZones => listEquals(_zones, defaultTapZones);

  TapZoneAction actionForZone(int index) {
    if (index < 0 || index >= zoneCount) return TapZoneAction.none;
    return _zones[index];
  }

  /// [normalized] is a tap position divided by the viewport size, so both
  /// components are in 0..1 (values outside are clamped onto the nearest zone).
  TapZoneAction actionForNormalizedOffset(Offset normalized) {
    final double dx = normalized.dx.isFinite ? normalized.dx : 0.5;
    final double dy = normalized.dy.isFinite ? normalized.dy : 0.5;
    final int col = (dx * columns).floor().clamp(0, columns - 1).toInt();
    final int row = (dy * rows).floor().clamp(0, rows - 1).toInt();
    return _zones[row * columns + col];
  }

  void setZoneAction(int index, TapZoneAction action) {
    if (index < 0 || index >= zoneCount || _zones[index] == action) return;
    _zones = List<TapZoneAction>.of(_zones)..[index] = action;
    _changed();
  }

  /// Replaces all six zones at once. Ignored unless exactly six are given.
  void applyPreset(List<TapZoneAction> sixActions) {
    if (sixActions.length != zoneCount) return;
    if (listEquals(_zones, sixActions)) return;
    _zones = List<TapZoneAction>.of(sixActions);
    _changed();
  }

  void resetTapZones() => applyPreset(defaultTapZones);

  void setBrightnessEdge(BrightnessSwipeEdge edge) {
    if (_brightnessEdge == edge) return;
    _brightnessEdge = edge;
    _changed();
  }

  void _changed() {
    notifyListeners();
    _save();
  }

  // Fire-and-forget: the in-memory value is already authoritative.
  Future<void> _save() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
        tapZonesKey,
        _zones.map((TapZoneAction a) => a.name).toList(),
      );
      await prefs.setString(brightnessEdgeKey, _brightnessEdge.name);
    } catch (e, st) {
      debugPrint('Reader gesture settings save failed: $e\n$st');
    }
  }
}
