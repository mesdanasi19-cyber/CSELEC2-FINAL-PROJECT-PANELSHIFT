import 'package:flutter/material.dart';

import '../home/library_models.dart';
import 'library_display_controller.dart';
import 'settings_widgets.dart';

/// Settings > App > Bookshelf Mode: library layout, 3D backdrop, grid columns.
///
/// Returns plain cards in a [Column]; the host provides scrolling and padding.
/// Each control is its own [SettingsCard], so a new bookshelf option is one
/// more card inserted into the list below.
class BookshelfSettingsPane extends StatelessWidget {
  const BookshelfSettingsPane({super.key, required this.controller});

  final LibraryDisplayController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (BuildContext context, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _LayoutCard(controller: controller),
            const SizedBox(height: kSettingsCardGap),
            _BackdropCard(controller: controller),
            const SizedBox(height: kSettingsCardGap),
            _GridColumnsCard(controller: controller),
          ],
        );
      },
    );
  }
}

// -----------------------------------------------------------------------------
// Library layout
// -----------------------------------------------------------------------------

class _LayoutCard extends StatelessWidget {
  const _LayoutCard({required this.controller});

  final LibraryDisplayController controller;

  static const List<_LayoutOption> _options = <_LayoutOption>[
    _LayoutOption(
      LibraryViewMode.grid,
      'Grid',
      'Covers in rows',
      Icons.grid_view,
    ),
    _LayoutOption(
      LibraryViewMode.list,
      'List',
      'One comic per row',
      Icons.view_list,
    ),
    _LayoutOption(
      LibraryViewMode.stack,
      'Stack',
      'Horizontal book spines piled up',
      Icons.view_agenda_outlined,
    ),
    _LayoutOption(
      LibraryViewMode.verticalStack,
      'Vertical Stack',
      'Upright spines standing on shelves',
      Icons.view_week_outlined,
    ),
  ];

  @override
  Widget build(BuildContext context) {
    return SettingsCard(
      title: 'Library layout',
      bodyPadding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
      child: Column(
        children: [
          for (final _LayoutOption option in _options)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: SettingsChoiceTile(
                icon: option.icon,
                title: option.title,
                subtitle: option.subtitle,
                selected: controller.viewMode == option.mode,
                onTap: () => controller.setViewMode(option.mode),
              ),
            ),
        ],
      ),
    );
  }
}

class _LayoutOption {
  const _LayoutOption(this.mode, this.title, this.subtitle, this.icon);

  final LibraryViewMode mode;
  final String title;
  final String subtitle;
  final IconData icon;
}

// -----------------------------------------------------------------------------
// 3D bookshelf backdrop
// -----------------------------------------------------------------------------

class _BackdropCard extends StatelessWidget {
  const _BackdropCard({required this.controller});

  final LibraryDisplayController controller;

  @override
  Widget build(BuildContext context) {
    return SettingsCard(
      bodyPadding: const EdgeInsets.symmetric(vertical: 8),
      child: SettingsSwitchTile(
        title: '3D bookshelf backdrop',
        subtitle: 'Stand your comics on wooden shelves instead of plain cards.',
        value: controller.bookshelfMode,
        onChanged: controller.setBookshelfMode,
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// Grid columns
// -----------------------------------------------------------------------------

class _GridColumnsCard extends StatelessWidget {
  const _GridColumnsCard({required this.controller});

  final LibraryDisplayController controller;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final bool enabled = controller.viewMode == LibraryViewMode.grid;

    return SettingsCard(
      title: 'Grid columns',
      description: enabled
          ? 'Auto fits as many comics as the screen width allows.'
          : 'Only available in the Grid layout.',
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final int value in LibraryDisplayController.columnChoices)
            ChoiceChip(
              label: Text(value == 0 ? 'Auto' : '$value'),
              selected: controller.gridColumns == value,
              showCheckmark: false,
              selectedColor: scheme.primaryContainer,
              backgroundColor: scheme.surface,
              disabledColor: scheme.surface,
              side: BorderSide(color: scheme.outlineVariant),
              labelStyle: theme.textTheme.labelLarge?.copyWith(
                color: controller.gridColumns == value
                    ? scheme.onPrimaryContainer
                    : scheme.onSurface,
              ),
              onSelected: enabled
                  ? (_) => controller.setGridColumns(value)
                  : null,
            ),
        ],
      ),
    );
  }
}
