import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// ==========================================
/// Home screen shortcuts
/// ==========================================

/// Every button the home header can show, in canonical display order.
/// The names are persisted, so do not rename them.
enum HomeShortcutId {
  search,
  view,
  sort,
  settings,
  sections,
  importComic,
  bookshelfMode,
  showTitles,
  readingStats,
  openLastRead,
  syncWatchFolder,
  deleteAllRead,
  shelfDecor,
  arrangeShelf,
}

extension HomeShortcutIdInfo on HomeShortcutId {
  String get title => switch (this) {
    HomeShortcutId.search => 'Search',
    HomeShortcutId.view => 'View mode',
    HomeShortcutId.sort => 'Sort',
    HomeShortcutId.settings => 'Settings',
    HomeShortcutId.sections => 'Sections',
    HomeShortcutId.importComic => 'Import',
    HomeShortcutId.bookshelfMode => 'Bookshelf Mode',
    HomeShortcutId.showTitles => 'Comic titles',
    HomeShortcutId.readingStats => 'Reading Stats',
    HomeShortcutId.openLastRead => 'Continue reading',
    HomeShortcutId.syncWatchFolder => 'Sync folder',
    HomeShortcutId.deleteAllRead => 'Delete all read',
    HomeShortcutId.shelfDecor => 'Shelf Decor',
    HomeShortcutId.arrangeShelf => 'Arrange shelf',
  };

  String get description => switch (this) {
    HomeShortcutId.search => 'Find comics by title',
    HomeShortcutId.view => 'Change the library layout',
    HomeShortcutId.sort => 'Order comics and sections',
    HomeShortcutId.settings => 'Open app settings',
    HomeShortcutId.sections => 'Jump to a library section',
    HomeShortcutId.importComic => 'Add comics to your library',
    HomeShortcutId.bookshelfMode => 'Turn 3D shelves on or off',
    HomeShortcutId.showTitles => 'Show or hide titles in this view',
    HomeShortcutId.readingStats => 'See your goal, totals and streaks',
    HomeShortcutId.openLastRead => 'Open the last comic you read',
    HomeShortcutId.syncWatchFolder => 'Check the watch folder for new comics',
    HomeShortcutId.deleteAllRead => 'Remove finished comics, after confirming',
    HomeShortcutId.shelfDecor => 'Place decor items on your vertical bookshelf',
    HomeShortcutId.arrangeShelf => 'Drag comics and decor to reorder your shelf',
  };

  IconData get icon => switch (this) {
    HomeShortcutId.search => Icons.search,
    HomeShortcutId.view => Icons.grid_view_outlined,
    HomeShortcutId.sort => Icons.sort,
    HomeShortcutId.settings => Icons.settings_outlined,
    HomeShortcutId.sections => Icons.bookmarks_outlined,
    HomeShortcutId.importComic => Icons.library_add_outlined,
    HomeShortcutId.bookshelfMode => Icons.shelves,
    HomeShortcutId.showTitles => Icons.title,
    HomeShortcutId.readingStats => Icons.insights_outlined,
    HomeShortcutId.openLastRead => Icons.auto_stories_outlined,
    HomeShortcutId.syncWatchFolder => Icons.sync,
    HomeShortcutId.deleteAllRead => Icons.delete_sweep_outlined,
    HomeShortcutId.shelfDecor => Icons.local_florist_outlined,
    HomeShortcutId.arrangeShelf => Icons.open_with,
  };

  /// Pinned shortcuts cannot be turned off.
  bool get isPinnedByDefault => this == HomeShortcutId.settings;
}

/// Which shortcuts are enabled, and in what order. Each change notifies once
/// and saves in the background.
class HomeShortcutsController extends ChangeNotifier {
  static const String storageKey = 'panelshift.home.shortcuts.v1';

  static const List<HomeShortcutId> defaultShortcuts = <HomeShortcutId>[
    HomeShortcutId.search,
    HomeShortcutId.view,
    HomeShortcutId.sort,
    HomeShortcutId.settings,
    HomeShortcutId.sections,
  ];

  List<HomeShortcutId> _shortcuts = List<HomeShortcutId>.of(defaultShortcuts);

  /// Enabled shortcuts in the user's order.
  List<HomeShortcutId> get shortcuts =>
      List<HomeShortcutId>.unmodifiable(_shortcuts);

  bool isEnabled(HomeShortcutId id) => _shortcuts.contains(id);

  bool get isDefault => listEquals(_shortcuts, defaultShortcuts);

  Future<void> load() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final List<String>? stored = prefs.getStringList(storageKey);
      if (stored == null) return;

      final Map<String, HomeShortcutId> byName = HomeShortcutId.values
          .asNameMap();
      // A set literal drops duplicates and keeps first-seen order.
      final Set<HomeShortcutId> clean = <HomeShortcutId>{
        for (final String name in stored)
          if (byName[name] case final HomeShortcutId id) id,
      };
      if (clean.isEmpty) return;
      clean.add(HomeShortcutId.settings);
      _shortcuts = clean.toList();
      notifyListeners();
    } catch (e) {
      debugPrint('PanelShift: could not load home shortcuts: $e');
    }
  }

  int maxButtonsForWidth(double width) {
    if (width < 360) return 4;
    if (width < 600) return 5;
    if (width < 840) return 6;
    return 8;
  }

  /// The buttons that fit on a screen of [width]. Overflow choices stay saved.
  /// Settings always fits: if it is ordered past the cut, it takes the last
  /// visible slot.
  List<HomeShortcutId> visibleShortcutsForWidth(double width) {
    final List<HomeShortcutId> visible = _shortcuts
        .take(maxButtonsForWidth(width))
        .toList();
    if (!visible.contains(HomeShortcutId.settings)) {
      visible.last = HomeShortcutId.settings;
    }
    return List<HomeShortcutId>.unmodifiable(visible);
  }

  void setEnabled(HomeShortcutId id, bool enabled) {
    if (enabled == isEnabled(id)) return;
    if (!enabled && id.isPinnedByDefault) return;
    enabled ? _shortcuts.add(id) : _shortcuts.remove(id);
    _commit();
  }

  /// Indices refer to [shortcuts] and follow [ReorderableListView.onReorder],
  /// where [newIndex] is counted before the dragged item is removed.
  void reorder(int oldIndex, int newIndex) {
    if (oldIndex < 0 || oldIndex >= _shortcuts.length) return;
    if (newIndex > oldIndex) newIndex -= 1;
    final int target = math.max(0, math.min(newIndex, _shortcuts.length - 1));
    if (target == oldIndex) return;
    _shortcuts.insert(target, _shortcuts.removeAt(oldIndex));
    _commit();
  }

  void resetToDefault() {
    if (isDefault) return;
    _shortcuts = List<HomeShortcutId>.of(defaultShortcuts);
    _commit();
  }

  void _commit() {
    notifyListeners();
    unawaited(
      _save(<String>[for (final HomeShortcutId id in _shortcuts) id.name]),
    );
  }

  Future<void> _save(List<String> names) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(storageKey, names);
    } catch (e) {
      debugPrint('PanelShift: could not save $storageKey: $e');
    }
  }
}
