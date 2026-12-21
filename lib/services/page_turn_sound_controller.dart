import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Preloads a short page-turn sound and reuses a small pool of players.
///
/// The sound is deliberately independent of reader navigation. The curl widget
/// calls [play] only after its PageController leaves a settled page index, so
/// panel stepping/zooming never reaches this controller.
class PageTurnSoundController {
  static const String _defaultAsset = 'audio/page_turn.mp3';
  static const String _enabledKey = 'reader.pageSound.enabled';
  static const String _volumeKey = 'reader.pageSound.volume';
  static const String _customPathKey = 'reader.pageSound.customPath';
  static const int _maxCustomSoundBytes = 8 * 1024 * 1024;
  static const MethodChannel _safChannel = MethodChannel('panelshift/saf_picker');

  bool _enabled = true;
  double _volume = 0.46;
  String? _customPath;
  SharedPreferences? _preferences;
  AudioPlayer? _player;
  Source? _source;
  Future<void>? _initialization;
  bool _disposed = false;
  bool _ready = false;

  /// Runtime-only silence, never saved. The reader sets it while the swipe
  /// transition is active (swipe turns are silent) without touching the user's
  /// saved on/off choice.
  bool muted = false;

  bool get enabled => _enabled;
  double get volume => _volume;
  String? get customSoundName {
    final String? path = _customPath;
    return path == null ? null : path.split(Platform.pathSeparator).last;
  }

  Future<void> initialize() => _initialization ??= _initialize();

  Future<void> _initialize() async {
    try {
      _preferences = await SharedPreferences.getInstance();
      _enabled = _preferences?.getBool(_enabledKey) ?? true;
      _volume = (_preferences?.getDouble(_volumeKey) ?? 0.46)
          .clamp(0.0, 1.0)
          .toDouble();
      _customPath = _preferences?.getString(_customPathKey);
    } catch (error, stackTrace) {
      // Audio must never prevent the comic reader from opening.
      _preferences = null;
      debugPrint('Could not load page-sound preferences: $error\n$stackTrace');
    }

    final String? savedPath = _customPath;
    if (savedPath != null) {
      try {
        final bool exists;
        if (savedPath.startsWith('content://')) {
          exists = await _safChannel.invokeMethod<bool>(
            'existsUri',
            <String, Object>{'uri': savedPath},
          ) ??
              false;
        } else {
          exists = await File(savedPath).exists();
        }
        if (exists) {
          await _replacePlayer(DeviceFileSource(savedPath));
          if (_player != null) {
            _ready = true;
            return;
          }
        }
      } catch (error, stackTrace) {
        debugPrint('Could not restore custom page sound: $error\n$stackTrace');
      }
      _customPath = null;
      try {
        await _preferences?.remove(_customPathKey);
      } catch (_) {
        // Preferences are optional; use the bundled sound for this session.
      }
    }

    try {
      await _replacePlayer(AssetSource(_defaultAsset));
    } catch (error, stackTrace) {
      // Keep the reader functional even if the platform audio backend fails.
      debugPrint('Could not preload bundled page sound: $error\n$stackTrace');
    } finally {
      // Do not play with defaults before saved settings/custom source have
      // finished loading. A very early turn is simply silent, never delayed.
      _ready = true;
    }
  }

  Future<void> _replacePlayer(Source source) async {
    final AudioPlayer candidate = AudioPlayer();
    await candidate.setPlayerMode(PlayerMode.mediaPlayer);
    await candidate.setReleaseMode(ReleaseMode.stop);
    await candidate.setSource(source);
    if (_disposed) {
      await candidate.dispose();
      return;
    }

    final AudioPlayer? previous = _player;
    _player = candidate;
    _source = source;
    if (previous != null) {
      try {
        await previous.dispose();
      } catch (error) {
        debugPrint('Could not dispose previous page-sound player: $error');
      }
    }
  }

  /// Fire-and-forget by design: never make a pointer or page animation await
  /// audio I/O. Stops any playing sound and restarts from the beginning on
  /// every new curl.
  void play() {
    final AudioPlayer? player = _player;
    final Source? source = _source;
    if (_disposed ||
        !_ready ||
        !_enabled ||
        muted ||
        player == null ||
        source == null) {
      return;
    }
    unawaited(_restartPlayer(player, source, _volume));
  }

  Future<void> _restartPlayer(
      AudioPlayer player,
      Source source,
      double volume,
      ) async {
    try {
      await player.stop();
      await player.play(source, volume: volume);
    } catch (error, stackTrace) {
      debugPrint('Page-turn sound playback failed: $error\n$stackTrace');
    }
  }

  Future<void> setEnabled(bool value) async {
    await initialize();
    if (_disposed) return;
    _enabled = value;
    try {
      await _preferences?.setBool(_enabledKey, value);
    } catch (error) {
      debugPrint('Could not persist page-sound enabled state: $error');
    }
  }

  Future<void> setVolume(double value) async {
    await initialize();
    if (_disposed) return;
    _volume = value.clamp(0.0, 1.0).toDouble();
    try {
      await _preferences?.setDouble(_volumeKey, _volume);
    } catch (error) {
      debugPrint('Could not persist page-sound volume: $error');
    }
  }

  /// Lets the user select WAV, MP3 or M4A audio and references it in-place
  /// via a persisted SAF content:// URI instead of copying it internally.
  Future<String?> importCustomSound() async {
    await initialize();
    if (_disposed) return null;

    final Map<dynamic, dynamic>? picked =
    await _safChannel.invokeMapMethod<dynamic, dynamic>('pickAudio');
    if (picked == null) return null;

    final String? uri = picked['uri'] as String?;
    final String name = (picked['fileName'] as String?) ?? '';
    final int size = (picked['size'] as num?)?.toInt() ?? 0;

    if (uri == null || uri.isEmpty) {
      throw const FormatException('That audio file could not be read.');
    }

    final int extensionSeparator = name.lastIndexOf('.');
    if (extensionSeparator <= 0 || extensionSeparator == name.length - 1) {
      throw const FormatException('Choose a WAV, MP3 or M4A audio file.');
    }
    final String extension = name.substring(extensionSeparator + 1).toLowerCase();
    if (!const <String>{'wav', 'mp3', 'm4a'}.contains(extension)) {
      throw const FormatException('Choose a WAV, MP3 or M4A audio file.');
    }

    if (size <= 0 || size > _maxCustomSoundBytes) {
      throw const FormatException(
        'The page sound must be between 1 byte and 8 MB.',
      );
    }

    // Build and preload the replacement before swapping out the current player.
    await _replacePlayer(DeviceFileSource(uri));
    if (_player == null) {
      throw StateError('The custom page sound could not be initialized.');
    }
    final String? previousPath = _customPath;
    _customPath = uri;
    try {
      await _preferences?.setString(_customPathKey, uri);
    } catch (error) {
      // The selected sound remains active for this session even when the
      // platform preference store is temporarily unavailable.
      debugPrint('Could not persist custom page-sound path: $error');
    }
    if (previousPath != null && previousPath != uri) {
      unawaited(_deleteFileQuietly(previousPath));
    }
    return name;
  }

  /// Switches back to the tiny bundled default and removes the copied override.
  Future<void> useBundledSound() async {
    await initialize();
    if (_disposed) return;
    await _replacePlayer(AssetSource(_defaultAsset));
    final String? previousPath = _customPath;
    _customPath = null;
    try {
      await _preferences?.remove(_customPathKey);
    } catch (error) {
      debugPrint('Could not clear custom page-sound preference: $error');
    }
    if (previousPath != null) unawaited(_deleteFileQuietly(previousPath));
  }

  Future<void> _deleteFileQuietly(String path) async {
    if (path.startsWith('content://')) return;
    try {
      final File file = File(path);
      if (await file.exists()) await file.delete();
    } catch (error) {
      debugPrint('Could not remove old page sound: $error');
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final AudioPlayer? player = _player;
    _player = null;
    _source = null;
    if (player != null) await player.dispose();
  }
}