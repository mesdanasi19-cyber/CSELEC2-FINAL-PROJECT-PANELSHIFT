import 'dart:async';

import 'package:flutter/material.dart';

import '../services/comic_cache_service.dart';
import 'settings_widgets.dart';
import 'storage_controller.dart';

/// Settings > Storage: auto-delete, cache usage and CBR retention.
class StorageSettingsPane extends StatefulWidget {
  const StorageSettingsPane({
    super.key,
    required this.controller,
    this.onDeleteAllRead,
  });

  final StorageController controller;
  final VoidCallback? onDeleteAllRead;

  @override
  State<StorageSettingsPane> createState() => _StorageSettingsPaneState();
}

class _StorageSettingsPaneState extends State<StorageSettingsPane> {
  /// How often the usage figures are re-measured while the pane is open.
  static const Duration _refreshEvery = Duration(seconds: 5);

  Timer? _refreshTimer;
  CacheUsage? _usage;
  bool _measureFailed = false;
  bool _measuring = false;
  bool _cleaning = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _refreshTimer = Timer.periodic(
      _refreshEvery,
      (_) => unawaited(_refresh()),
    );
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_measuring) return;
    _measuring = true;
    try {
      final CacheUsage usage = await ComicCacheService.instance.measureUsage();
      if (!mounted) return;
      setState(() {
        _usage = usage;
        _measureFailed = false;
      });
    } catch (e) {
      debugPrint('PanelShift: could not measure cache usage: $e');
      if (mounted) setState(() => _measureFailed = true);
    } finally {
      _measuring = false;
    }
  }

  Future<void> _clean(Future<void> Function() action, String done) async {
    if (_cleaning) return;
    setState(() => _cleaning = true);
    String message = done;
    try {
      await action();
    } catch (e) {
      debugPrint('PanelShift: cache cleanup failed: $e');
      message = 'Cleanup failed. Please try again.';
    }
    await _refresh();
    if (!mounted) return;
    setState(() => _cleaning = false);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
      );
  }

  /// Deleting device files cannot be reverted, so choosing it is confirmed.
  Future<void> _chooseDeviceFileScope() async {
    if (widget.controller.autoDeleteScope == AutoDeleteScope.libraryAndFile) {
      return;
    }
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        final ColorScheme scheme = Theme.of(dialogContext).colorScheme;
        return AlertDialog(
          icon: Icon(Icons.delete_forever_outlined, color: scheme.error),
          title: const Text('Delete files from this device?'),
          content: const Text(
            'Finished comics will have their original files permanently '
            'deleted. You get a few seconds to undo after closing the reader; '
            'after that the file cannot be restored.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: scheme.error,
                foregroundColor: scheme.onError,
              ),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Delete files'),
            ),
          ],
        );
      },
    );
    if (confirmed != true) return;
    await widget.controller.setAutoDeleteScope(AutoDeleteScope.libraryAndFile);
  }

  Future<void> _setRetention(bool retain) async {
  if (_cleaning || retain == widget.controller.retainCbrCache) return;
  setState(() => _cleaning = true);
  try {
    await widget.controller.setRetainCbrCache(retain);
    if (!retain) {
      await ComicCacheService.instance.clearCbrCache();
    }
    await _refresh();
  } finally {
    if (mounted) setState(() => _cleaning = false);
  }
}

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (BuildContext context, Widget? _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildAutoDeleteCard(),
            const SizedBox(height: kSettingsCardGap),
            _buildUsageCard(),
            const SizedBox(height: kSettingsCardGap),
            _buildRetentionCard(),
          ],
        );
      },
    );
  }

  Widget _buildAutoDeleteCard() {
    final StorageController controller = widget.controller;
    return SettingsCard(
      title: 'Finished comics',
      description:
          'A comic is finished when its saved position is on the last page. '
          'Nothing is deleted while the reader is open.',
      bodyPadding: const EdgeInsets.only(top: 4, bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SettingsSwitchTile(
            title: 'Auto-delete when finished',
            subtitle: 'Runs after you close the reader, with an Undo option',
            value: controller.autoDeleteFinished,
            onChanged: (bool value) =>
                unawaited(controller.setAutoDeleteFinished(value)),
          ),
          if (controller.autoDeleteFinished) ...[
            const SettingsDivider(),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
              child: Column(
                children: [
                  SettingsChoiceTile(
                    icon: Icons.library_books_outlined,
                    title: 'Library entry only',
                    subtitle: 'Your comic file is left untouched',
                    selected: controller.autoDeleteScope ==
                        AutoDeleteScope.libraryOnly,
                    onTap: () => unawaited(
                      controller.setAutoDeleteScope(
                        AutoDeleteScope.libraryOnly,
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  SettingsChoiceTile(
                    icon: Icons.delete_forever_outlined,
                    title: 'Library entry & device file',
                    subtitle: 'Also permanently deletes the comic file',
                    selected: controller.autoDeleteScope ==
                        AutoDeleteScope.libraryAndFile,
                    onTap: () => unawaited(_chooseDeviceFileScope()),
                  ),
                ],
              ),
            ),
          ],
          if (widget.onDeleteAllRead != null) ...[
            const SettingsDivider(),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.tonalIcon(
                  onPressed: widget.onDeleteAllRead,
                  icon: const Icon(Icons.delete_sweep_outlined),
                  label: const Text('Delete all read'),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildUsageCard() {
    final CacheUsage? usage = _usage;
    String size(int Function(CacheUsage u) pick) {
      if (usage != null) return _formatBytes(pick(usage));
      return _measureFailed ? 'Unavailable' : 'Measuring...';
    }

    Widget row(String label, String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(child: Text(label)),
          const SizedBox(width: 12),
          Text(value),
        ],
      ),
    );

    return SettingsCard(
      title: 'Cache',
      description:
          'Purging orphans removes unfinished CBR extractions and interrupted '
          'index writes.',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          row('Temporary CBR cache', size((CacheUsage u) => u.cbrBytes)),
          row('Cover thumbnails', size((CacheUsage u) => u.coverBytes)),
          row('Page index and dimensions', size((CacheUsage u) => u.indexBytes)),
          const SettingsDivider(),
          row('Total', size((CacheUsage u) => u.totalBytes)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.tonalIcon(
                onPressed: _cleaning
                    ? null
                    : () => unawaited(
                        _clean(
                          ComicCacheService.instance.clearCbrCache,
                          'Temporary CBR cache cleared.',
                        ),
                      ),
                icon: const Icon(Icons.cleaning_services_outlined),
                label: const Text('Clear temporary CBR cache'),
              ),
              OutlinedButton.icon(
                onPressed: _cleaning
                    ? null
                    : () => unawaited(
                        _clean(
                          ComicCacheService.instance.purgeOrphans,
                          'Orphaned cache files purged.',
                        ),
                      ),
                icon: const Icon(Icons.auto_delete_outlined),
                label: const Text('Purge orphaned cache files'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRetentionCard() {
    final bool retain = widget.controller.retainCbrCache;
    const int limitMb = ComicCacheService.maxCacheBytes ~/ (1024 * 1024);
    return SettingsCard(
      title: 'CBR temporary files',
      description: '.cbr comics are unpacked before they can be read.',
      bodyPadding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
      child: Column(
        children: [
          SettingsChoiceTile(
            icon: Icons.speed_outlined,
            title: 'Keep for faster reopening',
            subtitle: 'Up to $limitMb MB; least recently used removed first',
            selected: retain,
            onTap: () => unawaited(_setRetention(true)),
          ),
          const SizedBox(height: 4),
          SettingsChoiceTile(
            icon: Icons.delete_sweep_outlined,
            title: 'Clear when a comic closes',
            subtitle: 'Saves space; comics unpack again on every open',
            selected: !retain,
            onTap: () => unawaited(_setRetention(false)),
          ),
        ],
      ),
    );
  }
}
