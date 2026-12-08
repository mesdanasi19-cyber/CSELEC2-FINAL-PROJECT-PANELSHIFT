import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// What auto-delete removes once a finished comic's reader has been closed.
enum AutoDeleteScope {
  /// Library entry, cover, index and progress. The source file stays.
  libraryOnly,

  /// All of the above, plus the file (or SAF document) on the device.
  libraryAndFile,
}

/// Storage preferences. Created once in `main()` and alive for the whole
/// process. Setters notify immediately and persist in the background.
class StorageController extends ChangeNotifier {
  StorageController._(
    this._prefs, {
    required bool autoDeleteFinished,
    required AutoDeleteScope autoDeleteScope,
    required bool retainCbrCache,
  }) : _autoDeleteFinished = autoDeleteFinished,
       _autoDeleteScope = autoDeleteScope,
       _retainCbrCache = retainCbrCache;

  static const String _autoDeleteKey = 'panelshift.autoDeleteFinished.v1';
  static const String _scopeKey = 'panelshift.autoDeleteScope.v1';
  static const String _retainCbrKey = 'panelshift.retainCbrCache.v1';

  /// Never throws. If preferences cannot be read, the defaults apply and
  /// changes last only for this run.
  static Future<StorageController> load() async {
    SharedPreferences? prefs;
    bool autoDelete = false;
    AutoDeleteScope scope = AutoDeleteScope.libraryOnly;
    bool retain = true;
    try {
      prefs = await SharedPreferences.getInstance();
      autoDelete = prefs.getBool(_autoDeleteKey) ?? false;
      final String? stored = prefs.getString(_scopeKey);
      for (final AutoDeleteScope candidate in AutoDeleteScope.values) {
        if (candidate.name == stored) scope = candidate;
      }
      retain = prefs.getBool(_retainCbrKey) ?? true;
    } catch (e) {
      debugPrint('PanelShift: could not load storage settings: $e');
    }
    return StorageController._(
      prefs,
      autoDeleteFinished: autoDelete,
      autoDeleteScope: scope,
      retainCbrCache: retain,
    );
  }

  final SharedPreferences? _prefs;
  bool _autoDeleteFinished;
  AutoDeleteScope _autoDeleteScope;
  bool _retainCbrCache;

  bool get autoDeleteFinished => _autoDeleteFinished;
  AutoDeleteScope get autoDeleteScope => _autoDeleteScope;

  /// Keep `.cbr` extractions after closing (up to the cache's LRU limit).
  bool get retainCbrCache => _retainCbrCache;

  Future<void> setAutoDeleteFinished(bool value) async {
    if (value == _autoDeleteFinished) return;
    _autoDeleteFinished = value;
    notifyListeners();
    await _persist((SharedPreferences p) => p.setBool(_autoDeleteKey, value));
  }

  Future<void> setAutoDeleteScope(AutoDeleteScope value) async {
    if (value == _autoDeleteScope) return;
    _autoDeleteScope = value;
    notifyListeners();
    await _persist((SharedPreferences p) => p.setString(_scopeKey, value.name));
  }

  Future<void> setRetainCbrCache(bool value) async {
    if (value == _retainCbrCache) return;
    _retainCbrCache = value;
    notifyListeners();
    await _persist((SharedPreferences p) => p.setBool(_retainCbrKey, value));
  }

  Future<void> _persist(
    Future<bool> Function(SharedPreferences prefs) write,
  ) async {
    final SharedPreferences? prefs = _prefs;
    if (prefs == null) return;
    try {
      await write(prefs);
    } catch (e) {
      debugPrint('PanelShift: could not save storage setting: $e');
    }
  }
}
