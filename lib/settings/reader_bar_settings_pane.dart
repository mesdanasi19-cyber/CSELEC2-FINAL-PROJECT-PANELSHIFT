import 'package:flutter/material.dart';

import '../widgets/reader_bar_customizer_dialog.dart';
import 'reader_bar_controller.dart';
import 'settings_widgets.dart';

/// ==========================================
/// Settings > Reading > Toolbar & Defaults
/// ==========================================
///
/// Card 1 edits which tools are pinned to the reader's bottom bar (the same
/// list as the in-reader "More" dialog). Card 2 edits the defaults every comic
/// opens with. Everything is written through [ReaderBarController], which the
/// reader also reads and writes, so both places always agree.
///
/// Screen Lock and Brightness can be pinned here but have no default: they are
/// session-local in the reader on purpose.
class ReaderBarSettingsPane extends StatefulWidget {
  const ReaderBarSettingsPane({super.key, required this.controller});

  final ReaderBarController controller;

  @override
  State<ReaderBarSettingsPane> createState() => _ReaderBarSettingsPaneState();
}

class _ReaderBarSettingsPaneState extends State<ReaderBarSettingsPane> {
  bool _soundReady = false;
  bool _bgMusicReady = false;

  // Slider thumbs follow the finger through these; the value is stored (and
  // persisted) once, when the drag ends.
  double? _dragDim;
  double? _dragSpeedIndex;
  double? _dragVolume;
  double? _dragBgMusicVolume;

  ReaderBarController get _c => widget.controller;

  @override
  void initState() {
    super.initState();
    _prepareSound();
    _prepareBgMusic();
  }

  Future<void> _prepareSound() async {
    await _c.ensureSoundReady();
    if (mounted) setState(() => _soundReady = true);
  }

  Future<void> _prepareBgMusic() async {
    await _c.ensureBackgroundMusicReady();
    if (mounted) setState(() => _bgMusicReady = true);
  }

  String _formatSpeed(double speed) => '${speed}x';

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _importSound() async {
    try {
      await _c.importCustomSound();
    } catch (error) {
      _showError('Could not import page sound: $error');
    }
  }

  Future<void> _useDefaultSound() async {
    try {
      await _c.useBundledSound();
    } catch (error) {
      _showError('Could not restore default sound: $error');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _c,
      builder: (BuildContext context, Widget? _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildPinnedCard(context),
            const SizedBox(height: kSettingsCardGap),
            _buildDefaultsCard(context),
          ],
        );
      },
    );
  }

  // ---------------------------------------------------------------------------
  // Card 1: pinned bar
  // ---------------------------------------------------------------------------

  Widget _buildPinnedCard(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final bool full = _c.isBarFull;

    return SettingsCard(
      title: 'Pinned Reader Bar',
      description:
          '${_c.pinnedCount}/$kMaxPinnedReaderControls slots used. '
          '"More" always stays on the bar'
          '${full ? '; untick a button to free a slot.' : '.'}',
      bodyPadding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (int i = 0; i < ReaderBarControlId.values.length; i++) ...[
            if (i > 0) const SettingsDivider(),
            _buildPinRow(ReaderBarControlId.values[i], full),
          ],
          const SettingsDivider(),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
            child: Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: _c.isPinnedDefault ? null : _c.resetPinnedControls,
                icon: Icon(
                  Icons.restart_alt,
                  color: _c.isPinnedDefault
                      ? scheme.onSurface.withValues(alpha: 0.38)
                      : scheme.primary,
                ),
                label: const Text('Reset to default'),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPinRow(ReaderBarControlId id, bool full) {
    final bool pinned = _c.isPinned(id);
    final bool canToggle = pinned || !full;

    return CheckboxListTile(
      value: pinned,
      onChanged: canToggle
          ? (bool? value) => _c.setPinned(id, value ?? false)
          : null,
      secondary: Icon(id.icon),
      title: Text(id.title),
      subtitle: Text(
        id.isSessionOnly ? '${id.description} (never saved)' : id.description,
      ),
      controlAffinity: ListTileControlAffinity.trailing,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
    );
  }

  // ---------------------------------------------------------------------------
  // Card 2: defaults
  // ---------------------------------------------------------------------------

  Widget _buildDefaultsCard(BuildContext context) {
    return SettingsCard(
      title: 'Default Reader Settings',
      description:
          'Every comic opens with these. Changes made in the reader are saved '
          'here too. Screen lock and brightness are never saved.',
      bodyPadding: const EdgeInsets.only(top: 8, bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // --- Layout ---
          SettingsSwitchTile(
            title: 'Double-page view',
            subtitle: 'Open comics as two-page spreads when possible',
            value: _c.spreadViewDouble,
            onChanged: _c.setSpreadViewDouble,
          ),
          const SettingsDivider(),
          SettingsSwitchTile(
            title: 'Manga mode',
            subtitle: 'Right-to-left page and panel order',
            value: _c.mangaMode,
            onChanged: _c.setMangaMode,
          ),
          const SettingsDivider(),
          SettingsSwitchTile(
            title: 'Auto-open last comic',
            subtitle: 'Reopen the last comic you were reading when the app launches',
            value: _c.autoOpenLastRead,
            onChanged: _c.setAutoOpenLastRead,
          ),
          const SettingsDivider(),

          // --- Transition + speed ---
          const _GroupLabel('Page transition'),
          _choiceGroup(<Widget>[
            SettingsChoiceTile(
              icon: Icons.auto_stories,
              title: 'Page curl',
              subtitle: 'Pages peel like paper',
              selected: _c.transitionMode == PageTransitionMode.curl,
              onTap: () => _c.setTransitionMode(PageTransitionMode.curl),
            ),
            SettingsChoiceTile(
              icon: Icons.swipe,
              title: 'Horizontal swipe',
              subtitle: 'Pages slide sideways (no page sound)',
              selected: _c.transitionMode == PageTransitionMode.swipe,
              onTap: () => _c.setTransitionMode(PageTransitionMode.swipe),
            ),
          ]),
          _buildSpeedRow(context),
          const SettingsDivider(),

          // --- Full page step ---
          const _GroupLabel('Full-page step'),
          _choiceGroup(<Widget>[
            _stepTile(
              FullPageStepMode.none,
              Icons.fullscreen_exit,
              'Off',
              'Go straight from panel to panel',
            ),
            _stepTile(
              FullPageStepMode.afterLast,
              Icons.vertical_align_bottom,
              'After last panel',
              'Show the whole page once its panels are done',
            ),
            _stepTile(
              FullPageStepMode.beforeFirst,
              Icons.vertical_align_top,
              'Before first panel',
              'Show the whole page before its panels',
            ),
            _stepTile(
              FullPageStepMode.both,
              Icons.unfold_more,
              'Before and after',
              'Show the whole page on both ends',
            ),
          ]),
          const SettingsDivider(),

          // --- Panels ---
          SettingsSwitchTile(
            title: 'Panel dim',
            subtitle: 'Dim everything except the current panel',
            value: _c.panelDim,
            onChanged: _c.setPanelDim,
          ),
          _buildDimRow(context),
          const SettingsDivider(),
          SettingsSwitchTile(
            title: 'Regular panel shapes',
            subtitle: 'Off: irregular outlines that follow the artwork',
            value: _c.panelShapesRegular,
            onChanged: _c.setPanelShapesRegular,
          ),
          const SettingsDivider(),
          const _GroupLabel('Detection outlines'),
          _choiceGroup(<Widget>[
            SettingsChoiceTile(
              icon: Icons.border_clear,
              title: 'Off',
              subtitle: 'Hide panel and speech bubble outlines',
              selected: _c.panelOutlines == PanelOutlineOverlayMode.off,
              onTap: () => _c.setPanelOutlines(PanelOutlineOverlayMode.off),
            ),
            SettingsChoiceTile(
              icon: Icons.border_outer,
              title: 'Outlines only',
              subtitle: 'Draw panel outlines and numbers',
              selected:
              _c.panelOutlines == PanelOutlineOverlayMode.outlinesOnly,
              onTap: () =>
                  _c.setPanelOutlines(PanelOutlineOverlayMode.outlinesOnly),
            ),
            SettingsChoiceTile(
              icon: Icons.chat_bubble_outline,
              title: 'Bubbles only',
              subtitle: 'Draw detected speech bubbles and owner tags',
              selected:
              _c.panelOutlines == PanelOutlineOverlayMode.bubblesOnly,
              onTap: () =>
                  _c.setPanelOutlines(PanelOutlineOverlayMode.bubblesOnly),
            ),
            SettingsChoiceTile(
              icon: Icons.dashboard_customize,
              title: 'Both',
              subtitle: 'Draw both panel outlines and speech bubbles',
              selected: _c.panelOutlines == PanelOutlineOverlayMode.both,
              onTap: () => _c.setPanelOutlines(PanelOutlineOverlayMode.both),
            ),
          ]),
          const SettingsDivider(),
          SettingsSwitchTile(
            title: 'Sharpen / HD',
            subtitle: 'Enhance the current panel (uses the GPU)',
            value: _c.sharpenHd,
            onChanged: _c.setSharpenHd,
          ),
          const SettingsDivider(),

          // --- Sound ---
          const _GroupLabel('Page Sound'),
          ..._buildSoundSection(context),
          const SettingsDivider(),

          // --- Background Music ---
          const _GroupLabel('Background Music'),
          ..._buildBgMusicSection(context),
        ],
      ),
    );
  }

  Widget _choiceGroup(List<Widget> tiles) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (int i = 0; i < tiles.length; i++) ...[
            if (i > 0) const SizedBox(height: 4),
            tiles[i],
          ],
        ],
      ),
    );
  }

  Widget _stepTile(
    FullPageStepMode mode,
    IconData icon,
    String title,
    String subtitle,
  ) {
    return SettingsChoiceTile(
      icon: icon,
      title: title,
      subtitle: subtitle,
      selected: _c.fullPageStep == mode,
      onTap: () => _c.setFullPageStep(mode),
    );
  }

  Widget _buildSpeedRow(BuildContext context) {
    final int last = kPageTurnSpeedOptions.length - 1;
    final int storedIndex = kPageTurnSpeedOptions.indexOf(_c.turnSpeed);
    final double position = (_dragSpeedIndex ?? storedIndex.toDouble())
        .clamp(0.0, last.toDouble())
        .toDouble();
    final double shown = kPageTurnSpeedOptions[position.round()];

    return _SliderRow(
      title: 'Page-turn speed',
      valueText: _formatSpeed(shown),
      caption: '1.0x is a relaxed, book-like turn.',
      slider: Slider(
        value: position,
        min: 0,
        max: last.toDouble(),
        divisions: last,
        label: _formatSpeed(shown),
        onChanged: (double v) => setState(() => _dragSpeedIndex = v),
        onChangeEnd: (double v) {
          setState(() => _dragSpeedIndex = null);
          _c.setTurnSpeed(kPageTurnSpeedOptions[v.round()]);
        },
      ),
    );
  }

  Widget _buildDimRow(BuildContext context) {
    final double level = _dragDim ?? _c.dimLevel;
    final String text = '${(level * 100).round()}%';

    return _SliderRow(
      title: 'Dim level',
      valueText: text,
      slider: Slider(
        value: level,
        min: 0,
        max: 1,
        divisions: 20,
        label: text,
        onChanged: (double v) => setState(() => _dragDim = v),
        onChangeEnd: (double v) {
          setState(() => _dragDim = null);
          _c.setDimLevel(v);
        },
      ),
    );
  }

  List<Widget> _buildSoundSection(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final bool ready = _soundReady;
    final double volume = _dragVolume ?? _c.pageSoundVolume;
    final String? custom = _c.customSoundName;

    return <Widget>[
      SettingsSwitchTile(
        title: 'Play sound on page turns',
        subtitle: 'Page curl only; swipe turns are silent',
        value: _c.pageSoundEnabled,
        onChanged: ready ? _c.setPageSoundEnabled : null,
      ),
      _SliderRow(
        title: 'Volume',
        valueText: '${(volume * 100).round()}%',
        slider: Slider(
          value: volume.clamp(0.0, 1.0).toDouble(),
          min: 0,
          max: 1,
          divisions: 20,
          label: '${(volume * 100).round()}%',
          onChanged: ready ? (double v) => setState(() => _dragVolume = v) : null,
          onChangeEnd: ready
              ? (double v) {
                  setState(() => _dragVolume = null);
                  _c.setPageSoundVolume(v);
                }
              : null,
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              custom == null
                  ? 'Sound: Built-in paper rustle'
                  : 'Sound: $custom',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'Custom sounds: WAV, MP3 or M4A, up to 8 MB.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                OutlinedButton.icon(
                  onPressed: ready ? _importSound : null,
                  icon: const Icon(Icons.upload_file_outlined),
                  label: const Text('Import custom'),
                ),
                if (custom != null)
                  TextButton(
                    onPressed: ready ? _useDefaultSound : null,
                    child: const Text('Use default'),
                  ),
              ],
            ),
          ],
        ),
      ),
    ];
  }

  List<Widget> _buildBgMusicSection(BuildContext context) {
    final bool ready = _bgMusicReady;
    final double volume = _dragBgMusicVolume ?? _c.bgMusicVolume;
    final String? selectedId = _c.bgMusicTrackId;

    return <Widget>[
      SettingsSwitchTile(
        title: 'Enable background music',
        subtitle: 'Loop ambient music while reading',
        value: _c.bgMusicEnabled,
        onChanged: ready ? _c.setBgMusicEnabled : null,
      ),
      _SliderRow(
        title: 'Music volume',
        valueText: '${(volume * 100).round()}%',
        slider: Slider(
          value: volume.clamp(0.0, 1.0).toDouble(),
          min: 0,
          max: 1,
          divisions: 20,
          label: '${(volume * 100).round()}%',
          onChanged: ready
              ? (double v) => setState(() => _dragBgMusicVolume = v)
              : null,
          onChangeEnd: ready
              ? (double v) {
            setState(() => _dragBgMusicVolume = null);
            _c.setBgMusicVolume(v);
          }
              : null,
        ),
      ),
      if (ready && _c.bgMusicTracks.isNotEmpty) ...[
        const _GroupLabel('Track'),
        _choiceGroup(<Widget>[
          for (final track in _c.bgMusicTracks)
            SettingsChoiceTile(
              icon: Icons.music_note,
              title: track.title,
              subtitle: 'Built-in ambient track',
              selected: selectedId == track.id,
              onTap: () => _c.setBgMusicTrack(track.id),
            ),
        ]),
      ],
    ];
  }
}

/// Small primary-colored label that starts a group inside a card.
class _GroupLabel extends StatelessWidget {
  const _GroupLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Text(
        text,
        style: theme.textTheme.labelLarge?.copyWith(
          color: theme.colorScheme.primary,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.4,
        ),
      ),
    );
  }
}

/// Title + live value on one line, an optional caption, then the slider.
class _SliderRow extends StatelessWidget {
  const _SliderRow({
    required this.title,
    required this.valueText,
    required this.slider,
    this.caption,
  });

  final String title;
  final String valueText;
  final String? caption;
  final Widget slider;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: theme.textTheme.bodyLarge?.copyWith(
                    color: scheme.onSurface,
                  ),
                ),
              ),
              Text(
                valueText,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          if (caption != null)
            Text(
              caption!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          slider,
        ],
      ),
    );
  }
}


