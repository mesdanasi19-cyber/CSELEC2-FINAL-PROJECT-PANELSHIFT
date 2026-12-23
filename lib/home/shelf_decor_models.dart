import 'dart:math' as math;
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

import 'library_models.dart'; // ShelfDims

const double kMinDecorSize = 0.15, kMaxDecorSize = 1.0;

/// Returns true when [path] is an Android SAF `content://` URI rather than a
/// local filesystem path.
bool isContentUri(String? path) =>
    path != null && path.startsWith('content://');

/// Where the visible pixels sit inside a decor PNG.
@immutable
class DecorArt {
  const DecorArt(this.canvasAspect, this.bounds);

  /// width / height of the whole PNG, transparent margins included.
  final double canvasAspect;

  /// Opaque bounds as fractions (0..1) of the PNG.
  final Rect bounds;

  /// width / height of the visible artwork.
  double get aspect => canvasAspect * bounds.width / bounds.height;

  /// Saved sizes are heights of a box of [boxAspect] holding the whole PNG
  /// (BoxFit.contain). This converts one into the visible artwork's height.
  double visibleScale(double boxAspect) =>
      bounds.height * math.min(1.0, boxAspect / canvasAspect);

  bool closeTo(DecorArt o) =>
      (canvasAspect - o.canvasAspect).abs() < 0.002 &&
          (bounds.left - o.bounds.left).abs() < 0.002 &&
          (bounds.top - o.bounds.top).abs() < 0.002 &&
          (bounds.right - o.bounds.right).abs() < 0.002 &&
          (bounds.bottom - o.bounds.bottom).abs() < 0.002;
}

/// Measured from the bundled PNGs (alpha > 48). Used until the controller has
/// measured the asset itself, so nothing jumps on first frame.
const Map<String, DecorArt> kBuiltInDecorArt = <String, DecorArt>{
  'flower_vase': DecorArt(
    4096 / 4096,
    Rect.fromLTRB(271 / 4096, 295 / 4096, 3709 / 4096, 3929 / 4096),
  ),
  'retro_clock': DecorArt(
    5376 / 3584,
    Rect.fromLTRB(1492 / 5376, 175 / 3584, 3872 / 5376, 3225 / 3584),
  ),
  'picture_frame': DecorArt(
    6029 / 4125,
    Rect.fromLTRB(935 / 6029, 439 / 4125, 5089 / 6029, 3685 / 4125),
  ),
};

// Box aspects that saved built-in sizes refer to. Do not change: they keep
// existing placements at the size they had on screen before tight cropping.
const Map<String, double> _builtInAspects = <String, double>{
  'flower_vase': 852 / 900,
  'retro_clock': 703 / 900,
  'picture_frame': 900 / 703,
};

enum ShelfDecorType { builtIn, clock, pictureFrame, custom }

/// decorId used by every imported PNG.
const String kCustomDecorId = 'custom';

/// Picker grouping. Not persisted: it is derived from the definition.
enum ShelfDecorCategory {
  normalPng('Normal PNG'),
  functionalPng('Functional PNG'),
  model3d('3D');

  const ShelfDecorCategory(this.label);

  final String label;
}

extension ShelfDecorTypeCategory on ShelfDecorType {
  /// The category a type falls in unless its definition overrides it.
  ShelfDecorCategory get category => switch (this) {
    ShelfDecorType.builtIn ||
    ShelfDecorType.custom => ShelfDecorCategory.normalPng,
    ShelfDecorType.clock ||
    ShelfDecorType.pictureFrame => ShelfDecorCategory.functionalPng,
  };
}

@immutable
class ShelfDecorDefinition {
  const ShelfDecorDefinition({
    required this.id,
    required this.name,
    required this.type,
    this.assetPath,
    required this.slotWidth,
    required this.heightFraction,
    this.categoryOverride,
  })  : assert(slotWidth >= 1 && slotWidth <= 4),
        assert(heightFraction >= 0.5 && heightFraction <= 0.95);

  final String id;
  final String name;
  final ShelfDecorType type;
  final String? assetPath;

  /// Number of upright spine slots covered.
  final int slotWidth;

  /// Maximum height as a fraction of the spine height.
  final double heightFraction;

  /// Set only when [type] does not imply the category, such as a future 3D
  /// built-in using [ShelfDecorCategory.model3d].
  final ShelfDecorCategory? categoryOverride;

  ShelfDecorCategory get category => categoryOverride ?? type.category;
}

const List<ShelfDecorDefinition> kBuiltInDecor = <ShelfDecorDefinition>[
  ShelfDecorDefinition(
    id: 'flower_vase',
    name: 'Flower Vase',
    type: ShelfDecorType.builtIn,
    assetPath: 'assets/decor/flower_vase.png',
    slotWidth: 3,
    heightFraction: 0.85,
  ),
  ShelfDecorDefinition(
    id: 'retro_clock',
    name: 'Retro Clock',
    type: ShelfDecorType.clock,
    assetPath: 'assets/decor/clock_body.png',
    slotWidth: 2,
    heightFraction: 0.65,
  ),
  ShelfDecorDefinition(
    id: 'picture_frame',
    name: 'Picture Frame',
    type: ShelfDecorType.pictureFrame,
    assetPath: 'assets/decor/picture_frame.png',
    slotWidth: 2,
    heightFraction: 0.72,
  ),
];

/// Built-ins shown under [category], in [kBuiltInDecor] order.
List<ShelfDecorDefinition> builtInDecorIn(ShelfDecorCategory category) =>
    <ShelfDecorDefinition>[
      for (final ShelfDecorDefinition d in kBuiltInDecor)
        if (d.category == category) d,
    ];

ShelfDecorDefinition? builtInDecorById(String id) {
  for (final ShelfDecorDefinition d in kBuiltInDecor) {
    if (d.id == id) return d;
  }
  return null;
}

/// One decor item standing in one library section.
@immutable
class ShelfDecorPlacement {
  const ShelfDecorPlacement({
    required this.id,
    required this.decorId,
    required this.sectionGroupId,
    this.customImagePath,
    this.photoPath,
    this.slotWidth = 1,
    this.heightFraction,
    this.aspectRatio,
    required this.name,
  });

  final String id;
  final String decorId;

  /// Null means the ungrouped section.
  final String? sectionGroupId;
  final String? customImagePath;
  final String? photoPath;
  /// Legacy 1–4 width, only used to size items saved before [heightFraction].
  final int slotWidth;
  final double? heightFraction;

  /// Trimmed width / height. Null for custom PNGs not yet measured.
  final double? aspectRatio;
  final String name;

  double get aspect => aspectRatio ?? _builtInAspects[decorId] ?? 1.0;

  /// The saved size, in box units (see [DecorArt.visibleScale]). It may exceed
  /// [kMaxDecorSize] for padded PNGs. For on-screen sizes use
  /// ShelfDecorController.sizeFor / widthFor.
  double get storedSize =>
      heightFraction ??
          ShelfDims.decorWidthForSlots(slotWidth) /
              aspect /
              ShelfDims.stackSpineMaxWidth;

  double get size =>
      storedSize.clamp(kMinDecorSize, kMaxDecorSize).toDouble();

  double get width => ShelfDims.stackSpineMaxWidth * size * aspect;

  ShelfDecorType get type =>
      builtInDecorById(decorId)?.type ?? ShelfDecorType.custom;

  bool get isCustomContentUri => isContentUri(customImagePath);
  bool get isPhotoContentUri => isContentUri(photoPath);

  ShelfDecorPlacement copyWith({
    String? customImagePath,
    String? photoPath,
    double? heightFraction,
    double? aspectRatio,
  }) =>
      ShelfDecorPlacement(
        id: id,
        decorId: decorId,
        sectionGroupId: sectionGroupId,
        customImagePath: customImagePath ?? this.customImagePath,
        photoPath: photoPath ?? this.photoPath,
        slotWidth: slotWidth,
        heightFraction: heightFraction ?? this.heightFraction,
        aspectRatio: aspectRatio ?? this.aspectRatio,
        name: name,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'decorId': decorId,
    'sectionGroupId': sectionGroupId,
    'customImagePath': customImagePath,
    'photoPath': photoPath,
    'slotWidth': slotWidth,
    'heightFraction': heightFraction,
    'aspectRatio': aspectRatio,
    'name': name,
  };

  /// Returns null for unusable entries; bad optional fields are defaulted.
  static ShelfDecorPlacement? tryFromJson(Object? json) {
    if (json is! Map) return null;
    String? text(String key) {
      final Object? v = json[key];
      return v is String && v.isNotEmpty ? v : null;
    }

    final String? id = text('id');
    final String? decorId = text('decorId');
    if (id == null || decorId == null) return null;
    final ShelfDecorDefinition? def = builtInDecorById(decorId);
    final String? image = text('customImagePath');
    if (def == null && image == null) return null;
    final Object? width = json['slotWidth'];
    double? number(String key) {
      final Object? v = json[key];
      return v is num && v.isFinite && v > 0 ? v.toDouble() : null;
    }

    return ShelfDecorPlacement(
      heightFraction: number('heightFraction'),
      aspectRatio: number('aspectRatio'),
      id: id,
      decorId: decorId,
      sectionGroupId: text('sectionGroupId'),
      customImagePath: image,
      photoPath: text('photoPath'),
      slotWidth: width is num && width.isFinite
          ? width.toInt().clamp(1, 4).toInt()
          : def?.slotWidth ?? 1,
      name: text('name') ?? def?.name ?? 'Decor',
    );
  }
}
