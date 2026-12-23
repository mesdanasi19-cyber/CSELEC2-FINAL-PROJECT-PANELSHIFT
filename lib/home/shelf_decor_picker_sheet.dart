import 'package:flutter/material.dart';

import '../services/comic_cover_service.dart';
import 'library_models.dart';
import 'shelf_decor_controller.dart';
import 'shelf_decor_models.dart';

/// Opened by HomeShortcutId.shelfDecor. Offer it only while bookshelf mode and
/// Vertical Stack are both active.
Future<void> showShelfDecorPicker(
    BuildContext context, {
      required ShelfDecorController controller,
      required List<LibrarySection> sections,
    }) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerLow,
      builder: (_) =>
          _ShelfDecorPicker(controller: controller, sections: sections),
    );

String _percent(double size) => '${(size * 100).round()}%';

class _ShelfDecorPicker extends StatefulWidget {
  const _ShelfDecorPicker({required this.controller, required this.sections});

  final ShelfDecorController controller;
  final List<LibrarySection> sections;

  @override
  State<_ShelfDecorPicker> createState() => _ShelfDecorPickerState();
}

class _ShelfDecorPickerState extends State<_ShelfDecorPicker> {
  int _section = 0;
  ShelfDecorCategory _category = ShelfDecorCategory.normalPng;
  bool _busy = false;
  String? _error;

  String? get _groupId => widget.sections[_section].groupId;

  void _add(ShelfDecorDefinition def) {
    widget.controller.addPlacement(
      ShelfDecorPlacement(
        id: widget.controller.newId(),
        decorId: def.id,
        sectionGroupId: _groupId,
        heightFraction: def.heightFraction,
        name: def.name,
      ),
    );
    Navigator.pop(context);
  }

  Future<void> _import() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    PickedImageUri? picked;
    bool placed = false;
    try {
      picked = await ComicCoverService.pickImageUri(
        mimeTypes: const <String>['image/png'],
      );
      if (picked == null || !mounted) return;
      if (picked.mimeType.isNotEmpty &&
          picked.mimeType.toLowerCase() != 'image/png') {
        throw const FormatException('Please choose a PNG image.');
      }
      final (String, double)? details = await showDialog<(String, double)>(
        context: context,
        builder: (_) => const _ImportDialog(),
      );
      if (details == null || !mounted) return;
      await widget.controller.importCustomDecor(
        name: details.$1,
        uri: picked.uri,
        heightFraction: details.$2,
        sectionGroupId: _groupId,
      );
      placed = true;
      if (!mounted) return;
      final ScaffoldMessengerState? messenger =
      ScaffoldMessenger.maybeOf(context);
      Navigator.pop(context);
      if (!picked.persisted) {
        messenger?.showSnackBar(
          const SnackBar(
            content: Text(
              'Temporary image access — you may need to re-pick this PNG after restart.',
            ),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } on FormatException catch (e) {
      _error = e.message;
    } catch (e) {
      debugPrint('PanelShift: decor import failed: $e');
      _error = 'Could not import that image.';
    } finally {
      if (!placed && picked != null) {
        await widget.controller.releaseUriIfUnused(picked.uri);
      }
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final TextTheme text = theme.textTheme;
    final bool ready = widget.sections.isNotEmpty && !_busy;

    // ListTile's own disabled color does not come from the ColorScheme.
    WidgetStateColor tileColor(Color enabled) => WidgetStateColor.resolveWith(
          (Set<WidgetState> states) => states.contains(WidgetState.disabled)
          ? colors.onSurface.withAlpha(97)
          : enabled,
    );

    return ListTileTheme.merge(
      textColor: tileColor(colors.onSurface),
      iconColor: tileColor(colors.onSurfaceVariant),
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.only(bottom: 16),
        children: <Widget>[
          ListTile(
            title: Text(
              'Shelf decor',
              style: text.titleLarge?.copyWith(color: colors.onSurface),
            ),
          ),
          if (widget.sections.isEmpty)
            const ListTile(
              title: Text('Import a comic first to create a shelf.'),
            )
          else
            _sectionDropdown(colors, text),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Center(child: _categoryBar(colors, text)),
          ),
          Divider(height: 1, color: colors.outlineVariant),
          // Every tab is laid out and the tallest sets the height, so the
          // sheet does not jump when switching.
          IndexedStack(
            index: _category.index,
            children: <Widget>[
              for (final ShelfDecorCategory category
              in ShelfDecorCategory.values)
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: _tabRows(category, ready, colors),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _sectionDropdown(ColorScheme colors, TextTheme text) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: DropdownButton<int>(
      isExpanded: true,
      value: _section,
      dropdownColor: colors.surfaceContainer,
      iconEnabledColor: colors.onSurfaceVariant,
      style: text.bodyLarge?.copyWith(color: colors.onSurface),
      underline: Divider(height: 1, color: colors.outline),
      items: <DropdownMenuItem<int>>[
        for (int i = 0; i < widget.sections.length; i++)
          DropdownMenuItem<int>(
            value: i,
            child: Text(
              widget.sections[i].title ?? 'Ungrouped Comics',
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: (int? i) => setState(() => _section = i ?? 0),
    ),
  );

  Widget _categoryBar(ColorScheme colors, TextTheme text) =>
      SegmentedButton<ShelfDecorCategory>(
        showSelectedIcon: false,
        style: SegmentedButton.styleFrom(
          foregroundColor: colors.onSurface,
          selectedForegroundColor: colors.onSecondaryContainer,
          selectedBackgroundColor: colors.secondaryContainer,
          side: BorderSide(color: colors.outline),
          textStyle: text.labelMedium,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          visualDensity: VisualDensity.compact,
        ),
        segments: <ButtonSegment<ShelfDecorCategory>>[
          for (final ShelfDecorCategory category in ShelfDecorCategory.values)
            ButtonSegment<ShelfDecorCategory>(
              value: category,
              // Shrinks instead of wrapping at large text sizes.
              label: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(category.label, maxLines: 1, softWrap: false),
              ),
            ),
        ],
        selected: <ShelfDecorCategory>{_category},
        onSelectionChanged: (Set<ShelfDecorCategory> selection) =>
            setState(() => _category = selection.first),
      );

  List<Widget> _tabRows(
      ShelfDecorCategory category,
      bool ready,
      ColorScheme colors,
      ) =>
      switch (category) {
        ShelfDecorCategory.normalPng => <Widget>[
          for (final ShelfDecorDefinition def in builtInDecorIn(category))
            _builtInTile(def, ready),
          ListTile(
            enabled: ready,
            leading: const SizedBox.square(
              dimension: 48,
              child: Icon(Icons.add_photo_alternate_outlined),
            ),
            title: const Text('Import custom PNG'),
            subtitle: _error == null
                ? null
                : Text(_error!, style: TextStyle(color: colors.error)),
            onTap: _import,
          ),
        ],
        ShelfDecorCategory.functionalPng => <Widget>[
          for (final ShelfDecorDefinition def in builtInDecorIn(category))
            _builtInTile(def, ready),
        ],
        // Placeholders until the 3D asset, renderer and picker exist.
        ShelfDecorCategory.model3d => const <Widget>[
          ListTile(
            enabled: false,
            leading: SizedBox.square(
              dimension: 48,
              child: Icon(Icons.view_in_ar_outlined),
            ),
            title: Text('Action Figure'),
            subtitle: Text('Coming soon'),
          ),
          ListTile(
            enabled: false,
            leading: SizedBox.square(
              dimension: 48,
              child: Icon(Icons.upload_file_outlined),
            ),
            title: Text('Import custom 3D'),
            subtitle: Text('Coming soon'),
          ),
        ],
      };

  Widget _builtInTile(ShelfDecorDefinition def, bool ready) => ListTile(
    enabled: ready,
    leading: SizedBox.square(
      dimension: 48,
      child: Image.asset(def.assetPath!, cacheHeight: 144),
    ),
    title: Text('${def.name} • ${_percent(def.heightFraction)}'),
    onTap: () => _add(def),
  );
}

class _ImportDialog extends StatefulWidget {
  const _ImportDialog();

  @override
  State<_ImportDialog> createState() => _ImportDialogState();
}

class _ImportDialogState extends State<_ImportDialog> {
  final TextEditingController _name = TextEditingController();
  double _size = 0.65;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final TextTheme text = theme.textTheme;
    return AlertDialog(
      backgroundColor: colors.surfaceContainerHigh,
      title: Text(
        'Custom decor',
        style: text.headlineSmall?.copyWith(color: colors.onSurface),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextField(
              controller: _name,
              style: text.bodyLarge?.copyWith(color: colors.onSurface),
              cursorColor: colors.primary,
              decoration: InputDecoration(
                labelText: 'Name',
                labelStyle: TextStyle(color: colors.onSurfaceVariant),
                floatingLabelStyle: TextStyle(color: colors.primary),
                enabledBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: colors.outline),
                ),
                focusedBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: colors.primary, width: 2),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Size ${_percent(_size)}',
              style: text.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
            ),
            Slider(
              min: kMinDecorSize,
              max: kMaxDecorSize,
              divisions: 14,
              activeColor: colors.primary,
              inactiveColor: colors.secondaryContainer,
              value: _size,
              onChanged: (double v) => setState(() => _size = v),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          style: TextButton.styleFrom(foregroundColor: colors.primary),
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: colors.primary,
            foregroundColor: colors.onPrimary,
          ),
          onPressed: () => Navigator.pop(context, (_name.text, _size)),
          child: const Text('Add'),
        ),
      ],
    );
  }
}
