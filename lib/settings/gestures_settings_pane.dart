import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'reader_gesture_controller.dart';
import 'settings_widgets.dart';

/// "Reading > Gestures": the six tap zones and the brightness edge swipe.
/// Every change goes straight into [ReaderGestureController], which persists
/// it, so there is no Save button.
class GesturesSettingsPane extends StatelessWidget {
  const GesturesSettingsPane({super.key, required this.controller});

  final ReaderGestureController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (BuildContext context, Widget? _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _TapActionsCard(controller: controller),
            const SizedBox(height: kSettingsCardGap),
            _BrightnessEdgeCard(controller: controller),
          ],
        );
      },
    );
  }
}

// -----------------------------------------------------------------------------
// Presets
// -----------------------------------------------------------------------------

class _Preset {
  const _Preset(this.label, this.actions);

  final String label;
  final List<TapZoneAction> actions;
}

// Zone order: Top L, Top C, Top R, Bottom L, Bottom C, Bottom R.
const List<_Preset> _kPresets = <_Preset>[
  _Preset('Default (L / C / R)', ReaderGestureController.defaultTapZones),
  _Preset('Manga (R Back / L Forward)', <TapZoneAction>[
    TapZoneAction.forward,
    TapZoneAction.showControls,
    TapZoneAction.back,
    TapZoneAction.forward,
    TapZoneAction.showControls,
    TapZoneAction.back,
  ]),
  // The thumb rests on the bottom right: the whole lower right moves forward.
  _Preset('Right-Handed (Bottom Forward)', <TapZoneAction>[
    TapZoneAction.back,
    TapZoneAction.showControls,
    TapZoneAction.showControls,
    TapZoneAction.back,
    TapZoneAction.forward,
    TapZoneAction.forward,
  ]),
  // Mirror image of the right-handed layout.
  _Preset('Left-Handed (Bottom Forward)', <TapZoneAction>[
    TapZoneAction.showControls,
    TapZoneAction.showControls,
    TapZoneAction.back,
    TapZoneAction.forward,
    TapZoneAction.forward,
    TapZoneAction.back,
  ]),
];

// -----------------------------------------------------------------------------
// Tap actions
// -----------------------------------------------------------------------------

class _TapActionsCard extends StatelessWidget {
  const _TapActionsCard({required this.controller});

  final ReaderGestureController controller;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final List<TapZoneAction> zones = controller.tapZones;

    return SettingsCard(
      title: 'Tap actions',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: Text(
              'Tap a zone to cycle its action, or press and hold to pick one.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: AspectRatio(
                  aspectRatio: 1.3,
                  child: _ZoneGrid(controller: controller, zones: zones),
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          const SettingsDivider(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text(
              'Quick layouts',
              style: theme.textTheme.labelLarge?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final _Preset preset in _kPresets)
                  ChoiceChip(
                    label: Text(preset.label),
                    selected: listEquals(zones, preset.actions),
                    onSelected: (_) => controller.applyPreset(preset.actions),
                  ),
                ActionChip(
                  avatar: const Icon(Icons.restart_alt_rounded, size: 18),
                  label: const Text('Reset'),
                  onPressed: controller.isDefaultTapZones
                      ? null
                      : controller.resetTapZones,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The 2 x 3 picture of the reader screen.
class _ZoneGrid extends StatelessWidget {
  const _ZoneGrid({required this.controller, required this.zones});

  final ReaderGestureController controller;
  final List<TapZoneAction> zones;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: scheme.outline, width: 1.5),
      ),
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          children: <Widget>[
            for (int row = 0; row < ReaderGestureController.rows; row++) ...<Widget>[
              if (row > 0) const SizedBox(height: 8),
              Expanded(
                child: Row(
                  children: <Widget>[
                    for (int col = 0;
                    col < ReaderGestureController.columns;
                    col++) ...<Widget>[
                      if (col > 0) const SizedBox(width: 8),
                      Expanded(
                        child: _ZoneCell(
                          index: row * ReaderGestureController.columns + col,
                          action:
                          zones[row * ReaderGestureController.columns + col],
                          controller: controller,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ZoneColors {
  const _ZoneColors(this.background, this.foreground);

  final Color background;
  final Color foreground;
}

_ZoneColors _colorsFor(TapZoneAction action, ColorScheme scheme) {
  switch (action) {
    case TapZoneAction.back:
      return _ZoneColors(scheme.primaryContainer, scheme.onPrimaryContainer);
    case TapZoneAction.showControls:
      return _ZoneColors(scheme.tertiaryContainer, scheme.onTertiaryContainer);
    case TapZoneAction.forward:
      return _ZoneColors(scheme.secondaryContainer, scheme.onSecondaryContainer);
    case TapZoneAction.none:
      return _ZoneColors(scheme.surfaceContainerHighest, scheme.onSurfaceVariant);
  }
}

class _ZoneCell extends StatelessWidget {
  const _ZoneCell({
    required this.index,
    required this.action,
    required this.controller,
  });

  final int index;
  final TapZoneAction action;
  final ReaderGestureController controller;

  void _cycle() {
    final int next = (action.index + 1) % TapZoneAction.values.length;
    controller.setZoneAction(index, TapZoneAction.values[next]);
  }

  Future<void> _pick(BuildContext context) async {
    final TapZoneAction? picked = await showModalBottomSheet<TapZoneAction>(
      context: context,
      showDragHandle: true,
      builder: (BuildContext sheetContext) {
        final ThemeData theme = Theme.of(sheetContext);
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    'Zone ${index + 1} - ${ReaderGestureController.zoneLabels[index]}',
                    style: theme.textTheme.titleMedium,
                  ),
                ),
              ),
              for (final TapZoneAction option in TapZoneAction.values)
                ListTile(
                  leading: Icon(option.icon),
                  title: Text(option.label),
                  trailing: option == action
                      ? Icon(Icons.check, color: theme.colorScheme.primary)
                      : null,
                  onTap: () => Navigator.of(sheetContext).pop(option),
                ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
    if (picked != null) controller.setZoneAction(index, picked);
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final _ZoneColors colors = _colorsFor(action, scheme);
    final String position = ReaderGestureController.zoneLabels[index];

    return Semantics(
      button: true,
      label: 'Zone ${index + 1}, $position, ${action.label}',
      hint: 'Tap to change action, long press to choose',
      excludeSemantics: true,
      child: Material(
        color: colors.background,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(
            color: colors.foreground.withValues(alpha: 0.35),
            width: 1.2,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _cycle,
          onLongPress: () => _pick(context),
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      '${index + 1}',
                      style: theme.textTheme.titleLarge?.copyWith(
                        color: colors.foreground,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      position,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: colors.foreground.withValues(alpha: 0.8),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Icon(action.icon, size: 28, color: colors.foreground),
                    const SizedBox(height: 2),
                    Text(
                      action.label,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: colors.foreground,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// Brightness edge swipe
// -----------------------------------------------------------------------------

class _BrightnessEdgeCard extends StatelessWidget {
  const _BrightnessEdgeCard({required this.controller});

  final ReaderGestureController controller;

  @override
  Widget build(BuildContext context) {
    return SettingsCard(
      title: 'Brightness edge swipe',
      child: Column(
        children: <Widget>[
          SettingsChoiceTile(
            icon: Icons.do_not_disturb_on_outlined,
            title: 'Off',
            subtitle: 'Disable vertical edge swipe for screen brightness',
            selected: controller.brightnessEdge == BrightnessSwipeEdge.none,
            onTap: () {
              controller.setBrightnessEdge(BrightnessSwipeEdge.none);
            },
          ),
          const SettingsDivider(),
          SettingsChoiceTile(
            icon: Icons.border_left,
            title: 'Left edge',
            subtitle:
            'Swipe up or down along the left screen edge to adjust brightness',
            selected: controller.brightnessEdge == BrightnessSwipeEdge.left,
            onTap: () {
              controller.setBrightnessEdge(BrightnessSwipeEdge.left);
            },
          ),
          const SettingsDivider(),
          SettingsChoiceTile(
            icon: Icons.border_right,
            title: 'Right edge',
            subtitle:
            'Swipe up or down along the right screen edge to adjust brightness',
            selected: controller.brightnessEdge == BrightnessSwipeEdge.right,
            onTap: () {
              controller.setBrightnessEdge(BrightnessSwipeEdge.right);
            },
          ),
        ],
      ),
    );
  }
}