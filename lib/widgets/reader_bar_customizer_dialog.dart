import 'package:flutter/material.dart';

/// ==========================================
/// Reader bar customization
/// ==========================================
///
/// The reader's bottom bar shows up to [kMaxPinnedReaderControls] user-chosen
/// tools plus a permanent "More" button. "More" opens
/// [ReaderBarCustomizerDialog], which lists every tool below with a checkbox
/// (pin / unpin) and also lets the user use the tool right there.

/// Every tool that can be pinned to the reader bar. The declaration order is
/// also the order the pinned tools appear in on the bar.
enum ReaderBarControlId {
  spreadView, // Single / Double
  panelDim, // Panel Dim
  transitionMode, // Curl / Swipe
  pageSound, // Sound
  dimLevel, // Dim: #%
  fullPageStep, // Full: Off / After / Before / Both
  turnSpeed, // Speed #x
  panelShapes, // Irregular / Regular
  sharpenHd, // HD
  screenLock, // Locked / Unlocked
  panelOutlines, // Outlines
  mangaMode, // Manga
  brightness, // Bright: Auto / #%
  backgroundMusic, // Music
}

/// Static, state-independent facts about each tool: one source of truth for
/// the Settings pane and the customizer dialog. The reader's live labels and
/// icons (`Dim: 90%`, locked / unlocked, ...) still come from
/// [ReaderBarControlItem].
extension ReaderBarControlIdInfo on ReaderBarControlId {
  /// Short, state-free name.
  String get title => switch (this) {
    ReaderBarControlId.spreadView => 'Single / double page',
    ReaderBarControlId.panelDim => 'Panel dim',
    ReaderBarControlId.transitionMode => 'Page curl / swipe',
    ReaderBarControlId.pageSound => 'Page sound',
    ReaderBarControlId.dimLevel => 'Dim level',
    ReaderBarControlId.fullPageStep => 'Full-page step',
    ReaderBarControlId.turnSpeed => 'Page-turn speed',
    ReaderBarControlId.panelShapes => 'Panel shapes',
    ReaderBarControlId.sharpenHd => 'Sharpen / HD',
    ReaderBarControlId.screenLock => 'Screen lock',
    ReaderBarControlId.panelOutlines => 'Panel outlines',
    ReaderBarControlId.mangaMode => 'Manga mode',
    ReaderBarControlId.brightness => 'Brightness',
    ReaderBarControlId.backgroundMusic => 'Background music',
  };

  /// One line on what the tool does.
  String get description => switch (this) {
    ReaderBarControlId.spreadView => 'Read one page or a two-page spread',
    ReaderBarControlId.panelDim => 'Dim everything except the current panel',
    ReaderBarControlId.transitionMode => 'Page curl or horizontal swipe',
    ReaderBarControlId.pageSound => 'Sound and volume for page turns',
    ReaderBarControlId.dimLevel => 'How dark the area outside the panel is',
    ReaderBarControlId.fullPageStep =>
      'Show the whole page before / after its panels',
    ReaderBarControlId.turnSpeed => 'How fast pages turn',
    ReaderBarControlId.panelShapes => 'Irregular or regular (rectangular) panels',
    ReaderBarControlId.sharpenHd => 'Sharpen the current panel',
    ReaderBarControlId.screenLock => 'Disable swiping until unlocked',
    ReaderBarControlId.panelOutlines => 'Draw panel outlines and numbers',
    ReaderBarControlId.mangaMode => 'Right-to-left reading order',
    ReaderBarControlId.brightness => 'Screen brightness: Auto or fixed',
    ReaderBarControlId.backgroundMusic => 'Looping background music and volume',
  };

  /// Representative icon (the tool's off / default look).
  IconData get icon => switch (this) {
    ReaderBarControlId.spreadView => Icons.menu_book,
    ReaderBarControlId.panelDim => Icons.layers,
    ReaderBarControlId.transitionMode => Icons.auto_stories,
    ReaderBarControlId.pageSound => Icons.volume_up,
    ReaderBarControlId.dimLevel => Icons.brightness_6,
    ReaderBarControlId.fullPageStep => Icons.fullscreen,
    ReaderBarControlId.turnSpeed => Icons.speed,
    ReaderBarControlId.panelShapes => Icons.pentagon_outlined,
    ReaderBarControlId.sharpenHd => Icons.hd,
    ReaderBarControlId.screenLock => Icons.lock_outline,
    ReaderBarControlId.panelOutlines => Icons.border_outer,
    ReaderBarControlId.mangaMode => Icons.format_textdirection_r_to_l,
    ReaderBarControlId.brightness => Icons.brightness_auto,
    ReaderBarControlId.backgroundMusic => Icons.music_note,
  };

  /// True for tools that are never remembered between reading sessions. They
  /// can still be pinned to the bar; only their value is session-local.
  bool get isSessionOnly =>
      this == ReaderBarControlId.screenLock ||
      this == ReaderBarControlId.brightness;
}

/// The bar has two rows of five slots; one is always taken by "More".
const int kMaxPinnedReaderControls = 9;

/// Pinned out of the box. Screen lock, outlines, manga, brightness and
/// auto-open stay unchecked (still available in the More customizer list).
const List<ReaderBarControlId> kDefaultPinnedReaderControls =
    <ReaderBarControlId>[
      ReaderBarControlId.spreadView,
      ReaderBarControlId.panelDim,
      ReaderBarControlId.transitionMode,
      ReaderBarControlId.pageSound,
      ReaderBarControlId.dimLevel,
      ReaderBarControlId.fullPageStep,
      ReaderBarControlId.turnSpeed,
      ReaderBarControlId.panelShapes,
      ReaderBarControlId.sharpenHd,
    ];

/// Removes duplicates, keeps at most [kMaxPinnedReaderControls] (the first
/// ones given) and returns them in the bar's canonical order.
List<ReaderBarControlId> sanitizePinnedReaderControls(
  Iterable<ReaderBarControlId> ids,
) {
  final Set<ReaderBarControlId> kept = <ReaderBarControlId>{};
  for (final ReaderBarControlId id in ids) {
    if (kept.length >= kMaxPinnedReaderControls) break;
    kept.add(id);
  }
  return <ReaderBarControlId>[
    for (final ReaderBarControlId id in ReaderBarControlId.values)
      if (kept.contains(id)) id,
  ];
}

/// Parses persisted control names. Returns null when nothing usable was
/// stored (null input, or a non-empty list without a single valid name) so the
/// caller falls back to [kDefaultPinnedReaderControls]. An empty list is a
/// valid choice: the user unpinned everything.
List<ReaderBarControlId>? readerControlsFromNames(Iterable<String>? names) {
  if (names == null) return null;
  final Map<String, ReaderBarControlId> byName = ReaderBarControlId.values
      .asNameMap();
  final List<ReaderBarControlId> parsed = <ReaderBarControlId>[];
  int total = 0;
  for (final String name in names) {
    total++;
    final ReaderBarControlId? id = byName[name];
    if (id != null) parsed.add(id);
  }
  if (total > 0 && parsed.isEmpty) return null;
  return sanitizePinnedReaderControls(parsed);
}

/// One tool as it currently looks in the reader: icon, live label, state and
/// the action a tap runs. Rebuilt by the reader whenever the dialog or the bar
/// needs it, so it always mirrors the live state.
@immutable
class ReaderBarControlItem {
  const ReaderBarControlItem({
    required this.id,
    required this.icon,
    required this.label,
    required this.isActive,
    required this.enabled,
    required this.onTrigger,
    this.tooltip,
  });

  final ReaderBarControlId id;
  final IconData icon;

  /// Live text, e.g. `Single`, `Dim: 90%`, `Full: Both`, `Speed 1.0x`.
  final String label;

  /// Highlighted (feature on / non-default value).
  final bool isActive;

  /// False while the tool cannot be used yet (e.g. spread layout not ready).
  final bool enabled;

  /// Toggles / cycles the tool, or opens its sub-dialog.
  final VoidCallback onTrigger;

  /// Long-press hint on the bar; falls back to [label].
  final String? tooltip;
}

/// Compact customization modal, styled like `ThemeDialog` (home_theme.dart).
///
/// Row layout, left to right: tool icon, pin checkbox, live tool name.
///  * Checkbox: pins / unpins the tool; the bar updates immediately through
///    [onPinnedChanged]. Once [kMaxPinnedReaderControls] are pinned, every
///    unchecked box is disabled.
///  * Icon or name: runs the tool right away ([ReaderBarControlItem.onTrigger])
///    and the row refreshes, so the list always mirrors the reader.
class ReaderBarCustomizerDialog extends StatefulWidget {
  const ReaderBarCustomizerDialog({
    super.key,
    required this.itemsBuilder,
    required this.initialPinned,
    required this.onPinnedChanged,
    this.refresh,
  });

  /// Builds the current state of all 14 tools (called on every rebuild).
  final List<ReaderBarControlItem> Function() itemsBuilder;

  final List<ReaderBarControlId> initialPinned;

  /// Called with the new pinned list (canonical order) after every checkbox.
  final ValueChanged<List<ReaderBarControlId>> onPinnedChanged;

  /// Fires when the reader's state changed outside this dialog (a sub-dialog
  /// saved, an async toggle finished); the list re-reads [itemsBuilder].
  final Listenable? refresh;

  @override
  State<ReaderBarCustomizerDialog> createState() =>
      _ReaderBarCustomizerDialogState();
}

class _ReaderBarCustomizerDialogState
    extends State<ReaderBarCustomizerDialog> {
  late List<ReaderBarControlId> _pinned;

  @override
  void initState() {
    super.initState();
    _pinned = sanitizePinnedReaderControls(widget.initialPinned);
    widget.refresh?.addListener(_onExternalChange);
  }

  @override
  void didUpdateWidget(ReaderBarCustomizerDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.refresh != widget.refresh) {
      oldWidget.refresh?.removeListener(_onExternalChange);
      widget.refresh?.addListener(_onExternalChange);
    }
  }

  @override
  void dispose() {
    widget.refresh?.removeListener(_onExternalChange);
    super.dispose();
  }

  void _onExternalChange() {
    if (mounted) setState(() {});
  }

  void _setPinned(ReaderBarControlId id, bool pin) {
    final List<ReaderBarControlId> next = List<ReaderBarControlId>.of(_pinned);
    if (pin) {
      if (next.contains(id) || next.length >= kMaxPinnedReaderControls) return;
      next.add(id);
    } else {
      next.remove(id);
    }
    final List<ReaderBarControlId> normalized = sanitizePinnedReaderControls(
      next,
    );
    setState(() => _pinned = normalized);
    widget.onPinnedChanged(normalized);
  }

  void _trigger(ReaderBarControlItem item) {
    item.onTrigger();
    // Synchronous state changes are visible now; async ones arrive through
    // [ReaderBarCustomizerDialog.refresh].
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final TextTheme text = theme.textTheme;
    final List<ReaderBarControlItem> items = widget.itemsBuilder();
    final bool full = _pinned.length >= kMaxPinnedReaderControls;

    return AlertDialog(
      title: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Customize Reader Bar Buttons'),
          const SizedBox(height: 4),
          Text(
            '${_pinned.length}/$kMaxPinnedReaderControls slots used',
            style: text.bodySmall?.copyWith(
              color: full ? scheme.primary : scheme.onSurfaceVariant,
              fontWeight: full ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ],
      ),
      contentPadding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
      content: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final ReaderBarControlItem item in items)
                      _buildRow(item, scheme, text, full),
                  ],
                ),
              ),
            ),
            Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              child: Text(
                full
                    ? 'The bar is full. Untick a button to free a slot. '
                          'Tap an icon or name to use it.'
                    : 'Tick a box to pin a button to the bar. Tap an icon or '
                          'name to use it. "More" always stays on the bar.',
                style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Done'),
        ),
      ],
    );
  }

  Widget _buildRow(
    ReaderBarControlItem item,
    ColorScheme scheme,
    TextTheme text,
    bool full,
  ) {
    final bool pinned = _pinned.contains(item.id);
    final bool canToggle = pinned || !full;
    final VoidCallback? onTap = item.enabled ? () => _trigger(item) : null;

    final Color iconColor = !item.enabled
        ? scheme.onSurface.withValues(alpha: 0.38)
        : (item.isActive ? scheme.primary : scheme.onSurfaceVariant);
    final Color labelColor = item.enabled
        ? scheme.onSurface
        : scheme.onSurface.withValues(alpha: 0.38);

    return SizedBox(
      height: 48,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 1) Button icon: runs the tool.
          InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: onTap,
            child: SizedBox(
              width: 48,
              child: Icon(item.icon, size: 24, color: iconColor),
            ),
          ),
          // 2) Pin checkbox. At the limit, unchecked boxes are disabled.
          Semantics(
            label: 'Pin ${item.id.title} to the reader bar',
            child: Checkbox(
              value: pinned,
              onChanged: canToggle
                  ? (bool? value) => _setPinned(item.id, value ?? false)
                  : null,
            ),
          ),
          // 3) Live button name: runs the tool too.
          Expanded(
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: onTap,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Text(
                    item.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodyLarge?.copyWith(
                      color: labelColor,
                      fontWeight: item.isActive
                          ? FontWeight.w600
                          : FontWeight.w400,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
