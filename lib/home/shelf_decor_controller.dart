import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/comic_cover_service.dart';
import 'library_models.dart'; // ShelfDims
import 'shelf_decor_models.dart';

/// Shelf decor placements. Deliberately independent of ComicLibraryService, so
/// decor never appears in Search, Reading Stats or "Delete all read".
class ShelfDecorController extends ChangeNotifier {
  static const String storageKey = 'panelshift.shelfDecor.v1';
  static const String orderStorageKey = 'panelshift.sectionOrder.v1';
  static const String _ungroupedKey = '__ungrouped__';
  static const String folderName = 'panelshift_decor';

  static String comicKey(String id) => 'comic:$id';
  static String decorKey(String id) => 'decor:$id';

  List<ShelfDecorPlacement> _placements = <ShelfDecorPlacement>[];
  Map<String, List<String>> _sectionOrders = <String, List<String>>{};
  static const int _maxByteCacheBytes = 12 * 1024 * 1024;
  static const int _maxByteCacheEntries = 20;

  final Map<String, DecorArt> _art = <String, DecorArt>{};
  final Set<String> _measuringPaths = <String>{};
  final Map<String, Uint8List> _uriBytesCache = <String, Uint8List>{};
  int _uriBytesTotal = 0;
  final Map<String, Future<Uint8List?>> _inFlightUriLoads =
  <String, Future<Uint8List?>>{};
  final Set<String> _missingUris = <String>{};
  Directory? _dir;
  int _sequence = 0;

  /// Returns cached scaled bytes for [uri] (touching LRU order), or null.
  Uint8List? cachedUriBytes(String uri) => _getUriBytes(uri);

  /// True after a read attempt confirmed [uri] was moved, deleted, or revoked.
  bool isUriMissing(String uri) => _missingUris.contains(uri);

  /// Starts loading scaled bytes for [uri] if not already cached or pending.
  void requestUriBytes(
      String uri, {
        int maxSize = 1024,
        bool preserveAlpha = true,
        int quality = 90,
      }) {
    unawaited(
      _fetchUriBytes(
        uri,
        maxSize: maxSize,
        preserveAlpha: preserveAlpha,
        quality: quality,
      ),
    );
  }

  /// Releases [uri]'s persisted permission if no placement still uses it.
  Future<void> releaseUriIfUnused(String uri) => _releaseOrDelete(uri);

  Uint8List? _getUriBytes(String uri) {
    final Uint8List? bytes = _uriBytesCache.remove(uri);
    if (bytes != null) _uriBytesCache[uri] = bytes;
    return bytes;
  }

  void _putUriBytes(String uri, Uint8List bytes) {
    final Uint8List? previous = _uriBytesCache.remove(uri);
    if (previous != null) _uriBytesTotal -= previous.length;
    if (bytes.length > _maxByteCacheBytes) return;
    while (_uriBytesCache.isNotEmpty &&
        (_uriBytesCache.length >= _maxByteCacheEntries ||
            _uriBytesTotal + bytes.length > _maxByteCacheBytes)) {
      final String oldestKey = _uriBytesCache.keys.first;
      final Uint8List? oldest = _uriBytesCache.remove(oldestKey);
      if (oldest != null) _uriBytesTotal -= oldest.length;
    }
    _uriBytesCache[uri] = bytes;
    _uriBytesTotal += bytes.length;
  }

  void _evictUriCache(String uri) {
    final Uint8List? removed = _uriBytesCache.remove(uri);
    if (removed != null) _uriBytesTotal -= removed.length;
    _missingUris.remove(uri);
    _measuringPaths.remove(uri);
    _art.remove(uri);
  }

  bool _isPathReferenced(String path) => _placements.any(
        (ShelfDecorPlacement p) =>
    p.customImagePath == path || p.photoPath == path,
  );

  Future<void> _releaseOrDelete(String? path) async {
    if (path == null || path.isEmpty) return;
    if (_isPathReferenced(path)) return;
    if (isContentUri(path)) {
      _evictUriCache(path);
      await ComicCoverService.releaseUriPermission(path);
      return;
    }
    await _delete(path);
  }

  Future<Uint8List?> _fetchUriBytes(
      String uri, {
        int maxSize = 1024,
        bool preserveAlpha = true,
        int quality = 90,
        bool requireReference = true,
      }) {
    final Uint8List? cached = _getUriBytes(uri);
    if (cached != null) return Future<Uint8List?>.value(cached);
    if (_missingUris.contains(uri)) return Future<Uint8List?>.value(null);
    final Future<Uint8List?>? existing = _inFlightUriLoads[uri];
    if (existing != null) return existing;

    late final Future<Uint8List?> future;
    future = () async {
      try {
        final Uint8List? bytes = await ComicCoverService.readImageScaled(
          uri,
          maxSize: maxSize,
          preserveAlpha: preserveAlpha,
          quality: quality,
        );
        if (requireReference && !_isPathReferenced(uri)) return null;
        if (bytes == null || bytes.isEmpty) {
          _missingUris.add(uri);
          notifyListeners();
          return null;
        }
        _missingUris.remove(uri);
        _putUriBytes(uri, bytes);
        notifyListeners();
        return bytes;
      } catch (e) {
        debugPrint('PanelShift: could not read URI $uri: $e');
        if (!requireReference || _isPathReferenced(uri)) {
          _missingUris.add(uri);
          notifyListeners();
        }
        return null;
      } finally {
        if (identical(_inFlightUriLoads[uri], future)) {
          _inFlightUriLoads.remove(uri);
        }
      }
    }();
    _inFlightUriLoads[uri] = future;
    return future;
  }

  Duration? _maxReadingTime;
  DateTime? _timerStarted;

  List<String> orderForSection(String? groupId) =>
      List<String>.unmodifiable(
        _sectionOrders[groupId ?? _ungroupedKey] ?? const <String>[],
      );

  void setSectionOrder(String? groupId, List<String> keys) {
    _sectionOrders[groupId ?? _ungroupedKey] = List<String>.of(keys);
    notifyListeners();
    unawaited(_saveOrders());
  }

  /// Opaque bounds of [p]'s PNG, measured once per file.
  DecorArt artFor(ShelfDecorPlacement p) {
    final String? custom = p.customImagePath;
    final String? key = custom ?? builtInDecorById(p.decorId)?.assetPath;
    final DecorArt fallback = kBuiltInDecorArt[p.decorId] ??
        DecorArt(p.aspect, const ui.Rect.fromLTRB(0, 0, 1, 1));
    if (key == null) return fallback;
    final DecorArt? cached = _art[key];
    if (cached != null) return cached;
    if (custom != null &&
        isContentUri(custom) &&
        _missingUris.contains(custom)) {
      return fallback;
    }
    if (_measuringPaths.add(key)) {
      unawaited(_measureArt(key, fallback, isAsset: custom == null));
    }
    return fallback;
  }

  /// On-screen height of the visible artwork, as a fraction of a spine.
  double sizeFor(ShelfDecorPlacement p) =>
      (p.storedSize * artFor(p).visibleScale(p.aspect))
          .clamp(kMinDecorSize, kMaxDecorSize)
          .toDouble();

  /// On-screen width of the visible artwork in dp.
  double widthFor(ShelfDecorPlacement p) =>
      ShelfDims.stackSpineMaxWidth * sizeFor(p) * artFor(p).aspect;

  Future<void> _measureArt(
      String path,
      DecorArt fallback, {
        required bool isAsset,
      }) async {
    try {
      final Uint8List bytes;
      if (isAsset) {
        final ByteData data = await rootBundle.load(path);
        bytes = data.buffer.asUint8List(
          data.offsetInBytes,
          data.lengthInBytes,
        );
      } else if (isContentUri(path)) {
        final Uint8List? loaded = _getUriBytes(path) ??
            await _fetchUriBytes(
              path,
              maxSize: 1024,
              preserveAlpha: true,
            );
        if (loaded == null || loaded.isEmpty) return;
        bytes = loaded;
      } else {
        final File file = File(path);
        if (!await file.exists()) return;
        bytes = await file.readAsBytes();
      }
      final DecorArt? art = await _measureBytes(bytes, isAsset: isAsset);
      if (art == null) return;
      if (!isAsset && isContentUri(path) && !_isPathReferenced(path)) return;
      _art[path] = art;
      if (!art.closeTo(fallback)) notifyListeners();
    } catch (e) {
      debugPrint('PanelShift: could not measure bounds of $path: $e');
    }
  }

  static Future<DecorArt?> _measureBytes(
      Uint8List bytes, {
        required bool isAsset,
      }) async {
    // Scan a copy at most 1024 px wide: the bundled PNGs are up to 6029 px,
    // nearly 100 MB of RGBA at full size.
    final ui.ImmutableBuffer buffer =
    await ui.ImmutableBuffer.fromUint8List(bytes);
    final ui.ImageDescriptor descriptor =
    await ui.ImageDescriptor.encoded(buffer);
    ui.Codec? codec;
    final ui.Image image;
    final double canvasAspect;
    try {
      if (descriptor.width <= 0 || descriptor.height <= 0) return null;
      canvasAspect = descriptor.width / descriptor.height;
      codec = await descriptor.instantiateCodec(
        targetWidth: descriptor.width > 1024 ? 1024 : descriptor.width,
      );
      image = (await codec.getNextFrame()).image;
    } finally {
      codec?.dispose();
      descriptor.dispose();
      buffer.dispose();
    }
    try {
      final ByteData? rgba = await image.toByteData();
      if (rgba == null) return null;
      final (int l, int t, int r, int b) = await compute(
        _opaqueBounds,
        (
        rgba.buffer.asUint8List(rgba.offsetInBytes, rgba.lengthInBytes),
        image.width,
        image.height,
        // Built-ins ignore faint fringes; imports keep soft edges.
        isAsset ? 48 : 12,
        ),
      );
      if (r <= l || b <= t) return null;
      return DecorArt(
        canvasAspect,
        ui.Rect.fromLTRB(
          l / image.width,
          t / image.height,
          r / image.width,
          b / image.height,
        ),
      );
    } finally {
      image.dispose();
    }
  }

  List<ShelfDecorPlacement> get placements =>
      List<ShelfDecorPlacement>.unmodifiable(_placements);

  List<ShelfDecorPlacement> placementsForSection(String? groupId) =>
      <ShelfDecorPlacement>[
        for (final ShelfDecorPlacement p in _placements)
          if (p.sectionGroupId == groupId) p,
      ];

  String newId() => '${DateTime.now().microsecondsSinceEpoch}_${_sequence++}';

  Future<void> load() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final String? rawOrders = prefs.getString(orderStorageKey);
      bool loadedOrders = false;
      if (rawOrders != null) {
        final Object? decodedOrders = jsonDecode(rawOrders);
        if (decodedOrders is Map) {
          _sectionOrders = <String, List<String>>{
            for (final MapEntry<Object?, Object?> e in decodedOrders.entries)
              if (e.key is String && e.value is List)
                e.key as String: <String>[
                  for (final Object? item in e.value as List)
                    if (item is String && item.isNotEmpty) item,
                ],
          };
          loadedOrders = true;
        }
      }

      final String? raw = prefs.getString(storageKey);
      if (raw == null) {
        if (loadedOrders) notifyListeners();
        return;
      }
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) {
        if (loadedOrders) notifyListeners();
        return;
      }
      final Directory dir = await _directory();
      // Keep content:// URIs intact; only local file names are resolved against
      // the app directory (which can move across OS updates).
      String? resolve(String? name) {
        if (name == null) return null;
        return isContentUri(name) ? name : '${dir.path}/${_baseName(name)}';
      }
      _placements = <ShelfDecorPlacement>[
        for (final Object? entry in decoded)
          if (ShelfDecorPlacement.tryFromJson(entry)
          case final ShelfDecorPlacement p)
            p.copyWith(
              customImagePath: resolve(p.customImagePath),
              photoPath: resolve(p.photoPath),
            ),
      ];
      notifyListeners();
      unawaited(_trimLegacy());
    } catch (e) {
      debugPrint('PanelShift: could not load shelf decor: $e');
    }
  }

  void addPlacement(ShelfDecorPlacement placement) {
    if (_placements.any((ShelfDecorPlacement p) => p.id == placement.id)) return;
    _placements.add(placement);
    _commit();
  }

  void removePlacement(String id) {
    final int i = _placements.indexWhere((ShelfDecorPlacement p) => p.id == id);
    if (i < 0) return;
    final ShelfDecorPlacement removed = _placements.removeAt(i);
    final String key = decorKey(id);
    bool ordersChanged = false;
    for (final List<String> list in _sectionOrders.values) {
      if (list.remove(key)) ordersChanged = true;
    }
    _commit();
    if (ordersChanged) unawaited(_saveOrders());
    unawaited(_releaseOrDelete(removed.customImagePath));
    unawaited(_releaseOrDelete(removed.photoPath));
  }

  /// Live resize. [size] is the on-screen size (see [sizeFor]). Pass [save]
  /// when the handle is released.
  void resize(String id, double size, {bool save = false}) {
    final int i = _placements.indexWhere((ShelfDecorPlacement p) => p.id == id);
    if (i < 0) return;
    final ShelfDecorPlacement p = _placements[i];
    restoreStoredSize(
      id,
      size / artFor(p).visibleScale(p.aspect),
      save: save,
    );
  }

  /// Sets the saved size directly (used by resize and its Cancel button).
  void restoreStoredSize(String id, double stored, {bool save = true}) {
    final int i = _placements.indexWhere((ShelfDecorPlacement p) => p.id == id);
    if (i < 0) return;
    if (_placements[i].heightFraction != stored) {
      _placements[i] = _placements[i].copyWith(heightFraction: stored);
      notifyListeners();
    }
    if (save) unawaited(_save());
  }

  Map<String, List<String>> snapshotOrders() => <String, List<String>>{
    for (final MapEntry<String, List<String>> e in _sectionOrders.entries)
      e.key: List<String>.of(e.value),
  };

  void restoreOrders(Map<String, List<String>> snapshot) {
    _sectionOrders = <String, List<String>>{
      for (final MapEntry<String, List<String>> e in snapshot.entries)
        e.key: List<String>.of(e.value),
    };
    notifyListeners();
    unawaited(_saveOrders());
  }

  /// One-time trim of custom PNGs saved without an aspect ratio.
  Future<void> _trimLegacy() async {
    for (final ShelfDecorPlacement p in placements) {
      final String? path = p.customImagePath;
      if (path == null || isContentUri(path) || p.aspectRatio != null) {
        continue;
      }
      try {
        final (Uint8List bytes, double aspect) =
            await _trim(await File(path).readAsBytes());
        final Directory dir = await _directory();
        // New name, so no stale FileImage cache entry is reused.
        final String target = '${dir.path}/decor_${newId()}.png';
        await File(target).writeAsBytes(bytes, flush: true);
        final int i =
            _placements.indexWhere((ShelfDecorPlacement q) => q.id == p.id);
        if (i < 0) {
          await _delete(target);
          continue;
        }
        _placements[i] = _placements[i]
            .copyWith(customImagePath: target, aspectRatio: aspect);
        notifyListeners();
        await _save();
        await _delete(path);
      } catch (e) {
        debugPrint('PanelShift: could not trim decor: $e');
      }
    }
  }

  /// Crops fully transparent edges. Returns PNG bytes and width / height.
  static Future<(Uint8List, double)> _trim(Uint8List png) async {
    final ui.Codec codec = await ui.instantiateImageCodec(png);
    final ui.Image image = (await codec.getNextFrame()).image;
    codec.dispose();
    try {
      final ByteData data = (await image.toByteData())!;
      final (int l, int t, int r, int b) = await compute(
          _opaqueBounds,
          (data.buffer.asUint8List(), image.width, image.height, 12));
      if (r <= l) throw const FormatException('That PNG is fully transparent.');
      final int w = r - l, h = b - t;
      if (w == image.width && h == image.height) return (png, w / h);
      final ui.PictureRecorder recorder = ui.PictureRecorder();
      ui.Canvas(recorder)
          .drawImage(image, ui.Offset(-l.toDouble(), -t.toDouble()), ui.Paint());
      final ui.Picture picture = recorder.endRecording();
      final ui.Image cropped = await picture.toImage(w, h);
      picture.dispose();
      final ByteData out =
          (await cropped.toByteData(format: ui.ImageByteFormat.png))!;
      cropped.dispose();
      return (out.buffer.asUint8List(), w / h);
    } finally {
      image.dispose();
    }
  }

  /// Stores an in-place `content://` URI directly, or copies a legacy local
  /// file at [path] into the decor folder. Returns true if updated.
  Future<bool> updatePictureFramePhoto(String id, String path) async {
    try {
      if (isContentUri(path)) {
        _missingUris.remove(path);
        final Uint8List? bytes = await _fetchUriBytes(
          path,
          maxSize: 1024,
          preserveAlpha: false,
          quality: 88,
          requireReference: false,
        );
        if (bytes == null || bytes.isEmpty) {
          await _releaseOrDelete(path);
          return false;
        }
        // Looked up after the await: the item may have been removed meanwhile.
        final int i =
        _placements.indexWhere((ShelfDecorPlacement p) => p.id == id);
        if (i < 0) {
          await _releaseOrDelete(path);
          return false;
        }
        final String? old = _placements[i].photoPath;
        _placements[i] = _placements[i].copyWith(photoPath: path);
        _commit();
        if (old != null && old != path) await _releaseOrDelete(old);
        return true;
      }

      final Directory dir = await _directory();
      final String target = '${dir.path}/photo_${newId()}.img';
      await File(path).copy(target);
      // Looked up after the awaits: the item may have been removed meanwhile.
      final int i =
      _placements.indexWhere((ShelfDecorPlacement p) => p.id == id);
      if (i < 0) {
        await _delete(target);
        return false;
      }
      final String? old = _placements[i].photoPath;
      _placements[i] = _placements[i].copyWith(photoPath: target);
      _commit();
      if (old != null && old != target) await _releaseOrDelete(old);
      return true;
    } catch (e) {
      debugPrint('PanelShift: could not set frame photo: $e');
      return false;
    }
  }

  /// Stores an in-place PNG `content://` URI and places it in [sectionGroupId]
  /// (null = ungrouped) without copying into app storage.
  /// Throws [FormatException] if the URI cannot be read as a non-empty PNG.
  Future<ShelfDecorPlacement> importCustomDecor({
    required String name,
    required String uri,
    required double heightFraction,
    String? sectionGroupId,
  }) async {
    _missingUris.remove(uri);
    final Uint8List? bytes;
    try {
      bytes = await ComicCoverService.readImageScaled(
        uri,
        maxSize: 1024,
        preserveAlpha: true,
      );
    } catch (_) {
      throw const FormatException('That PNG could not be read.');
    }
    if (bytes == null || bytes.isEmpty) {
      throw const FormatException('That PNG could not be read.');
    }
    const List<int> signature = <int>[137, 80, 78, 71, 13, 10, 26, 10];
    if (bytes.length < 8 || !listEquals(bytes.sublist(0, 8), signature)) {
      throw const FormatException('Please choose a PNG image.');
    }
    final DecorArt? art;
    try {
      art = await _measureBytes(bytes, isAsset: false);
    } catch (_) {
      throw const FormatException('That PNG could not be read.');
    }
    if (art == null) {
      throw const FormatException('That PNG is fully transparent.');
    }

    // Store in box units so the visible artwork starts at [heightFraction]
    // even when the original PNG has transparent padding around it.
    final double visibleScale = art.visibleScale(art.aspect);
    final double storedHeight =
    visibleScale > 0 ? heightFraction / visibleScale : heightFraction;

    final String id = newId();
    _art[uri] = art;
    _measuringPaths.add(uri);
    _putUriBytes(uri, bytes);
    final ShelfDecorPlacement placement = ShelfDecorPlacement(
      id: id,
      decorId: kCustomDecorId,
      sectionGroupId: sectionGroupId,
      customImagePath: uri,
      heightFraction: storedHeight,
      aspectRatio: art.aspect,
      name: name.trim().isEmpty ? 'Custom decor' : name.trim(),
    );
    addPlacement(placement);
    return placement;
  }

  /// The item's PNG for sharing, or null if unavailable. Picture frames export
  /// the frame only, not the photo composite.
  Future<({String path, Uint8List bytes})?> exportDecorPng(
      ShelfDecorPlacement placement,
      ) async {
    try {
      final String? custom = placement.customImagePath;
      if (custom != null) {
        if (isContentUri(custom)) {
          final Uint8List? bytes = _getUriBytes(custom) ??
              await ComicCoverService.readImageScaled(
                custom,
                maxSize: 1024,
                preserveAlpha: true,
              );
          if (bytes == null || bytes.isEmpty) return null;
          final Directory temp = await getTemporaryDirectory();
          final File file = File('${temp.path}/${placement.id}.png');
          await file.writeAsBytes(bytes, flush: true);
          return (path: file.path, bytes: bytes);
        }
        return (path: custom, bytes: await File(custom).readAsBytes());
      }
      final String? asset = builtInDecorById(placement.decorId)?.assetPath;
      if (asset == null) return null;
      final ByteData data = await rootBundle.load(asset);
      final Uint8List bytes =
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      final Directory temp = await getTemporaryDirectory();
      final File file = File('${temp.path}/${placement.decorId}.png');
      await file.writeAsBytes(bytes, flush: true);
      return (path: file.path, bytes: bytes);
    } catch (e) {
      debugPrint('PanelShift: could not export decor: $e');
      return null;
    }
  }

  // Reading timer: a wall-clock countdown for this app session only.
  Duration? get maxReadingTime => _maxReadingTime;

  Duration? get remainingReadingTime {
    final Duration? max = _maxReadingTime;
    final DateTime? start = _timerStarted;
    if (max == null || start == null) return null;
    final Duration left = max - DateTime.now().difference(start);
    return left.isNegative ? Duration.zero : left;
  }

  void setMaxReadingTime(Duration? value) {
    _maxReadingTime = value;
    _timerStarted = value == null ? null : DateTime.now();
    notifyListeners();
  }

  Future<Directory> _directory() async {
    final Directory? cached = _dir;
    if (cached != null) return cached;
    final Directory support = await getApplicationSupportDirectory();
    return _dir = await Directory('${support.path}/$folderName')
        .create(recursive: true);
  }

  static String _baseName(String path) => path.split(RegExp(r'[/\\]')).last;

  Future<void> _delete(String? path) async {
    if (path == null) return;
    try {
      final File file = File(path);
      if (await file.exists()) await file.delete();
    } catch (e) {
      debugPrint('PanelShift: could not delete decor file: $e');
    }
  }

  void _commit() {
    notifyListeners();
    unawaited(_save());
  }

  Future<void> _save() async {
    String? name(String? path) {
      if (path == null) return null;
      return isContentUri(path) ? path : _baseName(path);
    }
    final String json = jsonEncode(<Map<String, Object?>>[
      for (final ShelfDecorPlacement p in _placements)
        <String, Object?>{
          ...p.toJson(),
          'customImagePath': name(p.customImagePath),
          'photoPath': name(p.photoPath),
        },
    ]);
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setString(storageKey, json);
    } catch (e) {
      debugPrint('PanelShift: could not save $storageKey: $e');
    }
  }

  Future<void> _saveOrders() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setString(orderStorageKey, jsonEncode(_sectionOrders));
    } catch (e) {
      debugPrint('PanelShift: could not save $orderStorageKey: $e');
    }
  }
}

(int, int, int, int) _opaqueBounds((Uint8List, int, int, int) input) {
  final (Uint8List rgba, int width, int height, int threshold) = input;
  int l = width, t = height, r = 0, b = 0;
  for (int y = 0; y < height; y++) {
    for (int x = 0; x < width; x++) {
      // Ignore very faint specks/shadow dust so they don't leave invisible gaps.
      if (rgba[(y * width + x) * 4 + 3] <= threshold) continue;
      if (x < l) l = x;
      if (x >= r) r = x + 1;
      if (y < t) t = y;
      b = y + 1;
    }
  }
  return (l, t, r, b);
}
