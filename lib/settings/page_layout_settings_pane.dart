import 'package:flutter/material.dart';

import 'page_layout_controller.dart';
import 'settings_widgets.dart';

/// Settings > Reading > Page Layout.
///
/// Three cards: how a full page is fitted, panel splitting, and zooming
/// (zoom carry-over and the touch-and-hold magnifier). The host (settings
/// screen) supplies scrolling and padding.
class PageLayoutSettingsPane extends StatelessWidget {
  const PageLayoutSettingsPane({super.key, required this.controller});

  final PageLayoutController controller;

  /// Magnification levels offered as chips. All lie inside
  /// [PageLayoutController.minMagnifierScale]..[PageLayoutController.maxMagnifierScale].
  static const List<double> _magnifierScales = <double>[2.0, 2.5, 3.0, 4.0];

  static IconData _iconFor(PageFitMode mode) => switch (mode) {
    PageFitMode.fitScreen => Icons.fit_screen,
    PageFitMode.fitWidth => Icons.swap_horiz,
    PageFitMode.fitHeight => Icons.swap_vert,
  };

  static String _scaleLabel(double scale) {
    return '${scale.toStringAsFixed(1)}x';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (BuildContext context, Widget? _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SettingsCard(
              title: 'Page fit mode',
              description: 'How a full page is framed in the reader.',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  for (int i = 0; i < PageFitMode.values.length; i++) ...<Widget>[
                    if (i > 0) const SizedBox(height: 4),
                    SettingsChoiceTile(
                      icon: _iconFor(PageFitMode.values[i]),
                      title: PageFitMode.values[i].title,
                      subtitle: PageFitMode.values[i].description,
                      selected: controller.pageFitMode == PageFitMode.values[i],
                      onTap: () => controller.setPageFitMode(
                        PageFitMode.values[i],
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: kSettingsCardGap),
            SettingsCard(
              title: 'Panel splitting',
              bodyPadding: const EdgeInsets.symmetric(vertical: 4),
              child: Column(
                children: <Widget>[
                  SettingsSwitchTile(
                    title: 'Split wide panels in portrait',
                    subtitle:
                    'Step through full-width panels in two overlapping '
                        "2/3 steps so the center isn't cut off",
                    value: controller.splitWideInPortrait,
                    onChanged: controller.setSplitWideInPortrait,
                  ),
                  const SettingsDivider(),
                  SettingsSwitchTile(
                    title: 'Split tall panels in landscape',
                    subtitle:
                    'Step through full-height panels in two overlapping '
                        '2/3 steps, top to bottom',
                    value: controller.splitTallInLandscape,
                    onChanged: controller.setSplitTallInLandscape,
                  ),
                ],
              ),
            ),
            const SizedBox(height: kSettingsCardGap),
            SettingsCard(
              title: 'Zooming',
              bodyPadding: const EdgeInsets.symmetric(vertical: 4),
              child: Column(
                children: <Widget>[
                  SettingsSwitchTile(
                    title: 'Keep zoom across page turns',
                    subtitle:
                    'Preserve manual pinch-zoom and pan alignment when '
                        'flipping pages',
                    value: controller.rememberZoomAcrossPages,
                    onChanged: controller.setRememberZoomAcrossPages,
                  ),
                  const SettingsDivider(),
                  SettingsSwitchTile(
                    title: 'Touch-and-hold magnifier',
                    subtitle:
                    'Press and hold on a page to inspect details with a '
                        'movable zoom camera',
                    value: controller.longPressMagnifier,
                    onChanged: controller.setLongPressMagnifier,
                  ),
                  AnimatedSize(
                    duration: const Duration(milliseconds: 180),
                    curve: Curves.easeInOut,
                    alignment: Alignment.topCenter,
                    child: controller.longPressMagnifier
                        ? _MagnifierOptionsSection(
                      scale: controller.magnifierScale,
                      scales: _magnifierScales,
                      labelFor: _scaleLabel,
                      onScaleSelected: controller.setMagnifierScale,
                      shape: controller.magnifierShape,
                      onShapeSelected: controller.setMagnifierShape,
                    )
                        : const SizedBox(width: double.infinity),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Compact "Magnification" and "Shape" rows, shown while the magnifier is on.
class _MagnifierOptionsSection extends StatelessWidget {
  const _MagnifierOptionsSection({
    required this.scale,
    required this.scales,
    required this.labelFor,
    required this.onScaleSelected,
    required this.shape,
    required this.onShapeSelected,
  });

  final double scale;
  final List<double> scales;
  final String Function(double) labelFor;
  final ValueChanged<double> onScaleSelected;
  final MagnifierShape shape;
  final ValueChanged<MagnifierShape> onShapeSelected;

  static IconData _iconForShape(MagnifierShape s) => switch (s) {
    MagnifierShape.circle => Icons.circle_outlined,
    MagnifierShape.roundedSquare => Icons.crop_square_rounded,
    MagnifierShape.wideRectangle => Icons.crop_16_9_rounded,
  };

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                'Magnification',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: <Widget>[
                    for (final double option in scales)
                      ChoiceChip(
                        label: Text(labelFor(option)),
                        selected: (scale - option).abs() < 0.01,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) => onScaleSelected(option),
                      ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: <Widget>[
              Text(
                'Shape',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: <Widget>[
                    for (final MagnifierShape option in MagnifierShape.values)
                      ChoiceChip(
                        avatar: Icon(_iconForShape(option), size: 16),
                        label: Text(option.title),
                        selected: shape == option,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) => onShapeSelected(option),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}