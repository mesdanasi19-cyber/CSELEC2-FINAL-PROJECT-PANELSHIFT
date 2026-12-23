import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'home_shortcuts_controller.dart';
import 'settings_widgets.dart';

/// ==========================================
/// Settings > App > Home Shortcuts
/// ==========================================

/// Turns header buttons on or off and sets their priority. Enabled shortcuts
/// come first and can be dragged; disabled ones follow in canonical order.
class HomeShortcutsSettingsPane extends StatelessWidget {
  const HomeShortcutsSettingsPane({super.key, required this.controller});

  final HomeShortcutsController controller;

  @override
  Widget build(BuildContext context) {
    final double width = MediaQuery.sizeOf(context).width;

    return ListenableBuilder(
      listenable: controller,
      builder: (BuildContext context, Widget? _) {
        final ThemeData theme = Theme.of(context);
        final TextStyle? caption = theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        );

        final List<HomeShortcutId> enabled = controller.shortcuts;
        final List<HomeShortcutId> rows = <HomeShortcutId>[
          ...enabled,
          for (final HomeShortcutId id in HomeShortcutId.values)
            if (!controller.isEnabled(id)) id,
        ];
        final List<HomeShortcutId> visible = controller
            .visibleShortcutsForWidth(width);
        final int slots = controller.maxButtonsForWidth(width);
        final int hidden = enabled.length - visible.length;

        return SettingsCard(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text('Home Shortcuts', style: theme.textTheme.titleMedium),
                  const SizedBox(height: 4),
                  Text(
                    '${visible.length} of $slots slots shown on this screen',
                    style: caption,
                  ),
                  Text(
                    hidden > 0
                        ? '${enabled.length} enabled, $hidden hidden on this '
                              'screen. Drag to choose which appear.'
                        : '${enabled.length} enabled. Drag to reorder.',
                    style: caption,
                  ),
                ],
              ),
            ),
            const SizedBox(height: kSettingsCardGap),
            ReorderableListView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              buildDefaultDragHandles: false,
              itemCount: rows.length,
              // Drops below the enabled group land at the end of it.
              onReorder: (int oldIndex, int newIndex) => controller.reorder(
                oldIndex,
                math.min(newIndex, enabled.length),
              ),
              itemBuilder: (BuildContext context, int index) {
                final HomeShortcutId id = rows[index];
                final bool on = controller.isEnabled(id);
                final String? status = id.isPinnedByDefault
                    ? 'Always shown'
                    : on && !visible.contains(id)
                    ? 'Hidden on this screen'
                    : null;

                return Material(
                  key: ValueKey<HomeShortcutId>(id),
                  type: MaterialType.transparency,
                  child: CheckboxListTile(
                    value: on,
                    onChanged: id.isPinnedByDefault
                        ? null
                        : (bool? value) =>
                              controller.setEnabled(id, value ?? false),
                    controlAffinity: ListTileControlAffinity.leading,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                    title: Row(
                      children: <Widget>[
                        Icon(id.icon, size: 20),
                        const SizedBox(width: 12),
                        Expanded(child: Text(id.title)),
                      ],
                    ),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(id.description),
                        if (status != null) Text(status, style: caption),
                      ],
                    ),
                    secondary: on
                        ? ReorderableDragStartListener(
                            index: index,
                            child: Tooltip(
                              message: 'Drag to reorder',
                              child: const Padding(
                                padding: EdgeInsets.all(12),
                                child: Icon(Icons.drag_handle),
                              ),
                            ),
                          )
                        : const SizedBox(width: 48),
                  ),
                );
              },
            ),
            const SizedBox(height: kSettingsCardGap),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: TextButton.icon(
                  onPressed: controller.isDefault
                      ? null
                      : controller.resetToDefault,
                  icon: const Icon(Icons.restart_alt),
                  label: const Text('Reset to default'),
                ),
              ),
            ),
              ],
            ),
        );
      },
    );
  }
}
