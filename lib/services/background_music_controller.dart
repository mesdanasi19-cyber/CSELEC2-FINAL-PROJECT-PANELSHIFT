import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A saved named timestamp inside an imported background music track.
@immutable
class BgMusicFlag {
  const BgMusicFlag({
    required this.id,
    required this.name,
    required this.positionMs,
  });

  final String id;
  final String name;
  final int positionMs;
}

/// One selectable background track: built in (asset) or imported (file).
@immutable
class BgMusicTrack {
  const BgMusicTrack({
    required this.id,
    required this.title,
    required this.assetPath,
    this.isCustom = false,
    this.startMs = 0,
    this.durationMs = 0,
    this.flags = const <BgMusicFlag>[],
  });

  final String id;
  final String title;

  /// Asset path for built-in tracks, absolute file path for custom ones.
  final String assetPath;
  final bool isCustom;
  final int startMs;
  final int durationMs;
  final List<BgMusicFlag> flags;

  BgMusicTrack copyWith({
    int? startMs,
    int? durationMs,
    List<BgMusicFlag>? flags,
  }) {
    return BgMusicTrack(
      id: id,
      title: title,
      assetPath: assetPath,
      isCustom: isCustom,
      startMs: startMs ?? this.startMs,
      durationMs: durationMs ?? this.durationMs,
      flags: flags ?? this.flags,
    );
  }
}

/// The single source of truth for built-in music. Swap titles and files here;
/// keep the ids stable so the saved selection still resolves.
const List<BgMusicTrack> kBuiltInBgTracks = <BgMusicTrack>[
  BgMusicTrack(
    id: 'builtin.1',
    title: 'Rain',
    assetPath: 'assets/audio/light_rain.mp3',
  ),
  BgMusicTrack(
    id: 'builtin.2',
    title: 'Fireplace',
    assetPath: 'assets/audio/fireplace_crackling.mp3',
  ),
  BgMusicTrack(
    id: 'builtin.3',
    title: 'Nature',
    assetPath: 'assets/audio/nature.mp3',
  ),
];

/// A failure with a message that can be shown to the user as it is.
class BgMusicException implements Exception {
  const BgMusicException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Looping background music on its own [AudioPlayer], independent of the
/// page-turn sound.
///
/// Player calls are queued, and each one brings the player in line with the
/// current state, so quick taps and lifecycle changes cannot overtake each
/// other. Nothing here needs to be awaited by the reader.
class BackgroundMusicController extends ChangeNotifier {
  static const String _enabledKey = 'reader.bgMusic.enabled';
  static const String _volumeKey = 'reader.bgMusic.volume';
  static const String _selectedKey = 'reader.bgMusic.selectedTrackId';
  static const String _customKey = 'reader.bgMusic.customTracks.v1';

  static const int maxImportBytes = 200 * 1024 * 1024;
  static const List<String> _extensions = <String>['mp3', 'wav', 'm4a'];
  static const String missingTrackMessage = 'Track file not added yet';
  static const MethodChannel _safChannel = MethodChannel('panelshift/saf_picker');

  AudioPlayer? _player;
  SharedPreferences? _prefs;
  Future<void>? _initializing;
  Future<void> _queue = Future<void>.value();

  bool _enabled = false;
  double _volume = 0.35;
  String? _selectedId;
  final List<BgMusicTrack> _customTracks = <BgMusicTrack>[];

  /// Id of the track whose source is currently set on the player.
  String? _loadedId;
  bool _foreground = true;
  bool _stopped = false;
  bool _autoPlayAllowed = true;
  bool _disposed = false;
  bool _isSeeking = false;
  DateTime? _ignorePositionUntil;

  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration>? _durationSub;
  StreamSubscription<void>? _completeSub;
  final ValueNotifier<int> _positionMs = ValueNotifier<int>(0);
  final Set<String> _probingDurations = <String>{};
  final Set<String> _failedDurationProbes = <String>{};
  Future<void> _probeQueue = Future<void>.value();

  bool get enabled => _enabled;
  double get volume => _volume;
  String? get selectedTrackId => _selectedId;
  String? get loadedTrackId => _loadedId;
  ValueListenable<int> get positionMs => _positionMs;
  List<BgMusicTrack> get customTracks =>
      List<BgMusicTrack>.unmodifiable(_customTracks);

  void _setLivePosition(int ms) {
    if (_disposed) return;
    final int safe = ms < 0 ? 0 : ms;
    if (_positionMs.value != safe) _positionMs.value = safe;
  }

  /// Avoids stalling Android MediaPlayer by seeking to the exact tail of EOF.
  int _safeSeekMs(int targetMs, int durationMs) {
    if (targetMs <= 0) return 0;
    if (durationMs <= 0) return targetMs;
    if (durationMs > 2000 && targetMs >= durationMs - 1000) return 0;
    return targetMs.clamp(0, durationMs).toInt();
  }
  Set<String>? _bundledAssets;

  BgMusicTrack? _trackById(String? id) {
    if (id == null) return null;
    for (final BgMusicTrack track in kBuiltInBgTracks) {
      if (track.id == id) return track;
    }
    for (final BgMusicTrack track in _customTracks) {
      if (track.id == id) return track;
    }
    return null;
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  /// Safe to call more than once.
  Future<void> initialize({bool autoPlay = true}) {
    if (_initializing == null) _autoPlayAllowed = autoPlay;
    return _initializing ??= _initialize();
  }

  /// Allows or holds automatic playback (for example, while a comic loads).
  Future<void> setAutoPlayAllowed(bool allowed) {
    _autoPlayAllowed = allowed;
    return _sync();
  }

  Future<void> _initialize() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      _prefs = prefs;
      _enabled = prefs.getBool(_enabledKey) ?? false;
      _volume = (prefs.getDouble(_volumeKey) ?? 0.35).clamp(0.0, 1.0).toDouble();
      _selectedId = prefs.getString(_selectedKey);
      _readCustomTracks(prefs.getString(_customKey));
      if (_trackById(_selectedId) == null) _selectedId = null;
      if (_disposed) return;

      final AudioPlayer player = AudioPlayer();
      _player = player;
      // Android only: take no audio focus, so this player and the page-turn
      // sound never pause or duck each other. Other platforms keep defaults.
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        await player.setAudioContext(
          AudioContext(
            android: const AudioContextAndroid(
              audioFocus: AndroidAudioFocus.none,
              usageType: AndroidUsageType.media,
              contentType: AndroidContentType.music,
            ),
          ),
        );
      }
      // Use ReleaseMode.stop so onPlayerComplete reliably fires on Android
      // when the track reaches the end, allowing us to reset to 0:00 and loop.
      await player.setReleaseMode(ReleaseMode.stop);
      _positionSub = player.onPositionChanged.listen((Duration pos) {
        if (_disposed || _loadedId == null || _isSeeking) return;
        final DateTime? ignoreUntil = _ignorePositionUntil;
        if (ignoreUntil != null && DateTime.now().isBefore(ignoreUntil)) {
          return;
        }
        final BgMusicTrack? track = _trackById(_loadedId);
        final int ms = pos.inMilliseconds;
        if (track != null && track.durationMs > 0) {
          _setLivePosition(ms.clamp(0, track.durationMs).toInt());
        } else {
          _setLivePosition(ms);
        }
      });
      _durationSub = player.onDurationChanged.listen((Duration dur) {
        final String? id = _loadedId;
        final int ms = dur.inMilliseconds;
        if (_disposed || id == null || ms <= 0) return;
        final int index =
        _customTracks.indexWhere((BgMusicTrack t) => t.id == id);
        if (index < 0) return;
        final BgMusicTrack track = _customTracks[index];
        if (track.durationMs == 0 || (track.durationMs - ms).abs() > 500) {
          _customTracks[index] = track.copyWith(
            durationMs: ms,
            startMs: track.startMs.clamp(0, ms).toInt(),
          );
          unawaited(_saveCustomTracks());
          _changed();
        }
      });
      _completeSub = player.onPlayerComplete.listen((_) {
        unawaited(_handleTrackCompleted());
      });
    } catch (e, st) {
      debugPrint('Background music initialization failed: $e\n$st');
    }
    _changed();
    unawaited(_sync());
  }

  Future<void> _handleTrackCompleted() {
    final Future<void> work = _queue.then((_) async {
      try {
        final AudioPlayer? player = _player;
        final String? id = _loadedId;
        if (player == null || _disposed || id == null) return;
        if (!_enabled || _stopped || !_autoPlayAllowed || !_foreground) return;
        if (_selectedId != id) return;
        final DateTime? ignoreUntil = _ignorePositionUntil;
        if (ignoreUntil != null && DateTime.now().isBefore(ignoreUntil)) return;

        final int index =
        _customTracks.indexWhere((BgMusicTrack t) => t.id == id);
        if (index >= 0 && _customTracks[index].startMs != 0) {
          _customTracks[index] = _customTracks[index].copyWith(startMs: 0);
          await _saveCustomTracks();
          _changed();
        }
        _setLivePosition(0);
        _isSeeking = true;
        _ignorePositionUntil =
            DateTime.now().add(const Duration(milliseconds: 400));
        try {
          await player.seek(Duration.zero).timeout(const Duration(seconds: 4));
          if (_disposed ||
              !_enabled ||
              _stopped ||
              !_autoPlayAllowed ||
              !_foreground ||
              _selectedId != id) {
            return;
          }
          await player.resume().timeout(const Duration(seconds: 4));
        } catch (e) {
          debugPrint('Looping track failed, reloading: $e');
          _loadedId = null;
          await _apply();
        } finally {
          _isSeeking = false;
        }
      } catch (e) {
        debugPrint('Handling completed track failed: $e');
      }
    });
    _queue = work.then<void>((_) {});
    return work;
  }

  void _readCustomTracks(String? raw) {
    if (raw == null) return;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return;
      for (final dynamic item in decoded) {
        if (item is! Map) continue;
        final Object? id = item['id'];
        final Object? title = item['title'];
        final Object? path = item['path'];
        if (id is! String || title is! String || path is! String) continue;

        final List<BgMusicFlag> flags = <BgMusicFlag>[];
        final Object? rawFlags = item['flags'];
        if (rawFlags is List) {
          for (final dynamic f in rawFlags) {
            if (f is! Map) continue;
            final Object? fid = f['id'];
            final Object? fname = f['name'];
            if (fid is! String || fname is! String) continue;
            flags.add(
              BgMusicFlag(
                id: fid,
                name: fname,
                positionMs: (f['positionMs'] as num?)?.toInt() ?? 0,
              ),
            );
          }
        }
        _customTracks.add(
          BgMusicTrack(
            id: id,
            title: title,
            assetPath: path,
            isCustom: true,
            startMs: (item['startMs'] as num?)?.toInt() ?? 0,
            durationMs: (item['durationMs'] as num?)?.toInt() ?? 0,
            flags: List<BgMusicFlag>.unmodifiable(flags),
          ),
        );
      }
    } catch (e) {
      debugPrint('Saved music list could not be read: $e');
    }
  }

  Future<void> _saveCustomTracks() async {
    await _prefs?.setString(
    _customKey,
    jsonEncode([
      for (final BgMusicTrack t in _customTracks)
        <String, Object>{
          'id': t.id,
          'title': t.title,
          'path': t.assetPath,
          'startMs': t.startMs,
          'durationMs': t.durationMs,
          'flags': [
            for (final BgMusicFlag f in t.flags)
              <String, Object>{
              'id': f.id,
              'name': f.name,
              'positionMs': f.positionMs,
              },
            ],
          },
        ]
      ),
    );
  }

  Future<bool> _isAvailable(BgMusicTrack track) async {
    try {
      if (track.isCustom) {
        if (track.assetPath.startsWith('content://')) {
          final bool? exists = await _safChannel.invokeMethod<bool>(
            'existsUri',
            <String, Object>{'uri': track.assetPath},
          );
          return exists ?? false;
        }
        return await File(track.assetPath).exists();
      }
      Set<String>? assets = _bundledAssets;
      if (assets == null) {
        final AssetManifest manifest = await AssetManifest.loadFromAssetBundle(
          rootBundle,
        );
        assets = manifest.listAssets().toSet();
        _bundledAssets = assets;
      }
      return assets.contains(track.assetPath);
    } catch (e) {
      debugPrint('Could not check "${track.assetPath}": $e');
      return false;
    }
  }

  /// Returns null on success, otherwise a message for the user.
  Future<String?> selectTrack(String id) async {
    await initialize();
    final BgMusicTrack? track = _trackById(id);
    if (track == null || !await _isAvailable(track)) {
      return missingTrackMessage;
    }
    _selectedId = id;
    _stopped = false;
    _changed();
    await _prefs?.setString(_selectedKey, id);
    return _sync();
  }

  /// Returns null on success, otherwise a message for the user. With nothing
  /// selected, turning music on picks the first track whose file exists.
  Future<String?> setEnabled(bool value) async {
    await initialize();
    if (value && _selectedId == null) {
      for (final BgMusicTrack track in kBuiltInBgTracks.followedBy(_customTracks)) {
        if (await _isAvailable(track)) {
          _enabled = true;
          _stopped = false;
          _changed();
          await _prefs?.setBool(_enabledKey, true);
          return selectTrack(track.id);
        }
      }
      _enabled = false;
      _changed();
      return missingTrackMessage;
    }
    _enabled = value;
    _stopped = false;
    _changed();
    await _prefs?.setBool(_enabledKey, value);
    return _sync();
  }

  /// Pass [persist] false for live preview while a slider is being dragged.
  Future<void> setVolume(
      double value, {
        bool persist = true,
        bool notify = true,
      }) async {
    _volume = value.clamp(0.0, 1.0).toDouble();
    if (notify) _changed();
    if (_disposed) return;
    try {
      await _player?.setVolume(_volume);
      if (persist && !_disposed) await _prefs?.setDouble(_volumeKey, _volume);
    } catch (e) {
      debugPrint('Setting music volume failed: $e');
    }
  }

  Future<void> pauseForBackground() {
    _foreground = false;
    return _sync();
  }

  Future<void> resumeFromBackground() {
    _foreground = true;
    return _sync();
  }

  /// Stops playback without changing the saved on/off choice.
  Future<void> stop() {
    _stopped = true;
    return _sync();
  }

  Future<String?> _sync() {
    final Future<String?> result = _queue.then((_) => _apply());
    _queue = result.then<void>((_) {});
    return result;
  }

  Future<String?> _apply() async {
    final AudioPlayer? player = _player;
    if (player == null || _disposed) return null;
    try {
      final BgMusicTrack? track = _trackById(_selectedId);
      if (!_enabled || _stopped || !_autoPlayAllowed || track == null) {
        if (_loadedId != null) {
          _loadedId = null;
          _setLivePosition(0);
          await player.stop();
        }
        return null;
      }
      if (!_foreground) {
        if (player.state == PlayerState.playing) await player.pause();
        return null;
      }
      if (_loadedId != track.id) {
        _loadedId = null;
        await player.stop();
        if (!await _isAvailable(track)) return missingTrackMessage;
        if (_disposed ||
            !_enabled ||
            _stopped ||
            !_autoPlayAllowed ||
            !_foreground ||
            _selectedId != track.id) {
          return null;
        }
        await player.setSource(
          track.isCustom
              ? DeviceFileSource(track.assetPath)
          // AssetSource already prefixes "assets/".
              : AssetSource(track.assetPath.replaceFirst('assets/', '')),
        );
        if (_disposed ||
            !_enabled ||
            _stopped ||
            !_autoPlayAllowed ||
            !_foreground ||
            _selectedId != track.id) {
          return null;
        }
        await player.setVolume(_volume);

        BgMusicTrack latest = _trackById(track.id) ?? track;
        int knownDuration = latest.durationMs;
        if (latest.isCustom && knownDuration == 0) {
          final Duration? dur = await player
              .getDuration()
              .timeout(const Duration(seconds: 4), onTimeout: () => null);
          knownDuration = dur?.inMilliseconds ?? 0;
          if (knownDuration > 0 && !_disposed) {
            final int idx = _customTracks
                .indexWhere((BgMusicTrack t) => t.id == track.id);
            if (idx >= 0) {
              _customTracks[idx] =
                  _customTracks[idx].copyWith(durationMs: knownDuration);
              await _saveCustomTracks();
              _changed();
            }
          }
          if (_disposed ||
              !_enabled ||
              _stopped ||
              !_autoPlayAllowed ||
              !_foreground ||
              _selectedId != track.id) {
            return null;
          }
          latest = _trackById(track.id) ?? latest;
        }

        if (latest.isCustom && latest.startMs > 0) {
          final int safeStart = _safeSeekMs(latest.startMs, knownDuration);
          if (safeStart > 0) {
            _isSeeking = true;
            _ignorePositionUntil =
                DateTime.now().add(const Duration(milliseconds: 400));
            try {
              await player
                  .seek(Duration(milliseconds: safeStart))
                  .timeout(const Duration(seconds: 4));
            } finally {
              _isSeeking = false;
            }
          } else if (!_disposed) {
            final int idx = _customTracks
                .indexWhere((BgMusicTrack t) => t.id == track.id);
            if (idx >= 0) {
              _customTracks[idx] = _customTracks[idx].copyWith(startMs: 0);
              await _saveCustomTracks();
              _changed();
            }
          }
          _setLivePosition(safeStart);
        } else {
          _setLivePosition(0);
        }
        _loadedId = track.id;
      }
      // The app may have been backgrounded, stopped, switched, or closed
      // while the song was loading.
      if (!_disposed &&
          _foreground &&
          _enabled &&
          !_stopped &&
          _autoPlayAllowed &&
          _selectedId == track.id &&
          player.state != PlayerState.playing) {
        await player.resume();
      }
      return null;
    } catch (e, st) {
      debugPrint('Background music playback failed: $e\n$st');
      _loadedId = null;
      return 'Could not play this track';
    }
  }

  /// Lets the user pick an audio file and references it in-place via SAF URI.
  /// Returns null if the picker was cancelled; throws [BgMusicException].
  Future<BgMusicTrack?> importCustomTrack() async {
    await initialize();
    final Map<dynamic, dynamic>? picked =
    await _safChannel.invokeMapMethod<dynamic, dynamic>('pickAudio');
    if (picked == null) return null;

    final String? uri = picked['uri'] as String?;
    final String fileName = (picked['fileName'] as String?) ?? '';
    final int size = (picked['size'] as num?)?.toInt() ?? -1;

    if (uri == null || uri.isEmpty) {
      throw const BgMusicException('That file could not be read.');
    }
    final int dot = fileName.lastIndexOf('.');
    final String ext = dot < 0
        ? ''
        : fileName.substring(dot + 1).toLowerCase();
    if (!_extensions.contains(ext)) {
      throw const BgMusicException('Choose an MP3, WAV or M4A file.');
    }
    if (size == 0) throw const BgMusicException('That file is empty.');
    if (size > maxImportBytes) {
      throw const BgMusicException('Music files are limited to 200 MB.');
    }

    final String id = 'custom.${DateTime.now().microsecondsSinceEpoch}';
    final String rawTitle = dot > 0 ? fileName.substring(0, dot).trim() : '';

    final BgMusicTrack track = BgMusicTrack(
      id: id,
      title: rawTitle.isEmpty ? 'Imported track' : rawTitle,
      assetPath: uri,
      isCustom: true,
    );
    _customTracks.add(track);
    await _saveCustomTracks();
    await selectTrack(id);
    if (_loadedId != id) unawaited(loadTrackDuration(id));
    return track;
  }

  /// Reads and saves the total duration of an imported track for its scrubber.
  Future<int> loadTrackDuration(String id) async {
    await initialize(autoPlay: false);
    if (_disposed) return 0;
    final int initialIndex = _customTracks.indexWhere((BgMusicTrack t) => t.id == id);
    if (initialIndex < 0) return 0;
    if (_customTracks[initialIndex].durationMs > 0) {
      return _customTracks[initialIndex].durationMs;
    }
    if (_probingDurations.contains(id) || _failedDurationProbes.contains(id)) {
      return 0;
    }

    _probingDurations.add(id);
    final Future<int> task = _probeQueue.then((_) async {
      try {
        if (_disposed) return 0;
        final int index =
        _customTracks.indexWhere((BgMusicTrack t) => t.id == id);
        if (index < 0) return 0;
        final BgMusicTrack track = _customTracks[index];
        if (track.durationMs > 0) return track.durationMs;

        if (!await _isAvailable(track) || _disposed) {
          _failedDurationProbes.add(id);
          return 0;
        }

        int ms = 0;
        if (_loadedId == id && _player != null) {
          final Future<int> read = _queue.then<int>((_) async {
            if (_disposed || _loadedId != id || _player == null) return 0;
            final Duration? dur = await _player!
                .getDuration()
                .timeout(const Duration(seconds: 6), onTimeout: () => null);
            return dur?.inMilliseconds ?? 0;
          });
          _queue = read.then<void>((_) {});
          ms = await read;
        } else {
          final AudioPlayer probe = AudioPlayer();
          try {
            if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
              await probe.setAudioContext(
                AudioContext(
                  android: const AudioContextAndroid(
                    audioFocus: AndroidAudioFocus.none,
                    usageType: AndroidUsageType.media,
                    contentType: AndroidContentType.music,
                  ),
                ),
              );
            }
            await probe
                .setSource(DeviceFileSource(track.assetPath))
                .timeout(const Duration(seconds: 6));
            final Duration? dur = await probe
                .getDuration()
                .timeout(const Duration(seconds: 6), onTimeout: () => null);
            ms = dur?.inMilliseconds ?? 0;
          } finally {
            await probe.dispose();
          }
        }
        if (_disposed) return 0;
        final int freshIndex =
        _customTracks.indexWhere((BgMusicTrack t) => t.id == id);
        if (ms > 0 && freshIndex >= 0) {
          _customTracks[freshIndex] =
              _customTracks[freshIndex].copyWith(durationMs: ms);
          await _saveCustomTracks();
          _changed();
        } else if (ms <= 0) {
          _failedDurationProbes.add(id);
        }
        return ms;
      } catch (e) {
        _failedDurationProbes.add(id);
        debugPrint('Could not read duration for "$id": $e');
        return 0;
      } finally {
        _probingDurations.remove(id);
      }
    });
    _probeQueue = task.then<void>((_) {});
    return task;
  }

  /// Sets the starting time for an imported track and performs one queued seek.
  Future<void> setTrackStart(
      String id,
      int startMs, {
        bool persist = true,
      }) async {
    final int index = _customTracks.indexWhere((BgMusicTrack t) => t.id == id);
    if (index < 0) return;
    final BgMusicTrack track = _customTracks[index];
    final int safeMs = _safeSeekMs(startMs, track.durationMs);
    _customTracks[index] = track.copyWith(startMs: safeMs);
    if (_loadedId == id) {
      _ignorePositionUntil =
          DateTime.now().add(const Duration(milliseconds: 400));
      _setLivePosition(safeMs);
    }
    _changed();
    if (persist) await _saveCustomTracks();

    if (_loadedId != id) return;

    final Future<void> work = _queue.then((_) async {
      final AudioPlayer? player = _player;
      if (player == null || _disposed || _loadedId != id) return;
      _isSeeking = true;
      _ignorePositionUntil =
          DateTime.now().add(const Duration(milliseconds: 400));
      try {
        await player
            .seek(Duration(milliseconds: safeMs))
            .timeout(const Duration(seconds: 4));
        if (!_disposed &&
            _enabled &&
            !_stopped &&
            _autoPlayAllowed &&
            _foreground &&
            _selectedId == id &&
            _loadedId == id &&
            player.state != PlayerState.playing) {
          await player.resume().timeout(const Duration(seconds: 4));
        }
      } catch (e) {
        debugPrint('Seeking music failed, restarting from 0:00: $e');
        if (_disposed || _loadedId != id) return;
        try {
          final int idx =
          _customTracks.indexWhere((BgMusicTrack t) => t.id == id);
          if (idx >= 0) {
            _customTracks[idx] = _customTracks[idx].copyWith(startMs: 0);
            await _saveCustomTracks();
            _changed();
          }
          _setLivePosition(0);
          _loadedId = null;
          await _apply();
        } catch (recoveryError) {
          debugPrint('Music recovery failed: $recoveryError');
        }
      } finally {
        _isSeeking = false;
      }
    });
    _queue = work.then<void>((_) {});
    await work;
  }

  /// Adds a named time flag under an imported track.
  Future<void> addFlag(String trackId, String name, int positionMs) async {
    final int index = _customTracks.indexWhere((BgMusicTrack t) => t.id == trackId);
    if (index < 0) return;
    final String clean = name.trim();
    if (clean.isEmpty) return;
    final BgMusicTrack track = _customTracks[index];
    final List<BgMusicFlag> updated = List<BgMusicFlag>.of(track.flags)
      ..add(
        BgMusicFlag(
          id: 'flag.${DateTime.now().microsecondsSinceEpoch}',
          name: clean,
          positionMs: positionMs < 0 ? 0 : positionMs,
        ),
      )
      ..sort((BgMusicFlag a, BgMusicFlag b) => a.positionMs.compareTo(b.positionMs));
    _customTracks[index] = track.copyWith(flags: List<BgMusicFlag>.unmodifiable(updated));
    await _saveCustomTracks();
    _changed();
  }

  /// Removes a saved flag from an imported track.
  Future<void> deleteFlag(String trackId, String flagId) async {
    final int index = _customTracks.indexWhere((BgMusicTrack t) => t.id == trackId);
    if (index < 0) return;
    final BgMusicTrack track = _customTracks[index];
    final List<BgMusicFlag> updated =
    track.flags.where((BgMusicFlag f) => f.id != flagId).toList();
    _customTracks[index] = track.copyWith(flags: List<BgMusicFlag>.unmodifiable(updated));
    await _saveCustomTracks();
    _changed();
  }

  /// Selects the track (if needed) and jumps straight to a saved flag's time.
  Future<void> jumpToFlag(String trackId, BgMusicFlag flag) async {
    if (_selectedId != trackId) {
      final int index =
      _customTracks.indexWhere((BgMusicTrack t) => t.id == trackId);
      if (index < 0) return;
      final BgMusicTrack track = _customTracks[index];
      if (!await _isAvailable(track) || _disposed) return;
      final int freshIndex =
      _customTracks.indexWhere((BgMusicTrack t) => t.id == trackId);
      if (freshIndex < 0) return;
      final int safeMs =
      _safeSeekMs(flag.positionMs, _customTracks[freshIndex].durationMs);
      _customTracks[freshIndex] =
          _customTracks[freshIndex].copyWith(startMs: safeMs);
      await _saveCustomTracks();
      _changed();
      await selectTrack(trackId);
      return;
    }
    await setTrackStart(trackId, flag.positionMs);
  }

  /// Deleting the selected track stops it and leaves nothing selected.
  Future<void> deleteCustomTrack(String id) async {
    await initialize();
    final int index = _customTracks.indexWhere((BgMusicTrack t) => t.id == id);
    if (index < 0) return;
    final BgMusicTrack track = _customTracks.removeAt(index);
    _probingDurations.remove(id);
    _failedDurationProbes.remove(id);
    if (_selectedId == id) {
      _selectedId = null;
      _setLivePosition(0);
      await _prefs?.remove(_selectedKey);
      await _sync();
    }
    await _saveCustomTracks();
    _changed();
    // Only delete local files from older copied imports; never delete the
    // user's original file referenced by a content:// URI.
    if (!track.assetPath.startsWith('content://')) {
      try {
        await File(track.assetPath).delete();
      } catch (e) {
        debugPrint('Deleting music file failed: $e');
      }
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(_positionSub?.cancel());
    unawaited(_durationSub?.cancel());
    unawaited(_completeSub?.cancel());
    _positionMs.dispose();
    unawaited(
      _queue.then((_) async {
        try {
          await _player?.dispose();
        } catch (e) {
          debugPrint('Disposing music player failed: $e');
        }
      }),
    );
    super.dispose();
  }
}
