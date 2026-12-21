import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// Full-screen cropper that turns one picture into [count] spine covers.
///
/// Returns one PNG per comic, in order (left to right when [isVerticalStack],
/// otherwise top to bottom), or null if the user cancels.
class SpineCoverCropperDialog extends StatefulWidget {
  const SpineCoverCropperDialog({
    super.key,
    required this.imageBytes,
    required this.count,
    required this.isVerticalStack,
    required this.spineAspectRatio,
    this.comicTitles = const <String>[],
  })  : assert(count > 0),
        assert(spineAspectRatio > 0);

  final Uint8List imageBytes;
  final int count;

  /// True: upright books side by side. False: books lying flat in a pile.
  final bool isVerticalStack;

  /// Width / height of ONE spine as drawn on the shelf.
  final double spineAspectRatio;

  final List<String> comicTitles;

  static Future<List<Uint8List>?> show(
    BuildContext context, {
    required Uint8List imageBytes,
    required int count,
    required bool isVerticalStack,
    required double spineAspectRatio,
    List<String> comicTitles = const <String>[],
  }) {
    return Navigator.of(context).push<List<Uint8List>>(
      MaterialPageRoute<List<Uint8List>>(
        fullscreenDialog: true,
        builder: (_) => SpineCoverCropperDialog(
          imageBytes: imageBytes,
          count: count,
          isVerticalStack: isVerticalStack,
          spineAspectRatio: spineAspectRatio,
          comicTitles: comicTitles,
        ),
      ),
    );
  }

  @override
  State<SpineCoverCropperDialog> createState() =>
      _SpineCoverCropperDialogState();
}

class _SpineCoverCropperDialogState extends State<SpineCoverCropperDialog> {
  /// Preview bitmap limit: 2.5 MP is about 10 MB of RGBA.
  static const int _previewMaxPixels = 2500000;

  /// Temporary bitmap limit while saving: 8 MP is about 32 MB of RGBA.
  static const int _saveMaxPixels = 8000000;

  /// Longest side of each saved spine. Plenty for a shelf tile.
  static const int _sliceMaxSide = 1200;

  static const double _maxZoom = 8;

  ui.Image? _preview;
  Size _sourceSize = Size.zero;
  bool _loadFailed = false;
  bool _saving = false;

  // Position is stored relative to the image, not the screen, so it survives
  // rotation and resizing.
  double _zoom = 1;
  Offset _focus = const Offset(0.5, 0.5); // image point at the frame's centre

  double _startZoom = 1;
  Offset _anchor = Offset.zero;

  double get _frameAspect => widget.isVerticalStack
      ? widget.spineAspectRatio * widget.count
      : widget.spineAspectRatio / widget.count;

  @override
  void initState() {
    super.initState();
    _loadPreview();
  }

  @override
  void dispose() {
    _preview?.dispose();
    super.dispose();
  }

  // --- decoding --------------------------------------------------------------

  /// Decodes [widget.imageBytes], scaled down by [scaleFor]. Never upscales.
  /// The caller owns (and must dispose) the returned image.
  Future<ui.Image> _decode(double Function(int w, int h) scaleFor) async {
    final ui.ImmutableBuffer buffer =
        await ui.ImmutableBuffer.fromUint8List(widget.imageBytes);
    try {
      final ui.ImageDescriptor descriptor =
          await ui.ImageDescriptor.encoded(buffer);
      _sourceSize =
          Size(descriptor.width.toDouble(), descriptor.height.toDouble());
      final double scale =
          math.min(1.0, scaleFor(descriptor.width, descriptor.height));
      // Only the width is given, so the aspect ratio is always preserved.
      final ui.Codec codec = await descriptor.instantiateCodec(
        targetWidth: math.max(1, (descriptor.width * scale).floor()),
      );
      try {
        return (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  Future<void> _loadPreview() async {
    try {
      final ui.Image image = await _decode(
        (int w, int h) => math.sqrt(_previewMaxPixels / (w * h)),
      );
      if (!mounted) {
        image.dispose();
        return;
      }
      setState(() => _preview = image);
    } catch (e) {
      debugPrint('SpineCoverCropper: could not decode image: $e');
      if (mounted) setState(() => _loadFailed = true);
    }
  }

  // --- geometry --------------------------------------------------------------

  /// The part of the image inside the frame, in 0..1 image coordinates.
  Rect _crop(double imageAspect) {
    final double ratio = _frameAspect / imageAspect;
    final double width = math.min(1.0, ratio) / _zoom;
    final double height = math.min(1.0, 1 / ratio) / _zoom;
    return Rect.fromCenter(center: _focus, width: width, height: height);
  }

  /// Keeps the image covering the whole frame.
  Offset _clampFocus(Offset focus, double imageAspect) {
    final Size size = _crop(imageAspect).size;
    double clampAxis(double value, double extent) {
      final double half = math.min(extent / 2, 0.5);
      return value.clamp(half, 1 - half).toDouble();
    }

    return Offset(
      clampAxis(focus.dx, size.width),
      clampAxis(focus.dy, size.height),
    );
  }

  Rect _frameIn(Size area) {
    final double maxW = math.max(1.0, area.width - 48);
    final double maxH = math.max(1.0, area.height - 48);
    final double width = math.min(maxW, maxH * _frameAspect);
    return Rect.fromCenter(
      center: area.center(Offset.zero),
      width: width,
      height: width / _frameAspect,
    );
  }

  /// Image point (0..1) under the screen point [p].
  Offset _toImage(Offset p, Rect frame, Rect crop) => Offset(
        crop.left + (p.dx - frame.left) / frame.width * crop.width,
        crop.top + (p.dy - frame.top) / frame.height * crop.height,
      );

  void _onScaleUpdate(ScaleUpdateDetails d, Rect frame, double aspect) {
    setState(() {
      _zoom = (_startZoom * d.scale).clamp(1.0, _maxZoom).toDouble();
      final Rect crop = _crop(aspect);
      // Keep the grabbed image point under the fingers.
      final Offset drift = _toImage(d.localFocalPoint, frame, crop) - _focus;
      _focus = _clampFocus(_anchor - drift, aspect);
    });
  }

  void _reset() => setState(() {
        _zoom = 1;
        _focus = const Offset(0.5, 0.5);
      });

  // --- saving ----------------------------------------------------------------

  Future<void> _save() async {
    final ui.Image? preview = _preview;
    if (preview == null || _saving) return;
    final Rect crop = _crop(preview.width / preview.height);

    // Take the preview off screen and free it BEFORE the larger decode, so
    // two big bitmaps are never alive together.
    setState(() {
      _saving = true;
      _preview = null;
    });
    await WidgetsBinding.instance.endOfFrame;
    preview.dispose();

    try {
      final List<Uint8List> slices = await _slice(crop);
      if (mounted) Navigator.of(context).pop(slices);
    } catch (e, st) {
      debugPrint('SpineCoverCropper: save failed: $e\n$st');
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save. Try a smaller image.')),
      );
      await _loadPreview();
    }
  }

  Future<List<Uint8List>> _slice(Rect crop) async {
    final bool vertical = widget.isVerticalStack;
    final int count = widget.count;

    // Size of one spine in original pixels, and the shrink it needs.
    final double spineW =
        crop.width * _sourceSize.width / (vertical ? count : 1);
    final double spineH =
        crop.height * _sourceSize.height / (vertical ? 1 : count);
    final double outputScale = _sliceMaxSide / math.max(spineW, spineH);

    final ui.Image source = await _decode(
      (int w, int h) =>
          math.min(outputScale, math.sqrt(_saveMaxPixels / (w * h))),
    );
    try {
      final Rect area = Rect.fromLTWH(
        crop.left * source.width,
        crop.top * source.height,
        crop.width * source.width,
        crop.height * source.height,
      );
      final double sliceW = area.width / (vertical ? count : 1);
      final double sliceH = area.height / (vertical ? 1 : count);
      final int outW = math.max(1, sliceW.round());
      final int outH = math.max(1, sliceH.round());

      final int saveW = vertical ? outW : outH;
      final int saveH = vertical ? outH : outW;
      final List<Uint8List> result = <Uint8List>[];
      // One at a time: only one slice bitmap exists at any moment.
      for (int i = 0; i < count; i++) {
        final ui.PictureRecorder recorder = ui.PictureRecorder();
        final Canvas canvas = Canvas(recorder);
        // Horizontal slices are rotated back 90° CCW so all saved spines share
        // the same upright master orientation.
        if (!vertical) {
          canvas.translate(0, outW.toDouble());
          canvas.rotate(-math.pi / 2);
        }
        canvas.drawImageRect(
          source,
          Rect.fromLTWH(
            area.left + (vertical ? i * sliceW : 0),
            area.top + (vertical ? 0 : i * sliceH),
            sliceW,
            sliceH,
          ),
          Rect.fromLTWH(0, 0, outW.toDouble(), outH.toDouble()),
          Paint()..filterQuality = FilterQuality.high,
        );
        final ui.Picture picture = recorder.endRecording();
        final ui.Image slice;
        try {
          slice = await picture.toImage(saveW, saveH);
        } finally {
          picture.dispose();
        }
        try {
          final ByteData? png =
              await slice.toByteData(format: ui.ImageByteFormat.png);
          if (png == null) throw StateError('PNG encoding returned no data');
          result.add(
            png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
          );
        } finally {
          slice.dispose();
        }
      }
      return result;
    } finally {
      source.dispose();
    }
  }

  // --- UI --------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final bool ready = _preview != null && !_saving;
    return PopScope(
      canPop: !_saving,
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          automaticallyImplyLeading: false,
          leading: IconButton(
            icon: const Icon(Icons.close),
            tooltip: 'Cancel',
            onPressed: _saving ? null : () => Navigator.of(context).pop(),
          ),
          title: Text(
            widget.count == 1 ? 'Spine cover' : '${widget.count}-book mural',
          ),
          actions: <Widget>[
            IconButton(
              icon: const Icon(Icons.restart_alt),
              tooltip: 'Reset zoom',
              onPressed: ready ? _reset : null,
            ),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: FilledButton(
                onPressed: ready ? _save : null,
                child: const Text('Save'),
              ),
            ),
          ],
        ),
        body: SafeArea(
          top: false,
          child: Column(
            children: <Widget>[
              Expanded(child: _buildStage()),
              _buildCaption(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildStage() {
    final ui.Image? image = _preview;
    if (_loadFailed) {
      return const Center(
        child: Text(
          'This image could not be opened. Choose another one.',
          style: TextStyle(color: Colors.white70),
        ),
      );
    }
    if (image == null || _saving) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const CircularProgressIndicator(),
            const SizedBox(height: 12),
            Text(
              _saving ? 'Slicing spines…' : 'Opening image…',
              style: const TextStyle(color: Colors.white70),
            ),
          ],
        ),
      );
    }

    final double aspect = image.width / image.height;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final Rect frame = _frameIn(constraints.biggest);
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onScaleStart: (ScaleStartDetails d) {
            _startZoom = _zoom;
            _anchor = _toImage(d.localFocalPoint, frame, _crop(aspect));
          },
          onScaleUpdate: (ScaleUpdateDetails d) =>
              _onScaleUpdate(d, frame, aspect),
          child: ClipRect(
            child: CustomPaint(
              size: constraints.biggest,
              painter: _CropPainter(
                image: image,
                crop: _crop(aspect),
                frame: frame,
                count: widget.count,
                vertical: widget.isVerticalStack,
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildCaption() {
    final List<String> titles =
        widget.comicTitles.take(widget.count).toList(growable: false);
    final String order =
        widget.isVerticalStack ? 'left to right' : 'top to bottom';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            widget.count == 1
                ? 'Drag and pinch to line up the art'
                : 'Drag and pinch. Books are numbered $order.',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white70),
          ),
          if (titles.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Text(
                <String>[
                  for (int i = 0; i < titles.length; i++)
                    widget.count == 1 ? titles[i] : '${i + 1}. ${titles[i]}',
                ].join('     '),
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Draws the image, the dimmed surround, the locked frame and the split lines.
class _CropPainter extends CustomPainter {
  const _CropPainter({
    required this.image,
    required this.crop,
    required this.frame,
    required this.count,
    required this.vertical,
  });

  final ui.Image image;
  final Rect crop;
  final Rect frame;
  final int count;
  final bool vertical;

  @override
  void paint(Canvas canvas, Size size) {
    final double width = frame.width / crop.width;
    final double height = frame.height / crop.height;
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      Rect.fromLTWH(
        frame.left - crop.left * width,
        frame.top - crop.top * height,
        width,
        height,
      ),
      Paint()..filterQuality = FilterQuality.medium,
    );

    canvas.drawPath(
      Path()
        ..fillType = PathFillType.evenOdd
        ..addRect(Offset.zero & size)
        ..addRect(frame),
      Paint()..color = const Color(0xB3000000),
    );

    final double step = (vertical ? frame.width : frame.height) / count;
    for (int i = 1; i < count; i++) {
      final Offset from = vertical
          ? Offset(frame.left + i * step, frame.top)
          : Offset(frame.left, frame.top + i * step);
      final Offset to = vertical
          ? Offset(from.dx, frame.bottom)
          : Offset(frame.right, from.dy);
      _dashed(canvas, from, to);
    }

    canvas.drawRect(
      frame,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = Colors.white,
    );

    if (count > 1 && step >= 18) _numbers(canvas, step);
  }

  /// Dark underlay plus white dashes, visible on light and dark art.
  void _dashed(Canvas canvas, Offset from, Offset to) {
    final Paint shadow = Paint()
      ..strokeWidth = 3
      ..color = const Color(0x66000000);
    final Paint line = Paint()
      ..strokeWidth = 1.2
      ..color = const Color(0xD9FFFFFF);
    final double length = (to - from).distance;
    final Offset unit = (to - from) / length;
    canvas.drawLine(from, to, shadow);
    for (double d = 0; d < length; d += 10) {
      canvas.drawLine(
        from + unit * d,
        from + unit * math.min(d + 6, length),
        line,
      );
    }
  }

  void _numbers(Canvas canvas, double step) {
    for (int i = 0; i < count; i++) {
      final TextPainter text = TextPainter(
        text: TextSpan(
          text: '${i + 1}',
          style: const TextStyle(
            color: Colors.white,
            fontSize: 11,
            fontWeight: FontWeight.w700,
            shadows: <Shadow>[Shadow(blurRadius: 3)],
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final Offset origin = vertical
          ? Offset(
              frame.left + i * step + (step - text.width) / 2,
              frame.top + 4,
            )
          : Offset(
              frame.left + 6,
              frame.top + i * step + (step - text.height) / 2,
            );
      text.paint(canvas, origin);
      text.dispose();
    }
  }

  @override
  bool shouldRepaint(_CropPainter old) =>
      old.image != image ||
      old.crop != crop ||
      old.frame != frame ||
      old.count != count ||
      old.vertical != vertical;
}
