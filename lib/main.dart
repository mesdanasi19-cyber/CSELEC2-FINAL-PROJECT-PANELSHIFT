import 'dart:async';

import 'package:flutter/material.dart';

import 'home/home_screen.dart';
import 'services/comic_cache_service.dart';
import 'settings/app_theme.dart';
import 'settings/library_display_controller.dart';
import 'settings/reader_gesture_controller.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Orphan cleanup is pure disk I/O. Started before the first frame it competes
  // with the library's cover reads on slow flash storage, so it waits until the
  // UI has settled.
  unawaited(
    Future<void>.delayed(const Duration(seconds: 4))
        .then<void>((_) => ComicCacheService.instance.purgeOrphans())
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
  final ReaderGestureController gestureController =
      await ReaderGestureController.load();
  runApp(
    PanelShiftApp(
      themeController: themeController,
      displayController: displayController,
      gestureController: gestureController,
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
    required this.gestureController,
  });

  final AppThemeController themeController;
  final LibraryDisplayController displayController;
  final ReaderGestureController gestureController;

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
        gestureController: gestureController,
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
