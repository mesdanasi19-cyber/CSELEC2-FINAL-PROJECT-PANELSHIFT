import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../services/comic_cover_service.dart';
import 'bookshelf_backdrop.dart'; // ShelfPalette
import 'library_models.dart';
import 'shelf_decor_controller.dart';
import 'shelf_decor_models.dart';

/// One decor item standing on a shelf plank.
class ShelfDecorSlot extends StatefulWidget {
  const ShelfDecorSlot({
    super.key,
    required this.placement,
    required this.controller,
    required this.palette,
    this.maxUsableWidth,
    this.isResizing = false,
    this.isArranging = false,
    this.isDragFeedback = false,
    this.onStartResize,
    this.onStartArrange,
  });

  final ShelfDecorPlacement placement;
  final ShelfDecorController controller;
  final ShelfPalette palette;
  final double? maxUsableWidth;
  final bool isResizing;
  final bool isArranging;

  /// The copy that follows the finger in Arrange mode: no blur or shadows.
  final bool isDragFeedback;
  final VoidCallback? onStartResize;
  final VoidCallback? onStartArrange;

  static const double spacing = 2.0;

  @override
  State<ShelfDecorSlot> createState() => _ShelfDecorSlotState();
}

class _ShelfDecorSlotState extends State<ShelfDecorSlot> {
  /// Optional per-item seating nudge in dp (positive = down). Tight cropping
  /// puts every item's lowest solid pixel on the same plane, so all are 0.
  static const Map<String, double> _extraDrop = <String, double>{
    'flower_vase': 0.0,
    'retro_clock': 0.0,
    'picture_frame': 0.0,
  };

  double? _dragSize;
  double _dragStartSize = 0.65;
  Offset _dragStartGlobal = Offset.zero;

  @override
  void didUpdateWidget(ShelfDecorSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.placement.id != oldWidget.placement.id ||
        (!widget.isResizing && oldWidget.isResizing)) {
      _dragSize = null;
    }
  }

  double _maxSizeFor(double aspect) {
    final double? usable = widget.maxUsableWidth;
    if (usable == null || usable <= 0 || aspect <= 0) return kMaxDecorSize;
    final double byWidth = usable / (ShelfDims.stackSpineMaxWidth * aspect);
    return math
        .min(kMaxDecorSize, byWidth)
        .clamp(kMinDecorSize, kMaxDecorSize)
        .toDouble();
  }

  void _beginCornerDrag(Offset globalPos) {
    _dragStartSize = widget.controller.sizeFor(widget.placement);
    _dragStartGlobal = globalPos;
    setState(() => _dragSize = _dragStartSize);
  }

  void _updateCornerDrag(
      Offset globalPos, {
        required double aspect,
        required double maxSize,
        required bool isTop,
        required double signX,
      }) {
    final Offset delta = globalPos - _dragStartGlobal;
    final double next;
    if (isTop) {
      // Follow the diagonal outward/upward away from the locked bottom-center.
      final double rayX = signX * aspect * 0.5;
      const double rayY = -1.0;
      final double rayLen = math.sqrt(rayX * rayX + rayY * rayY);
      final double proj =
          delta.dx * (rayX / rayLen) + delta.dy * (rayY / rayLen);
      final double fullDiag = ShelfDims.stackSpineMaxWidth * rayLen;
      next = (_dragStartSize + proj / fullDiag)
          .clamp(kMinDecorSize, maxSize)
          .toDouble();
    } else {
      // Bottom corners scale outward/inward horizontally while bottom stays flat.
      final double fullHalfW = ShelfDims.stackSpineMaxWidth * aspect * 0.5;
      next = (_dragStartSize + (signX * delta.dx) / fullHalfW)
          .clamp(kMinDecorSize, maxSize)
          .toDouble();
    }
    if ((next - (_dragSize ?? _dragStartSize)).abs() < 0.001) return;
    setState(() => _dragSize = next);
  }

  void _endCornerDrag() {
    final double? finalSize = _dragSize;
    setState(() => _dragSize = null);
    if (finalSize != null) {
      widget.controller.resize(widget.placement.id, finalSize, save: true);
    }
  }

  void _cancelCornerDrag() {
    if (_dragSize == null) return;
    setState(() => _dragSize = null);
  }

  Widget _cornerHandle({
    required bool isTop,
    required double signX,
    required double previewW,
    required double visibleH,
    required double aspect,
    required double maxSize,
    required Color primary,
  }) {
    final double hitSize =
    math.min(32.0, math.max(20.0, math.min(previewW, visibleH) * 0.45));
    const double knobSize = 14.0;
    final Alignment align = Alignment(signX, isTop ? -1.0 : 1.0);

    return Positioned(
      left: signX < 0 ? 0 : null,
      right: signX > 0 ? 0 : null,
      top: isTop ? 0 : null,
      bottom: !isTop ? 0 : null,
      width: hitSize,
      height: hitSize,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: (DragStartDetails d) => _beginCornerDrag(d.globalPosition),
        onPanUpdate: (DragUpdateDetails d) => _updateCornerDrag(
          d.globalPosition,
          aspect: aspect,
          maxSize: maxSize,
          isTop: isTop,
          signX: signX,
        ),
        onPanEnd: (_) => _endCornerDrag(),
        onPanCancel: _cancelCornerDrag,
        child: Align(
          alignment: align,
          child: Container(
            width: knobSize,
            height: knobSize,
            decoration: BoxDecoration(
              color: Colors.white,
              shape: BoxShape.circle,
              border: Border.all(color: primary, width: 2.0),
              boxShadow: const <BoxShadow>[
                BoxShadow(
                  color: Color(0x66000000),
                  blurRadius: 3,
                  offset: Offset(0, 1),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ShelfDecorPlacement placement = widget.placement;
    final ShelfDecorDefinition? def = builtInDecorById(placement.decorId);
    final String? asset = def?.assetPath;
    final String? file = placement.customImagePath;
    if (asset == null && file == null) return const SizedBox.shrink();

    final DecorArt trim = widget.controller.artFor(placement);
    final double aspect = trim.aspect;
    final double size = widget.controller.sizeFor(placement);
    final bool feedback = widget.isDragFeedback;
    ImageProvider? source;
    bool customMissing = false;
    if (asset != null) {
      source = AssetImage(asset);
    } else if (isContentUri(file)) {
      final Uint8List? uriBytes = widget.controller.cachedUriBytes(file!);
      if (uriBytes != null) {
        source = MemoryImage(uriBytes);
      } else if (widget.controller.isUriMissing(file)) {
        customMissing = true;
      } else {
        widget.controller.requestUriBytes(
          file,
          maxSize: 1024,
          preserveAlpha: true,
        );
      }
    } else {
      source = FileImage(File(file!));
    }

    // Decode size stays tied to saved width so corner dragging never re-decodes.
    // It covers the whole PNG, of which only [trim.bounds] is on screen.
    final ImageProvider? image = source == null
        ? null
        : ResizeImage(
      source,
      width: (widget.controller.widthFor(placement) /
          trim.bounds.width *
          MediaQuery.devicePixelRatioOf(context) *
          1.25)
          .round()
          .clamp(1, 2048),
      policy: ResizeImagePolicy.fit,
    );

    // Lays the whole PNG out so that its opaque bounds exactly fill the box.
    Widget picture({Color? tint, BlendMode blend = BlendMode.srcIn}) {
      if (image == null) {
        if (tint != null && blend == BlendMode.srcIn) {
          return const SizedBox.shrink();
        }
        return customMissing
            ? const DecoratedBox(
          decoration: BoxDecoration(
            color: Color(0x33000000),
            borderRadius: BorderRadius.all(Radius.circular(6)),
          ),
          child: Center(
            child: Icon(
              Icons.broken_image_outlined,
              color: Color(0xCCFFFFFF),
            ),
          ),
        )
            : const SizedBox.shrink();
      }
      return LayoutBuilder(
        builder: (BuildContext context, BoxConstraints c) {
          final Rect b = trim.bounds;
          final double fullW = c.maxWidth / b.width;
          final double fullH = c.maxHeight / b.height;
          return Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              Positioned(
                left: -b.left * fullW,
                top: -b.top * fullH,
                width: fullW,
                height: fullH,
                child: Image(
                  image: image,
                  fit: BoxFit.contain,
                  alignment: Alignment.bottomCenter,
                  color: tint,
                  colorBlendMode: tint == null ? null : blend,
                  gaplessPlayback: true,
                  errorBuilder: (_, __, ___) =>
                  blend == BlendMode.srcIn && tint != null
                      ? const SizedBox.shrink()
                      : const Center(
                    child: Icon(Icons.broken_image_outlined),
                  ),
                ),
              ),
            ],
          );
        },
      );
    }

    // RGB multipliers: walnut dims and warms, oak stays nearly neutral.
    final bool dark = widget.palette == ShelfPalette.dark;
    final double r = dark ? 0.88 : 1.0;
    final double g = dark ? 0.80 : 0.98;
    final double b = dark ? 0.70 : 0.95;

    // Drag feedback tints while drawing, which avoids an offscreen layer.
    Widget base() => feedback
        ? picture(
            tint: Color.fromRGBO(
              (r * 255).round(),
              (g * 255).round(),
              (b * 255).round(),
              1,
            ),
            blend: BlendMode.modulate,
          )
        : picture();

    final Widget front = switch (placement.type) {
      ShelfDecorType.pictureFrame => _FramedPhoto(
        photoPath: placement.photoPath,
        controller: widget.controller,
        frame: base(),
      ),
      ShelfDecorType.clock => Stack(
        fit: StackFit.expand,
        children: <Widget>[
          base(),
          _ClockHands(controller: widget.controller),
        ],
      ),
      _ => base(),
    };

    final double dropY = _extraDrop[placement.decorId] ?? 0.0;

    final Widget art = LayoutBuilder(
      builder: (BuildContext context, BoxConstraints c) {
        final double boxW = c.maxWidth;
        final double boxH = c.maxHeight;
        final double liveSize =
            widget.isResizing ? (_dragSize ?? size) : size;
        final double ratio = size > 0 ? liveSize / size : 1.0;
        // Shadows stop at the plank lip after both the nudge and the live
        // resize scale have been applied.
        final double clipLift = (dropY +
                ShelfDims.plankFace +
                ShelfDims.decorDrop -
                ShelfDims.plankBelowBook) /
            ratio;

        final Widget item = Stack(
          fit: StackFit.expand,
          clipBehavior: Clip.none,
          children: <Widget>[
            if (!feedback && image != null) ...<Widget>[
              ClipRect(
                clipper: _PlankClipper(lift: clipLift),
                child: const Stack(
                  clipBehavior: Clip.none,
                  children: <Widget>[
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: -4,
                      height: 8,
                      child: CustomPaint(painter: _ContactShadowPainter()),
                    ),
                  ],
                ),
              ),
              ClipRect(
                clipper: _PlankClipper(lift: clipLift),
                child: Transform.translate(
                  offset: const Offset(3, 1),
                  child: ImageFiltered(
                    imageFilter: ui.ImageFilter.blur(sigmaX: 2.5, sigmaY: 2.5),
                    child: ClipRect(
                      child: picture(tint: const Color(0x59160B04)),
                    ),
                  ),
                ),
              ),
            ],
            if (feedback)
              front
            else
              ColorFiltered(
                colorFilter: ColorFilter.matrix(<double>[
                  r, 0, 0, 0, 0, //
                  0, g, 0, 0, 0, //
                  0, 0, b, 0, 0, //
                  0, 0, 0, 1, 0, //
                ]),
                child: front,
              ),
          ],
        );

        if (!widget.isResizing) {
          return Transform.translate(offset: Offset(0, dropY), child: item);
        }

        final double previewW = boxW * ratio;
        final double visibleH = boxH * ratio;
        final double maxSize = _maxSizeFor(aspect);
        final Color primary = Theme.of(context).colorScheme.primary;

        return Stack(
          clipBehavior: Clip.none,
          children: <Widget>[
            // Translate outside the scale: the nudge must not grow with it.
            Transform.translate(
              offset: Offset(0, dropY),
              child: Transform.scale(
                scale: ratio,
                alignment: Alignment.bottomCenter,
                child: item,
              ),
            ),
            Positioned(
              left: (boxW - previewW) / 2,
              bottom: -dropY,
              width: previewW,
              height: visibleH,
              child: Stack(
                clipBehavior: Clip.none,
                children: <Widget>[
                  IgnorePointer(
                    child: Container(
                      decoration: BoxDecoration(
                        border: Border.all(color: primary, width: 1.5),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 0,
                    right: 0,
                    top: visibleH > 120 ? 6 : -26,
                    child: IgnorePointer(
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black87,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            '${(liveSize * 100).round()}%',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  _cornerHandle(
                    isTop: true,
                    signX: -1,
                    previewW: previewW,
                    visibleH: visibleH,
                    aspect: aspect,
                    maxSize: maxSize,
                    primary: primary,
                  ),
                  _cornerHandle(
                    isTop: true,
                    signX: 1,
                    previewW: previewW,
                    visibleH: visibleH,
                    aspect: aspect,
                    maxSize: maxSize,
                    primary: primary,
                  ),
                  _cornerHandle(
                    isTop: false,
                    signX: -1,
                    previewW: previewW,
                    visibleH: visibleH,
                    aspect: aspect,
                    maxSize: maxSize,
                    primary: primary,
                  ),
                  _cornerHandle(
                    isTop: false,
                    signX: 1,
                    previewW: previewW,
                    visibleH: visibleH,
                    aspect: aspect,
                    maxSize: maxSize,
                    primary: primary,
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );

    final bool passive = widget.isArranging || widget.isResizing;
    return Semantics(
      label: placement.name,
      button: !passive,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: passive
            ? null
            : switch (placement.type) {
          ShelfDecorType.clock => () => _pickTimer(context),
          ShelfDecorType.pictureFrame
          when placement.photoPath == null ||
              widget.controller.isUriMissing(placement.photoPath!) =>
              () => unawaited(_choosePhoto()),
          _ => null,
        },
        onLongPress: passive ? null : () => _showMenu(context),
        child: RepaintBoundary(
          child: Align(
            alignment: Alignment.bottomCenter,
            child: FractionallySizedBox(
              heightFactor: size,
              alignment: Alignment.bottomCenter,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: AspectRatio(aspectRatio: aspect, child: art),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _choosePhoto() async {
    try {
      final PickedImageUri? picked = await ComicCoverService.pickImageUri(
        mimeTypes: const <String>['image/*'],
      );
      if (picked == null) return;
      if (!mounted) {
        await widget.controller.releaseUriIfUnused(picked.uri);
        return;
      }
      final bool ok = await widget.controller.updatePictureFramePhoto(
        widget.placement.id,
        picked.uri,
      );
      if (!mounted) return;
      if (!ok) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(
            content: Text('Could not load that photo.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      } else if (!picked.persisted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(
            content: Text(
              'Temporary photo access — you may need to re-pick it after restart.',
            ),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      debugPrint('PanelShift: could not pick frame photo: $e');
    }
  }

  Future<void> _showMenu(BuildContext context) async {
    final String? action = await showModalBottomSheet<String>(
      context: context,
      builder: (BuildContext sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(title: Text(widget.placement.name)),
            if (widget.placement.type == ShelfDecorType.pictureFrame)
              ListTile(
                leading: const Icon(Icons.photo_outlined),
                title: const Text('Change photo'),
                onTap: () => Navigator.pop(sheet, 'photo'),
              ),
            ListTile(
              leading: const Icon(Icons.open_in_full),
              title: const Text('Resize'),
              onTap: () => Navigator.pop(sheet, 'resize'),
            ),
            ListTile(
              leading: const Icon(Icons.open_with),
              title: const Text('Arrange shelf'),
              onTap: () => Navigator.pop(sheet, 'arrange'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Remove from shelf'),
              onTap: () => Navigator.pop(sheet, 'remove'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'photo') await _choosePhoto();
    if (action == 'resize') widget.onStartResize?.call();
    if (action == 'arrange') widget.onStartArrange?.call();
    if (action == 'remove') {
      widget.controller.removePlacement(widget.placement.id);
    }
  }

  Future<void> _pickTimer(BuildContext context) => showDialog<void>(
    context: context,
    builder: (BuildContext dialog) => SimpleDialog(
      title: const Text('Reading timer'),
      children: <Widget>[
        for (final (String label, Duration? value)
        in const <(String, Duration?)>[
          ('15m', Duration(minutes: 15)),
          ('30m', Duration(minutes: 30)),
          ('1h', Duration(hours: 1)),
          ('Off', null),
        ])
          SimpleDialogOption(
            onPressed: () {
              widget.controller.setMaxReadingTime(value);
              Navigator.pop(dialog);
            },
            child: Text(label),
          ),
      ],
    ),
  );
}

class _FramedPhoto extends StatelessWidget {
  const _FramedPhoto({
    required this.photoPath,
    required this.controller,
    required this.frame,
  });

  final String? photoPath;
  final ShelfDecorController controller;
  final Widget frame;

  @override
  Widget build(BuildContext context) {
    final String? path = photoPath;
    const Widget empty = ColoredBox(
      color: Color(0xFFD8CBB4),
      child: Icon(
        Icons.add_photo_alternate_outlined,
        size: 20,
        color: Color(0xFF6B5A45),
      ),
    );
    const Widget missing = ColoredBox(
      color: Color(0xFFD8CBB4),
      child: Icon(
        Icons.broken_image_outlined,
        size: 20,
        color: Color(0xFF6B5A45),
      ),
    );

    final Widget photo;
    if (path == null) {
      photo = empty;
    } else if (isContentUri(path)) {
      final Uint8List? bytes = controller.cachedUriBytes(path);
      if (bytes != null) {
        photo = Image.memory(
          bytes,
          fit: BoxFit.cover,
          cacheWidth: 400,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => missing,
        );
      } else if (controller.isUriMissing(path)) {
        photo = missing;
      } else {
        controller.requestUriBytes(
          path,
          maxSize: 1024,
          preserveAlpha: false,
          quality: 88,
        );
        photo = const ColoredBox(color: Color(0xFFD8CBB4));
      }
    } else {
      photo = Image.file(
        File(path),
        fit: BoxFit.cover,
        cacheWidth: 400,
        errorBuilder: (_, __, ___) => missing,
      );
    }

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints c) => Stack(
        fit: StackFit.expand,
        children: <Widget>[
          // The frame's transparent window, as fractions of the visible frame,
          // tucked about 0.7% under the wood so no hairline gap shows.
          Positioned(
            left: c.maxWidth * 0.095,
            right: c.maxWidth * 0.096,
            top: c.maxHeight * 0.124,
            bottom: c.maxHeight * 0.122,
            child: ClipRect(child: photo),
          ),
          frame,
        ],
      ),
    );
  }
}

class _ClockHands extends StatefulWidget {
  const _ClockHands({required this.controller});

  final ShelfDecorController controller;

  @override
  State<_ClockHands> createState() => _ClockHandsState();
}

class _ClockHandsState extends State<_ClockHands> {
  final ValueNotifier<int> _tick = ValueNotifier<int>(0);
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick.value++);
  }

  @override
  void dispose() {
    _timer.cancel();
    _tick.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: _ClockPainter(
      widget.controller,
      Listenable.merge(<Listenable>[_tick, widget.controller]),
    ),
  );
}

class _ClockPainter extends CustomPainter {
  _ClockPainter(this.controller, Listenable repaint) : super(repaint: repaint);

  final ShelfDecorController controller;

  @override
  void paint(Canvas canvas, Size size) {
    // [size] is the visible clock. The cream dial's centre and radius are
    // measured as fractions of those bounds.
    final double radius = size.width * 0.364;
    final Offset c = Offset(size.width * 0.504, size.height * 0.589);
    final DateTime now = DateTime.now();

    final Duration? max = controller.maxReadingTime;
    final Duration? left = controller.remainingReadingTime;
    if (max != null && left != null && max.inSeconds > 0) {
      final bool done = left == Duration.zero;
      canvas.drawArc(
        Rect.fromCircle(center: c, radius: radius * 0.93),
        -math.pi / 2,
        done ? math.pi * 2 : math.pi * 2 * left.inSeconds / max.inSeconds,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = radius * 0.07
          ..color = done ? const Color(0xFFB3261E) : const Color(0xCCB7791F),
      );
    }

    void hand(double turns, double length, double width, Color color) {
      final double a = turns * 2 * math.pi - math.pi / 2;
      canvas.drawLine(
        c,
        c + Offset(math.cos(a), math.sin(a)) * (radius * length),
        Paint()
          ..color = color
          ..strokeWidth = radius * width
          ..strokeCap = StrokeCap.round,
      );
    }

    const Color ink = Color(0xFF1C1612);
    hand((now.hour % 12 + now.minute / 60) / 12, 0.45, 0.09, ink);
    hand((now.minute + now.second / 60) / 60, 0.66, 0.06, ink);
    hand(now.second / 60, 0.70, 0.025, const Color(0xFF9E2B20));
    canvas.drawCircle(c, radius * 0.08, Paint()..color = ink);
  }

  @override
  bool shouldRepaint(_ClockPainter old) => old.controller != controller;
}

/// Stops shadows at the top lip of the plank's front face; other sides are free.
class _PlankClipper extends CustomClipper<Rect> {
  const _PlankClipper({required this.lift});

  final double lift;

  @override
  Rect getClip(Size size) =>
      Rect.fromLTRB(-40, -40, size.width + 40, size.height - lift);

  @override
  bool shouldReclip(_PlankClipper old) => old.lift != lift;
}

class _ContactShadowPainter extends CustomPainter {
  const _ContactShadowPainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawOval(
      Rect.fromCenter(
        center: size.center(Offset.zero),
        width: size.width * 0.72,
        height: size.height * 0.7,
      ),
      Paint()
        ..color = const Color(0x80000000)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
    );
  }

  @override
  bool shouldRepaint(_ContactShadowPainter old) => false;
}