#pragma once

// panelshift_internal.h
// Step 1 of the panelshift_core.cpp modularization: shared constants, shared
// structs / aliases and low-level geometry utilities. All code is moved verbatim
// from the former anonymous namespace of panelshift_core.cpp.

#include <opencv2/core.hpp>
#include <opencv2/imgproc.hpp>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <utility>
#include <vector>

namespace panelshift::internal {

// ---- Page-wide base-panel refinement thresholds -----------------------------------
// Outermost screen-parallel edge alignment (align_outermost_screen_sides)
    constexpr int kPageDiagonalNoSnapCount = 5;          // disable page-wide edge/gutter snapping when a page has >= this many diagonal edges
    constexpr float kOuterMarginBandNorm = 0.08f;        // both endpoints of an outermost edge lie within 8% of the screen border
    constexpr double kOuterMaxTiltDeg = 12.0;            // max tilt of an outermost edge relative to its screen border
    constexpr double kOuterMinSpanOverlap = 0.30;        // another panel "lies between" edge and border at >= 30% longitudinal overlap
    constexpr float kOuterBetweenTolNorm = 0.005f;       // slack (page fraction) when testing whether a panel sits between edge and border
    constexpr float kOuterBleedNorm = 0.008f;            // an edge this close to the border already bleeds: it is set flush (0 / width / height)
    constexpr float kOuterClusterNorm = 0.025f;          // outermost edges of one side within 2.5% of each other share one target line
    constexpr double kOuterDiagonalMaxTiltDeg = 35.0;    // max tilt (degrees) of a diagonal outermost edge on a screen edge/corner to align parallel to that border
    constexpr float kOuterDiagonalBandNorm = 0.14f;      // max border distance (page fraction) for the farther endpoint of a diagonal outermost edge when its closer endpoint is within kOuterMarginBandNorm and no neighbor blocks it

// Adjustable panel spacing & parallel gutter alignment
    constexpr float kPanelSpacingNorm = 0.010f;          // ADJUSTABLE: target gutter spacing between parallel panels (0..1 page scale)
    constexpr float kGutterMatchMaxDistNorm = 0.045f;    // max gap/overlap distance to treat two facing edges as a gutter pair
    constexpr double kGutterParallelMaxAngleDeg = 14.0;  // max angle difference between facing edges to make them parallel
    constexpr double kGutterMinSharedSpan = 0.35;        // min longitudinal overlap fraction along the shorter edge
    constexpr double kGutterDiagonalToStraightMaxDeg = 35.0; // max angle difference when a diagonal edge faces a straight (axis-aligned) neighbor edge
    constexpr float kGutterDiagonalMaxDistNorm = 0.085f;     // max gap distance (fraction of min(width, height)) when aligning a diagonal edge to a straight neighbor edge

// Adjustable panel overlap cutting (two priorities, see carve_base_panel_overlaps)
    constexpr double kPanelOverlapCutThreshold = 0.012;  // ADJUSTABLE: min overlap area fraction (of smaller panel) before cutting
    constexpr double kInsideOverlapRatio = 0.90;         // a panel is "completely inside" another when >= 90% of it overlaps ...
    constexpr double kInsideAreaRatio = 1.25;            // ... and the other panel is more than 1.25x its area
    constexpr double kIrregularityTie = 0.03;            // irregularity scores within this of each other = tie (smaller panel yields)
    constexpr double kYieldBleedTie = 0.02;              // Priority 2: bleed (or lost-area) fractions within this of each other = tie -> shape_irregularity / area decide
    constexpr double kYieldBigAreaRatio = 1.15;          // Priority 2: when the larger panel is > 1.15x the smaller one, the LARGER panel yields (the smaller panel cuts through it intact)
    constexpr double kYieldSmallBleedOverride = 0.15;    // Priority 2: ... unless small_bleed - big_bleed (outside its own 160x160 mask) exceeds this -> the smaller (bloated / hallucinated) panel yields
    constexpr double kYieldSmallIrregOverride = 0.25;    // Priority 2: ... or on regular pages, small is much more irregular/jagged than big -> the smaller panel yields
    constexpr double kInteriorHoleMinRemovalRatio = 0.25; // Priority 2: carving panel A by B must remove >= this fraction of their overlap from A's RETR_EXTERNAL outline, else it only punched an interior hole
    constexpr double kMultiCarveMinKeepRatio = 0.15;     // Priority 1 carve may leave as little as 15% of the cut panel
    constexpr double kOverlapGridMaxEdge = 640.0;        // overlap ratios are measured on a grid of at most this many px per edge

// Adjustable thin-excess trimming after a panel cut (see carve_panel_against)
    constexpr float kCutThinExcessMaxThicknessNorm = 0.025f; // ADJUSTABLE: max thickness (fraction of min(width, height)) of a post-cut excess strip to trim
    constexpr float kCutThinExcessMinAspect = 3.0f;          // ADJUSTABLE: min length-to-thickness ratio of a post-cut protrusion to count as thin excess
    constexpr double kCutThinExcessMaxAreaRatio = 0.25;      // ADJUSTABLE: max fraction of the cut panel's area that thin-excess trimming is allowed to remove

// Cut-panel clean-up (see clean_cut_polygon)
    constexpr float kFirstCutCleanMorphNorm = 0.018f;       // ADJUSTABLE: morphological closing/opening kernel fraction (of min(width, height))
    constexpr double kFirstCutSimplifyEpsilonNorm = 0.008;  // ADJUSTABLE: Douglas-Peucker epsilon fraction (of min(width, height))
    constexpr double kFirstCutCollinearDeg = 14.0;          // ADJUSTABLE: merge consecutive edges on a cut panel with turn angle < this (degrees)
    constexpr double kFirstCutMinEdgeNorm = 0.025;          // ADJUSTABLE: a cut-panel edge shorter than this x min(width, height) is merged away
    constexpr double kCutOrthoSnapDeg = 25.0;               // ADJUSTABLE: regular pages - a cut-panel edge within this of horizontal / vertical snaps to exact axis
    constexpr double kCutOrthoChamferMaxLenNorm = 0.045;    // ADJUSTABLE: regular pages - a remaining diagonal edge up to this x min(width, height) becomes ONE axis-aligned corner
    constexpr double kCutOrthoMaxShiftNorm = 0.08;          // safety guard: orthogonalisation may move a vertex at most this x min(width, height) ...
    constexpr double kCutOrthoMaxAreaChange = 0.15;         // ... and may change the polygon area by at most this fraction
    constexpr double kCutRescueMinRectAreaRatio = 0.60;     // Priority 2 rescue rectangle must keep >= 60% of the carved polygon's area

// Post-cut residual straightening (regular pages only, see straighten_cut_residual_edges)
    constexpr double kPostCutResidualSnapDeg = 8.0;         // edges tilted <= this off an axis after a cut snap onto it (> kAxisSnapDegrees, far below a real diagonal)

// Two-sided corner outward snap (see snap_corner_two_sided)
    constexpr double kCornerSnapMaxLegNorm = 0.10;          // each leg of the filled corner triangle <= this x min(width, height)
    constexpr double kCornerSnapMaxGrowth = 1.25;           // the snapped panel may grow by at most 25%
    constexpr double kCornerSnapBBoxTolPx = 2.5;            // the filled corner must be a bounding-box corner of the panel

// Irregular cut panel -> ONE regular rectangle (see simplify_irregular_cut_to_single_rect)
    constexpr double kCutRectTriggerIrregularity = 0.45;
    constexpr int kCutRectTriggerMaxVertices = 6;
    constexpr double kCutRectTriggerMinSolidity = 0.72;
    constexpr double kCutEncapsulateFullPageRatio = 0.50;
    constexpr float kCutNeighborClusterGapNorm = 0.030f;

// Safety guards of the refinement passes
    constexpr float kGutterMaxCornerShiftNorm = 0.12f;
    constexpr double kGutterMinAreaRatio = 0.50;
    constexpr double kGutterMaxAreaRatio = 2.00;
    constexpr double kCarveMinKeepRatio = 0.30;

// 3-side-flush duplicate sub-panel merge (see merge_three_sided_duplicate_panels)
    constexpr double kDupMinAreaRatio = 1.15;            // the larger panel must be > 1.15x the area of the smaller one
    constexpr double kDupMinContainment = 0.88;          // >= 88% of the smaller panel must lie inside the larger one
    constexpr double kDupSideTolNorm = 0.022;            // a bounding-box side is "flush" within this x min(width, height)
    constexpr int kDupMinFlushSides = 3;                 // >= 3 of 4 bounding-box sides must be flush (2 = true nested / inset panel, kept)
    constexpr double kDupSideSpanMin = 0.85;             // a flush side must be filled by the smaller panel along >= 85% of the shared extent

// Panel border trimming (see trim_panel_border_outlines; runs on final_polys in Pass 4)
    constexpr float kBorderTrimMaxBandNorm = 0.055f;     // was 0.035f (~10-16 px on 640p)
    constexpr float kBorderTrimMaxFrameNorm = 0.022f;    // was 0.015f
    constexpr int kBorderTrimWhiteMinLuma = 215;         // was 235 (catches off-white/JPEG gutters)
    constexpr int kBorderTrimBlackMaxLuma = 65;          // was 30 (catches anti-aliased dark ink lines)
    constexpr double kBorderTrimLineUniformRatio = 0.85; // was 0.92 (tolerates slight corner/halftone noise)
    constexpr double kBorderTrimMinKeepAreaRatio = 0.78;

// Smart outward border retracing (see trim_panel_border_outlines, Phase 2)
    constexpr float kBorderExpandMaxShiftNorm = 0.07f;     // max outward corner / edge expansion, as a fraction of min(width, height)
    constexpr double kBorderExpandMaxAreaGrowth = 1.20;    // max area ratio allowed after outward border retracing
    constexpr double kBorderExpandMinWhiteSupport = 0.85;  // min fraction of white gutter pixels backing the traced black frame line

// Model input edge
    constexpr int kInputSize = 640;

// ---- yolov8n_panels_bubbles_seg.onnx output contract --------------------------
    constexpr int kNumClasses = 2;
    constexpr int kMaskCoeffs = 32;
    constexpr int kProtoSize = 160;
    constexpr int kDetRows = 4 + kNumClasses + kMaskCoeffs;  // 38
    constexpr int kCoeffRow0 = 4 + kNumClasses;              // 6

// ---- Thresholds ---------------------------------------------------------------
    constexpr float kConfThreshold = 0.45f;
    constexpr float kBubbleConfThreshold = 0.15f;
    constexpr float kNmsThreshold = 0.45f;
    constexpr float kBubbleNmsThreshold = 0.50f;
    constexpr int kMaxPanels = 30;
    constexpr int kMaxBubbles = 64;
    constexpr float kMaskThreshold = 0.5f;

// ---- Speech-bubble / text-box ownership ---------------------------------------
    constexpr float kBubbleOwnerMaxPanelRatio = 1.25f;
    constexpr float kBubbleOwnerMinInside = 0.18f;
    constexpr int kBubbleOwnerDominance = 2;
    constexpr int kBubbleGutterKernel = 5;
    constexpr float kBubbleAboveBonus = 1.0f;
    constexpr float kBubbleGutterMinContact = 12.0f;
    constexpr float kBubbleGutterDominance = 1.5f;

// ---- Tail tie-breaker (bubble split ~50/50 between two panels) ------------------
    constexpr int kTailMinOverlapPixels = 3;
    constexpr float kTailMinCombinedOverlap = 0.25f;
    constexpr float kTailKernelScale = 1.1f;
    constexpr float kTailTipMinRadiusScale = 1.15f;
    constexpr int kTailTipBonus = 4;

// ---- Parallel whole-side extension of panel + owned bubbles --------------------
    constexpr double kExtensionSimplifyEpsilonPx = 2.0;
    constexpr double kExtensionSpanSlack = 0.15;
    constexpr double kExtensionNeighborMaxOverlap = 0.25;
    constexpr int kExtensionOffsetSearchIters = 12;
    constexpr double kExtensionMinOffsetPx = 1.0;
    constexpr double kExtensionOuterSideTolPx = 2.5;
    constexpr double kExtensionMinSideNorm = 0.02;
    constexpr double kExtensionCornerMinSin = 0.20;
    constexpr double kExtensionNeighborParallelMaxDeg = 35.0;
    constexpr double kExtensionNeighborMinSpan = 0.25;
    constexpr double kExtensionScreenParallelMaxDeg = 35.0;
    constexpr double kExtensionScreenFlushSnapNorm = 0.012;
    constexpr double kExtensionScreenSnapPx = 2.0;
    constexpr double kHullApproxRatio = 0.015;

// ---- Full-wall line shifting of bubble-protruding panel walls (see extrude_bubble_sides) ----
    constexpr double kProtrudeMinPx = 1.0;               // a bubble protrudes past a wall when its farthest point projects > this px along the wall's outward normal
    constexpr double kProtrudedSlantMinDeg = 4.0;        // a wall slanted more than this vs. its opposite wall counts as bubble-distorted (> kAxisSnapDegrees)
    constexpr double kProtrudedMatchMaxDeg = 6.0;        // neighbor edge <-> flagged segment: max angle between the two lines
    constexpr double kProtrudedMatchTolNorm = 0.006;     // neighbor edge <-> flagged segment: max line distance (x min(width, height), at least 3 px)
    constexpr double kExtensionBoundsMarginPx = 2.0;     // intersections must stay inside bbox(union(panel, owned bubbles)) + this margin
    constexpr double kBubbleCoverTolPx = 1.0;            // an owned-bubble point counts as covered when it is at most this far outside the polygon
    constexpr int kExtensionMaxRepairRounds = 8;         // build / validate / coverage-repair rounds per panel

// ---- Panel polygon geometry ---------------------------------------------------
    constexpr double kQuadSearchMinRatio = 0.002;
    constexpr double kQuadSearchMaxRatio = 0.15;
    constexpr int kQuadSearchIterations = 20;
    constexpr double kQuadMinAreaRatio = 0.85;
    constexpr double kTriangleMinAreaRatio = 0.96;
    constexpr double kAxisSnapDegrees = 3.5;
    constexpr double kRectSnapMinRectangularity = 0.95;
    constexpr double kRectSnapMaxDriftNorm = 0.018;
    constexpr int kBoxClampMarginPx = 2;
    constexpr double kSimplifyRatioStep = 0.005;
    constexpr double kSimplifyRatioCap = 0.08;

    constexpr double kMinSolidityWithBubbles = 0.35;
    constexpr size_t kMaxHullVertices = 6;

// ---- Panel geometry filter (normalised 0..1 page coordinates) -----------------
    constexpr float kMinPanelWidth = 0.06f;
    constexpr float kMinPanelHeight = 0.05f;
    constexpr float kMinPanelArea = 0.008f;
    constexpr float kMaxPanelAspect = 12.0f;
    constexpr float kEdgeBandLow = 0.02f;
    constexpr float kEdgeBandHigh = 0.98f;
    constexpr float kEdgeMinWidth = 0.09f;
    constexpr float kEdgeMinHeight = 0.07f;

// ---- Post-processing switches -------------------------------------------------
    constexpr bool kCutReadingOrder = true;

// ---- Limits & platform --------------------------------------------------------
    constexpr int kMaxImageEdge = 16384;
    constexpr int kMaxAnchors = 100000;
    constexpr bool kSwapRB = false;
    constexpr int kDnnThreads = 4;

// ---- Second-stage high-resolution per-panel bubble pass (see panel_bubble_crop.h) ----
// Phase 1: every finalized panel is cropped from the full-resolution frame (tiled when extra
// wide / tall), run through the SAME model at 640x640 and its bubble boxes are mapped back to page
// pixels. None of these constants touch panel detection, carving, extrusion or panel ordering.
    constexpr bool kEnablePanelBubbleStage = true;       // master switch: false = legacy bubble output only
    constexpr float kCropBubbleConfThreshold = 0.25f;    // crop pass sees crisp pixels: stricter than kBubbleConfThreshold (fewer false positives)
    constexpr float kCropBubbleMaxAreaFrac = 0.80f;      // a bubble box may cover at most this fraction of its tile
    constexpr int kCropMinSidePx = 48;                   // panels with a bounding-box side below this are not cropped
    constexpr float kCropPadNorm = 0.02f;                // crop padding = this x the panel's longer side (bubbles / tails bleed past borders) ...
    constexpr int kCropMinPadPx = 6;                     // ... but at least this many px
    constexpr double kCropMinGain = 1.65;                // skip a crop that is not sampled >= 1.15x finer than the full-page pass (covers "one panel == whole page")
    constexpr double kTileAspectTrigger = 1.85;           // a crop whose long/short side ratio exceeds this is tiled along its long side
    constexpr double kTileTargetAspect = 1.35;           // desired tile long/short ratio (near-square: little stretch at 640x640)
    constexpr double kTileOverlapFrac = 0.25;            // neighbouring tiles overlap by this fraction of a tile
    constexpr int kMaxTilesPerPanel = 3;
    constexpr int kMaxCropInferences = 4;               // hard cap of extra forward passes per page (mobile CPU budget)
    constexpr float kSeamTouch640 = 4.0f;                // a box within this many model px of an interior tile seam is a seam fragment
    constexpr float kSeamScorePenalty = 0.6f;            // seam fragments rank lower in dedup so whole bubbles from the neighbouring tile win
    constexpr double kSeamMergeGapPx = 6.0;              // seam fragments of one bubble from adjacent tiles are re-joined within this gap ...
    constexpr double kSeamMergeMinCrossOverlap = 0.60;   // ... when they overlap >= 60% across the seam direction
    constexpr float kBubbleDedupIoU = 0.45f;             // cross-tile / cross-pass NMS: IoU above this = same bubble
    constexpr float kBubbleDedupContain = 0.75f;         // ... or >= 75% of the smaller box lies inside an already kept one
    constexpr float kFullPageKeepScore = 0.40f;          // full-page (low-res) bubble inside a successfully cropped panel survives only with at least this score
    constexpr int kMinBubbleSidePx = 8;                  // page-pixel side below this = noise
    constexpr float kBubbleOwnerPanelMinInside = 0.30f;  // owner panel must contain >= 30% of the bubble box
    constexpr float kBubbleOwnerGutterReachNorm = 0.03f; // gutter fallback: bubble centre within this x min(width, height) of a panel outline
    constexpr float kBubbleOwnerUniqueMarginPx = 2.0f;   // gutter fallback: nearest panel must beat the runner-up by this many px

// ---- Shared aliases and structs -----------------------------------------------
    using Polygon = std::vector<cv::Point2f>;

    inline float clamp01(float v) { return std::max(0.0f, std::min(1.0f, v)); }
    inline int clampi(int v, int lo, int hi) { return std::max(lo, std::min(hi, v)); }

    struct BubbleMask {
        cv::Mat mask160;
        int pixels;
        cv::Rect2d box640;
    };

    struct FusionScratch {
        cv::Mat full;
        cv::Mat bin;
        cv::Mat base_canvas;
    };

    // A panel wall (page pixel coordinates) that is bubble-distorted: an owned bubble protrudes past
    // it, it was already shifted by Pass 3, or it is slanted against its opposite wall.
    struct ProtrudedSegment {
        cv::Point2d a;
        cv::Point2d b;
    };

    struct NeighborPanel {
        const cv::Mat* mask160;
        int pixels;
        cv::Rect2d box640;
        const std::vector<cv::Point>* poly;
        // Bubble-distorted walls of this neighbor (matched geometrically against *poly's edges, so the
        // flags survive the neighbor being extruded). nullptr = none known.
        const std::vector<ProtrudedSegment>* protruded = nullptr;
    };

    struct OverlapGrid {
        double scale = 1.0;
        cv::Size size;
        std::vector<cv::Mat> masks;
        std::vector<cv::Rect> boxes;
        std::vector<double> areas;
        cv::Mat tmp;

        void init(size_t count, int width, int height) {
            scale = std::min(1.0, kOverlapGridMaxEdge / static_cast<double>(std::max(width, height)));
            size = cv::Size(std::max(1, cvRound(static_cast<double>(width) * scale)),
                            std::max(1, cvRound(static_cast<double>(height) * scale)));
            masks.assign(count, cv::Mat());
            boxes.assign(count, cv::Rect());
            areas.assign(count, 0.0);
        }

        void append(const std::vector<cv::Point>& poly) {
            masks.emplace_back();
            boxes.emplace_back();
            areas.push_back(0.0);
            set(masks.size() - 1, poly);
        }

        void set(size_t i, const std::vector<cv::Point>& poly) {
            masks[i].create(size, CV_8U);
            masks[i].setTo(cv::Scalar(0));
            boxes[i] = cv::Rect();
            areas[i] = 0.0;
            if (poly.size() < 3) return;

            std::vector<cv::Point> pts;
            pts.reserve(poly.size());
            for (const cv::Point& p : poly) {
                pts.push_back(cv::Point(clampi(cvRound(static_cast<double>(p.x) * scale), 0, size.width),
                                        clampi(cvRound(static_cast<double>(p.y) * scale), 0, size.height)));
            }
            const cv::Point* data = pts.data();
            const int npts = static_cast<int>(pts.size());
            cv::fillPoly(masks[i], &data, &npts, 1, cv::Scalar(255));
            areas[i] = static_cast<double>(cv::countNonZero(masks[i]));
            boxes[i] = cv::boundingRect(pts) & cv::Rect(0, 0, size.width, size.height);
        }

        double overlap(size_t i, size_t j) {
            const cv::Rect r = boxes[i] & boxes[j];
            if (r.empty()) return 0.0;
            cv::bitwise_and(masks[i](r), masks[j](r), tmp);
            return static_cast<double>(cv::countNonZero(tmp));
        }
    };

    struct CutRectLog {
        std::vector<size_t> replaced;
        std::vector<size_t> ngon_fallback;
        std::vector<size_t> cut_panels;
        bool had_priority1_cut = false;
    };

// ---- Low-level shared utilities ------------------------------------------------
    inline bool unit_vector(const cv::Point2d& v, cv::Point2d& out) {
        const double len = std::sqrt(v.dot(v));
        if (!(len > 1e-9)) return false;
        out = cv::Point2d(v.x / len, v.y / len);
        return true;
    }

    inline void snap_direction_to_axis(cv::Point2d& t) {
        constexpr double kRadToDeg = 180.0 / 3.14159265358979323846;
        const double ang = std::atan2(std::fabs(t.y), std::fabs(t.x)) * kRadToDeg;
        if (ang <= kAxisSnapDegrees) {
            t = cv::Point2d(t.x >= 0.0 ? 1.0 : -1.0, 0.0);
        } else if (90.0 - ang <= kAxisSnapDegrees) {
            t = cv::Point2d(0.0, t.y >= 0.0 ? 1.0 : -1.0);
        }
    }

    inline bool line_intersection(const cv::Point2d& p0, const cv::Point2d& t0,
                                  const cv::Point2d& p1, const cv::Point2d& t1, cv::Point2d& out) {
        const double cross = t0.x * t1.y - t0.y * t1.x;
        if (std::fabs(cross) < 1e-3) return false;
        const cv::Point2d d = p1 - p0;
        const double s = (d.x * t1.y - d.y * t1.x) / cross;
        out = cv::Point2d(p0.x + s * t0.x, p0.y + s * t0.y);
        return true;
    }

    inline double polygon_area2(const std::vector<cv::Point2d>& v) {
        double area2 = 0.0;
        for (size_t i = 0; i < v.size(); ++i) {
            const cv::Point2d& a = v[i];
            const cv::Point2d& b = v[(i + 1) % v.size()];
            area2 += a.x * b.y - b.x * a.y;
        }
        return area2;
    }

    inline bool is_axis_aligned_edge(const cv::Point2d& a, const cv::Point2d& b,
                                     int width, int height) {
        constexpr double kRadToDeg = 180.0 / 3.14159265358979323846;
        const double dx = std::fabs(b.x - a.x);
        const double dy = std::fabs(b.y - a.y);
        if (dx == 0.0 && dy == 0.0) return false;
        const double angle_deg = std::atan2(dy, dx) * kRadToDeg;
        if (std::min(angle_deg, 90.0 - angle_deg) > kAxisSnapDegrees) return false;
        const double drift = (angle_deg < 45.0) ? dy : dx;
        const double max_drift_px =
                kRectSnapMaxDriftNorm * static_cast<double>(std::max(1, std::min(width, height)));
        return drift <= max_drift_px;
    }

    inline cv::Rect scaled_box_rect(const cv::Rect2d& box640, int width, int height, int pad_x, int pad_y) {
        const double sx = static_cast<double>(width) / static_cast<double>(kInputSize);
        const double sy = static_cast<double>(height) / static_cast<double>(kInputSize);
        const int x0 = clampi(static_cast<int>(std::floor(box640.x * sx)) - pad_x, 0, width);
        const int y0 = clampi(static_cast<int>(std::floor(box640.y * sy)) - pad_y, 0, height);
        const int x1 = clampi(static_cast<int>(std::ceil((box640.x + box640.width) * sx)) + pad_x, 0, width);
        const int y1 = clampi(static_cast<int>(std::ceil((box640.y + box640.height) * sy)) + pad_y, 0, height);
        if (x1 <= x0 || y1 <= y0) return cv::Rect();
        return cv::Rect(x0, y0, x1 - x0, y1 - y0);
    }

    inline std::vector<cv::Point> rect_corners(const cv::Rect& r) {
        return std::vector<cv::Point>{cv::Point(r.x, r.y), cv::Point(r.x + r.width, r.y),
                                      cv::Point(r.x + r.width, r.y + r.height),
                                      cv::Point(r.x, r.y + r.height)};
    }

    inline void raster_polygon(cv::Mat& mask, const std::vector<cv::Point>& poly, const cv::Point& origin) {
        const cv::Point* pts = poly.data();
        const int npts = static_cast<int>(poly.size());
        cv::fillPoly(mask, &pts, &npts, 1, cv::Scalar(255), cv::LINE_8, 0,
                     cv::Point(-origin.x, -origin.y));
    }

    inline const std::vector<cv::Point>* largest_contour(
            const std::vector<std::vector<cv::Point>>& contours) {
        const std::vector<cv::Point>* largest = nullptr;
        double largest_area = 0.0;
        for (const std::vector<cv::Point>& cnt : contours) {
            const double a = cv::contourArea(cnt);
            if (a > largest_area) {
                largest_area = a;
                largest = &cnt;
            }
        }
        return largest;
    }

    inline bool is_valid_panel_bounds(float x, float y, float w, float h) {
        if (!std::isfinite(x) || !std::isfinite(y) || !std::isfinite(w) || !std::isfinite(h)) return false;
        if (!(w > 0.0f) || !(h > 0.0f)) return false;

        if (w < kMinPanelWidth) return false;
        if (h < kMinPanelHeight) return false;
        if (w * h < kMinPanelArea) return false;
        if ((w / h) > kMaxPanelAspect || (h / w) > kMaxPanelAspect) return false;

        if ((x <= kEdgeBandLow || (x + w) >= kEdgeBandHigh) && w < kEdgeMinWidth) return false;
        if ((y <= kEdgeBandLow || (y + h) >= kEdgeBandHigh) && h < kEdgeMinHeight) return false;
        return true;
    }

    inline bool polygon_bounds(const Polygon& poly, float& x, float& y, float& w, float& h) {
        if (poly.empty()) return false;
        float min_x = 1.0f, min_y = 1.0f, max_x = 0.0f, max_y = 0.0f;
        for (const cv::Point2f& p : poly) {
            min_x = std::min(min_x, p.x);
            min_y = std::min(min_y, p.y);
            max_x = std::max(max_x, p.x);
            max_y = std::max(max_y, p.y);
        }
        x = min_x;
        y = min_y;
        w = max_x - min_x;
        h = max_y - min_y;
        return true;
    }

    inline void normalize_polygon(const std::vector<cv::Point>& poly, int width, int height, Polygon& out) {
        out.clear();
        const float inv_w = 1.0f / static_cast<float>(width);
        const float inv_h = 1.0f / static_cast<float>(height);
        out.reserve(poly.size());
        for (const cv::Point& p : poly) {
            out.push_back(cv::Point2f(clamp01(static_cast<float>(p.x) * inv_w),
                                      clamp01(static_cast<float>(p.y) * inv_h)));
        }
    }

    inline bool is_completely_inside(double area_a, double area_b, double overlap_area) {
        const double small_area = std::min(area_a, area_b);
        const double big_area = std::max(area_a, area_b);
        return overlap_area >= kInsideOverlapRatio * small_area && big_area > kInsideAreaRatio * small_area;
    }

    inline bool is_inset_panel_pair(const std::vector<cv::Point>& poly_a,
                             const std::vector<cv::Point>& poly_b) {
        if (poly_a.size() < 3 || poly_b.size() < 3) return false;
        const cv::Rect box_a = cv::boundingRect(poly_a);
        const cv::Rect box_b = cv::boundingRect(poly_b);
        const cv::Rect inter = box_a & box_b;
        if (inter.empty()) return false;

        const double area_a = std::fabs(cv::contourArea(poly_a));
        const double area_b = std::fabs(cv::contourArea(poly_b));
        if (!(area_a > 0.0) || !(area_b > 0.0)) return false;

        const double small_area = std::min(area_a, area_b);
        const double big_area = std::max(area_a, area_b);
        if (!(big_area > kInsideAreaRatio * small_area)) return false;
        if (static_cast<double>(inter.area()) < kInsideOverlapRatio * small_area) return false;

        const cv::Rect roi = inter;
        cv::Mat mask_a(roi.size(), CV_8U, cv::Scalar(0));
        cv::Mat mask_b(roi.size(), CV_8U, cv::Scalar(0));
        const cv::Point* pa = poly_a.data();
        const cv::Point* pb = poly_b.data();
        const int na = static_cast<int>(poly_a.size());
        const int nb = static_cast<int>(poly_b.size());
        cv::fillPoly(mask_a, &pa, &na, 1, cv::Scalar(255), cv::LINE_8, 0, -roi.tl());
        cv::fillPoly(mask_b, &pb, &nb, 1, cv::Scalar(255), cv::LINE_8, 0, -roi.tl());

        cv::Mat both;
        cv::bitwise_and(mask_a, mask_b, both);
        return is_completely_inside(area_a, area_b, static_cast<double>(cv::countNonZero(both)));
    }

    inline int gutter_clear_px(int width, int height) {
        const double dim = static_cast<double>(std::min(width, height));
        return std::max(1, static_cast<int>(std::lround(static_cast<double>(kPanelSpacingNorm) * dim)) - 1);
    }

    inline long long neighbor_contact_px(const std::vector<std::vector<cv::Point>>& polys,
                                  const std::vector<char>& dropped, size_t self,
                                  const std::vector<cv::Point>& poly, int clear_px, int width,
                                  int height) {
        if (poly.size() < 3) return 0;
        const cv::Rect page_rect(0, 0, width, height);
        const cv::Rect pb = cv::boundingRect(poly);
        const cv::Rect grown = cv::Rect(pb.x - clear_px - 1, pb.y - clear_px - 1,
                                        pb.width + 2 * clear_px + 2, pb.height + 2 * clear_px + 2) & page_rect;
        if (grown.empty()) return 0;

        cv::Mat self_mask(grown.size(), CV_8U, cv::Scalar(0));
        raster_polygon(self_mask, poly, grown.tl());
        if (clear_px > 0) {
            cv::dilate(self_mask, self_mask,
                       cv::getStructuringElement(cv::MORPH_RECT, cv::Size(2 * clear_px + 1, 2 * clear_px + 1)));
        }
        long long total = 0;
        cv::Mat nb_mask, hit;
        for (size_t q = 0; q < polys.size(); ++q) {
            if (q == self || (q < dropped.size() && dropped[q]) || polys[q].size() < 3) continue;
            if ((grown & cv::boundingRect(polys[q])).empty()) continue;
            nb_mask.create(grown.size(), CV_8U);
            nb_mask.setTo(cv::Scalar(0));
            raster_polygon(nb_mask, polys[q], grown.tl());
            cv::bitwise_and(nb_mask, self_mask, hit);
            total += cv::countNonZero(hit);
        }
        return total;
    }

}  // namespace panelshift::internal
