import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../services/native_opencv_service.dart';

class ComicPanelPainter extends CustomPainter {
  final List<ComicPanel> panels;
  final List<ComicBubble> bubbles;
  final int activeIndex;
  final bool showDimming;
  final bool showOutlines;
  final bool showBubbles;
  final double dimmingOpacity;

  ComicPanelPainter({
    required this.panels,
    this.bubbles = const <ComicBubble>[],
    required this.activeIndex,
    this.showDimming = true,
    this.showOutlines = true,
    this.showBubbles = false,
    this.dimmingOpacity = 0.65,
  });

  /// The panel's outline scaled to [size]: its polygon, or its bounding
  /// rectangle when it has fewer than 3 vertices.
  static ui.Path _panelPath(ComicPanel panel, Size size) {
    final ui.Path path = ui.Path();
    final List<Offset> pts = panel.polygon;
    if (pts.length < 3) {
      path.addRect(
        Rect.fromLTWH(
          panel.x * size.width,
          panel.y * size.height,
          panel.width * size.width,
          panel.height * size.height,
        ),
      );
      return path;
    }
    path.moveTo(pts[0].dx * size.width, pts[0].dy * size.height);
    for (int i = 1; i < pts.length; i++) {
      path.lineTo(pts[i].dx * size.width, pts[i].dy * size.height);
    }
    path.close();
    return path;
  }

  /// Where the "#N" badge goes: the polygon vertex closest to the top-left corner
  /// of the panel's bounds (so a diagonal top edge does not leave the badge
  /// floating in the gutter), or the bounds corner itself for a rectangle.
  static Offset _badgeAnchor(ComicPanel panel, Rect bounds, Size size) {
    final List<Offset> pts = panel.polygon;
    if (pts.length < 3) return bounds.topLeft;

    Offset best = Offset(pts[0].dx * size.width, pts[0].dy * size.height);
    double bestDist = (best - bounds.topLeft).distanceSquared;
    for (int i = 1; i < pts.length; i++) {
      final Offset p = Offset(pts[i].dx * size.width, pts[i].dy * size.height);
      final double d = (p - bounds.topLeft).distanceSquared;
      if (d < bestDist) {
        best = p;
        bestDist = d;
      }
    }
    return best;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (panels.isEmpty && (!showBubbles || bubbles.isEmpty)) return;

    // 1. Draw dimming overlay only if enabled
    if (showDimming && activeIndex >= 0 && activeIndex < panels.length) {
      final activePath = _panelPath(panels[activeIndex], size);

      final dimPaint = Paint()
        ..color = Colors.black.withOpacity(dimmingOpacity)
        ..style = PaintingStyle.fill;

      final clearPaint = Paint()
        ..style = PaintingStyle.fill
        ..blendMode = BlendMode.clear;

      canvas.saveLayer(Offset.zero & size, Paint());
      canvas.drawRect(Offset.zero & size, dimPaint);
      // Punch the exact (possibly diagonal) panel shape out of the dimming.
      canvas.drawPath(activePath, clearPaint);
      canvas.restore();
    }

    // 2. Draw panel outlines, badges, and speech bubble overlays only if enabled
    if (showOutlines) {
      final strokePaint = Paint()
        ..color = Colors.yellowAccent
        ..style = PaintingStyle.stroke
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = 3.0;

      final activeStrokePaint = Paint()
        ..color = Colors.cyanAccent
        ..style = PaintingStyle.stroke
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = 4.5;

      // Constituent (pre-merge) rectangles of a merged panel: a different
      // colour and a thinner stroke so they never hide the outer outline.
      final subStrokePaint = Paint()
        ..color = Colors.orangeAccent
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0;

      for (int i = 0; i < panels.length; i++) {
        final panel = panels[i];
        final rect = Rect.fromLTWH(
          panel.x * size.width,
          panel.y * size.height,
          panel.width * size.width,
          panel.height * size.height,
        );
        final panelPath = _panelPath(panel, size);

        final isCurrent = (i == activeIndex && showDimming);
        canvas.drawPath(panelPath, isCurrent ? activeStrokePaint : strokePaint);

        final textSpan = TextSpan(
          text: ' #${i + 1} ',
          style: TextStyle(
            color: Colors.black,
            fontSize: 14,
            fontWeight: FontWeight.bold,
            backgroundColor: isCurrent
                ? Colors.cyanAccent
                : Colors.yellowAccent,
          ),
        );

        final textPainter = TextPainter(
          text: textSpan,
          textDirection: TextDirection.ltr,
        )..layout();

        final badge = _badgeAnchor(panel, rect, size);
        textPainter.paint(canvas, Offset(badge.dx + 4, badge.dy + 4));

        // 3. Merged sub-panels, labelled #<outer>.<n>. Outline only: the outer
        // panel stays the single camera stop.
        for (int k = 0; k < panel.mergedSubPanels.length; k++) {
          final sub = panel.mergedSubPanels[k];
          final subRect = Rect.fromLTWH(
            sub.left * size.width,
            sub.top * size.height,
            sub.width * size.width,
            sub.height * size.height,
          );
          canvas.drawRect(subRect, subStrokePaint);

          final subPainter = TextPainter(
            text: TextSpan(
              text: ' #${i + 1}.${k + 1} ',
              style: const TextStyle(
                color: Colors.black,
                fontSize: 11,
                fontWeight: FontWeight.bold,
                backgroundColor: Colors.orangeAccent,
              ),
            ),
            textDirection: TextDirection.ltr,
          )..layout();

          // Bottom-left corner, so it never sits on the outer "#n" badge at
          // the top-left of the outer box.
          subPainter.paint(
            canvas,
            Offset(subRect.left + 3, subRect.bottom - subPainter.height - 3),
          );
        }
      }

    }

        // 4. Detected speech bubbles & panel ownership badges (B1 · P1, etc.)
        if (showBubbles && bubbles.isNotEmpty) {
          final ownedBubblePaint = Paint()
            ..color = Colors.lightGreenAccent
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.2;

        final unownedBubblePaint = Paint()
          ..color = Colors.pinkAccent
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2;

        for (int b = 0; b < bubbles.length; b++) {
          final ComicBubble bubble = bubbles[b];
          final Rect bRect = Rect.fromLTWH(
            bubble.bounds.left * size.width,
            bubble.bounds.top * size.height,
            bubble.bounds.width * size.width,
            bubble.bounds.height * size.height,
          );
          final bool isOwned =
              bubble.ownerPanel >= 0 && bubble.ownerPanel < panels.length;

          canvas.drawRect(
            bRect,
            isOwned ? ownedBubblePaint : unownedBubblePaint,
          );

          final String ownerLabel =
          isOwned ? 'P${bubble.ownerPanel + 1}' : 'Unowned';
          final Color badgeBg =
          isOwned ? Colors.lightGreenAccent : Colors.pinkAccent;

          final TextPainter bubblePainter = TextPainter(
            text: TextSpan(
              text: ' B${b + 1} · $ownerLabel ',
              style: TextStyle(
                color: Colors.black,
                fontSize: 11,
                fontWeight: FontWeight.bold,
                backgroundColor: badgeBg,
              ),
            ),
            textDirection: TextDirection.ltr,
          )..layout();

          // Place badge just above the bubble's top-left corner when space
          // permits so it doesn't obscure dialogue text; otherwise tuck inside.
          final double badgeX = bRect.left.clamp(
            0.0,
            (size.width - bubblePainter.width).clamp(0.0, double.infinity),
          );
          final double aboveY = bRect.top - bubblePainter.height - 2.0;
          final double badgeY = aboveY >= 0.0
              ? aboveY
              : (bRect.top + 2.0).clamp(
            0.0,
            (size.height - bubblePainter.height).clamp(
              0.0,
              double.infinity,
            ),
          );

          bubblePainter.paint(canvas, Offset(badgeX, badgeY));
        }
        }
  }

  @override
  bool shouldRepaint(covariant ComicPanelPainter oldDelegate) {
    return oldDelegate.panels != panels ||
        oldDelegate.bubbles != bubbles ||
        oldDelegate.activeIndex != activeIndex ||
        oldDelegate.showDimming != showDimming ||
        oldDelegate.showOutlines != showOutlines ||
        oldDelegate.showBubbles != showBubbles ||
        oldDelegate.dimmingOpacity != dimmingOpacity;
  }
}