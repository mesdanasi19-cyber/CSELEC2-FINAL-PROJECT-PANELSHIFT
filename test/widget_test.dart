import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:panelshift/settings/storage_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:panelshift/main.dart';
import 'package:panelshift/settings/app_theme.dart';
import 'package:panelshift/settings/library_display_controller.dart';
import 'package:panelshift/settings/reader_gesture_controller.dart';
import 'package:panelshift/settings/reader_bar_controller.dart';
import 'package:panelshift/settings/page_layout_controller.dart';
import 'package:panelshift/settings/home_shortcuts_controller.dart';
import 'package:panelshift/home/shelf_decor_controller.dart';

void main() {
  testWidgets('PanelShiftApp smoke test', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final AppThemeController themeController =
    await AppThemeController.load();
    final LibraryDisplayController displayController =
    await LibraryDisplayController.load();
    final ReaderGestureController gestureController =
    await ReaderGestureController.load();
    final StorageController storageController =
    await StorageController.load();
    final ReaderBarController readerBarController =
    await ReaderBarController.load();
    final PageLayoutController pageLayoutController =
    await PageLayoutController.load();
    final HomeShortcutsController homeShortcutsController =
    HomeShortcutsController();
    final ShelfDecorController shelfDecorController =
    ShelfDecorController();

    await tester.pumpWidget(
      PanelShiftApp(
        themeController: themeController,
        displayController: displayController,
        gestureController: gestureController,
        storageController: storageController,
        readerBarController: readerBarController,
        pageLayoutController: pageLayoutController,
        homeShortcutsController: homeShortcutsController,
        shelfDecorController: shelfDecorController,
      ),
    );
    await tester.pump();

    expect(find.byType(PanelShiftApp), findsOneWidget);
    expect(find.byType(MaterialApp), findsOneWidget);
  });
}