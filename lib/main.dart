import 'dart:async';

import 'package:flutter/material.dart';

import 'home/home_screen.dart';
import 'home/shelf_decor_controller.dart';
import 'services/comic_cache_service.dart';
import 'services/reading_stats_service.dart';
import 'settings/app_theme.dart';
import 'settings/home_shortcuts_controller.dart';
import 'settings/library_display_controller.dart';
import 'settings/page_layout_controller.dart';
import 'settings/reader_bar_controller.dart';
import 'settings/reader_gesture_controller.dart';
import 'settings/storage_controller.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Orphan cleanup is pure disk I/O. Started before the first frame it competes
  // with the library's cover reads on slow flash storage, so it waits until the
  // UI has settled.
  final Future<StorageController> storageLoad = StorageController.load();
  unawaited(
    Future<void>.delayed(const Duration(seconds: 4))
        .then<void>((_) async {
          await ComicCacheService.instance.purgeOrphans();
          // Catches extractions left over if the app was killed while reading.
          if (!(await storageLoad).retainCbrCache) {
            await ComicCacheService.instance.clearCbrCache();
          }
        })
        .catchError((Object error, StackTrace st) {
          debugPrint('PanelShift cache cleanup failed: $error');
        }),
  );
  // The settings controllers are loaded before the first frame so the app
  // never flashes default colors or the wrong library layout first.
  // SharedPreferences is a single small file, read once and cached.
  final AppThemeController themeController = await AppThemeController.load();
  final LibraryDisplayController displayController =
  await LibraryDisplayController.load();
  final HomeShortcutsController homeShortcutsController =
  HomeShortcutsController();
  await homeShortcutsController.load();
  final ShelfDecorController shelfDecorController = ShelfDecorController();
  await shelfDecorController.load();
  final ReaderGestureController gestureController =
  await ReaderGestureController.load();
  // Pinned reader-bar tools and reading defaults. Pure SharedPreferences: no
  // audio or reader work happens here (the page sound is prepared lazily).
  final ReaderBarController readerBarController =
      await ReaderBarController.load();
  // Page fit mode, oversized-panel splitting and zoom carry-over.
  final PageLayoutController pageLayoutController =
      await PageLayoutController.load();
  final StorageController storageController = await storageLoad;
  // Local reading stats (loaded once before the app UI appears).
  await ReadingStatsService.load();
  runApp(
    PanelShiftApp(
      themeController: themeController,
      displayController: displayController,
      homeShortcutsController: homeShortcutsController,
      shelfDecorController: shelfDecorController,
      gestureController: gestureController,
      readerBarController: readerBarController,
      pageLayoutController: pageLayoutController,
      storageController: storageController,
    ),
  );
}

/// The controllers live for the whole process, so they are created in [main]
/// and simply handed down; nothing here needs to dispose them.
class PanelShiftApp extends StatelessWidget {
  const PanelShiftApp({
    super.key,
    required this.themeController,
    required this.displayController,
    required this.homeShortcutsController,
    required this.shelfDecorController,
    required this.gestureController,
    required this.readerBarController,
    required this.pageLayoutController,
    required this.storageController,
  });

  final AppThemeController themeController;
  final LibraryDisplayController displayController;
  final HomeShortcutsController homeShortcutsController;
  final ShelfDecorController shelfDecorController;
  final ReaderGestureController gestureController;
  final ReaderBarController readerBarController;
  final PageLayoutController pageLayoutController;
  final StorageController storageController;

  @override
  Widget build(BuildContext context) {
    // The home screen is passed as the builder's `child`: a theme change
    // rebuilds MaterialApp only, and the screen's State is never replaced.
    // Routes pushed above it (Settings) restyle live because they read the
    // same MaterialApp theme.
    return ValueListenableBuilder<AppThemeSettings>(
      valueListenable: themeController,
      child: ComicProcessorScreen(
        title: 'PanelShift Core Engine',
        themeController: themeController,
        displayController: displayController,
        homeShortcutsController: homeShortcutsController,
        shelfDecorController: shelfDecorController,
        gestureController: gestureController,
        readerBarController: readerBarController,
        pageLayoutController: pageLayoutController,
        storageController: storageController,
      ),
      builder: (BuildContext context, AppThemeSettings settings, Widget? home) {
        return MaterialApp(
          title: 'PanelShift Core',
          theme: settings.toThemeData(),
          home: home,
        );
      },
    );
  }
}
