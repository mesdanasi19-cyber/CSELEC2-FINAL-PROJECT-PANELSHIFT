import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../home/library_models.dart';

/// ==========================================
/// Library display settings
/// ==========================================

/// Holds how the library dashboard is laid out and persists every change.
///
/// Created once in `main()` (see [load]) and shared by the home screen, which
/// listens and re-lays out, and the Settings screen, which only calls the
/// `set...` methods. Each setter ignores a no-op, updates the value, notifies
/// once and saves in the background, mirroring `AppThemeController`.
///
/// The SharedPreferences keys are the ones the home screen has always used, so
/// settings saved by earlier versions keep working.
class LibraryDisplayController extends ChangeNotifier {
  LibraryDisplayController({
    LibraryViewMode viewMode = LibraryViewMode.grid,
    bool bookshelfMode = false,
    int gridColumns = 0,
    Map<LibraryViewMode, bool> showTitleOverrides =
        const <LibraryViewMode, bool>{},
  }) : _viewMode = viewMode,
       _bookshelfMode = bookshelfMode,
       _gridColumns = columnChoices.contains(gridColumns) ? gridColumns : 0,
       _showTitleOverrides = Map<LibraryViewMode, bool>.of(showTitleOverrides);

  static const String viewModeKey = 'panelshift.libraryViewMode.v1';
  static const String bookshelfModeKey = 'panelshift.bookshelfMode.v1';
  static const String gridColumnsKey = 'panelshift.gridColumns.v1';

  /// Per-view-mode title visibility: `panelshift.home.showTitle.<mode name>`.
  static const String showTitleKeyPrefix = 'panelshift.home.showTitle.';

  /// Comics per row in the grid: 0 = Auto (responsive), otherwise 2..6.
  static const List<int> columnChoices = <int>[0, 2, 3, 4, 5, 6];

  LibraryViewMode _viewMode;
  bool _bookshelfMode;
  int _gridColumns;
  final Map<LibraryViewMode, bool> _showTitleOverrides;

  LibraryViewMode get viewMode => _viewMode;
  bool get bookshelfMode => _bookshelfMode;

  /// 0 = Auto, otherwise 2..6.
  int get gridColumns => _gridColumns;

  /// Only the modes the user has toggled. A mode that is missing follows
  /// [LibraryViewMode.defaultShowTitle] (see [showTitleFor]).
  Map<LibraryViewMode, bool> get showTitleOverrides =>
      Map<LibraryViewMode, bool>.unmodifiable(_showTitleOverrides);

  bool showTitleFor(LibraryViewMode mode) =>
      _showTitleOverrides[mode] ?? mode.defaultShowTitle;

  /// Reads every saved value and returns a controller already holding them,
  /// so `main()` can hand it to the app before the first frame.
  static Future<LibraryDisplayController> load() async {
    LibraryViewMode viewMode = LibraryViewMode.grid;
    bool bookshelf = false;
    int columns = 0;
    final Map<LibraryViewMode, bool> titles = <LibraryViewMode, bool>{};
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();

      final String? storedMode = prefs.getString(viewModeKey);
      for (final LibraryViewMode candidate in LibraryViewMode.values) {
        if (candidate.name == storedMode) {
          viewMode = candidate;
          break;
        }
      }

      bookshelf = prefs.getBool(bookshelfModeKey) ?? false;

      final int? storedColumns = prefs.getInt(gridColumnsKey);
      if (storedColumns != null && columnChoices.contains(storedColumns)) {
        columns = storedColumns;
      }

      for (final LibraryViewMode mode in LibraryViewMode.values) {
        final bool? value = prefs.getBool('$showTitleKeyPrefix${mode.name}');
        if (value != null) titles[mode] = value;
      }
    } catch (e) {
      debugPrint('PanelShift: could not load library display settings: $e');
    }
    return LibraryDisplayController(
      viewMode: viewMode,
      bookshelfMode: bookshelf,
      gridColumns: columns,
      showTitleOverrides: titles,
    );
  }

  void setViewMode(LibraryViewMode mode) {
    if (mode == _viewMode) return;
    _viewMode = mode;
    notifyListeners();
    unawaited(_saveString(viewModeKey, mode.name));
  }

  void setBookshelfMode(bool enabled) {
    if (enabled == _bookshelfMode) return;
    _bookshelfMode = enabled;
    notifyListeners();
    unawaited(_saveBool(bookshelfModeKey, enabled));
  }

  /// [columns] is 0 (Auto) or 2..6; anything else is ignored.
  void setGridColumns(int columns) {
    if (columns == _gridColumns || !columnChoices.contains(columns)) return;
    _gridColumns = columns;
    notifyListeners();
    unawaited(_saveInt(gridColumnsKey, columns));
  }

  /// Title visibility for one view mode only.
  void setShowTitle(LibraryViewMode mode, bool show) {
    if (show == showTitleFor(mode)) return;
    _showTitleOverrides[mode] = show;
    notifyListeners();
    unawaited(_saveBool('$showTitleKeyPrefix${mode.name}', show));
  }

  /// Title visibility for every view mode at once.
  void setShowTitleForAll(bool show) {
    final List<LibraryViewMode> changed = <LibraryViewMode>[
      for (final LibraryViewMode mode in LibraryViewMode.values)
        if (showTitleFor(mode) != show) mode,
    ];
    if (changed.isEmpty) return;
    for (final LibraryViewMode mode in changed) {
      _showTitleOverrides[mode] = show;
    }
    notifyListeners();
    for (final LibraryViewMode mode in changed) {
      unawaited(_saveBool('$showTitleKeyPrefix${mode.name}', show));
    }
  }

  Future<void> _saveString(String key, String value) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, value);
    } catch (e) {
      debugPrint('PanelShift: could not save $key: $e');
    }
  }

  Future<void> _saveBool(String key, bool value) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setBool(key, value);
    } catch (e) {
      debugPrint('PanelShift: could not save $key: $e');
    }
  }

  Future<void> _saveInt(String key, int value) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setInt(key, value);
    } catch (e) {
      debugPrint('PanelShift: could not save $key: $e');
    }
  }
}
