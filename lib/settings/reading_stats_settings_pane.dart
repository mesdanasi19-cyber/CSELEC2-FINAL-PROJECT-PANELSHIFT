import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/reading_stats_service.dart';

/// ==========================================
/// Reading Stats settings pane
/// ==========================================
///
/// Six cards, hosted by SettingsScreen's scroller (it supplies scrolling,
/// padding and the 640 dp max width, so the pane is just a Column):
///   1. Reading Goal
///   2. Format Breakdown
///   3. Reading Totals
///   4. Streaks & Habits
///   5. Library & Section Completion
///   6. Controls (pause tracking, reset)
///
/// Everything is colored from `Theme.of(context).colorScheme`, and rows are
/// built from flexible widgets so the pane fits the 600 dp two-pane layout and
/// narrow phones alike. The pane only listens to [ReadingStatsService]; all
/// numbers are computed from its cached data, nothing is re-parsed.
class ReadingStatsSettingsPane extends StatefulWidget {
  const ReadingStatsSettingsPane({super.key, required this.controller});

  final ReadingStatsService controller;

  @override
  State<ReadingStatsSettingsPane> createState() =>
      _ReadingStatsSettingsPaneState();
}

class _ReadingStatsSettingsPaneState extends State<ReadingStatsSettingsPane> {
  static const SizedBox _gap = SizedBox(height: 16);

  @override
  void initState() {
    super.initState();
    // Fresh library snapshot (format breakdown, section completion).
    unawaited(widget.controller.refreshLibrary());
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (BuildContext context, Widget? _) {
        final ReadingStatsService c = widget.controller;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildGoalCard(context, c),
            _gap,
            _buildFormatCard(context, c),
            _gap,
            _buildTotalsCard(context, c),
            _gap,
            _buildStreaksCard(context, c),
            _gap,
            _buildLibraryCard(context, c),
            _gap,
            _buildControlsCard(context, c),
          ],
        );
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 1. Reading Goal
  // ---------------------------------------------------------------------------

  Widget _buildGoalCard(BuildContext context, ReadingStatsService c) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final ReadingGoal goal = c.goal;
    final GoalProgress progress = c.goalProgress;
    final String summary =
        '${progress.done} / ${progress.target} comics read \u2014 ${progress.percent}%';

    return _StatsCard(
      title: 'Reading Goal',
      icon: Icons.flag_outlined,
      trailing: IconButton(
        tooltip: 'Edit goal',
        icon: const Icon(Icons.edit_outlined),
        onPressed: () => _editGoal(context, c),
      ),
      children: <Widget>[
        Text(
          summary,
          style: theme.textTheme.titleMedium?.copyWith(
            color: scheme.onSurface,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 10),
        _Bar(
          value: progress.fraction,
          semanticsLabel: 'Reading goal progress',
          semanticsValue: '${progress.percent} percent',
        ),
        const SizedBox(height: 10),
        Text(
          progress.reached
              ? 'Goal reached!'
              : '${progress.remaining} ${progress.remaining == 1 ? 'comic' : 'comics'} remaining',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: progress.reached ? scheme.primary : scheme.onSurfaceVariant,
            fontWeight: progress.reached ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '${goal.timeframe.label} goal \u00b7 ${goal.scope.label}',
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Future<void> _editGoal(BuildContext context, ReadingStatsService c) async {
    final ReadingGoal? result = await showDialog<ReadingGoal>(
      context: context,
      builder: (BuildContext context) => _EditGoalDialog(initial: c.goal),
    );
    if (result != null) await c.setGoal(result);
  }

  // ---------------------------------------------------------------------------
  // 2. Format Breakdown
  // ---------------------------------------------------------------------------

  Widget _buildFormatCard(BuildContext context, ReadingStatsService c) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final Map<ComicFormat, FormatBreakdown> breakdown = c.formatBreakdown;
    final int uncategorized = c.uncategorizedComicCount;
    final TextStyle? head = theme.textTheme.labelSmall?.copyWith(
      color: scheme.onSurfaceVariant,
      fontWeight: FontWeight.w600,
    );

    return _StatsCard(
      title: 'Format Breakdown',
      icon: Icons.category_outlined,
      children: <Widget>[
        Row(
          children: <Widget>[
            const Expanded(child: SizedBox.shrink()),
            _NumberCell(text: 'Done', style: head),
            _NumberCell(text: 'Reading', style: head),
            _NumberCell(text: 'Unread', style: head),
          ],
        ),
        const SizedBox(height: 4),
        ..._withDividers(<Widget>[
          for (final ComicFormat format in ComicFormat.values)
            _FormatRow(
              format: format,
              data: breakdown[format] ?? FormatBreakdown.empty,
            ),
        ], scheme),
        if (uncategorized > 0) ...<Widget>[
          Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
          const SizedBox(height: 10),
          Text(
            '$uncategorized ${uncategorized == 1 ? 'comic' : 'comics'} '
                'excluded \u2014 page count not cached yet. Open '
                '${uncategorized == 1 ? 'it' : 'them'} once to categorize.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 3. Reading Totals
  // ---------------------------------------------------------------------------

  Widget _buildTotalsCard(BuildContext context, ReadingStatsService c) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return _StatsCard(
      title: 'Reading Totals',
      icon: Icons.bar_chart_outlined,
      children: _withDividers(<Widget>[
        _StatRow(label: 'Comics finished', value: '${c.finishedComicCount}'),
        _StatRow(label: 'Pages today', value: _formatCount(c.pagesToday)),
        _StatRow(label: 'Pages this week', value: _formatCount(c.pagesThisWeek)),
        _StatRow(
          label: 'Pages this month',
          value: _formatCount(c.pagesThisMonth),
        ),
        _StatRow(label: 'Pages all time', value: _formatCount(c.pagesAllTime)),
        _StatRow(
          label: 'Total reading time',
          value: _formatDuration(c.totalReadingSeconds),
          detail: c.secondsToday > 0
              ? '${_formatDuration(c.secondsToday)} today'
              : null,
        ),
      ], scheme),
    );
  }

  // ---------------------------------------------------------------------------
  // 4. Streaks & Habits
  // ---------------------------------------------------------------------------

  Widget _buildStreaksCard(BuildContext context, ReadingStatsService c) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final double avgPages = c.averagePagesPerSession;
    final double avgMinutes = c.averageMinutesPerFinishedComic;
    final String? busyDay = c.busiestWeekdayName;
    final ReadingTimeBucket? busyTime = c.busiestTimeBucket;

    return _StatsCard(
      title: 'Streaks & Habits',
      icon: Icons.local_fire_department_outlined,
      children: _withDividers(<Widget>[
        _StatRow(label: 'Current streak', value: _formatDays(c.currentStreak)),
        _StatRow(label: 'Longest streak', value: _formatDays(c.longestStreak)),
        _StatRow(
          label: 'Average pace',
          value: avgPages <= 0
              ? '\u2014'
              : '${avgPages.toStringAsFixed(avgPages >= 10 ? 0 : 1)} pages / session',
          detail: avgMinutes <= 0
              ? null
              : '${avgMinutes.round()} min per finished comic',
        ),
        _StatRow(label: 'Busiest day', value: busyDay ?? '\u2014'),
        _StatRow(label: 'Busiest time', value: busyTime?.label ?? '\u2014'),
        _FinishedReadRow(
          label: 'Longest read (pages)',
          read: c.longestFinishedByPages,
        ),
        _FinishedReadRow(
          label: 'Shortest read (pages)',
          read: c.shortestFinishedByPages,
        ),
        _FinishedReadRow(
          label: 'Longest read (time)',
          read: c.longestFinishedByTime,
        ),
        _FinishedReadRow(
          label: 'Shortest read (time)',
          read: c.shortestFinishedByTime,
        ),
      ], scheme),
    );
  }

  // ---------------------------------------------------------------------------
  // 5. Library & Section Completion
  // ---------------------------------------------------------------------------

  Widget _buildLibraryCard(BuildContext context, ReadingStatsService c) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final int total = c.libraryTotal;
    final int finished = c.libraryFinished;
    final int percent = total == 0 ? 0 : ((finished * 100) ~/ total);

    // Only sections the user has actually read in, most-read first.
    final List<SectionCompletion> sections = c.sectionCompletion
        .where((SectionCompletion s) => s.pagesRead > 0 || s.finished > 0)
        .take(5)
        .toList();

    return _StatsCard(
      title: 'Library & Section Completion',
      icon: Icons.collections_bookmark_outlined,
      children: <Widget>[
        if (total == 0)
          Text(
            'No comics in your library yet.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          )
        else ...<Widget>[
          Text(
            '$finished / $total comics finished \u2014 $percent%',
            style: theme.textTheme.titleMedium?.copyWith(
              color: scheme.onSurface,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 10),
          _Bar(
            value: c.libraryCompletion,
            semanticsLabel: 'Library completion',
            semanticsValue: '$percent percent',
          ),
          const SizedBox(height: 16),
          Text(
            'Most-read sections',
            style: theme.textTheme.labelLarge?.copyWith(
              color: scheme.primary,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          if (sections.isEmpty)
            Text(
              'Read a few pages and your most-read sections show up here.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            )
          else
            for (final SectionCompletion s in sections) _SectionRow(section: s),
        ],
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 6. Controls
  // ---------------------------------------------------------------------------

  Widget _buildControlsCard(BuildContext context, ReadingStatsService c) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return _StatsCard(
      title: 'Controls',
      icon: Icons.tune,
      children: <Widget>[
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Pause tracking'),
          subtitle: Text(
            c.statsTrackingEnabled
                ? 'Reading time, pages and streaks are being recorded.'
                : 'Paused: new reading time, pages and streaks are ignored.',
          ),
          value: !c.statsTrackingEnabled,
          onChanged: (bool paused) =>
              unawaited(c.setTrackingEnabled(!paused)),
        ),
        const SizedBox(height: 4),
        Text(
          'Finishing a comic (reaching its last page) and your saved reading '
              'positions are still recorded while paused.',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              foregroundColor: scheme.error,
              side: BorderSide(color: scheme.error),
            ),
            onPressed: () => _confirmReset(context, c),
            icon: const Icon(Icons.restart_alt),
            label: const Text('Reset stats'),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          'Resetting clears recorded stats, streaks and daily history. Your '
          'comics, covers and saved reading positions are not touched.',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Future<void> _confirmReset(
    BuildContext context,
    ReadingStatsService c,
  ) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        final ColorScheme scheme = Theme.of(dialogContext).colorScheme;
        return AlertDialog(
          title: const Text('Reset reading stats?'),
          content: const Text(
            'This clears your recorded pages, reading time, streaks and daily '
            'history. Your comics, covers, saved reading positions and reading '
            'goal are kept. This cannot be undone.',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: scheme.error,
                foregroundColor: scheme.onError,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Reset'),
            ),
          ],
        );
      },
    );
    if (confirmed != true) return;
    await c.resetStats();
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('Reading stats reset')),
    );
  }
}

// -----------------------------------------------------------------------------
// Formatting helpers
// -----------------------------------------------------------------------------

String _formatCount(int value) {
  final String digits = value.abs().toString();
  final StringBuffer out = StringBuffer(value < 0 ? '-' : '');
  for (int i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) out.write(',');
    out.write(digits[i]);
  }
  return out.toString();
}

String _formatDays(int days) => days == 1 ? '1 day' : '$days days';

String _formatDuration(int seconds) {
  if (seconds <= 0) return '0m';
  if (seconds < 60) return '${seconds}s';
  final int minutes = seconds ~/ 60;
  if (minutes < 60) return '${minutes}m';
  final int hours = minutes ~/ 60;
  final int rest = minutes % 60;
  return rest == 0 ? '${hours}h' : '${hours}h ${rest}m';
}

List<Widget> _withDividers(List<Widget> rows, ColorScheme scheme) {
  return <Widget>[
    for (int i = 0; i < rows.length; i++) ...<Widget>[
      if (i > 0) Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
      rows[i],
    ],
  ];
}

// -----------------------------------------------------------------------------
// Building blocks
// -----------------------------------------------------------------------------

/// Card chrome matching the Settings screen (surfaceContainerLow, 16 dp
/// radius, outlineVariant border).
///
/// Kept private on purpose: if you prefer the shared `SettingsCard` from
/// settings_widgets.dart, replace this class' body with a call to it; every
/// card in this file goes through here.
class _StatsCard extends StatelessWidget {
  const _StatsCard({
    required this.title,
    required this.icon,
    required this.children,
    this.trailing,
  });

  final String title;
  final IconData icon;
  final Widget? trailing;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return Material(
      color: scheme.surfaceContainerLow,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SizedBox(
              height: 48,
              child: Row(
                children: <Widget>[
                  Icon(icon, size: 22, color: scheme.primary),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (trailing != null) trailing!,
                ],
              ),
            ),
            const SizedBox(height: 4),
            ...children,
          ],
        ),
      ),
    );
  }
}

class _Bar extends StatelessWidget {
  const _Bar({
    required this.value,
    required this.semanticsLabel,
    required this.semanticsValue,
  });

  final double value;
  final String semanticsLabel;
  final String semanticsValue;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: LinearProgressIndicator(
        value: value.clamp(0.0, 1.0).toDouble(),
        minHeight: 10,
        backgroundColor: scheme.surfaceContainerHighest,
        color: scheme.primary,
        semanticsLabel: semanticsLabel,
        semanticsValue: semanticsValue,
      ),
    );
  }
}

/// A label on the left and a right-aligned value (with an optional second
/// line) on the right. Wraps instead of overflowing on narrow phones.
class _StatRow extends StatelessWidget {
  const _StatRow({required this.label, required this.value, this.detail});

  final String label;
  final String value;
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            flex: 5,
            child: Text(
              label,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            flex: 6,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: <Widget>[
                Text(
                  value,
                  textAlign: TextAlign.end,
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (detail != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      detail!,
                      textAlign: TextAlign.end,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _FinishedReadRow extends StatelessWidget {
  const _FinishedReadRow({required this.label, required this.read});

  final String label;
  final FinishedRead? read;

  @override
  Widget build(BuildContext context) {
    final FinishedRead? r = read;
    if (r == null) return _StatRow(label: label, value: '\u2014');
    final String title = r.title.isEmpty ? 'Untitled comic' : r.title;
    final List<String> parts = <String>[
      if (r.pages > 0) '${_formatCount(r.pages)} pages',
      if (r.seconds > 0) _formatDuration(r.seconds),
    ];
    return _StatRow(
      label: label,
      value: title,
      detail: parts.isEmpty ? null : parts.join(' \u00b7 '),
    );
  }
}

class _NumberCell extends StatelessWidget {
  const _NumberCell({required this.text, this.style});

  final String text;
  final TextStyle? style;

  static const double width = 58;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      child: Text(
        text,
        textAlign: TextAlign.center,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      ),
    );
  }
}

class _FormatRow extends StatelessWidget {
  const _FormatRow({required this.format, required this.data});

  final ComicFormat format;
  final FormatBreakdown data;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final TextStyle? number = theme.textTheme.titleSmall?.copyWith(
      color: scheme.onSurface,
      fontWeight: FontWeight.w600,
    );
    final TextStyle? muted = number?.copyWith(color: scheme.onSurfaceVariant);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  ComicFormatRules.label(format),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyLarge?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  ComicFormatRules.rangeLabel(format),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          _NumberCell(text: '${data.finished}', style: number),
          _NumberCell(text: '${data.inProgress}', style: number),
          _NumberCell(text: '${data.unread}', style: muted),
        ],
      ),
    );
  }
}

class _SectionRow extends StatelessWidget {
  const _SectionRow({required this.section});

  final SectionCompletion section;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  section.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Text(
                '${section.finished} / ${section.total}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _Bar(
            value: section.fraction,
            semanticsLabel: '${section.name} completion',
            semanticsValue: '${section.finished} of ${section.total} finished',
          ),
          const SizedBox(height: 2),
          Text(
            '${_formatCount(section.pagesRead)} pages read',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// Edit goal dialog
// -----------------------------------------------------------------------------

class _EditGoalDialog extends StatefulWidget {
  const _EditGoalDialog({required this.initial});

  final ReadingGoal initial;

  @override
  State<_EditGoalDialog> createState() => _EditGoalDialogState();
}

class _EditGoalDialogState extends State<_EditGoalDialog> {
  late final TextEditingController _target = TextEditingController(
    text: '${widget.initial.target}',
  );
  late GoalTimeframe _timeframe = widget.initial.timeframe;
  late GoalScope _scope = widget.initial.scope;
  String? _error;

  @override
  void dispose() {
    _target.dispose();
    super.dispose();
  }

  void _save() {
    final int? value = int.tryParse(_target.text.trim());
    if (value == null ||
        value < ReadingGoal.minTarget ||
        value > ReadingGoal.maxTarget) {
      setState(() {
        _error =
            'Enter a number from ${ReadingGoal.minTarget} to ${ReadingGoal.maxTarget}';
      });
      return;
    }
    Navigator.of(context).pop(
      ReadingGoal(target: value, timeframe: _timeframe, scope: _scope),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final TextStyle? sectionLabel = theme.textTheme.labelLarge?.copyWith(
      color: scheme.primary,
      fontWeight: FontWeight.w700,
    );

    return AlertDialog(
      title: const Text('Edit reading goal'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            TextField(
              controller: _target,
              keyboardType: TextInputType.number,
              inputFormatters: <TextInputFormatter>[
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(4),
              ],
              decoration: InputDecoration(
                labelText: 'Number of comics',
                errorText: _error,
                border: const OutlineInputBorder(),
              ),
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
              onSubmitted: (_) => _save(),
            ),
            const SizedBox(height: 20),
            Text('Timeframe', style: sectionLabel),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final GoalTimeframe value in GoalTimeframe.values)
                  ChoiceChip(
                    label: Text(value.label),
                    selected: value == _timeframe,
                    onSelected: (_) => setState(() => _timeframe = value),
                  ),
              ],
            ),
            const SizedBox(height: 20),
            Text('Counts', style: sectionLabel),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final GoalScope value in GoalScope.values)
                  ChoiceChip(
                    label: Text(value.label),
                    selected: value == _scope,
                    onSelected: (_) => setState(() => _scope = value),
                  ),
              ],
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}
