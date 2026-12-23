import 'package:flutter/material.dart';

import 'app_theme.dart';
import 'appearance_settings_pane.dart';
import 'bookshelf_settings_pane.dart';
import 'gestures_settings_pane.dart';
import 'home_shortcuts_controller.dart';
import 'home_shortcuts_settings_pane.dart';
import 'library_display_controller.dart';
import 'page_layout_controller.dart';
import 'page_layout_settings_pane.dart';
import 'reader_bar_controller.dart';
import 'reader_bar_settings_pane.dart';
import '../services/reading_stats_service.dart';
import 'reader_gesture_controller.dart';
import 'reading_stats_settings_pane.dart';
import 'storage_controller.dart';
import 'storage_settings_pane.dart';

/// ==========================================
/// Settings screen
/// ==========================================
///
/// Responsive master-detail:
///  * width >= [SettingsScreen.wideBreakpoint]: a navigation rail on the left
///    (~28% of the width) and the selected category's pane on the right,
///    separated by a 1 px `outlineVariant` divider;
///  * narrower: a single category list; tapping a category pushes its pane as
///    its own page with a back button.
///
/// Every surface, divider, highlight and control is colored from
/// `Theme.of(context).colorScheme`, so changing the mode or accent color in
/// Appearance restyles this very screen live.
///
/// To extend: add a [SettingsCategory] to an existing [SettingsSection], or a
/// new [SettingsSection], in [_SettingsScreenState._buildSections]. The rail,
/// the phone list and the navigation pick it up automatically.

/// One entry in the navigation (a pane the user can open).
class SettingsCategory {
  const SettingsCategory({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.builder,
  });

  /// Stable key, used to remember the selection and to animate between panes.
  final String id;
  final String title;

  /// Shown under the title in the phone list.
  final String subtitle;
  final IconData icon;

  /// Builds the pane's cards. The host supplies scrolling and padding.
  final WidgetBuilder builder;
}

/// A labelled group of categories (for example "App").
class SettingsSection {
  const SettingsSection({required this.title, required this.categories});

  final String title;
  final List<SettingsCategory> categories;
}

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.themeController,
    required this.displayController,
    required this.homeShortcutsController,
    required this.gestureController,
    required this.readerBarController,
    required this.pageLayoutController,
    required this.storageController,
    this.initialCategoryId,
    this.onDeleteAllRead,
  });

  /// Width, in dp, from which the two-pane layout is used.
  static const double wideBreakpoint = 600;

  final AppThemeController themeController;
  final LibraryDisplayController displayController;
  final HomeShortcutsController homeShortcutsController;
  final ReaderGestureController gestureController;
  final ReaderBarController readerBarController;
  final PageLayoutController pageLayoutController;
  final StorageController storageController;

  /// Optional category id to open immediately (used by the Reading Stats shortcut).
  final String? initialCategoryId;
  final VoidCallback? onDeleteAllRead;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final List<SettingsSection> _sections = _buildSections();
  late String _selectedId =
      widget.initialCategoryId ?? _sections.first.categories.first.id;

  List<SettingsSection> _buildSections() => <SettingsSection>[
    SettingsSection(
      title: 'App',
      categories: <SettingsCategory>[
        SettingsCategory(
          id: 'appearance',
          title: 'Appearance',
          subtitle: 'Theme mode, accent color, comic titles',
          icon: Icons.palette_outlined,
          builder: (BuildContext context) => AppearanceSettingsPane(
            themeController: widget.themeController,
            displayController: widget.displayController,
          ),
        ),
        SettingsCategory(
          id: 'bookshelf',
          title: 'Bookshelf Mode',
          subtitle: 'Library layout, 3D shelves, grid columns',
          icon: Icons.shelves,
          builder: (BuildContext context) =>
              BookshelfSettingsPane(controller: widget.displayController),
        ),
        SettingsCategory(
          id: 'home_shortcuts',
          title: 'Home Shortcuts',
          subtitle: 'Choose and reorder header buttons on the home screen',
          icon: Icons.view_headline_outlined,
          builder: (BuildContext context) => HomeShortcutsSettingsPane(
            controller: widget.homeShortcutsController,
          ),
        ),
        SettingsCategory(
          id: 'storage',
          title: 'Storage',
          subtitle: 'Auto-delete, cache usage, CBR temporary files',
          icon: Icons.storage_outlined,
          builder: (BuildContext context) => StorageSettingsPane(
            controller: widget.storageController,
            onDeleteAllRead: widget.onDeleteAllRead,
          ),
        ),
      ],
    ),
    SettingsSection(
      title: 'Reading',
      categories: <SettingsCategory>[
        SettingsCategory(
          id: 'gestures',
          title: 'Gestures',
          subtitle: 'Tap zones and edge brightness swipe',
          icon: Icons.touch_app_outlined,
          builder: (BuildContext context) =>
              GesturesSettingsPane(controller: widget.gestureController),
        ),
        SettingsCategory(
          id: 'page_layout',
          title: 'Page Layout',
          subtitle: 'Page fit mode, panel splitting, zoom across pages',
          icon: Icons.aspect_ratio,
          builder: (BuildContext context) =>
              PageLayoutSettingsPane(controller: widget.pageLayoutController),
        ),
        SettingsCategory(
          id: 'reader_bar',
          title: 'Toolbar & Defaults',
          subtitle: 'Pinned reader buttons and default reading settings',
          icon: Icons.tune,
          builder: (BuildContext context) =>
              ReaderBarSettingsPane(controller: widget.readerBarController),
        ),
        SettingsCategory(
          id: 'reading_stats',
          title: 'Reading Stats',
          subtitle: 'Reading goal, totals, streaks, library completion',
          icon: Icons.insights_outlined,
          builder: (BuildContext context) {
            final ReadingStatsService? stats =
                ReadingStatsService.maybeInstance;
            if (stats == null) {
              return const Text('Reading stats are still loading.');
            }
            return ReadingStatsSettingsPane(controller: stats);
          },
        ),
      ],
    ),
  ];

  SettingsCategory get _selected => _sections
      .expand((SettingsSection section) => section.categories)
      .firstWhere(
        (SettingsCategory category) => category.id == _selectedId,
        orElse: () => _sections.first.categories.first,
      );

  void _openCategory(SettingsCategory category) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) =>
            _SettingsDetailPage(category: category),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: scheme.surface,
      appBar: AppBar(
        leading: const BackButton(),
        title: const Text('Settings'),
        backgroundColor: scheme.surface,
        foregroundColor: scheme.onSurface,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Divider(
            height: 1,
            thickness: 1,
            color: scheme.outlineVariant,
          ),
        ),
      ),
      body: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          return constraints.maxWidth >= SettingsScreen.wideBreakpoint
              ? _buildWide(constraints.maxWidth)
              : _buildNarrow();
        },
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Wide: rail | divider | detail
  // ---------------------------------------------------------------------------

  Widget _buildWide(double width) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    // ~28% of the width, kept between a readable minimum and a sane maximum
    // (28% of 600 dp alone would clip "Bookshelf Mode").
    final double railWidth = (width * 0.28).clamp(220.0, 360.0).toDouble();
    final SettingsCategory selected = _selected;

    return Row(
      children: [
        SizedBox(
          width: railWidth,
          child: ColoredBox(
            color: scheme.surfaceContainerLow,
            child: ListView(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
              children: [
                for (final SettingsSection section in _sections) ...[
                  _SectionHeader(title: section.title),
                  for (final SettingsCategory category in section.categories)
                    _RailPill(
                      category: category,
                      selected: category.id == selected.id,
                      onTap: () => setState(() => _selectedId = category.id),
                    ),
                ],
              ],
            ),
          ),
        ),
        VerticalDivider(width: 1, thickness: 1, color: scheme.outlineVariant),
        Expanded(
          child: ColoredBox(
            color: scheme.surface,
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              child: _PaneScroller(
                key: ValueKey<String>(selected.id),
                heading: selected.title,
                padding: const EdgeInsets.fromLTRB(24, 20, 24, 32),
                child: selected.builder(context),
              ),
            ),
          ),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Narrow: category list -> pushed detail page
  // ---------------------------------------------------------------------------

  Widget _buildNarrow() {
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        for (final SettingsSection section in _sections) ...[
          _SectionHeader(title: section.title),
          Material(
            color: scheme.surfaceContainerLow,
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: scheme.outlineVariant),
            ),
            child: Column(
              children: [
                for (int i = 0; i < section.categories.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 1,
                      thickness: 1,
                      indent: 72,
                      color: scheme.outlineVariant,
                    ),
                  _CategoryRow(
                    category: section.categories[i],
                    onTap: () => _openCategory(section.categories[i]),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),
        ],
      ],
    );
  }
}

// -----------------------------------------------------------------------------
// Navigation pieces
// -----------------------------------------------------------------------------

/// "App" style label above a group of categories.
class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      child: Text(
        title,
        style: theme.textTheme.labelLarge?.copyWith(
          color: theme.colorScheme.primary,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.4,
        ),
      ),
    );
  }
}

/// A rail item; the active one is a `primaryContainer` pill.
class _RailPill extends StatelessWidget {
  const _RailPill({
    required this.category,
    required this.selected,
    required this.onTap,
  });

  final SettingsCategory category;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final Color fg = selected ? scheme.onPrimaryContainer : scheme.onSurface;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Semantics(
        button: true,
        selected: selected,
        child: Material(
          color: selected ? scheme.primaryContainer : Colors.transparent,
          borderRadius: BorderRadius.circular(28),
          child: InkWell(
            borderRadius: BorderRadius.circular(28),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Row(
                children: [
                  Icon(
                    category.icon,
                    size: 22,
                    color: selected
                        ? scheme.onPrimaryContainer
                        : scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      category.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        color: fg,
                        fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A row in the phone category list.
class _CategoryRow extends StatelessWidget {
  const _CategoryRow({required this.category, required this.onTap});

  final SettingsCategory category;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return ListTile(
      onTap: onTap,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.primaryContainer,
          shape: BoxShape.circle,
        ),
        child: SizedBox(
          width: 40,
          height: 40,
          child: Icon(category.icon, color: scheme.onPrimaryContainer),
        ),
      ),
      title: Text(category.title),
      subtitle: Text(
        category.subtitle,
        style: TextStyle(color: scheme.onSurfaceVariant),
      ),
      trailing: Icon(Icons.chevron_right, color: scheme.onSurfaceVariant),
    );
  }
}

// -----------------------------------------------------------------------------
// Detail hosting
// -----------------------------------------------------------------------------

/// Scrolling, padding and a readable max width around a pane. [heading] is
/// shown only when given (the wide layout has no AppBar title for the pane).
class _PaneScroller extends StatelessWidget {
  const _PaneScroller({
    super.key,
    this.heading,
    required this.padding,
    required this.child,
  });

  final String? heading;
  final EdgeInsets padding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return SizedBox.expand(
      child: SingleChildScrollView(
        padding: padding,
        child: Align(
          alignment: Alignment.topLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (heading != null) ...[
                  Text(
                    heading!,
                    style: theme.textTheme.headlineSmall?.copyWith(
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 16),
                ],
                child,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Phone: one category as its own page, back button returns to the list.
class _SettingsDetailPage extends StatelessWidget {
  const _SettingsDetailPage({required this.category});

  final SettingsCategory category;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: scheme.surface,
      appBar: AppBar(
        leading: const BackButton(),
        title: Text(category.title),
        backgroundColor: scheme.surface,
        foregroundColor: scheme.onSurface,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Divider(
            height: 1,
            thickness: 1,
            color: scheme.outlineVariant,
          ),
        ),
      ),
      body: _PaneScroller(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
        child: category.builder(context),
      ),
    );
  }
}
