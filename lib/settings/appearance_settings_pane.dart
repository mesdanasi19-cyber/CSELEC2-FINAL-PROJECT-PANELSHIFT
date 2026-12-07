import 'package:flutter/material.dart';

import '../home/library_models.dart';
import 'app_theme.dart';
import 'library_display_controller.dart';
import 'settings_widgets.dart';

/// Settings > App > Appearance: theme mode, accent color, comic titles.
///
/// Returns plain cards in a [Column]; the host (wide detail pane or narrow
/// detail page) provides the scrolling and padding. To add another card,
/// insert it in the list below.
class AppearanceSettingsPane extends StatelessWidget {
  const AppearanceSettingsPane({
    super.key,
    required this.themeController,
    required this.displayController,
  });

  final AppThemeController themeController;
  final LibraryDisplayController displayController;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _ThemeModeCard(controller: themeController),
        const SizedBox(height: kSettingsCardGap),
        _AccentColorCard(controller: themeController),
        const SizedBox(height: kSettingsCardGap),
        _ShowTitlesCard(controller: displayController),
      ],
    );
  }
}

// -----------------------------------------------------------------------------
// Theme mode
// -----------------------------------------------------------------------------

class _ThemeModeCard extends StatelessWidget {
  const _ThemeModeCard({required this.controller});

  final AppThemeController controller;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return SettingsCard(
      title: 'Theme mode',
      description:
          'Bookshelf wood follows the mode: walnut in dark, oak in light.',
      child: ValueListenableBuilder<AppThemeSettings>(
        valueListenable: controller,
        builder: (BuildContext context, AppThemeSettings settings, _) {
          return SizedBox(
            width: double.infinity,
            child: SegmentedButton<Brightness>(
              showSelectedIcon: false,
              style: SegmentedButton.styleFrom(
                backgroundColor: scheme.surface,
                foregroundColor: scheme.onSurface,
                selectedBackgroundColor: scheme.primaryContainer,
                selectedForegroundColor: scheme.onPrimaryContainer,
                side: BorderSide(color: scheme.outlineVariant),
              ),
              segments: const <ButtonSegment<Brightness>>[
                ButtonSegment<Brightness>(
                  value: Brightness.light,
                  icon: Icon(Icons.light_mode_outlined),
                  label: Text('Light'),
                ),
                ButtonSegment<Brightness>(
                  value: Brightness.dark,
                  icon: Icon(Icons.dark_mode_outlined),
                  label: Text('Dark'),
                ),
              ],
              selected: <Brightness>{settings.brightness},
              onSelectionChanged: (Set<Brightness> selection) =>
                  controller.select(brightness: selection.first),
            ),
          );
        },
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// Accent color
// -----------------------------------------------------------------------------

class _AccentColorCard extends StatelessWidget {
  const _AccentColorCard({required this.controller});

  final AppThemeController controller;

  @override
  Widget build(BuildContext context) {
    return SettingsCard(
      title: 'Accent color',
      child: ValueListenableBuilder<AppThemeSettings>(
        valueListenable: controller,
        builder: (BuildContext context, AppThemeSettings settings, _) {
          return Wrap(
            spacing: 6,
            runSpacing: 10,
            children: [
              for (final AppThemePreset preset in AppThemePresets.all)
                _AccentSwatch(
                  preset: preset,
                  selected: preset.argb == settings.preset.argb,
                  onTap: () => controller.select(preset: preset),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _AccentSwatch extends StatelessWidget {
  const _AccentSwatch({
    required this.preset,
    required this.selected,
    required this.onTap,
  });

  final AppThemePreset preset;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final Color color = preset.color;
    final Color onColor =
        ThemeData.estimateBrightnessForColor(color) == Brightness.dark
        ? Colors.white
        : Colors.black;

    return Semantics(
      button: true,
      selected: selected,
      label: preset.name,
      excludeSemantics: true,
      child: SizedBox(
        width: 76,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Outer ring is the "active" marker: primary when selected,
                // invisible (same size, so nothing shifts) otherwise.
                AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: selected ? scheme.primary : Colors.transparent,
                      width: 2.5,
                    ),
                  ),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: color,
                      shape: BoxShape.circle,
                      border: Border.all(color: scheme.outlineVariant),
                    ),
                    child: SizedBox(
                      width: 40,
                      height: 40,
                      child: selected
                          ? Icon(Icons.check, size: 22, color: onColor)
                          : null,
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  preset.name,
                  maxLines: 2,
                  textAlign: TextAlign.center,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontSize: 10.5,
                    height: 1.15,
                    color: selected ? scheme.primary : scheme.onSurfaceVariant,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// Show comic titles
// -----------------------------------------------------------------------------

class _ShowTitlesCard extends StatelessWidget {
  const _ShowTitlesCard({required this.controller});

  final LibraryDisplayController controller;

  static String _label(LibraryViewMode mode) => switch (mode) {
    LibraryViewMode.grid => 'Grid',
    LibraryViewMode.list => 'List',
    LibraryViewMode.stack => 'Stack',
    LibraryViewMode.verticalStack => 'Vertical Stack',
  };

  @override
  Widget build(BuildContext context) {
    return SettingsCard(
      title: 'Show comic titles',
      description: 'Choose for every layout at once, or one layout at a time.',
      bodyPadding: const EdgeInsets.only(top: 8, bottom: 8),
      child: ListenableBuilder(
        listenable: controller,
        builder: (BuildContext context, _) {
          final bool all = LibraryViewMode.values.every(
            controller.showTitleFor,
          );
          return Column(
            children: [
              SettingsSwitchTile(
                title: 'All layouts',
                value: all,
                onChanged: controller.setShowTitleForAll,
              ),
              const SettingsDivider(),
              for (final LibraryViewMode mode in LibraryViewMode.values)
                SettingsSwitchTile(
                  title: _label(mode),
                  subtitle:
                      mode == LibraryViewMode.grid && controller.bookshelfMode
                      ? 'The 3D bookshelf grid shows covers only, so this '
                            'applies when the backdrop is off.'
                      : null,
                  value: controller.showTitleFor(mode),
                  onChanged: (bool show) => controller.setShowTitle(mode, show),
                ),
            ],
          );
        },
      ),
    );
  }
}
