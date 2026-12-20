import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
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
        if (await File(savedPath).exists()) {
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

  /// Lets the user import WAV, MP3 or M4A audio. The selected file is copied
  /// into app-private storage so it remains available after a restart and is
  /// not tied to a temporary picker/cache URI.
  /// Lets the user import WAV, MP3 or M4A audio. The selected file is copied
  /// into app-private storage so it remains available after a restart and is
  /// not tied to a temporary picker/cache URI.
  Future<String?> importCustomSound() async {
    await initialize();
    if (_disposed) return null;

    final PlatformFile? picked = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const <String>['wav', 'mp3', 'm4a'],
    );
    if (picked == null) return null;

    final String name = picked.name;
    final int extensionSeparator = name.lastIndexOf('.');
    if (extensionSeparator <= 0 || extensionSeparator == name.length - 1) {
      throw const FormatException('Choose a WAV, MP3 or M4A audio file.');
    }
    final String extension = name.substring(extensionSeparator + 1).toLowerCase();
    if (!const <String>{'wav', 'mp3', 'm4a'}.contains(extension)) {
      throw const FormatException('Choose a WAV, MP3 or M4A audio file.');
    }

    final int size = picked.lengthSync() ?? await picked.length() ?? 0;
    if (size <= 0 || size > _maxCustomSoundBytes) {
      throw const FormatException(
        'The page sound must be between 1 byte and 8 MB.',
      );
    }

    final Uint8List bytes;
    if (picked.path != null) {
      bytes = await File(picked.path!).readAsBytes();
    } else {
      bytes = await picked.readAsBytes();
    }

    final Directory supportDirectory = await getApplicationSupportDirectory();
    final Directory soundDirectory = Directory(
      '${supportDirectory.path}${Platform.pathSeparator}page_sounds',
    );
    await soundDirectory.create(recursive: true);

    final String storedName =
        'page_turn_${DateTime.now().microsecondsSinceEpoch}.$extension';
    final File storedFile = File(
      '${soundDirectory.path}${Platform.pathSeparator}$storedName',
    );
    await storedFile.writeAsBytes(bytes, flush: true);

    try {
      // Build and preload the replacement before swapping out the current player.
      await _replacePlayer(DeviceFileSource(storedFile.path));
      if (_player == null) {
        throw StateError('The custom page sound could not be initialized.');
      }
      final String? previousPath = _customPath;
      _customPath = storedFile.path;
      try {
        await _preferences?.setString(_customPathKey, storedFile.path);
      } catch (error) {
        // The imported sound remains active for this session even when the
        // platform preference store is temporarily unavailable.
        debugPrint('Could not persist custom page-sound path: $error');
      }
      if (previousPath != null && previousPath != storedFile.path) {
        unawaited(_deleteFileQuietly(previousPath));
      }
      return storedName;
    } catch (_) {
      await _deleteFileQuietly(storedFile.path);
      rethrow;
    }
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