import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// ==========================================
/// 0. App theme (seed color + brightness)
/// ==========================================

/// One selectable seed color. [monochrome] renders the whole Material scheme in
/// neutral greys (used by "Monochrome Slate").
@immutable
class AppThemePreset {
  const AppThemePreset(this.name, this.argb, {this.monochrome = false});

  final String name;

  /// 0xAARRGGBB. This int is what gets persisted.
  final int argb;
  final bool monochrome;

  Color get color => Color(argb);
}

class AppThemePresets {
  const AppThemePresets._();

  static const AppThemePreset deepPurple = AppThemePreset(
    'Deep Purple',
    0xFF673AB7,
  );
  static const AppThemePreset crimson = AppThemePreset('Crimson', 0xFFC62828);
  static const AppThemePreset cobalt = AppThemePreset(
    'Cobalt Blue',
    0xFF0047AB,
  );
  static const AppThemePreset emerald = AppThemePreset('Emerald', 0xFF2E9E6B);
  static const AppThemePreset amber = AppThemePreset('Amber', 0xFFFFB300);
  static const AppThemePreset rose = AppThemePreset('Rose', 0xFFF06292);
  static const AppThemePreset slate = AppThemePreset(
    'Monochrome Slate',
    0xFF607D8B,
    monochrome: true,
  );

  static const List<AppThemePreset> all = <AppThemePreset>[
    deepPurple,
    crimson,
    cobalt,
    emerald,
    amber,
    rose,
    slate,
  ];

  /// The preset saved as [argb], or Deep Purple for anything unknown.
  static AppThemePreset byArgb(int? argb) {
    for (final AppThemePreset preset in all) {
      if (preset.argb == argb) return preset;
    }
    return deepPurple;
  }
}

/// Immutable theme choice: seed color + dark/light.
@immutable
class AppThemeSettings {
  const AppThemeSettings({required this.preset, required this.brightness});

  static const AppThemeSettings defaults = AppThemeSettings(
    preset: AppThemePresets.deepPurple,
    brightness: Brightness.dark,
  );

  final AppThemePreset preset;
  final Brightness brightness;

  ThemeData toThemeData() {
    final ColorScheme scheme = ColorScheme.fromSeed(
      seedColor: preset.color,
      brightness: brightness,
      dynamicSchemeVariant: preset.monochrome
          ? DynamicSchemeVariant.monochrome
          : DynamicSchemeVariant.tonalSpot,
    );
    return ThemeData(
      colorScheme: scheme,
      useMaterial3: true,
      brightness: brightness,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AppThemeSettings &&
      other.preset.argb == preset.argb &&
      other.brightness == brightness;

  @override
  int get hashCode => Object.hash(preset.argb, brightness);
}

/// Holds the live theme at the app root. The Settings screen only ever calls
/// [select]; `PanelShiftApp` listens and rebuilds the [MaterialApp] with the
/// new [ThemeData], so the screens below keep their State (scroll position,
/// search, selection, pre-indexer queue).
class AppThemeController extends ValueNotifier<AppThemeSettings> {
  AppThemeController([AppThemeSettings initial = AppThemeSettings.defaults])
    : super(initial);

  static const String seedKey = 'panelshift.themeSeed.v1';
  static const String brightnessKey = 'panelshift.themeBrightness.v1';

  /// Reads the saved theme and returns a controller already holding it, so
  /// `main()` can hand it to the app before the first frame.
  static Future<AppThemeController> load() async =>
      AppThemeController(await loadSaved());

  static Future<AppThemeSettings> loadSaved() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      return AppThemeSettings(
        preset: AppThemePresets.byArgb(prefs.getInt(seedKey)),
        brightness: prefs.getString(brightnessKey) == Brightness.light.name
            ? Brightness.light
            : Brightness.dark,
      );
    } catch (e) {
      debugPrint('PanelShift: could not load theme: $e');
      return AppThemeSettings.defaults;
    }
  }

  void select({AppThemePreset? preset, Brightness? brightness}) {
    final AppThemeSettings next = AppThemeSettings(
      preset: preset ?? value.preset,
      brightness: brightness ?? value.brightness,
    );
    if (next == value) return;
    value = next;
    unawaited(_save(next));
  }

  Future<void> _save(AppThemeSettings settings) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setInt(seedKey, settings.preset.argb);
      await prefs.setString(brightnessKey, settings.brightness.name);
    } catch (e) {
      debugPrint('PanelShift: could not save theme: $e');
    }
  }
}
