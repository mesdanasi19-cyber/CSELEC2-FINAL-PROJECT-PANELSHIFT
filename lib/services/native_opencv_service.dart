import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show Offset, Rect;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'isolate_rpc.dart';

class ComicPanel {
  /// Bounding box of [polygon] (normalised 0..1). Navigation, the zoom camera,
  /// reading-order sorting and spread geometry all work on this box.
  final double x;
  final double y;
  final double width;
  final double height;

  /// The panel outline (normalised 0..1 page coordinates), from the instance
  /// segmentation mask. Empty for a panel that only has a rectangle; painters
  /// then fall back to the bounding box.
  final List<Offset> polygon;

  /// The pre-merge rectangles (normalised 0..1) this panel was merged from.
  /// The segmentation pipeline does not merge panels, so this is always empty
  /// for detected panels; the field stays so existing readers keep compiling.
  /// Display metadata only: navigation and zoom use the outer panel alone.
  final List<Rect> mergedSubPanels;

  const ComicPanel({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.polygon = const <Offset>[],
    this.mergedSubPanels = const <Rect>[],
  });

  /// Builds a panel from its outline; [x], [y], [width] and [height] are the
  /// min/max X and Y bounds of [polygon].
  factory ComicPanel.fromPolygon(
    List<Offset> polygon, {
    List<Rect> mergedSubPanels = const <Rect>[],
  }) {
    if (polygon.isEmpty) {
      throw ArgumentError.value(polygon, 'polygon', 'must not be empty');
    }
    double minX = polygon.first.dx;
    double maxX = minX;
    double minY = polygon.first.dy;
    double maxY = minY;
    for (final Offset p in polygon) {
      if (p.dx < minX) minX = p.dx;
      if (p.dx > maxX) maxX = p.dx;
      if (p.dy < minY) minY = p.dy;
      if (p.dy > maxY) maxY = p.dy;
    }
    return ComicPanel(
      x: minX,
      y: minY,
      width: maxX - minX,
      height: maxY - minY,
      polygon: List<Offset>.unmodifiable(polygon),
      mergedSubPanels: mergedSubPanels,
    );
  }

  @override
  String toString() =>
      'ComicPanel(x: $x, y: $y, w: $width, h: $height, '
          'vertices: ${polygon.length}, sub: ${mergedSubPanels.length})';
}

class ComicBubble {
  /// Normalised 0..1 bounding box of the detected speech bubble.
  final Rect bounds;

  /// Reading-order index of the panel that owns this bubble (`-1` if unowned).
  final int ownerPanel;

  const ComicBubble({
    required this.bounds,
    this.ownerPanel = -1,
  });

  @override
  String toString() =>
      'ComicBubble(bounds: $bounds, ownerPanel: $ownerPanel)';
}

/// Size of the native output buffer, in floats. It holds the packed layout
///   [panel_count, vert_count_0, x0, y0, x1, y1, ..., vert_count_1, x0, y0, ...]
/// followed immediately by:
///   [bubble_count, bx0, by0, bw0, bh0, owner0, ...]
const int kPanelOutFloats = 4096;

// Native ABI. `initYoloModel` returns 1 (loaded) / 0 (failed).
typedef InitYoloC = Int32 Function(Pointer<Utf8> modelPath);
typedef InitYoloDart = int Function(Pointer<Utf8> modelPath);

// `process_comic_panels` writes the packed polygon layout described at
// [kPanelOutFloats] and never writes past `maxFloats` floats of `outBuffer`.
// `regularShapes`: 0 = default irregular outlines, 1 = force regular
// (orthogonal / rectangular) outlines.
typedef ProcessComicPanelsC = Int32 Function(
  Pointer<Uint8> pixelData,
  Int32 width,
  Int32 height,
  Pointer<Float> outBuffer,
  Int32 maxPanels,
  Int32 maxFloats,
  Int32 regularShapes,
);

typedef ProcessComicPanelsDart = int Function(
  Pointer<Uint8> pixelData,
  int width,
  int height,
  Pointer<Float> outBuffer,
  int maxPanels,
  int maxFloats,
  int regularShapes,
);

/// Number of floats at the start of [f] that form complete, well-formed panel
/// records plus any trailing bubble records (`[bubble_count, x, y, w, h, owner, ...]`).
int _packedLength(Float32List f) {
  if (f.isEmpty) return 0;
  final double declared = f[0];
  if (!declared.isFinite || declared < 1) return 1;
  final int count = declared.round();
  int pos = 1;
  for (int i = 0; i < count; i++) {
    if (pos >= f.length) return pos;
    final double v = f[pos];
    if (!v.isFinite) return pos;
    final int n = v.round();
    if (n < 3 || pos + 1 + 2 * n > f.length) return pos;
    pos += 1 + 2 * n;
  }

  if (pos >= f.length) return pos;
  final double declaredBubbles = f[pos];
  if (!declaredBubbles.isFinite || declaredBubbles < 0) return pos;
  final int bubbleCount = declaredBubbles.round();
  pos += 1;
  for (int b = 0; b < bubbleCount; b++) {
    if (pos + 5 > f.length) break;
    pos += 5;
  }
  return pos;
}

/// Symbol lookups for one isolate. Dart statics are per-isolate, so the UI
/// isolate and the detection worker each create their own instance; the
/// shared library and the model it holds are process-wide.
class _NativeBindings {
  _NativeBindings() {
    if (!Platform.isAndroid) {
      throw UnsupportedError(
        'Native OpenCV is currently configured for Android only.',
      );
    }
    final DynamicLibrary lib = DynamicLibrary.open('libpanelshift_core.so');
    _init = lib.lookupFunction<InitYoloC, InitYoloDart>('initYoloModel');
    _process = lib.lookupFunction<ProcessComicPanelsC, ProcessComicPanelsDart>(
      'process_comic_panels',
    );
  }

  late final InitYoloDart _init;
  late final ProcessComicPanelsDart _process;

  int init(String modelPath) {
    final Pointer<Utf8> pathPtr = modelPath.toNativeUtf8();
    try {
      return _init(pathPtr);
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Returns the packed polygon buffer (see [kPanelOutFloats]): the panel count,
  /// then one `[vert_count, x0, y0, x1, y1, ...]` record per panel, all
  /// normalised 0..1. Empty when there is nothing to report.
  ///
  /// [regularShapes] false = default irregular outlines, true = regular
  /// (orthogonal / rectangular) outlines.
  Float32List detect(
    Uint8List rgba,
    int width,
    int height,
    int maxPanels, {
    bool regularShapes = false,
  }) {
    if (rgba.isEmpty || width <= 0 || height <= 0 || maxPanels <= 0) {
      return Float32List(0);
    }

    // Require exactly width * height * 4 RGBA bytes.
    final int expectedBytes = width * height * 4;
    if (rgba.length != expectedBytes) {
      throw ArgumentError(
        'Invalid RGBA buffer: expected $expectedBytes bytes, '
        'received ${rgba.length}.',
      );
    }

    Pointer<Uint8>? pixelPtr;
    Pointer<Float>? outPtr;

    try {
      // Allocate inside try so a failure in the second allocation
      // cannot leak the first allocation.
      pixelPtr = malloc<Uint8>(rgba.length);
      outPtr = malloc<Float>(kPanelOutFloats);

      pixelPtr.asTypedList(rgba.length).setAll(0, rgba);

      final Float32List out = outPtr.asTypedList(kPanelOutFloats);
      out.fillRange(0, kPanelOutFloats, 0.0);

      final int count = _process(
        pixelPtr,
        width,
        height,
        outPtr,
        maxPanels,
        kPanelOutFloats,
        regularShapes ? 1 : 0,
      );
      if (count <= 0) return Float32List(0);

      // Copy the result before freeing native memory.
      return Float32List.fromList(
        Float32List.sublistView(out, 0, _packedLength(out)),
      );
    } finally {
      if (pixelPtr != null) {
        malloc.free(pixelPtr);
      }
      if (outPtr != null) {
        malloc.free(outPtr);
      }
    }
  }
}

// -----------------------------------------------------------------------------
// Detection worker isolate
// -----------------------------------------------------------------------------

void _detectionWorkerMain(List<Object?> boot) {
  final _NativeBindings native = _NativeBindings();
  serveRpc(boot[0] as SendPort, (String op, Object? args) {
    switch (op) {
      case 'init':
        // Model load + warm-up inference happen here, never on the UI isolate.
        return native.init(args as String);
      case 'detect':
        final List<Object?> a = args as List<Object?>;
        final Uint8List rgba = (a[0] as TransferableTypedData)
            .materialize()
            .asUint8List();
        // a[4] (optional): regular-shapes flag; absent = irregular (old callers).
        final bool regularShapes = a.length > 4 && a[4] == true;
        return native.detect(
          rgba,
          a[1] as int,
          a[2] as int,
          a[3] as int,
          regularShapes: regularShapes,
        );
    }
    throw ArgumentError.value(op, 'op', 'unknown operation');
  });
}

class NativeOpenCvService {
  NativeOpenCvService._();

  /// The segmentation model. The file name differs from the old box model
  /// (`yolov8_panels.onnx`) on purpose: an install that already cached the old
  /// file must not keep feeding it to the segmentation decoder.
  static const String _modelAsset = 'assets/yolov8n_panels_bubbles_seg.onnx';
  static const String _modelFileName = 'yolov8n_panels_bubbles_seg.onnx';

  static IsolateRpc? _liveWorker;
  static Future<IsolateRpc>? _starting;
  static _NativeBindings? _mainBindings;

  static Future<String> prepareYoloModelAsset() async {
    final Directory appDocDir = await getApplicationDocumentsDirectory();
    final String localPath = '${appDocDir.path}/$_modelFileName';

    final File localFile = File(localPath);

    // Reuse an existing, non-empty model.
    if (await localFile.exists()) {
      final int existingLength = await localFile.length();

      if (existingLength > 0) {
        return localPath;
      }

      // Remove an incomplete or empty model file.
      await localFile.delete();
    }

    final ByteData data = await rootBundle.load(_modelAsset);

    final Uint8List bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );

    if (bytes.isEmpty) {
      throw StateError('YOLO model asset is empty.');
    }

    // Write to a temporary file first, so a failed write cannot leave
    // a partially copied model at the final destination.
    final File temporaryFile = File('$localPath.tmp');

    try {
      await temporaryFile.writeAsBytes(bytes, flush: true);

      if (await temporaryFile.length() != bytes.length) {
        throw StateError('YOLO model copy is incomplete.');
      }

      await temporaryFile.rename(localPath);
    } catch (_) {
      if (await temporaryFile.exists()) {
        await temporaryFile.delete();
      }
      rethrow;
    }

    return localPath;
  }

  /// Spawns the detection isolate and loads the model inside it. Safe to call
  /// repeatedly and fire-and-forget: the UI isolate is never blocked, and the
  /// first detection simply waits for this to finish.
  static Future<void> initializeEngine() async {
    await ensureWorker();
  }

  /// The running detection worker (started on first use, restarted if it died).
  static Future<IsolateRpc> ensureWorker() async {
    final IsolateRpc? live = _liveWorker;
    if (live != null && !live.isClosed) return live;
    return _starting ??= _startWorker().whenComplete(() => _starting = null);
  }

  static Future<IsolateRpc> _startWorker() async {
    final String modelPath = await prepareYoloModelAsset();
    final IsolateRpc rpc = await IsolateRpc.spawn(
      _detectionWorkerMain,
      null,
      debugName: 'panel-detection',
    );
    try {
      final int? loaded = await rpc.call<int>('init', modelPath);
      // 0 = model failed to load (or is not a segmentation model); native code
      // then answers with one full-page panel per page, so reading still works.
      debugPrint(
        'Native YOLO model initialisation finished (loaded=${loaded == 1}).',
      );
    } catch (_) {
      await rpc.dispose();
      rethrow;
    }
    _liveWorker = rpc;
    return rpc;
  }

  static Future<void> shutdown() async {
    final IsolateRpc? live = _liveWorker;
    _liveWorker = null;
    await live?.dispose();
  }

  /// Synchronous detection on the CALLING isolate.
  ///
  /// This blocks for the whole inference. Only meant for tests and tooling;
  /// the reader uses `PanelDetectionService`, which runs it in the worker.
  @Deprecated('Blocks the calling isolate. Use PanelDetectionService.')
  static List<ComicPanel> detectPanels(
    Uint8List rawRgbaBytes,
    int width,
    int height, {
    int maxPanels = 20,
    bool regularShapes = false,
  }) {
    final _NativeBindings native = _mainBindings ??= _NativeBindings();
    return panelsFromFlat(
      native.detect(
        rawRgbaBytes,
        width,
        height,
        maxPanels,
        regularShapes: regularShapes,
      ),
    );
  }

  /// Decodes the worker's result:
  ///   [panel_count, vert_count_0, x0, y0, x1, y1, ..., vert_count_1, x0, y0, ...]
  ///
  /// Every read is bounds-checked against `flat.length`. A record whose
  /// `vert_count` is below 3 or runs past the end of the buffer ends decoding
  /// (the layout after it can no longer be trusted); the panels decoded so far
  /// are kept. A record with a non-finite coordinate is skipped on its own.
  static List<ComicPanel> panelsFromFlat(Float32List? flat) {
    if (flat == null || flat.isEmpty) return const <ComicPanel>[];

    final double declared = flat[0];
    if (!declared.isFinite || declared < 1) return const <ComicPanel>[];
    final int count = declared.round();

    final List<ComicPanel> panels = <ComicPanel>[];
    int pos = 1;
    for (int i = 0; i < count; i++) {
      if (pos >= flat.length) break;

      final double rawVertCount = flat[pos];
      if (!rawVertCount.isFinite) break;
      final int vertCount = rawVertCount.round();
      if (vertCount < 3) break;
      if (pos + 1 + 2 * vertCount > flat.length) break;

      final List<Offset> points = <Offset>[];
      bool valid = true;
      for (int k = 0; k < vertCount; k++) {
        final double px = flat[pos + 1 + 2 * k];
        final double py = flat[pos + 2 + 2 * k];
        if (!px.isFinite || !py.isFinite) {
          valid = false;
          break;
        }
        points.add(Offset(
          px.clamp(0.0, 1.0).toDouble(),
          py.clamp(0.0, 1.0).toDouble(),
        ));
      }
      pos += 1 + 2 * vertCount;

      if (valid) panels.add(ComicPanel.fromPolygon(points));
    }
    return List<ComicPanel>.unmodifiable(panels);
  }

  /// Decodes the trailing bubble records appended after the panels in [flat]:
  ///   [bubble_count, bx0, by0, bw0, bh0, owner0, ...]
  static List<ComicBubble> bubblesFromFlat(Float32List? flat) {
    if (flat == null || flat.isEmpty) return const <ComicBubble>[];

    final double declaredPanels = flat[0];
    if (!declaredPanels.isFinite || declaredPanels < 1) {
      return const <ComicBubble>[];
    }
    final int panelCount = declaredPanels.round();

    int pos = 1;
    for (int i = 0; i < panelCount; i++) {
      if (pos >= flat.length) return const <ComicBubble>[];
      final double rawVertCount = flat[pos];
      if (!rawVertCount.isFinite) return const <ComicBubble>[];
      final int vertCount = rawVertCount.round();
      if (vertCount < 3 || pos + 1 + 2 * vertCount > flat.length) {
        return const <ComicBubble>[];
      }
      pos += 1 + 2 * vertCount;
    }

    if (pos >= flat.length) return const <ComicBubble>[];
    final double declaredBubbles = flat[pos];
    if (!declaredBubbles.isFinite || declaredBubbles < 1) {
      return const <ComicBubble>[];
    }
    final int bubbleCount = declaredBubbles.round();
    pos += 1;

    final List<ComicBubble> bubbles = <ComicBubble>[];
    for (int b = 0; b < bubbleCount; b++) {
      if (pos + 5 > flat.length) break;
      final double bx = flat[pos];
      final double by = flat[pos + 1];
      final double bw = flat[pos + 2];
      final double bh = flat[pos + 3];
      final double rawOwner = flat[pos + 4];
      pos += 5;

      if (!bx.isFinite || !by.isFinite || !bw.isFinite || !bh.isFinite) {
        continue;
      }
      final double x = bx.clamp(0.0, 1.0).toDouble();
      final double y = by.clamp(0.0, 1.0).toDouble();
      final double w = bw.clamp(0.0, 1.0 - x).toDouble();
      final double h = bh.clamp(0.0, 1.0 - y).toDouble();
      if (w <= 0.0 || h <= 0.0) continue;

      final int owner = rawOwner.isFinite ? rawOwner.round() : -1;
      bubbles.add(
        ComicBubble(
          bounds: Rect.fromLTWH(x, y, w, h),
          ownerPanel: owner,
        ),
      );
    }
    return List<ComicBubble>.unmodifiable(bubbles);
  }
}
