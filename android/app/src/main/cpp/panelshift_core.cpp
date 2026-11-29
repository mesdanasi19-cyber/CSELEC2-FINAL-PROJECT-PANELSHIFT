#include <opencv2/core.hpp>
#include <opencv2/imgproc.hpp>
#include <opencv2/dnn.hpp>
#include <jni.h>
#include <android/log.h>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <limits>
#include <memory>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

// panel_postprocess.h: only sort_reading_order() (and the Box / Params types it
// needs) is still used. It orders the segmented panels by their bounding boxes, so
// the order the reader receives is the same as before the segmentation upgrade.
// Preferred layout: keep the header NEXT TO THIS FILE, it is then picked up
// automatically. The old Windows temp-folder path is kept only as a fallback so
// existing builds keep working; it breaks on any other machine / clean checkout,
// so once the header has been moved the #else branch can be deleted.
#if __has_include("panel_postprocess.h")
#include "panel_postprocess.h"
#else
#include "../../../../../../Users/USER/AppData/Local/Temp/panel_postprocess.h"
#endif

#define LOG_TAG "PanelShiftYolo"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

// Build with -DPANELSHIFT_PROFILE to log per-stage timings (ms) and how many
// detections survive each stage, for every page.
#ifdef PANELSHIFT_PROFILE
#define PS_TICK(name) const int64 name = cv::getTickCount()
#define PS_MS(a, b) (static_cast<double>((b) - (a)) * 1000.0 / cv::getTickFrequency())
#define PS_COUNT(name, expr) const size_t name = (expr)
#else
#define PS_TICK(name) ((void)0)
#define PS_COUNT(name, expr) ((void)0)
#endif

// Pipeline (everything runs on the page stretched to 640x640; output polygons are 0..1):
//   resize -> pack CHW blob -> forward -> [1,38,8400] detections + [1,32,160,160] protos
//   -> confidence filter (> kConfThreshold) -> cv::dnn::NMSBoxes -> top kMaxPanels
//   -> thin margin / border strips are rejected (is_valid_panel_bounds) before NMS
//   -> per detection: coeffs (1x32) * protos (32x25600) -> 160x160 logits
//   -> sigmoid INSIDE the detection's own box only -> 160x160 binary mask
//      (all surviving panels AND bubbles are decoded up front)
//   -> every speech bubble / text box is owned by AT MOST ONE panel (two tiers):
//        Tier 1 (interior): the panel that holds the most of it, if >= 12% of the bubble
//          lies inside that panel and no other panel comes within half of its overlap.
//        Tier 2 (gutter / white margin): a bubble still unowned is matched against every
//          panel's mask dilated by a 9x9 ellipse; a bubble floating above a panel (and
//          horizontally over it) gets a 1.35x bonus for that panel, so it attaches to
//          the panel BELOW it. Ownership must still be unambiguous (1.5x runner-up).
//        Tail tie-breaker (Tier 1 leftovers): a bubble split ~50/50 between two panels is
//          given to the panel its TAIL points into (see pick_panel_by_bubble_tail()).
//   -> at PAGE resolution: panel mask -> binarise -> morphological opening (shaves thin
//      character / border protrusion spikes) -> largest contour -> fit_quadrilateral():
//      a 4-vertex polygon (never a false triangle; minAreaRect corners when
//      approxPolyDP jumps from > 4 straight to < 4 vertices). ALL 4 edges are measured:
//      only a quad whose edges are all within 3.5 deg of horizontal / vertical AND that
//      fills its bounding box (>= 95%) snaps to an axis-aligned rectangle (clamped to the
//      panel's NMS box). Anything else keeps its exact irregular 4-vertex outline, only
//      clamped to the page, so diagonal gutters are never bent into kinks.
//   -> PAGE-WIDE refinement of the base panels, BEFORE any bubble is added (four passes):
//        Pass 1  every panel's base outline (above) + align_outermost_screen_sides(): every
//                OUTERMOST screen-bounded edge (tilt <= 12 deg, both endpoints within 8% of the
//                border, no other panel between it and the border) becomes strictly parallel to
//                the border. Edges are NOT pushed out to the border unless they already bleed
//                (<= 0.8%); edges of one side within 2.5% of each other share the length-weighted
//                average line. Corner panels get both outermost sides straightened.
//        Pass 2A parallelize_panel_gutters(): facing edges of neighbouring panels (normals
//                pointing at each other, shared span >= 35%, gap within +-4.5%) become
//                parallel at kPanelSpacingNorm; outermost edges stay fixed, and the outermost
//                alignment is re-applied afterwards.
//        Pass 2B carve_base_panel_overlaps(): two priorities. (1) a panel overlapping >= 2
//                others is cut first, all of them carved out of it; (2) every remaining 1-on-1
//                overlap cuts the more irregular panel against the more regular one. A panel
//                completely inside a single parent is never cut. After every cut, thin excess
//                strips left over by the cut (<= kCutThinExcessMaxThicknessNorm thick, elongated)
//                are trimmed away (see carve_panel_against()). EVERY cut panel (both priorities)
//                is then cleaned (clean_cut_polygon: closing + opening, multi-sided
//                simplification without forcing 4 sides). When the result is still too
//                irregular / too complex / not solid (kCutRectTrigger*) it is NOT dropped: the
//                raw pre-cut panel is encapsulated in ONE rectangle (the whole page when it
//                covers >= kCutEncapsulateFullPageRatio of it), neighbours within
//                kCutNeighborClusterGapNorm of each other are encapsulated together and
//                subtracted, and the largest inscribed rectangle replaces the panel
//                (simplify_irregular_cut_to_single_rect). A cut NEVER creates extra panels.
//                Priority 1 ONLY: when that grouped-neighbour encapsulation leaves no valid
//                rectangle, the panel is still not dropped: its raw pre-cut region minus every
//                INDIVIDUAL neighbour polygon (no clustering, no bounding-rectangle
//                encapsulation) is thin-excess filtered, cleaned (clean_cut_polygon) and kept
//                as its natural N-gon (carve_neighbors_without_encapsulation).
//                A panel is dropped only when neither a valid rectangle nor a valid N-gon fits.
//        Pass 2C post-carve parallelize_panel_gutters() + align_outermost_screen_sides():
//                re-aligns facing edges across both 4-sided and carved N-gon panels after
//                overlap cutting/simplification so carved edges recover strict parallelism.
//        Irregular / diagonal pages (skip_page_snap) run the same passes in a diagonal-preserving
//                mode: outermost alignment uses the straight rule only
//                (align_outermost_screen_sides(..., false)), parallelize_panel_gutters(..., true)
//                never pairs diagonal with straight edges, never axis-snaps a diagonal direction and
//                gives every diagonal gutter the exact kPanelSpacingNorm; a cut panel that still has
//                diagonal edges is never replaced by a rectangle. Regular pages are unaffected.
//   -> Pass 3 (owned speech bubbles / text boxes, with mutual-bubble awareness):
//      no bubble owned: that refined polygon is final. Bubbles owned: every WHOLE panel side
//      an owned bubble (padded detection box) protrudes past is shifted outward, strictly
//      PARALLEL to itself, by the protrusion depth (see extrude_bubble_sides()). Each panel
//      sees the already-extruded polygons (final_polys) of earlier panels so two facing
//      bubbles stop at kPanelSpacingNorm from each other rather than crossing over.
//      The extruded text edge runs strictly PARALLEL to whatever the side faces:
//        * an interior neighbouring panel: the edge runs all the way across any empty space up
//          to the neighbour's kPanelSpacingNorm gutter (or encloses the text parallel to the
//          neighbour's facing edge when it does overlap);
//        * otherwise a screen border (left / right / top / bottom, a single side anywhere along
//          it or several sides at a corner): the edge encloses the text and is NOT pushed across
//          a wide page margin; it only snaps flush onto the border when the text comes within
//          kExtensionScreenFlushSnapNorm of it;
//        * otherwise the side moves parallel to itself.
//      Never a wedge, never a slanted flank, never a stepped / partial-edge notch:
//        * a 4-sided panel is rebuilt by intersecting its consecutive edge lines (shifted
//          lines for protruded sides, original lines for the others), so one, two or more
//          protruded sides (top + right, a corner, ...) always meet at crisp corners;
//        * a carved (> 4 vertex) panel is NOT collapsed to a quad: its own outer sides are
//          found directly on the polygon, each protruded one is drawn as a parallel quad
//          together with the polygon (plus the corner patch between two adjacent protruded
//          outer sides), so the carved notches stay exactly as they were.
//      A shift that would cover > 25% of a neighbouring panel is shortened (binary search) to
//      the largest parallel offset that stays under that limit; it is never narrowed.
//      This is the ONLY stage allowed to overlap neighbouring panels (no cutting after it).
//      Base panel + extensions are rasterised on one canvas -> largest external contour
//      -> approxPolyDP (2 px) -> solidity check (only a badly fragmented shape,
//      solidity < 0.35, collapses to its convex hull simplified to <= 6 vertices)
//   -> sort_reading_order (on the polygons' bounding boxes) -> packed float buffer

namespace {

// ---- Page-wide base-panel refinement thresholds -----------------------------------
// The base panels of the WHOLE page are refined BEFORE any speech bubble is added:
//   1. every OUTERMOST screen-bounded edge is made strictly parallel to the screen border
//      (without being pushed out to the border unless it already bleeds there);
//   2. facing edges of neighbouring panels are made parallel at kPanelSpacingNorm;
//   3. excess overlap is cut out of overlapping base panels (kPanelOverlapCutThreshold),
//      multi-panel overlappers first, then the more irregular panel of every 1-on-1 overlap,
//      followed by a post-carve parallel gutter & screen-edge pass (Pass 2C).
// Owned speech bubbles / text boxes are extruded afterwards and are the ONLY thing allowed
// to overlap a neighbouring panel.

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
    constexpr double kMultiCarveMinKeepRatio = 0.15;     // Priority 1 carve may leave as little as 15% of the cut panel
    constexpr double kOverlapGridMaxEdge = 640.0;        // overlap ratios are measured on a grid of at most this many px per edge

// Adjustable thin-excess trimming after a panel cut (see carve_panel_against)
    constexpr float kCutThinExcessMaxThicknessNorm = 0.025f; // ADJUSTABLE: max thickness (fraction of min(width, height)) of a post-cut excess strip to trim (0 = off; increase to cut thicker excess, decrease to keep thinner strips)
    constexpr float kCutThinExcessMinAspect = 3.0f;          // ADJUSTABLE: min length-to-thickness ratio of a post-cut protrusion to count as thin excess (preserves genuine sharp corners on diagonal/triangular panels)
    constexpr double kCutThinExcessMaxAreaRatio = 0.25;      // ADJUSTABLE: max fraction of the cut panel's area that thin-excess trimming is allowed to remove

// Cut-panel clean-up (see clean_cut_polygon). EVERY panel a Priority 1 / Priority 2 cut changed is
// smoothed and simplified to its natural N-gon (NOT forced to 4 sides) first; whether it is then
// kept as that polygon or turned into rectangle(s) is decided by the kCutRect* limits below.
    constexpr float kFirstCutCleanMorphNorm = 0.018f;       // ADJUSTABLE: morphological closing/opening kernel fraction (of min(width, height)) to smooth jagged cut steps on a cut panel
    constexpr double kFirstCutSimplifyEpsilonNorm = 0.008;  // ADJUSTABLE: Douglas-Peucker epsilon fraction (of min(width, height)) for simplifying a cut polygon
    constexpr double kFirstCutCollinearDeg = 10.0;          // ADJUSTABLE: merge consecutive edges on a cut panel with turn angle < this (degrees)

// Irregular cut panel -> ONE regular rectangle (see simplify_irregular_cut_to_single_rect). A panel
// that a Priority 1 / Priority 2 cut left too irregular is no longer dropped: it is encapsulated
// in a single rectangle, the neighbours (clustered by proximity) are subtracted, and the largest
// axis-aligned rectangle left in the free area (never overlapping another panel) replaces it.
    constexpr double kCutRectTriggerIrregularity = 0.45;    // ADJUSTABLE: if a cut panel's shape_irregularity exceeds this after cleanup, decompose it into regular rectangle(s)
    constexpr int kCutRectTriggerMaxVertices = 6;           // ADJUSTABLE: if a cut panel has more vertices than this after cleanup, decompose it into regular rectangle(s)
    constexpr double kCutRectTriggerMinSolidity = 0.72;     // ADJUSTABLE: if a cut panel's solidity (area / convexHullArea) is below this after cleanup, decompose it into regular rectangle(s)
    constexpr double kCutEncapsulateFullPageRatio = 0.50;   // ADJUSTABLE: if the raw cut panel's bounding box covers >= 50% of the page area, encapsulate it as the whole page before subtracting neighbors
    constexpr float kCutNeighborClusterGapNorm = 0.030f;    // ADJUSTABLE: neighboring panels within this gap (fraction of min(width, height)) are encapsulated together into a single combined rectangle; farther neighbors are encapsulated and subtracted individually

// Safety guards of the two refinement passes (not part of the tuning surface)
    constexpr float kGutterMaxCornerShiftNorm = 0.12f;   // a rebuilt panel corner may move at most this x max(width, height)
    constexpr double kGutterMinAreaRatio = 0.50;         // a parallelised panel must keep 50% ...
    constexpr double kGutterMaxAreaRatio = 2.00;         // ... to 200% of its original area, else it keeps its outline
    constexpr double kCarveMinKeepRatio = 0.30;          // a Priority 2 carve may never leave less than 30% of the yielding panel

// Model input edge. The model is fed the whole page stretched to 640x640 (no
// letterboxing), so normalised output coordinates map 1:1 back onto the page.
    constexpr int kInputSize = 640;

// ---- yolov8n_panels_bubbles_seg.onnx output contract --------------------------
//   detections: [1, 4 + 2 + 32, 8400]  rows 0..3 = cx, cy, w, h (640px space),
//                                      row 4 = comic_panel confidence,
//                                      row 5 = speech_bubble confidence,
//                                      rows 6..37 = 32 mask coefficients
//   prototypes: [1, 32, 160, 160]
    constexpr int kNumClasses = 2;
    constexpr int kMaskCoeffs = 32;
    constexpr int kProtoSize = 160;
    constexpr int kDetRows = 4 + kNumClasses + kMaskCoeffs;  // 38
    constexpr int kCoeffRow0 = 4 + kNumClasses;              // 6

// ---- Thresholds ---------------------------------------------------------------
    constexpr float kConfThreshold = 0.45f;        // comic_panel confidence
    constexpr float kBubbleConfThreshold = 0.45f;  // speech_bubble confidence
    constexpr float kNmsThreshold = 0.45f;         // NMSBoxes IoU threshold
    constexpr int kMaxPanels = 30;                 // hard cap on panels per page
    constexpr int kMaxBubbles = 64;                // hard cap on speech bubbles per page
    constexpr float kMaskThreshold = 0.5f;         // probability a mask pixel needs

// ---- Speech-bubble / text-box ownership ---------------------------------------
// Each bubble is owned by at most ONE panel, decided in two tiers.
//   Tier 1 (interior overlap): the bubble mask overlaps the panel mask itself.
//   Tier 2 (gutter / white margin): a bubble that is still unowned is matched against
//   the panel masks DILATED by a small ellipse, so bubbles floating in the white space
//   next to a panel can still be attached to it.
    constexpr float kBubbleOwnerMaxPanelRatio = 1.25f;  // bubble must have fewer pixels than this x the panel's
    constexpr float kBubbleOwnerMinInside = 0.12f;      // Tier 1: min fraction of the bubble that lies inside the owner
    constexpr int kBubbleOwnerDominance = 2;            // Tier 1: owner overlap must be >= this x the runner-up's
    constexpr int kBubbleGutterKernel = 9;              // Tier 2: 9x9 ellipse in 160x160 space (~5.5% reach)
    constexpr float kBubbleAboveBonus = 1.35f;          // Tier 2: weight for a bubble above (and over) the panel
    constexpr float kBubbleGutterMinContact = 3.0f;     // Tier 2: min weighted contact pixels
    constexpr float kBubbleGutterDominance = 1.5f;      // Tier 2: owner contact must be >= this x the runner-up's

// ---- Tail tie-breaker (bubble split ~50/50 between two panels) ------------------
    constexpr int kTailMinOverlapPixels = 3;            // both candidate panels need >= this many overlap pixels
    constexpr float kTailMinCombinedOverlap = 0.25f;    // overlap(best) + overlap(second) >= this x bubble pixels
    constexpr float kTailKernelScale = 1.1f;            // body opening kernel = 1.1 x the thickest radius (forced odd)
    constexpr float kTailTipMinRadiusScale = 1.15f;     // a tail tip lies farther than this x R_max from the body centre
    constexpr int kTailTipBonus = 4;                    // score bonus when the tail tip (3x3) touches a panel

// ---- Parallel whole-side extension of panel + owned bubbles --------------------
    constexpr double kExtensionSimplifyEpsilonPx = 2.0;  // approxPolyDP epsilon of the panel + extension outline
    constexpr double kExtensionSpanSlack = 0.15;         // a bubble counts for a side within [-0.15 L, 1.15 L] along it
    constexpr double kExtensionNeighborMaxOverlap = 0.25;// a shifted side may cover at most this share of another panel (offset is shortened, never narrowed)
    constexpr int kExtensionOffsetSearchIters = 12;      // binary-search steps that shorten an offset to respect kExtensionNeighborMaxOverlap
    constexpr double kExtensionMinOffsetPx = 1.0;        // a shift smaller than this is dropped
    constexpr double kExtensionOuterSideTolPx = 2.5;     // a polygon edge is an OUTER side when no vertex lies farther than this beyond its line
    constexpr double kExtensionMinSideNorm = 0.02;       // carved (> 4 vertex) polygons: outer edges shorter than this x min(width, height) are chamfer crumbs, not sides
    constexpr double kExtensionCornerMinSin = 0.20;      // corner patch / vertex rebuild: adjacent sides must differ by at least ~11.5 deg
    constexpr double kExtensionNeighborParallelMaxDeg = 35.0;  // max angle difference between a protruded panel side and a facing neighbor edge to align parallel to that neighbor
    constexpr double kExtensionNeighborMinSpan = 0.25;         // min longitudinal span overlap to match a facing neighbor edge
    constexpr double kExtensionScreenParallelMaxDeg = 35.0;    // max angle difference between a protruded panel side and a screen border (left/right/top/bottom) to align parallel to the screen
    constexpr double kExtensionScreenFlushSnapNorm = 0.012;    // if a screen-facing text protrusion comes within 1.2% of the screen border, snap it flush (0 / width / height)
    constexpr double kExtensionScreenSnapPx = 2.0;             // fuse_panel_polygon(): a vertex this close to 0 / width / height is snapped onto the border (contour tracing runs on pixel centres)
    constexpr double kHullApproxRatio = 0.015;           // outer-shape fallback of an irregular polygon

// ---- Panel polygon geometry ---------------------------------------------------
    constexpr double kQuadSearchMinRatio = 0.002;        // fit_quadrilateral(): smallest approxPolyDP epsilon (x perimeter)
    constexpr double kQuadSearchMaxRatio = 0.15;         // ... largest epsilon (x perimeter)
    constexpr int kQuadSearchIterations = 20;            // ... binary-search steps between the two
    constexpr double kQuadMinAreaRatio = 0.85;           // quad area / mask-contour area needed to accept a 4-vertex fit
    constexpr double kTriangleMinAreaRatio = 0.96;       // a 3-vertex fit is only kept if it covers this much of the mask
    constexpr double kAxisSnapDegrees = 3.5;             // EVERY quad edge within this of horizontal / vertical ...
    constexpr double kRectSnapMinRectangularity = 0.95;  // ... AND quad area / bounding-box area >= this = axis-aligned Rect
    constexpr double kRectSnapMaxDriftNorm = 0.018;      // ... AND no edge drifts more than this x min(width, height) end to end (3 deg over 150 px snaps; over 1000+ px it is a real slope / step)
    constexpr int kBoxClampMarginPx = 2;                 // page-pixel margin around the NMS box that clamps the base panel
    constexpr double kSimplifyRatioStep = 0.005;         // simplify_hull(): ratio increment ...
    constexpr double kSimplifyRatioCap = 0.08;           // ... up to this ratio

// Solidity = polygon area / convex hull area. Below the limit the shape is treated as
// badly fragmented and replaced by its convex hull (simplified to <= kMaxHullVertices).
// The limit is deliberately low: a diagonal panel with a bubble attached is legitimately
// concave and must not be turned back into a box.
    constexpr double kMinSolidityWithBubbles = 0.35;
    constexpr size_t kMaxHullVertices = 6;

// ---- Panel geometry filter (normalised 0..1 page coordinates) -----------------
    constexpr float kMinPanelWidth = 0.06f;    // thinner = vertical spine / margin strip
    constexpr float kMinPanelHeight = 0.05f;   // shorter = horizontal header / footer strip
    constexpr float kMinPanelArea = 0.008f;    // smaller = noise sliver
    constexpr float kMaxPanelAspect = 12.0f;   // more extreme = rule line
    constexpr float kEdgeBandLow = 0.02f;      // box touches the page perimeter when x/y <= this
    constexpr float kEdgeBandHigh = 0.98f;     // ... or when x + w / y + h >= this
    constexpr float kEdgeMinWidth = 0.09f;     // a perimeter-hugging box must be at least this wide
    constexpr float kEdgeMinHeight = 0.07f;    // ... and at least this tall
// ---- Post-processing switches -------------------------------------------------
// Reading order. false = row grouping only. true = also split at a clear gap when a
// box spans several rows (see panel_postprocess.h, sort_reading_order()).
    constexpr bool kCutReadingOrder = true;

// ---- Limits & platform --------------------------------------------------------

// Sanity limits for the caller's buffer and the model output. Anything outside
// them is treated as a failure and answered with the full-page fallback.
    constexpr int kMaxImageEdge = 16384;
    constexpr int kMaxAnchors = 100000;

// The pixels handed in are RGB(A) and Ultralytics models expect RGB, so no channel
// swap is needed here. blobFromImage(..., swapRB = true) is only right for a BGR
// cv::Mat (e.g. cv::imread); applied to this RGBA buffer it would feed the network
// BGR. Set to true only if your model was trained on BGR input.
    constexpr bool kSwapRB = false;

// Worker threads OpenCV may use for resize / the DNN CPU backend.
// 4 = one thread per big core on a 4+4 SoC such as the Snapdragon 685 in the
// Honor Pad 9. 0 = leave OpenCV's default.
    constexpr int kDnnThreads = 4;

// ---- Shared state & thread-safety audit ---------------------------------------
// Every object below is read and written ONLY while g_mutex is held:
//  * initYoloModel() and process_comic_panels() both take the lock first;
//  * Net::forward() runs under the lock and its outputs (views into the net's own
//    buffers, valid until the next forward()) are fully consumed before the lock is
//    released. Nothing that points into g_blob / g_small_rgba or the net's outputs
//    ever leaves a locked section; the caller-owned out_buffer is the only thing
//    handed back.
    std::mutex g_mutex;                    // serialises init + inference (Net is not thread-safe)
    std::unique_ptr<cv::dnn::Net> g_net;   // guarded by g_mutex
    std::vector<cv::String> g_out_names;   // net.getUnconnectedOutLayersNames(), guarded by g_mutex

// Buffers reused by every call (always 640x640, so OpenCV never reallocates them
// after warm-up):
//   g_blob        1x3x640x640 float input tensor   4.92 MB
//   g_small_rgba  640x640 RGBA, the resized page    1.64 MB
    cv::Mat g_blob;
    cv::Mat g_small_rgba;

    using Polygon = std::vector<cv::Point2f>;  // normalised 0..1 page coordinates

    inline float clamp01(float v) { return std::max(0.0f, std::min(1.0f, v)); }
    inline int clampi(int v, int lo, int hi) { return std::max(lo, std::min(hi, v)); }

// ---- Packed output layout (process_comic_panels) -------------------------------
//   [ panel_count,
//     vert_count_0, x0, y0, x1, y1, ...,
//     vert_count_1, x0, y0, ... ]
// All coordinates are normalised 0..1; counts are whole numbers stored as float.
// A panel costs 1 + 2 * vert_count floats. Panels that no longer fit in the
// caller's buffer are skipped, so the native side never writes past max_floats
// (this matters on 32-bit armeabi-v7a, where an overrun is a crash, not a glitch).
// Returns the number of panels written; out_buffer[0] always holds the same number.
    int write_panels(float* out_buffer, int max_floats, int max_panels,
                     const std::vector<Polygon>& polygons) {
        if (out_buffer == nullptr || max_floats < 1) return 0;
        out_buffer[0] = 0.0f;

        const size_t capacity = static_cast<size_t>(max_floats);
        size_t pos = 1;
        int count = 0;
        for (const Polygon& poly : polygons) {
            if (count >= max_panels) break;
            if (poly.size() < 3) continue;
            const size_t needed = 1 + 2 * poly.size();
            if (needed > capacity - pos) continue;  // pos <= capacity always holds

            out_buffer[pos++] = static_cast<float>(poly.size());
            for (const cv::Point2f& p : poly) {
                out_buffer[pos++] = p.x;
                out_buffer[pos++] = p.y;
            }
            ++count;
        }
        out_buffer[0] = static_cast<float>(count);
        return count;
    }

// Whole page as a single panel: used for covers / splash pages and whenever
// inference cannot run.
    int write_full_page(float* out_buffer, int max_floats) {
        const std::vector<Polygon> page{
                Polygon{{0.0f, 0.0f}, {1.0f, 0.0f}, {1.0f, 1.0f}, {0.0f, 1.0f}}};
        return write_panels(out_buffer, max_floats, 1, page);
    }

// One image row: RGBA bytes in, three float planes out, scaled to 0..1. This is the
// same arithmetic as blobFromImage (u8 * float(1/255)).
// __restrict tells the compiler the source and the three planes never overlap,
// which is what lets it vectorise the loop (NEON on arm64).
    inline void pack_row(const uint8_t* __restrict src, float* __restrict c0,
                         float* __restrict c1, float* __restrict c2, int n) {
        constexpr float kScale = static_cast<float>(1.0 / 255.0);
        constexpr int kSrc0 = kSwapRB ? 2 : 0;  // source channel for plane 0
        constexpr int kSrc2 = kSwapRB ? 0 : 2;  // source channel for plane 2
        for (int x = 0; x < n; ++x) {
            const uint8_t* p = src + 4 * x;
            c0[x] = static_cast<float>(p[kSrc0]) * kScale;
            c1[x] = static_cast<float>(p[1]) * kScale;
            c2[x] = static_cast<float>(p[kSrc2]) * kScale;
        }
    }

// Packs the 640x640 RGBA thumbnail into the 1x3x640x640 CHW float blob in ONE pass
// and without temporaries (alpha is ignored).
    void pack_input_blob(const cv::Mat& rgba, cv::Mat& blob) {
        constexpr int kPlane = kInputSize * kInputSize;
        const int sizes[4] = {1, 3, kInputSize, kInputSize};
        blob.create(4, sizes, CV_32F);  // no-op once the blob has this shape
        float* const plane0 = reinterpret_cast<float*>(blob.data);
        for (int y = 0; y < kInputSize; ++y) {
            const size_t row = static_cast<size_t>(y) * kInputSize;
            pack_row(rgba.ptr<uint8_t>(y), plane0 + row, plane0 + kPlane + row,
                     plane0 + 2 * kPlane + row, kInputSize);
        }
    }

// Finds the detection tensor (3D) and the prototype tensor (4D) among the net's
// outputs, whatever order they come in, and checks them against the model contract
// above. Detections may also come transposed ([1, 8400, 38]). The pointers refer into
// `outs`, which must outlive their use.
    bool pick_outputs(const std::vector<cv::Mat>& outs, const cv::Mat*& det, const cv::Mat*& proto) {
        det = nullptr;
        proto = nullptr;
        for (const cv::Mat& m : outs) {
            if (m.empty() || m.depth() != CV_32F) continue;
            if (m.dims == 3 && det == nullptr) {
                det = &m;
            } else if (m.dims == 4 && proto == nullptr) {
                proto = &m;
            }
        }
        if (det == nullptr || proto == nullptr) {
            LOGE("Model outputs are not a segmentation pair (outputs=%zu, det=%d, proto=%d). "
                 "Is this really yolov8n_panels_seg.onnx?",
                 outs.size(), det != nullptr, proto != nullptr);
            return false;
        }

        const int d1 = det->size[1];
        const int d2 = det->size[2];
        const bool transposed = d1 > d2;
        const int rows = transposed ? d2 : d1;
        const int cols = transposed ? d1 : d2;
        if (det->size[0] != 1 || rows != kDetRows || cols <= 0 || cols > kMaxAnchors) {
            LOGE("Unexpected detection tensor [%d,%d,%d]; expected [1,%d,N].", det->size[0], d1, d2,
                 kDetRows);
            return false;
        }
        if (proto->size[0] != 1 || proto->size[1] != kMaskCoeffs || proto->size[2] != kProtoSize ||
            proto->size[3] != kProtoSize) {
            LOGE("Unexpected prototype tensor [%d,%d,%d,%d]; expected [1,%d,%d,%d].", proto->size[0],
                 proto->size[1], proto->size[2], proto->size[3], kMaskCoeffs, kProtoSize, kProtoSize);
            return false;
        }
        return true;
    }

// Rectangle fallback for a detection whose mask yields no usable contour: the NMS
// box itself, so a confidently detected panel is never lost.
    void rect_polygon(const cv::Rect2d& box640, Polygon& out) {
        out.clear();
        constexpr float kInv = 1.0f / static_cast<float>(kInputSize);
        const float x0 = clamp01(static_cast<float>(box640.x) * kInv);
        const float y0 = clamp01(static_cast<float>(box640.y) * kInv);
        const float x1 = clamp01(static_cast<float>(box640.x + box640.width) * kInv);
        const float y1 = clamp01(static_cast<float>(box640.y + box640.height) * kInv);
        if (!(x1 > x0) || !(y1 > y0)) return;
        out.push_back(cv::Point2f(x0, y0));
        out.push_back(cv::Point2f(x1, y0));
        out.push_back(cv::Point2f(x1, y1));
        out.push_back(cv::Point2f(x0, y1));
    }

// Decodes one detection's 160x160 binary mask clamped strictly to its NMS box.
    void decode_proto_mask(const cv::Mat& logits, const cv::Rect2d& box640, cv::Mat& mask160) {
        constexpr float kToProto = static_cast<float>(kProtoSize) / static_cast<float>(kInputSize);
        const int mx1 = clampi(static_cast<int>(std::floor(box640.x * kToProto)), 0, kProtoSize);
        const int my1 = clampi(static_cast<int>(std::floor(box640.y * kToProto)), 0, kProtoSize);
        const int mx2 = clampi(static_cast<int>(std::ceil((box640.x + box640.width) * kToProto)), 0, kProtoSize);
        const int my2 = clampi(static_cast<int>(std::ceil((box640.y + box640.height) * kToProto)), 0, kProtoSize);

        mask160.create(kProtoSize, kProtoSize, CV_8U);
        mask160.setTo(cv::Scalar(0));
        const float* lg = logits.ptr<float>(0);
        for (int y = my1; y < my2; ++y) {
            uint8_t* mrow = mask160.ptr<uint8_t>(y);
            const float* lrow = lg + static_cast<size_t>(y) * kProtoSize;
            for (int x = mx1; x < mx2; ++x) {
                const float prob = 1.0f / (1.0f + std::exp(-lrow[x]));
                if (prob > kMaskThreshold) mrow[x] = 255;
            }
        }
    }

// True when a box (normalised 0..1 page coordinates) can be a real comic panel.
// Rejects margin / spine / header / footer strips, noise slivers and rule lines.
    bool is_valid_panel_bounds(float x, float y, float w, float h) {
        if (!std::isfinite(x) || !std::isfinite(y) || !std::isfinite(w) || !std::isfinite(h)) return false;
        if (!(w > 0.0f) || !(h > 0.0f)) return false;

        if (w < kMinPanelWidth) return false;   // vertically thin strip
        if (h < kMinPanelHeight) return false;  // horizontally thin strip
        if (w * h < kMinPanelArea) return false;
        if ((w / h) > kMaxPanelAspect || (h / w) > kMaxPanelAspect) return false;

        // Thin strips hugging the page perimeter.
        if ((x <= kEdgeBandLow || (x + w) >= kEdgeBandHigh) && w < kEdgeMinWidth) return false;
        if ((y <= kEdgeBandLow || (y + h) >= kEdgeBandHigh) && h < kEdgeMinHeight) return false;
        return true;
    }

// Same test for a detection box in 640x640 model space (clamped to the page first).
    bool is_valid_panel_box(const cv::Rect2d& box640) {
        constexpr float kInv = 1.0f / static_cast<float>(kInputSize);
        const float x0 = clamp01(static_cast<float>(box640.x) * kInv);
        const float y0 = clamp01(static_cast<float>(box640.y) * kInv);
        const float x1 = clamp01(static_cast<float>(box640.x + box640.width) * kInv);
        const float y1 = clamp01(static_cast<float>(box640.y + box640.height) * kInv);
        return is_valid_panel_bounds(x0, y0, x1 - x0, y1 - y0);
    }

// Bounding box of a normalised polygon. False for an empty polygon.
    bool polygon_bounds(const Polygon& poly, float& x, float& y, float& w, float& h) {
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

// Largest external contour by area, or nullptr when there is none.
    const std::vector<cv::Point>* largest_contour(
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

// Fits a 4-vertex polygon to a mask contour by searching the approxPolyDP epsilon
// (binary search between kQuadSearchMinRatio and kQuadSearchMaxRatio of the perimeter,
// keeping the SMALLEST epsilon that yields a usable 4-gon, i.e. the most faithful one).
//  * A 4-vertex fit is only usable when its area stays within kQuadMinAreaRatio of the
//    mask area, so a far-too-small / far-too-large quad is never accepted.
//  * quad_out never collapses to a triangle unless the mask itself is genuinely
//    triangular: a 3-vertex fit is only returned when its area covers >= 96% of the
//    mask area.
//  * If approxPolyDP jumps from > 4 vertices straight to < 4 (no usable 4-gon exists),
//    the 4 corners of cv::minAreaRect(contour) are returned instead.
// Returns false (quad_out empty) only for a degenerate / zero-area contour. On success
// quad_out has 4 vertices, or 3 for a genuine triangle.
    bool fit_quadrilateral(const std::vector<cv::Point>& contour, std::vector<cv::Point>& quad_out) {
        quad_out.clear();
        if (contour.size() < 3) return false;
        const double area_base = std::max(1.0, cv::contourArea(contour));
        const double peri = cv::arcLength(contour, true);
        if (!(peri > 0.0) || cv::contourArea(contour) < 1.0) return false;

        std::vector<cv::Point> approx;
        std::vector<cv::Point> best_quad;  // smallest-epsilon accepted 4-vertex fit
        std::vector<cv::Point> triangle;   // a genuinely triangular fit, if one was seen

        const auto consider = [&](double ratio) -> size_t {
            cv::approxPolyDP(contour, approx, ratio * peri, true);
            const size_t n = approx.size();
            if (n == 4) {
                const double qa = cv::contourArea(approx);
                if (qa >= kQuadMinAreaRatio * area_base && qa <= area_base / kQuadMinAreaRatio) {
                    best_quad = approx;
                }
            } else if (n == 3) {
                if (cv::contourArea(approx) / area_base >= kTriangleMinAreaRatio) triangle = approx;
            }
            return n;
        };

        double lo = kQuadSearchMinRatio;
        double hi = kQuadSearchMaxRatio;
        if (consider(lo) > 4) {
            // lo has too many vertices. Only search when hi is simple enough (<= 4).
            if (consider(hi) <= 4) {
                for (int it = 0; it < kQuadSearchIterations && (hi - lo) > 1e-4; ++it) {
                    const double mid = 0.5 * (lo + hi);
                    if (consider(mid) > 4) {
                        lo = mid;  // still too many vertices: simplify harder
                    } else {
                        hi = mid;  // <= 4 vertices: try to stay closer to the mask
                    }
                }
            }
        }

        if (!triangle.empty()) {
            quad_out = triangle;
            return true;
        }
        if (!best_quad.empty()) {
            quad_out = best_quad;
            return true;
        }

        // No usable 4-gon (> 4 jumped straight to < 4 vertices, or the 4-gon did not
        // follow the mask): the 4 corners of the minimum-area rotated rectangle.
        const cv::RotatedRect rr = cv::minAreaRect(contour);
        cv::Point2f pts[4];
        rr.points(pts);
        quad_out.reserve(4);
        for (int i = 0; i < 4; ++i) quad_out.push_back(cv::Point(cvRound(pts[i].x), cvRound(pts[i].y)));
        if (cv::contourArea(quad_out) < 1.0) {
            quad_out.clear();
            return false;
        }
        return true;
    }

// True only for a REAL axis-aligned rectangle: all 4 edges of the quad lie within
// kAxisSnapDegrees of horizontal (0 / 180 deg) or vertical (90 deg), AND the quad fills
// its bounding box (>= kRectSnapMinRectangularity). ONE diagonal edge (a slanted
// gutter, a trapezoid) is enough to return false. Also false when an edge's endpoint
// drift (|y1 - y0| of a horizontal edge, |x1 - x0| of a vertical one) exceeds
// kRectSnapMaxDriftNorm x min(width, height): a small tilt of a normal panel is mask
// jitter and snaps, but the same angle over a full-page-wide edge is a genuine slope /
// step and must keep its quad (snapping it would drag the edge across the gutter).
    bool is_axis_aligned_rectangle(const std::vector<cv::Point>& quad, int width, int height) {
        if (quad.size() != 4) return false;
        const double max_drift_px =
            kRectSnapMaxDriftNorm * static_cast<double>(std::max(1, std::min(width, height)));
        constexpr double kRadToDeg = 180.0 / 3.14159265358979323846;
        for (size_t i = 0; i < 4; ++i) {
            const cv::Point& a = quad[i];
            const cv::Point& b = quad[(i + 1) % 4];
            const double dx = std::fabs(static_cast<double>(b.x) - static_cast<double>(a.x));
            const double dy = std::fabs(static_cast<double>(b.y) - static_cast<double>(a.y));
            if (dx == 0.0 && dy == 0.0) return false;  // degenerate edge
            const double angle = std::atan2(dy, dx) * kRadToDeg;  // 0 = horizontal, 90 = vertical
            if (std::min(angle, 90.0 - angle) > kAxisSnapDegrees) return false;
            const double drift = (angle < 45.0) ? dy : dx;  // perpendicular endpoint offset
            if (drift > max_drift_px) return false;
        }
        const double quad_area = cv::contourArea(quad);
        const double box_area = static_cast<double>(cv::boundingRect(quad).area());
        return quad_area / std::max(1.0, box_area) >= kRectSnapMinRectangularity;
    }

    // One panel lies COMPLETELY inside the other: >= 90% of the smaller one overlaps the larger
// one, and the larger one is more than 1.25x its area.
    bool is_completely_inside(double area_a, double area_b, double overlap_area) {
        const double small_area = std::min(area_a, area_b);
        const double big_area = std::max(area_a, area_b);
        return overlap_area >= kInsideOverlapRatio * small_area && big_area > kInsideAreaRatio * small_area;
    }

    // True when one polygon lies completely inside the other (inset child inside parent).
// Uses bounding-box intersection first for a fast reject, then exact pixel overlap.
    bool is_inset_panel_pair(const std::vector<cv::Point>& poly_a,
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

        const cv::Rect roi = box_a | box_b;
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

// Convex hull (>= 3 points) simplified to at most `max_vertices` vertices: approxPolyDP
// with a growing epsilon; if that cannot get there, the 4-vertex fit of the hull.
// `out` is empty only for a degenerate hull.
    void simplify_hull(const std::vector<cv::Point>& hull, size_t max_vertices,
                       std::vector<cv::Point>& out) {
        out.clear();
        if (hull.size() < 3) return;

        const double peri = cv::arcLength(hull, true);
        double ratio = kHullApproxRatio;
        for (;;) {
            cv::approxPolyDP(hull, out, ratio * peri, true);
            if (out.size() < 3 || out.size() <= max_vertices || ratio >= kSimplifyRatioCap) break;
            ratio = std::min(ratio + kSimplifyRatioStep, kSimplifyRatioCap);
        }
        if (out.size() < 3 || out.size() > max_vertices) {
            std::vector<cv::Point> quad;
            out.clear();
            if (fit_quadrilateral(hull, quad)) out.swap(quad);
        }
    }

// Page-resolution pixel polygon -> normalised, clamped 0..1 polygon.
    void normalize_polygon(const std::vector<cv::Point>& poly, int width, int height, Polygon& out) {
        out.clear();
        const float inv_w = 1.0f / static_cast<float>(width);
        const float inv_h = 1.0f / static_cast<float>(height);
        out.reserve(poly.size());
        for (const cv::Point& p : poly) {
            out.push_back(cv::Point2f(clamp01(static_cast<float>(p.x) * inv_w),
                                      clamp01(static_cast<float>(p.y) * inv_h)));
        }
    }

// A speech bubble / text box detection. The 160x160 mask is only used to decide which
// panel owns the bubble; the polygon stage uses the detection box.
    struct BubbleMask {
        cv::Mat mask160;    // 160x160 binary mask (ownership test)
        int pixels;         // non-zero pixels of mask160
        cv::Rect2d box640;  // detection box in 640x640 model space
    };

// Scratch Mats reused across panels (page-sized, so they are allocated once).
    struct FusionScratch {
        cv::Mat full;          // upscaled mask (intermediate)
        cv::Mat bin;           // thresholded (and opened) panel mask
        cv::Mat base_canvas;   // panel + bubble rectangles, page resolution, CV_8U
    };

// A 640x640-space box scaled to page pixels, grown by (pad_x, pad_y) and clamped to the
// page. Returns an empty Rect when nothing is left of it.
    cv::Rect scaled_box_rect(const cv::Rect2d& box640, int width, int height, int pad_x, int pad_y) {
        const double sx = static_cast<double>(width) / static_cast<double>(kInputSize);
        const double sy = static_cast<double>(height) / static_cast<double>(kInputSize);
        const int x0 = clampi(static_cast<int>(std::floor(box640.x * sx)) - pad_x, 0, width);
        const int y0 = clampi(static_cast<int>(std::floor(box640.y * sy)) - pad_y, 0, height);
        const int x1 = clampi(static_cast<int>(std::ceil((box640.x + box640.width) * sx)) + pad_x, 0, width);
        const int y1 = clampi(static_cast<int>(std::ceil((box640.y + box640.height) * sy)) + pad_y, 0, height);
        if (x1 <= x0 || y1 <= y0) return cv::Rect();
        return cv::Rect(x0, y0, x1 - x0, y1 - y0);
    }

// Four corners of a rectangle (top-left, top-right, bottom-right, bottom-left).
    std::vector<cv::Point> rect_corners(const cv::Rect& r) {
        return std::vector<cv::Point>{cv::Point(r.x, r.y), cv::Point(r.x + r.width, r.y),
                                      cv::Point(r.x + r.width, r.y + r.height),
                                      cv::Point(r.x, r.y + r.height)};
    }

// ---- Speech-bubble tail ----------------------------------------------------------
// Decides which of two candidate panels a speech bubble's TAIL points into.
//  1. distance transform -> centre (max_loc) and radius (R_max) of the bubble body;
//  2. body_mask = opening of the bubble mask with an ellipse of k = max(3, odd(1.1 R_max));
//     tail_mask = bubble & ~body_mask, dilated by 3x3 so a tip touching a panel / character
//     edge is still captured;
//  3. tip = bubble pixel farthest from max_loc (only when farther than 1.15 R_max);
//  4. score(panel) = overlap pixels of the dilated tail with the panel mask (+4 when the
//     tip's 3x3 neighbourhood touches the panel mask).
// Returns 0 when mask_a has the strictly higher score, 1 when mask_b has, -1 on a tie or
// when the bubble has no usable body. All masks are 160x160 CV_8U.
    int pick_panel_by_bubble_tail(const cv::Mat& bubble_mask160, const cv::Mat& mask_a,
                                  const cv::Mat& mask_b) {
        cv::Mat dist;
        cv::distanceTransform(bubble_mask160, dist, cv::DIST_L2, 3);
        double max_val = 0.0;
        cv::Point max_loc;
        cv::minMaxLoc(dist, nullptr, &max_val, nullptr, &max_loc);
        if (!(max_val > 0.0)) return -1;
        const float r_max = static_cast<float>(max_val);

        const int k = std::max(3, (static_cast<int>(std::round(r_max * kTailKernelScale)) | 1));
        cv::Mat body_mask, not_body, tail_mask, dilated_tail;
        cv::morphologyEx(bubble_mask160, body_mask, cv::MORPH_OPEN,
                         cv::getStructuringElement(cv::MORPH_ELLIPSE, cv::Size(k, k)));
        cv::bitwise_not(body_mask, not_body);
        cv::bitwise_and(bubble_mask160, not_body, tail_mask);
        cv::dilate(tail_mask, dilated_tail,
                   cv::getStructuringElement(cv::MORPH_RECT, cv::Size(3, 3)), cv::Point(-1, -1), 1);

        // Tail tip: the bubble pixel farthest from the body centre.
        int tip_x = -1, tip_y = -1;
        float best_d2 = 0.0f;
        for (int y = 0; y < bubble_mask160.rows; ++y) {
            const uint8_t* row = bubble_mask160.ptr<uint8_t>(y);
            for (int x = 0; x < bubble_mask160.cols; ++x) {
                if (row[x] == 0) continue;
                const float dx = static_cast<float>(x - max_loc.x);
                const float dy = static_cast<float>(y - max_loc.y);
                const float d2 = dx * dx + dy * dy;
                if (d2 > best_d2) {
                    best_d2 = d2;
                    tip_x = x;
                    tip_y = y;
                }
            }
        }
        const float tip_min = r_max * kTailTipMinRadiusScale;
        const bool has_tip = tip_x >= 0 && best_d2 > tip_min * tip_min;

        cv::Mat overlap;
        const auto score = [&](const cv::Mat& panel_mask) -> int {
            cv::bitwise_and(dilated_tail, panel_mask, overlap);
            int sc = cv::countNonZero(overlap);
            if (has_tip) {
                bool touches = false;
                for (int dy = -1; dy <= 1 && !touches; ++dy) {
                    const int y = tip_y + dy;
                    if (y < 0 || y >= panel_mask.rows) continue;
                    for (int dx = -1; dx <= 1; ++dx) {
                        const int x = tip_x + dx;
                        if (x < 0 || x >= panel_mask.cols) continue;
                        if (panel_mask.at<uint8_t>(y, x) != 0) {
                            touches = true;
                            break;
                        }
                    }
                }
                if (touches) sc += kTailTipBonus;
            }
            return sc;
        };

        const int score_a = score(mask_a);
        const int score_b = score(mask_b);
        if (score_a > score_b) return 0;
        if (score_b > score_a) return 1;
        return -1;
    }

// ---- Parallel whole-side extension -----------------------------------------------
// Snaps a unit direction to exact horizontal / vertical when it is within
// kAxisSnapDegrees of that axis.
    inline void snap_direction_to_axis(cv::Point2d& t) {
        constexpr double kRadToDeg = 180.0 / 3.14159265358979323846;
        const double ang = std::atan2(std::fabs(t.y), std::fabs(t.x)) * kRadToDeg;  // 0..90
        if (ang <= kAxisSnapDegrees) {
            t = cv::Point2d(t.x >= 0.0 ? 1.0 : -1.0, 0.0);
        } else if (90.0 - ang <= kAxisSnapDegrees) {
            t = cv::Point2d(0.0, t.y >= 0.0 ? 1.0 : -1.0);
        }
    }

// Another panel of the page, as seen by the side-extension safety check.
    struct NeighborPanel {
        const cv::Mat* mask160;  // its 160x160 mask (never null)
        int pixels;              // non-zero pixels of mask160
        cv::Rect2d box640;       // its NMS box (used when the mask is empty)
        const std::vector<cv::Point>* poly;  // its refined / extruded polygon, page px; may be null / < 3 points
    };

    inline bool unit_vector(const cv::Point2d& v, cv::Point2d& out) {
        const double len = std::sqrt(v.dot(v));
        if (!(len > 1e-9)) return false;
        out = cv::Point2d(v.x / len, v.y / len);
        return true;
    }

// Share (0..1) of `nb` covered by the page-space quad already rasterised into `quad160`:
// measured on the neighbour's mask, or on its NMS box when its mask is empty.
    double neighbor_overlap_share(const cv::Mat& quad160, const NeighborPanel& nb, cv::Mat& tmp) {
        if (nb.mask160 != nullptr && nb.pixels > 0) {
            cv::bitwise_and(quad160, *nb.mask160, tmp);
            return static_cast<double>(cv::countNonZero(tmp)) / static_cast<double>(nb.pixels);
        }
        constexpr double kToProto = static_cast<double>(kProtoSize) / static_cast<double>(kInputSize);
        const cv::Rect r = cv::Rect(
                cv::Point(clampi(static_cast<int>(std::floor(nb.box640.x * kToProto)), 0, kProtoSize),
                          clampi(static_cast<int>(std::floor(nb.box640.y * kToProto)), 0, kProtoSize)),
                cv::Point(clampi(static_cast<int>(std::ceil((nb.box640.x + nb.box640.width) * kToProto)), 0, kProtoSize),
                          clampi(static_cast<int>(std::ceil((nb.box640.y + nb.box640.height) * kToProto)), 0, kProtoSize)));
        if (r.empty()) return 0.0;
        return static_cast<double>(cv::countNonZero(quad160(r))) / static_cast<double>(r.area());
    }

// Intersection of the lines p0 + s * t0 and p1 + u * t1. False when they are (nearly)
// parallel.
    inline bool line_intersection(const cv::Point2d& p0, const cv::Point2d& t0,
                                  const cv::Point2d& p1, const cv::Point2d& t1, cv::Point2d& out) {
        const double cross = t0.x * t1.y - t0.y * t1.x;
        if (std::fabs(cross) < 1e-3) return false;
        const cv::Point2d d = p1 - p0;
        const double s = (d.x * t1.y - d.y * t1.x) / cross;
        out = cv::Point2d(p0.x + s * t0.x, p0.y + s * t0.y);
        return true;
    }

// Rasterises a page-space polygon (clamped to [0, width] x [0, height]) onto a page canvas.
    void fill_page_polygon(cv::Mat& canvas, const std::vector<cv::Point2d>& poly, int width,
                           int height) {
        std::vector<cv::Point> pts;
        pts.reserve(poly.size());
        for (const cv::Point2d& q : poly) {
            const double x = std::max(0.0, std::min(static_cast<double>(width), q.x));
            const double y = std::max(0.0, std::min(static_cast<double>(height), q.y));
            pts.push_back(cv::Point(cvRound(x), cvRound(y)));
        }
        const std::vector<std::vector<cv::Point>> fill{pts};
        cv::fillPoly(canvas, fill, cv::Scalar(255));
    }

// Rasterises a page-space quad (4 points, clamped to the page) onto the 160x160 grid the
// neighbour-overlap check works on.
    void fill_quad_grid160(cv::Mat& grid160, const cv::Point2d* q, int width, int height) {
        grid160.create(kProtoSize, kProtoSize, CV_8U);
        grid160.setTo(cv::Scalar(0));
        const double sx = static_cast<double>(kProtoSize) / static_cast<double>(width);
        const double sy = static_cast<double>(kProtoSize) / static_cast<double>(height);
        std::vector<cv::Point> pts;
        pts.reserve(4);
        for (int i = 0; i < 4; ++i) {
            const double x = std::max(0.0, std::min(static_cast<double>(width), q[i].x));
            const double y = std::max(0.0, std::min(static_cast<double>(height), q[i].y));
            pts.push_back(cv::Point(cvRound(x * sx), cvRound(y * sy)));
        }
        const std::vector<std::vector<cv::Point>> fill{pts};
        cv::fillPoly(grid160, fill, cv::Scalar(255));
    }

// Twice the signed (shoelace) area of a page-space polygon.
    double polygon_area2(const std::vector<cv::Point2d>& v) {
        double area2 = 0.0;
        for (size_t i = 0; i < v.size(); ++i) {
            const cv::Point2d& a = v[i];
            const cv::Point2d& b = v[(i + 1) % v.size()];
            area2 += a.x * b.y - b.x * a.y;
        }
        return area2;
    }

// True when the (page-clamped) rectangle shares at least one pixel with the polygon.
// Rasterised on the intersection of both bounding boxes only, so the Mat stays bubble-sized.
    bool rect_intersects_polygon(const cv::Rect& rect, const std::vector<cv::Point>& poly,
                                 int width, int height) {
        if (poly.size() < 3) return false;
        const cv::Rect roi = rect & cv::boundingRect(poly) & cv::Rect(0, 0, width, height);
        if (roi.empty()) return false;
        cv::Mat mask(roi.size(), CV_8U, cv::Scalar(0));
        const cv::Point* pts = poly.data();
        const int npts = static_cast<int>(poly.size());
        cv::fillPoly(mask, &pts, &npts, 1, cv::Scalar(255), cv::LINE_8, 0,
                     cv::Point(-roi.x, -roi.y));
        return cv::countNonZero(mask) > 0;
    }

// True when edge a-b is within kAxisSnapDegrees of horizontal / vertical AND its
// perpendicular endpoint drift stays within kRectSnapMaxDriftNorm x min(width, height).
    inline bool is_axis_aligned_edge(const cv::Point2d& a, const cv::Point2d& b,
                                     int width, int height) {
        constexpr double kRadToDeg = 180.0 / 3.14159265358979323846;
        const double dx = std::fabs(b.x - a.x);
        const double dy = std::fabs(b.y - a.y);
        if (dx == 0.0 && dy == 0.0) return false;
        const double angle_deg = std::atan2(dy, dx) * kRadToDeg;  // 0..90
        if (std::min(angle_deg, 90.0 - angle_deg) > kAxisSnapDegrees) return false;
        const double drift = (angle_deg < 45.0) ? dy : dx;
        const double max_drift_px =
                kRectSnapMaxDriftNorm * static_cast<double>(std::max(1, std::min(width, height)));
        return drift <= max_drift_px;
    }

// Parallel whole-side extrusion of every panel side an owned bubble protrudes past.
//
// NEVER a triangular wedge, a slanted flank or a stepped / partial-edge notch: a protruded
// side always moves as a WHOLE, as ONE straight line (the "extruded line"), strictly
// parallel to a well-defined target direction.
//
// Sides. They are read straight off `base_poly` (or the 4 corners of `fallback_box` when
// there is no base polygon) - a carved polygon is NEVER collapsed with fit_quadrilateral() /
// minAreaRect, so no diagonal chord is invented across a carved notch. Side e runs
// A = P[e] -> B = P[e+1] (positive shoelace winding), unit tangent t, unit outward normal
// n = (t.y, -t.x). It is an OUTER side when no polygon vertex lies more than
// kExtensionOuterSideTolPx beyond its line (a supporting line of the whole panel); the edges
// of a carved notch face into the panel's hull, so they are never outer. A polygon with <= 4
// vertices uses every one of its sides; a carved (> 4 vertex) polygon ignores outer edges
// shorter than kExtensionMinSideNorm x min(width, height) (chamfer crumbs of the outline).
//
// Protrusion depth. A padded bubble rect counts for side e when some corner Q lies past it
// (d = (Q - A) . n > 0) and the rect overlaps the side's span, u = (Q - A) . t within
// [-kExtensionSpanSlack L, (1 + kExtensionSpanSlack) L]. h_e = the largest such d.
//
// Neighbour-parallel text edge. For a protruded side, every facing edge of every neighbour
// polygon (NeighborPanel::poly) is collected: its outward normal points back at the side
// (within kExtensionNeighborParallelMaxDeg), it overlaps the side's span (expanded by the
// protruding bubbles) by >= kExtensionNeighborMinSpan of the shorter span, and it lies on
// the outward side of the side. The extruded line then runs strictly PARALLEL to the
// span-weighted average direction t_target of those edges (axis-snapped within
// kAxisSnapDegrees), with n_target = (t_target.y, -t_target.x), at distance d_extruded
// from A along n_target:
//   * text does NOT overlap the neighbour: d_extruded = d_neighbor - gap, gap =
//     kPanelSpacingNorm x min(width, height). The text edge therefore runs completely across
//     any wide empty space up to the neighbour's gutter, strictly parallel to the neighbour's
//     facing edge, and never enters the gutter. When the text is wider than the room left
//     (d_neighbor - gap < d_enclose) the offset is clamped to d_neighbor - gap;
//   * text DOES overlap the neighbour: d_extruded = d_bubble (the edge encloses the text and
//     stays parallel to the neighbour's facing edge).
// d_extruded is never smaller than what is needed to keep BOTH ends of the original side
// inside the extension, so the result always grows the panel; when the gutter leaves no room
// for that (the neighbour is already at kPanelSpacingNorm) the side simply stays. The offset
// is then shortened by the neighbour-safety search, so a third panel partway across the space
// stops the extension cleanly.
//
// Screen-parallel text edge (align_to_screen_border). Only for a protruded side that has NO
// facing neighbour edge: when its outward normal faces a screen border (left x = 0, right
// x = width, top y = 0, bottom y = height) within kExtensionScreenParallelMaxDeg and no
// neighbour polygon lies in the corridor between the side's span and that border, the extruded
// line runs strictly PARALLEL to the border (n_target = the border's outward normal) at
//   d_extruded = min(max(d_bubble, d_base_min), d_screen)
// i.e. it encloses the text but is NEVER pushed across a wide page margin; only a protrusion
// that comes within kExtensionScreenFlushSnapNorm x min(width, height) of the border snaps flush
// onto it. Every side is evaluated independently, so a single screen-facing side anywhere along
// top / bottom / left / right, or several sides at a screen corner, are all handled. Only when
// neither a neighbour nor a screen border applies does the side move parallel to ITSELF by h_e,
// exactly as before.
//
// Neighbour safety. When the extension quad (A, B, B', A') would cover more than
// kExtensionNeighborMaxOverlap of another panel, the offset is binary-searched down to the
// largest one that stays under the limit. The side is never narrowed into a notch.
//
// Geometry. 1, 2 or more sides may be protruded at once (top + right, a corner, ...):
//  * 4-sided panel: the polygon is rebuilt by intersecting consecutive edge lines (the
//    extruded line for a protruded side, the original line for the others, vertices
//    clamped to the page): two adjacent protruded sides meet at a crisp corner;
//  * carved (> 4 vertex) panel (and any other shape): each protruded outer side is drawn
//    as its extension quad A, B, B', A' next to the base polygon already on the canvas
//    (A', B' = A, B moved along the side's own normal onto the extruded line), and the
//    corner patch between two ADJACENT protruded outer sides (up to the intersection of
//    their extruded lines) is filled too, so the carved notches survive.
    void extrude_bubble_sides(cv::Mat& canvas, const std::vector<cv::Point>& base_poly,
                              const cv::Rect& fallback_box,
                              const std::vector<cv::Rect>& bubble_rects,
                              const std::vector<NeighborPanel>& neighbors, int width, int height) {
        constexpr double kInf = std::numeric_limits<double>::infinity();
        constexpr double kDegToRad = 3.14159265358979323846 / 180.0;

        std::vector<cv::Point2d> P;
        if (base_poly.size() >= 3) {
            P.reserve(base_poly.size());
            for (const cv::Point& pt : base_poly) P.push_back(cv::Point2d(pt.x, pt.y));
        } else if (!fallback_box.empty()) {
            P = {cv::Point2d(fallback_box.x, fallback_box.y),
                 cv::Point2d(fallback_box.x + fallback_box.width, fallback_box.y),
                 cv::Point2d(fallback_box.x + fallback_box.width, fallback_box.y + fallback_box.height),
                 cv::Point2d(fallback_box.x, fallback_box.y + fallback_box.height)};
        } else {
            return;
        }

        // Enforce clockwise screen winding (area2 > 0) so outward normal is always (t.y, -t.x).
        const double base_area2 = polygon_area2(P);
        if (std::fabs(base_area2) < 2.0) return;
        if (base_area2 < 0.0) std::reverse(P.begin(), P.end());
        const size_t n_edges = P.size();

        struct Side {
            cv::Point2d a, b;      // A -> B
            cv::Point2d tan_v;     // unit tangent
            cv::Point2d nrm;       // unit OUTWARD normal
            double len = 0.0;
            double h = 0.0;        // protrusion depth along nrm (0 = side stays where it is)
            bool valid = false;    // non-degenerate edge
            bool outer = false;    // supporting line of the whole polygon
            bool primary = false;  // outer side that may be extruded
            double u_lo = 0.0;     // longitudinal span (along tan_v, from A) of the side ...
            double u_hi = 0.0;     // ... widened by the protruding bubbles
            std::vector<size_t> hits;  // bubble_rects that protrude past this side
            cv::Point2d lt;        // unit direction of the EXTRUDED line (tan_v unless neighbour-aligned)
            cv::Point2d ln;        // unit normal of the extruded line (nrm unless neighbour-aligned)
            double ld = 0.0;       // extruded line = { A + ld * ln + s * lt }; 0 = the side stays
        };
        std::vector<Side> sides(n_edges);

        const double min_primary_len =
                n_edges > 4 ? kExtensionMinSideNorm * static_cast<double>(std::min(width, height)) : 0.0;
        for (size_t e = 0; e < n_edges; ++e) {
            Side& sd = sides[e];
            sd.a = P[e];
            sd.b = P[(e + 1) % n_edges];
            const cv::Point2d ab = sd.b - sd.a;
            sd.len = std::sqrt(ab.dot(ab));
            if (!(sd.len > 1.0)) continue;
            sd.valid = true;
            sd.tan_v = cv::Point2d(ab.x / sd.len, ab.y / sd.len);
            sd.nrm = cv::Point2d(sd.tan_v.y, -sd.tan_v.x);
            sd.lt = sd.tan_v;
            sd.ln = sd.nrm;
            sd.u_lo = 0.0;
            sd.u_hi = sd.len;

            double beyond = -kInf;  // farthest vertex past the side's line
            for (const cv::Point2d& v : P) beyond = std::max(beyond, (v - sd.a).dot(sd.nrm));
            sd.outer = beyond <= kExtensionOuterSideTolPx;
            sd.primary = sd.outer && sd.len >= min_primary_len;
        }

        // Protrusion depth h_e of every primary side (and which bubbles protrude).
        for (Side& sd : sides) {
            if (!sd.primary) continue;
            double max_outward = 0.0;
            for (size_t bi = 0; bi < bubble_rects.size(); ++bi) {
                const cv::Rect& br = bubble_rects[bi];
                const cv::Point2d corners[4] = {
                        cv::Point2d(br.x, br.y), cv::Point2d(br.x + br.width, br.y),
                        cv::Point2d(br.x + br.width, br.y + br.height), cv::Point2d(br.x, br.y + br.height)};
                double d_max = -kInf, u_min = kInf, u_max = -kInf;
                for (const cv::Point2d& q : corners) {
                    const cv::Point2d v = q - sd.a;
                    d_max = std::max(d_max, v.dot(sd.nrm));
                    const double u = v.dot(sd.tan_v);
                    u_min = std::min(u_min, u);
                    u_max = std::max(u_max, u);
                }
                if (d_max > 0.0 && u_max >= -kExtensionSpanSlack * sd.len &&
                    u_min <= (1.0 + kExtensionSpanSlack) * sd.len) {
                    max_outward = std::max(max_outward, d_max);
                    sd.hits.push_back(bi);
                    sd.u_lo = std::min(sd.u_lo, u_min);
                    sd.u_hi = std::max(sd.u_hi, u_max);
                }
            }
            sd.h = max_outward;
        }

        // The quad A, B, B', A' between a side and an extruded line (ln, d): A' and B' are A and B
        // moved along the side's OWN normal until they reach the line. For the side's own
        // normal (ln = nrm) this is the plain parallel quad A, B, B + d n, A + d n.
        const auto extension_quad = [](const Side& sd, const cv::Point2d& ln, double d,
                                       cv::Point2d* q) {
            const double c = std::max(1e-3, sd.nrm.dot(ln));
            const double sa = d / c;
            const double sb = (d - (sd.b - sd.a).dot(ln)) / c;
            q[0] = sd.a;
            q[1] = sd.b;
            q[2] = cv::Point2d(sd.b.x + sb * sd.nrm.x, sd.b.y + sb * sd.nrm.y);
            q[3] = cv::Point2d(sd.a.x + sa * sd.nrm.x, sd.a.y + sa * sd.nrm.y);
        };

        // Neighbour safety: shorten the offset of the extruded line, never narrow the side.
        cv::Mat quad160, scratch160;
        const auto offset_is_safe = [&](const Side& sd, const cv::Point2d& ln, double d) -> bool {
            if (neighbors.empty()) return true;
            cv::Point2d q[4];
            extension_quad(sd, ln, d, q);
            fill_quad_grid160(quad160, q, width, height);
            for (const NeighborPanel& nb : neighbors) {
                if (neighbor_overlap_share(quad160, nb, scratch160) > kExtensionNeighborMaxOverlap) {
                    return false;
                }
            }
            return true;
        };
        // Largest safe offset in [lo, hi]; lo is the "no extension" line and is always safe.
        const auto shorten_offset = [&](const Side& sd, const cv::Point2d& ln, double lo,
                                        double hi) -> double {
            if (offset_is_safe(sd, ln, hi)) return hi;
            for (int it = 0; it < kExtensionOffsetSearchIters; ++it) {
                const double mid = 0.5 * (lo + hi);
                if (offset_is_safe(sd, ln, mid)) {
                    lo = mid;
                } else {
                    hi = mid;
                }
            }
            return lo;
        };

        // ---- Neighbour-parallel text edge ---------------------------------------------
        const double cos_parallel = std::cos(kExtensionNeighborParallelMaxDeg * kDegToRad);
        const double min_page_edge = static_cast<double>(std::min(width, height));
        const double target_gap = static_cast<double>(kPanelSpacingNorm) * min_page_edge;
        const double min_neighbor_edge = kExtensionMinSideNorm * min_page_edge;

        struct FacingEdge {
            cv::Point2d na, nb;  // the neighbour edge's end points
            cv::Point2d t;       // its unit tangent
            double span;         // longitudinal overlap with the side (weight)
            size_t neighbor;     // index into `neighbors`
        };
        std::vector<FacingEdge> facing;

        // Tries to align the extruded line of `sd` (which has bubbles protruding: sd.h > 0) to
        // the neighbour edges that face it. Returns
        //   0  no facing neighbour edge / no usable neighbour-parallel line (sd untouched): the
        //      caller moves the side parallel to ITSELF, as before;
        //   1  sd.lt / sd.ln / sd.ld hold the neighbour-parallel extruded line;
        //   2  a facing neighbour exists but the gutter (kPanelSpacingNorm) or the neighbour
        //      overlap limit leaves no room: the side stays where it is (sd untouched).
        const auto align_to_neighbors = [&](Side& sd) -> int {
            facing.clear();
            for (size_t ni = 0; ni < neighbors.size(); ++ni) {
                const NeighborPanel& nbp = neighbors[ni];
                if (nbp.poly == nullptr || nbp.poly->size() < 3) continue;
                const std::vector<cv::Point>& np = *nbp.poly;
                const size_t m = np.size();

                double np_area2 = 0.0;  // winding of the neighbour decides its outward normal
                for (size_t i = 0; i < m; ++i) {
                    const cv::Point& p0 = np[i];
                    const cv::Point& p1 = np[(i + 1) % m];
                    np_area2 += static_cast<double>(p0.x) * static_cast<double>(p1.y) -
                                static_cast<double>(p1.x) * static_cast<double>(p0.y);
                }
                if (std::fabs(np_area2) < 2.0) continue;
                const double wind = np_area2 > 0.0 ? 1.0 : -1.0;

                for (size_t i = 0; i < m; ++i) {
                    const cv::Point2d pa(np[i].x, np[i].y);
                    const cv::Point2d pb(np[(i + 1) % m].x, np[(i + 1) % m].y);
                    const cv::Point2d edge = pb - pa;
                    if (std::sqrt(edge.dot(edge)) < min_neighbor_edge) continue;  // crumb
                    cv::Point2d t_nb;
                    if (!unit_vector(edge, t_nb)) continue;
                    const cv::Point2d n_nb(wind * t_nb.y, -wind * t_nb.x);

                    // 1. the neighbour edge faces the side
                    if (sd.nrm.dot(n_nb) > -cos_parallel) continue;
                    // 3. it lies on the outward side of the side
                    const cv::Point2d mid(0.5 * (pa.x + pb.x), 0.5 * (pa.y + pb.y));
                    if ((mid - sd.a).dot(sd.nrm) <= -kExtensionOuterSideTolPx) continue;
                    // 2. longitudinal span overlap (side + protruding bubbles vs. neighbour edge)
                    const double ua = (pa - sd.a).dot(sd.tan_v);
                    const double ub = (pb - sd.a).dot(sd.tan_v);
                    const double n_lo = std::min(ua, ub);
                    const double n_hi = std::max(ua, ub);
                    const double overlap = std::min(n_hi, sd.u_hi) - std::max(n_lo, sd.u_lo);
                    const double shorter = std::min(sd.u_hi - sd.u_lo, n_hi - n_lo);
                    if (!(shorter > 1.0) || !(overlap >= kExtensionNeighborMinSpan * shorter)) continue;

                    facing.push_back(FacingEdge{pa, pb, t_nb, overlap, ni});
                }
            }
            if (facing.empty() || sd.hits.empty()) return 0;

            // Span-weighted average direction, oriented along the side and axis-snapped.
            cv::Point2d t_sum(0.0, 0.0);
            for (const FacingEdge& fe : facing) {
                const double sgn = fe.t.dot(sd.tan_v) >= 0.0 ? 1.0 : -1.0;
                t_sum.x += sgn * fe.span * fe.t.x;
                t_sum.y += sgn * fe.span * fe.t.y;
            }
            cv::Point2d t_target;
            if (!unit_vector(t_sum, t_target)) return 0;
            snap_direction_to_axis(t_target);
            if (t_target.dot(sd.tan_v) < 0.0) t_target = cv::Point2d(-t_target.x, -t_target.y);
            const cv::Point2d n_target(t_target.y, -t_target.x);  // away from sd, toward the neighbour
            if (sd.nrm.dot(n_target) < 0.5) return 0;

            // Closest facing line of the neighbour(s) and outermost protruding bubble corner,
            // both measured from A along n_target.
            double d_neighbor = kInf;
            for (const FacingEdge& fe : facing) {
                d_neighbor = std::min(d_neighbor, std::min((fe.na - sd.a).dot(n_target),
                                                           (fe.nb - sd.a).dot(n_target)));
            }
            double d_bubble = -kInf;
            for (const size_t bi : sd.hits) {
                const cv::Rect& br = bubble_rects[bi];
                const cv::Point2d corners[4] = {
                        cv::Point2d(br.x, br.y), cv::Point2d(br.x + br.width, br.y),
                        cv::Point2d(br.x + br.width, br.y + br.height), cv::Point2d(br.x, br.y + br.height)};
                for (const cv::Point2d& q : corners) d_bubble = std::max(d_bubble, (q - sd.a).dot(n_target));
            }
            if (!(d_bubble > -kInf) || !(d_neighbor < kInf)) return 0;

            // The extruded line must keep BOTH ends of the original side inside the extension.
            const double d_base_min = std::max(0.0, (sd.b - sd.a).dot(n_target));
            const double d_enclose = std::max(d_bubble, d_base_min);

            // Does the protruding text overlap a facing neighbour?
            bool overlaps_neighbor = d_bubble > d_neighbor;
            if (!overlaps_neighbor) {
                std::vector<char> seen(neighbors.size(), 0);
                for (const FacingEdge& fe : facing) {
                    if (seen[fe.neighbor]) continue;
                    seen[fe.neighbor] = 1;
                    const std::vector<cv::Point>& np = *neighbors[fe.neighbor].poly;
                    for (const size_t bi : sd.hits) {
                        if (rect_intersects_polygon(bubble_rects[bi], np, width, height)) {
                            overlaps_neighbor = true;
                            break;
                        }
                    }
                    if (overlaps_neighbor) break;
                }
            }

            double d_extruded;
            if (!overlaps_neighbor) {
                // Interior side, text does not touch the neighbour: the extruded text edge
                // runs ALL THE WAY across the empty space up to the neighbour's
                // kPanelSpacingNorm gutter, however wide that space is (it no longer stops
                // short at the text and leaves a wide gap). It never enters the gutter.
                const double d_max_allowed = d_neighbor - target_gap;
                if (d_max_allowed >= d_enclose) {
                    d_extruded = d_max_allowed;  // wide space: span it completely
                } else if (d_max_allowed >= d_base_min + kExtensionMinOffsetPx) {
                    d_extruded = d_max_allowed;  // text is wider than the gutter room: clamp
                } else {
                    return 2;                    // no room between the side and the gutter: the side stays
                }
            } else {
                // Enclose the overlapping text, parallel to the neighbour's facing edge.
                d_extruded = d_enclose;
            }
            // No room between the side and the neighbour's gutter: the side stays.
            if (!(d_extruded >= d_base_min + kExtensionMinOffsetPx)) return 2;

            // Shorten (binary search) so the extension never covers more than
            // kExtensionNeighborMaxOverlap of ANY panel: when a third panel sits partway across
            // the wide space, the extension stops cleanly before it.
            d_extruded = shorten_offset(sd, n_target, d_base_min, d_extruded);
            if (!(d_extruded >= d_base_min + kExtensionMinOffsetPx)) return 2;

            sd.lt = t_target;
            sd.ln = n_target;
            sd.ld = d_extruded;
            return 1;
        };

        // ---- Screen-parallel text edge -------------------------------------------------
        // Outward normals of the 4 screen borders: 0 LEFT (x = 0), 1 RIGHT (x = width),
        // 2 TOP (y = 0), 3 BOTTOM (y = height).
        const cv::Point2d kBorderNormals[4] = {cv::Point2d(-1.0, 0.0), cv::Point2d(1.0, 0.0),
                                               cv::Point2d(0.0, -1.0), cv::Point2d(0.0, 1.0)};
        const double cos_screen = std::cos(kExtensionScreenParallelMaxDeg * kDegToRad);
        const double screen_flush_px = kExtensionScreenFlushSnapNorm * min_page_edge;
        const cv::Rect page_bounds(0, 0, width, height);

        // True when some neighbour polygon lies between the side (across its span [u_lo, u_hi],
        // widened by the protruding bubbles) and the screen border: the corridor from that span
        // straight out to the border is rasterised and tested against every neighbour outline
        // (its NMS box when it has no polygon).
        const auto screen_corridor_blocked = [&](const Side& sd, int border) -> bool {
            if (neighbors.empty()) return false;
            const cv::Point2d bn = kBorderNormals[border];
            const double tol = kExtensionOuterSideTolPx;
            double lo = sd.u_lo + tol;
            double hi = sd.u_hi - tol;
            if (!(hi > lo)) {
                lo = sd.u_lo;
                hi = sd.u_hi;
            }
            const cv::Point2d s_lo(sd.a.x + lo * sd.tan_v.x + tol * bn.x,
                                   sd.a.y + lo * sd.tan_v.y + tol * bn.y);
            const cv::Point2d s_hi(sd.a.x + hi * sd.tan_v.x + tol * bn.x,
                                   sd.a.y + hi * sd.tan_v.y + tol * bn.y);
            const auto project = [&](const cv::Point2d& s) -> cv::Point2d {
                switch (border) {
                    case 0:  return cv::Point2d(0.0, s.y);
                    case 1:  return cv::Point2d(static_cast<double>(width), s.y);
                    case 2:  return cv::Point2d(s.x, 0.0);
                    default: return cv::Point2d(s.x, static_cast<double>(height));
                }
            };
            const cv::Point2d corridor_pts[4] = {s_lo, s_hi, project(s_hi), project(s_lo)};
            std::vector<cv::Point> corridor;
            corridor.reserve(4);
            for (const cv::Point2d& q : corridor_pts) {
                corridor.push_back(cv::Point(
                        clampi(cvRound(q.x), 0, width), clampi(cvRound(q.y), 0, height)));
            }
            const cv::Rect roi = cv::boundingRect(corridor) & page_bounds;
            if (roi.empty()) return false;

            cv::Mat corridor_mask(roi.size(), CV_8U, cv::Scalar(0));
            {
                const cv::Point* pts = corridor.data();
                const int npts = static_cast<int>(corridor.size());
                cv::fillPoly(corridor_mask, &pts, &npts, 1, cv::Scalar(255), cv::LINE_8, 0,
                             cv::Point(-roi.x, -roi.y));
            }
            if (cv::countNonZero(corridor_mask) == 0) return false;

            cv::Mat nb_mask, hit;
            for (const NeighborPanel& nbp : neighbors) {
                std::vector<cv::Point> outline;
                if (nbp.poly != nullptr && nbp.poly->size() >= 3) {
                    outline = *nbp.poly;
                } else {
                    const cv::Rect r = scaled_box_rect(nbp.box640, width, height, 0, 0);
                    if (r.empty()) continue;
                    outline = rect_corners(r);
                }
                if ((cv::boundingRect(outline) & roi).empty()) continue;  // cannot reach the corridor
                nb_mask.create(roi.size(), CV_8U);
                nb_mask.setTo(cv::Scalar(0));
                const cv::Point* pts = outline.data();
                const int npts = static_cast<int>(outline.size());
                cv::fillPoly(nb_mask, &pts, &npts, 1, cv::Scalar(255), cv::LINE_8, 0,
                             cv::Point(-roi.x, -roi.y));
                cv::bitwise_and(nb_mask, corridor_mask, hit);
                if (cv::countNonZero(hit) > 0) return true;
            }
            return false;
        };

        // Tries to align the extruded line of `sd` (sd.h > 0) to a screen border. Only called
        // when no neighbour edge faces the side. Returns 1 when sd.lt / sd.ln / sd.ld hold a
        // screen-parallel extruded line, 0 otherwise (sd untouched: the caller moves the side
        // parallel to ITSELF, as before).
        const auto align_to_screen_border = [&](Side& sd) -> int {
            if (sd.hits.empty()) return 0;
            for (int border = 0; border < 4; ++border) {
                const cv::Point2d bn = kBorderNormals[border];
                // The side's outward normal must face this border.
                if (sd.nrm.dot(bn) < cos_screen) continue;

                // Perpendicular distance from A to the border.
                double d_screen;
                switch (border) {
                    case 0:  d_screen = sd.a.x; break;
                    case 1:  d_screen = static_cast<double>(width) - sd.a.x; break;
                    case 2:  d_screen = sd.a.y; break;
                    default: d_screen = static_cast<double>(height) - sd.a.y; break;
                }
                if (!(d_screen > kExtensionMinOffsetPx)) continue;  // already on the border

                // No neighbour polygon between the side's span and the border.
                if (screen_corridor_blocked(sd, border)) continue;

                // Strictly parallel to the border. t = (-n.y, n.x) is the tangent for which
                // n = (t.y, -t.x); t . tan_v = n . nrm >= cos_screen > 0, so it already runs
                // along the side's own direction.
                const cv::Point2d n_target = bn;
                const cv::Point2d t_target(-bn.y, bn.x);

                double d_bubble = -kInf;
                for (const size_t bi : sd.hits) {
                    const cv::Rect& br = bubble_rects[bi];
                    const cv::Point2d corners[4] = {
                            cv::Point2d(br.x, br.y), cv::Point2d(br.x + br.width, br.y),
                            cv::Point2d(br.x + br.width, br.y + br.height),
                            cv::Point2d(br.x, br.y + br.height)};
                    for (const cv::Point2d& q : corners) {
                        d_bubble = std::max(d_bubble, (q - sd.a).dot(n_target));
                    }
                }
                if (!(d_bubble > -kInf)) continue;

                // Keep BOTH ends of the original side inside the extension.
                const double d_base_min = std::max(0.0, (sd.b - sd.a).dot(n_target));

                // Enclose the text, never beyond the border: screen-parallel sides do NOT
                // extend across a wide page margin. Only a protrusion that comes within
                // kExtensionScreenFlushSnapNorm of the border snaps flush onto it.
                double d_extruded = std::min(std::max(d_bubble, d_base_min), d_screen);
                if (d_bubble >= d_screen - screen_flush_px) d_extruded = d_screen;
                const double d_floor = std::max(d_base_min, kExtensionMinOffsetPx);
                if (!(d_extruded >= d_floor)) continue;

                // Never cover more than kExtensionNeighborMaxOverlap of any panel.
                d_extruded = shorten_offset(sd, n_target, d_base_min, d_extruded);
                if (!(d_extruded >= d_floor)) continue;
                // The "no extension" line d_base_min is only a search bound: confirm it is safe
                // when the result is just that (a side that merely rotates parallel).
                if (d_extruded < d_base_min + kExtensionMinOffsetPx &&
                    !offset_is_safe(sd, n_target, d_extruded)) {
                    continue;
                }

                sd.lt = t_target;
                sd.ln = n_target;
                sd.ld = d_extruded;
                return 1;
            }
            return 0;
        };

        bool any_shift = false;
        for (Side& sd : sides) {
            if (!(sd.h > 0.0)) continue;
            const bool side_is_straight = is_axis_aligned_edge(sd.a, sd.b, width, height);
            int aligned = 0;
            if (side_is_straight) {
                // Only axis-aligned sides rotate to match neighbor edges or screen borders;
                // diagonal sides extrude strictly parallel to themselves.
                aligned = neighbors.empty() ? 0 : align_to_neighbors(sd);
                if (aligned == 0) aligned = align_to_screen_border(sd);
            }
            if (aligned == 1) {
                any_shift = true;
                continue;
            }
            if (aligned == 2) continue;  // facing neighbour leaves no room: the side stays
            // No facing neighbour edge: the side moves parallel to ITSELF by its protrusion depth.
            double d = shorten_offset(sd, sd.nrm, 0.0, sd.h);
            if (d < kExtensionMinOffsetPx) d = 0.0;
            if (d > 0.0) {
                sd.lt = sd.tan_v;
                sd.ln = sd.nrm;
                sd.ld = d;
                any_shift = true;
            }
        }
        if (!any_shift) return;

        // ---- 4-sided panel: rebuild the polygon from its consecutive edge lines ----------
        if (n_edges == 4) {
            bool all_outer = true;
            for (const Side& sd : sides) all_outer = all_outer && sd.valid && sd.outer;
            if (all_outer) {
                std::vector<cv::Point2d> R(4);
                bool ok = true;
                for (size_t i = 0; i < 4 && ok; ++i) {
                    const Side& sp = sides[(i + 3) % 4];  // edge arriving at vertex i
                    const Side& sc = sides[i];            // edge leaving vertex i
                    if (!(sp.ld > 0.0) && !(sc.ld > 0.0)) {
                        R[i] = P[i];  // both lines unmoved: the vertex stays exactly where it is
                        continue;
                    }
                    const cv::Point2d lp(sp.a.x + sp.ld * sp.ln.x, sp.a.y + sp.ld * sp.ln.y);
                    const cv::Point2d lc(sc.a.x + sc.ld * sc.ln.x, sc.a.y + sc.ld * sc.ln.y);
                    cv::Point2d x;
                    if (!line_intersection(lp, sp.lt, lc, sc.lt, x)) {
                        ok = false;
                        break;
                    }
                    const cv::Point2d d = x - P[i];
                    if (std::sqrt(d.dot(d)) > 6.0 * (sp.ld + sc.ld) + 2.0) {  // runaway corner
                        ok = false;
                        break;
                    }
                    R[i] = x;
                }
                // An extrusion only ever grows the panel; anything else is not trusted.
                if (ok && polygon_area2(R) >= polygon_area2(P) - 1.0) {
                    fill_page_polygon(canvas, R, width, height);
                    return;
                }
            }
        }

        // ---- carved / irregular panel: extension quads + corner patches, notches kept ----
        for (const Side& sd : sides) {
            if (!(sd.ld > 0.0)) continue;
            cv::Point2d q[4];
            extension_quad(sd, sd.ln, sd.ld, q);
            fill_page_polygon(canvas, {q[0], q[1], q[2], q[3]}, width, height);
        }

        for (size_t e = 0; e < n_edges; ++e) {
            const Side& se = sides[e];
            if (!(se.ld > 0.0)) continue;

            // Next primary side, walking past degenerate edges and outer chamfer crumbs. A
            // non-outer edge (a carved notch) stops the walk: no patch across a notch.
            size_t f = (e + 1) % n_edges;
            bool found = false;
            for (size_t steps = 0; steps < n_edges && f != e; ++steps) {
                const Side& cand = sides[f];
                if (cand.primary) {
                    found = true;
                    break;
                }
                if (cand.valid && !cand.outer) break;
                f = (f + 1) % n_edges;
            }
            if (!found) continue;
            const Side& sf = sides[f];
            if (!(sf.ld > 0.0)) continue;

            const double cross = se.tan_v.x * sf.tan_v.y - se.tan_v.y * sf.tan_v.x;
            if (cross < kExtensionCornerMinSin) continue;  // collinear, or not a convex corner

            const cv::Point2d le(se.a.x + se.ld * se.ln.x, se.a.y + se.ld * se.ln.y);
            const cv::Point2d lf(sf.a.x + sf.ld * sf.ln.x, sf.a.y + sf.ld * sf.ln.y);
            cv::Point2d x;
            if (!line_intersection(le, se.lt, lf, sf.lt, x)) continue;
            const cv::Point2d d = x - se.b;
            if (std::sqrt(d.dot(d)) > 6.0 * (se.ld + sf.ld) + 2.0) continue;

            cv::Point2d qe[4], qf[4];
            extension_quad(se, se.ln, se.ld, qe);
            extension_quad(sf, sf.ln, sf.ld, qf);

            // Patch: B_e', X, A_f', then back along the polygon from A_f to B_e (just the
            // shared vertex for two directly adjacent sides).
            std::vector<cv::Point2d> patch;
            patch.push_back(qe[2]);
            patch.push_back(x);
            patch.push_back(qf[3]);
            const size_t first = (e + 1) % n_edges;
            for (size_t k = f;; k = (k + n_edges - 1) % n_edges) {
                patch.push_back(P[k]);
                if (k == first) break;
            }
            fill_page_polygon(canvas, patch, width, height);
        }
    }

// ---- Outermost screen-parallel edge alignment -------------------------------------
// Which screen border an outermost edge belongs to.
    enum OuterSide { kOuterLeft = 0, kOuterRight = 1, kOuterTop = 2, kOuterBottom = 3 };

// One OUTERMOST edge of a base panel: edge `edge` runs poly[edge] -> poly[(edge + 1) % n].
    struct OuterEdge {
        size_t panel;     // index into base_polys
        size_t edge;      // edge index inside that polygon
        int side;         // OuterSide
        cv::Point pa;     // the two endpoints as found (page px)
        cv::Point pb;
        double coord;     // mean border-axis coordinate: x for LEFT / RIGHT, y for TOP / BOTTOM (px)
        double length;    // edge length (px)
        double da;        // distance of endpoint pa to the screen border (px)
        double db;        // distance of endpoint pb to the screen border (px)
    };

// Finds every outermost edge of the page. An edge e (A -> B) of panel p is outermost for a
// screen side when ALL of these hold:
//   1. its tilt relative to that screen border is <= kOuterMaxTiltDeg (a steep slash that
//      touches a corner at one point is therefore never outermost) - or, for a DIAGONAL
//      outermost edge, <= kOuterDiagonalMaxTiltDeg (see 3);
//   2. its outward normal faces that border (so the far side of a narrow panel hugging the
//      border is not mistaken for an outer side);
//   3. BOTH endpoints lie within kOuterMarginBandNorm of the border; a diagonal edge
//      (tilt <= kOuterDiagonalMaxTiltDeg) is also accepted when its CLOSER endpoint lies within
//      kOuterMarginBandNorm and its FARTHER endpoint within kOuterDiagonalBandNorm;
//   4. no other panel q != p lies between the edge and the border across the edge's
//      longitudinal span (>= kOuterMinSpanOverlap of the span, along the border axis).
// All 4 sides are tested independently for every panel, so a corner panel reports both of
// its outermost sides (TOP + LEFT for a top-left panel, BOTTOM + RIGHT for bottom-right...).
// Tilts are measured in page pixels (the true geometric angle).
//
// allow_diagonal_outer (default true = the behaviour of every regular page): when false (used
// ONLY for pages with skip_page_snap == true) the diagonal rule is disabled - kOuterDiagonalMaxTiltDeg /
// kOuterDiagonalBandNorm are ignored and ONLY the straight rule (tilt <= kOuterMaxTiltDeg and both
// endpoints within kOuterMarginBandNorm) is evaluated. Genuine page-perimeter edges are still found,
// while genuinely diagonal edges are never reported as outermost (so never moved / rotated).
    void collect_outermost_edges(const std::vector<std::vector<cv::Point>>& polys, int width,
                                 int height, std::vector<OuterEdge>& out,
                                 bool allow_diagonal_outer = true) {
        out.clear();
        const size_t count = polys.size();
        if (count == 0 || width <= 0 || height <= 0) return;

        constexpr double kRadToDeg = 180.0 / 3.14159265358979323846;
        const double w = static_cast<double>(width);
        const double h = static_cast<double>(height);
        const double band_x = static_cast<double>(kOuterMarginBandNorm) * w;
        const double band_y = static_cast<double>(kOuterMarginBandNorm) * h;
        const double tol_x = static_cast<double>(kOuterBetweenTolNorm) * w;
        const double tol_y = static_cast<double>(kOuterBetweenTolNorm) * h;
        const double diag_band_x = static_cast<double>(kOuterDiagonalBandNorm) * w;
        const double diag_band_y = static_cast<double>(kOuterDiagonalBandNorm) * h;

        struct Extent {
            double min_x, max_x, min_y, max_y;
            bool valid;
        };
        std::vector<Extent> ext(count, Extent{0.0, 0.0, 0.0, 0.0, false});
        for (size_t p = 0; p < count; ++p) {
            if (polys[p].size() < 3) continue;
            Extent e{static_cast<double>(polys[p][0].x), static_cast<double>(polys[p][0].x),
                     static_cast<double>(polys[p][0].y), static_cast<double>(polys[p][0].y), true};
            for (const cv::Point& pt : polys[p]) {
                e.min_x = std::min(e.min_x, static_cast<double>(pt.x));
                e.max_x = std::max(e.max_x, static_cast<double>(pt.x));
                e.min_y = std::min(e.min_y, static_cast<double>(pt.y));
                e.max_y = std::max(e.max_y, static_cast<double>(pt.y));
            }
            ext[p] = e;
        }

        for (size_t p = 0; p < count; ++p) {
            if (!ext[p].valid) continue;
            const std::vector<cv::Point>& poly = polys[p];
            const size_t n = poly.size();

            double area2 = 0.0;  // twice the signed (shoelace) area: fixes the outward normal
            for (size_t i = 0; i < n; ++i) {
                const cv::Point& a = poly[i];
                const cv::Point& b = poly[(i + 1) % n];
                area2 += static_cast<double>(a.x) * static_cast<double>(b.y) -
                         static_cast<double>(b.x) * static_cast<double>(a.y);
            }
            if (std::fabs(area2) < 2.0) continue;
            const double winding = area2 > 0.0 ? 1.0 : -1.0;

            for (size_t e = 0; e < n; ++e) {
                const cv::Point& a = poly[e];
                const cv::Point& b = poly[(e + 1) % n];
                const double dx = static_cast<double>(b.x) - static_cast<double>(a.x);
                const double dy = static_cast<double>(b.y) - static_cast<double>(a.y);
                const double len = std::sqrt(dx * dx + dy * dy);
                if (!(len > 1.0)) continue;  // degenerate edge

                // Outward unit normal n = (t.y, -t.x) in the polygon's own winding.
                const double nx = winding * dy / len;
                const double ny = -winding * dx / len;
                const double adx = std::fabs(dx);
                const double ady = std::fabs(dy);

                for (int side = 0; side < 4; ++side) {
                    const bool vertical_side = side == kOuterLeft || side == kOuterRight;

                    // 1. tilt relative to the border (0 = perfectly parallel).
                    const double tilt = (vertical_side ? std::atan2(adx, ady) : std::atan2(ady, adx)) * kRadToDeg;
                    if (tilt > (allow_diagonal_outer ? kOuterDiagonalMaxTiltDeg : kOuterMaxTiltDeg)) continue;

                    // 2. the outward normal must face that border.
                    double toward = 0.0;
                    double da = 0.0, db = 0.0, band = 0.0;  // endpoint distances to the border
                    double diag_band = 0.0;                 // widest allowed far-endpoint distance of a diagonal edge
                    double coord = 0.0, lo = 0.0, hi = 0.0;  // edge coordinate / longitudinal span
                    switch (side) {
                        case kOuterLeft:
                            toward = -nx;
                            da = static_cast<double>(a.x);
                            db = static_cast<double>(b.x);
                            band = band_x;
                            diag_band = diag_band_x;
                            break;
                        case kOuterRight:
                            toward = nx;
                            da = w - static_cast<double>(a.x);
                            db = w - static_cast<double>(b.x);
                            band = band_x;
                            diag_band = diag_band_x;
                            break;
                        case kOuterTop:
                            toward = -ny;
                            da = static_cast<double>(a.y);
                            db = static_cast<double>(b.y);
                            band = band_y;
                            diag_band = diag_band_y;
                            break;
                        default:  // kOuterBottom
                            toward = ny;
                            da = h - static_cast<double>(a.y);
                            db = h - static_cast<double>(b.y);
                            band = band_y;
                            diag_band = diag_band_y;
                            break;
                    }
                    if (toward < 0.5) continue;

                    // 3. both endpoints inside the margin band of that border (unchanged rule for
                    //    near-parallel edges), or - for a diagonal edge - the closer endpoint inside
                    //    the margin band and the farther one inside the wider diagonal band.
                    const bool straight_rule = tilt <= kOuterMaxTiltDeg && da <= band && db <= band;
                    const bool diagonal_rule =
                            allow_diagonal_outer && std::min(da, db) <= band && std::max(da, db) <= diag_band;
                    if (!straight_rule && !diagonal_rule) continue;

                    if (vertical_side) {
                        coord = 0.5 * (static_cast<double>(a.x) + static_cast<double>(b.x));
                        lo = static_cast<double>(std::min(a.y, b.y));
                        hi = static_cast<double>(std::max(a.y, b.y));
                    } else {
                        coord = 0.5 * (static_cast<double>(a.y) + static_cast<double>(b.y));
                        lo = static_cast<double>(std::min(a.x, b.x));
                        hi = static_cast<double>(std::max(a.x, b.x));
                    }
                    const double span = std::max(hi - lo, 1.0);

                    // 4. no other panel between the edge and the border.
                    bool blocked = false;
                    for (size_t q = 0; q < count && !blocked; ++q) {
                        if (q == p || !ext[q].valid) continue;
                        const double q_lo = vertical_side ? ext[q].min_y : ext[q].min_x;
                        const double q_hi = vertical_side ? ext[q].max_y : ext[q].max_x;
                        const double along = std::min(hi, q_hi) - std::max(lo, q_lo);
                        if (along < kOuterMinSpanOverlap * span) continue;

                        switch (side) {
                            case kOuterLeft:   blocked = ext[q].max_x <= coord + tol_x; break;
                            case kOuterRight:  blocked = ext[q].min_x >= coord - tol_x; break;
                            case kOuterTop:    blocked = ext[q].max_y <= coord + tol_y; break;
                            default:           blocked = ext[q].min_y >= coord - tol_y; break;
                        }
                    }
                    if (blocked) continue;

                    out.push_back(OuterEdge{p, e, side, a, b, coord, len, da, db});
                }
            }
        }
    }

// Page-wide pass: makes every outermost edge strictly parallel to its screen border WITHOUT
// pushing it out to the border.
//  * An edge that already bleeds (<= kOuterBleedNorm from 0 / width / height) is set flush; so is
//    a TILTED edge one of whose corners already touches / bleeds the border (the entire edge
//    snaps flush, parallel to that screen border).
//  * All other outermost edges of one side are clustered: edges whose mean border
//    coordinates are within kOuterClusterNorm of each other share ONE target line, the
//    length-weighted average of their actual coordinates (the true outer comic margin, so
//    panels sharing a margin line up cleanly, and nothing is stretched out to the border).
//  * Both endpoints of every outermost edge move onto that target line (x = target for LEFT /
//    RIGHT, y = target for TOP / BOTTOM). A corner panel owns two outermost sides, so both
//    get straightened; the shared corner vertex receives both coordinates.
// A move that would collapse a polygon (contourArea < 1) is discarded for that polygon.
// Safe to call again later: an already aligned page stays where it is.
// allow_diagonal_outer is forwarded to collect_outermost_edges(): pass false (pages with
// skip_page_snap == true only) so that only genuine page-perimeter edges are aligned and every
// diagonal edge is left completely untouched.
    void align_outermost_screen_sides(std::vector<std::vector<cv::Point>>& base_polys, int width,
                                      int height, bool allow_diagonal_outer = true) {
        if (base_polys.empty() || width <= 0 || height <= 0) return;

        std::vector<OuterEdge> edges;
        collect_outermost_edges(base_polys, width, height, edges, allow_diagonal_outer);
        if (edges.empty()) return;

        const std::vector<std::vector<cv::Point>> original = base_polys;
        std::vector<char> touched(base_polys.size(), 0);

        const auto move_edge = [&](const OuterEdge& oe, int target_px) {
            std::vector<cv::Point>& poly = base_polys[oe.panel];
            const size_t f = (oe.edge + 1) % poly.size();
            if (oe.side == kOuterLeft || oe.side == kOuterRight) {
                poly[oe.edge].x = target_px;
                poly[f].x = target_px;
            } else {
                poly[oe.edge].y = target_px;
                poly[f].y = target_px;
            }
            touched[oe.panel] = 1;
        };

        for (int side = 0; side < 4; ++side) {
            const bool vertical_side = side == kOuterLeft || side == kOuterRight;
            const int dim_px = vertical_side ? width : height;
            const double dim = static_cast<double>(dim_px);
            const double border = (side == kOuterRight) ? static_cast<double>(width)
                                                        : (side == kOuterBottom) ? static_cast<double>(height) : 0.0;
            const double bleed_px = static_cast<double>(kOuterBleedNorm) * dim;
            const double cluster_px = static_cast<double>(kOuterClusterNorm) * dim;

            std::vector<const OuterEdge*> open;
            for (const OuterEdge& oe : edges) {
                if (oe.side != side) continue;
                if (std::min(oe.da, oe.db) <= bleed_px || std::fabs(oe.coord - border) <= bleed_px) {
                    move_edge(oe, static_cast<int>(border));  // already bleeding (one corner or the edge): flush
                } else {
                    open.push_back(&oe);
                }
            }
            if (open.empty()) continue;

            std::sort(open.begin(), open.end(),
                      [](const OuterEdge* a, const OuterEdge* b) { return a->coord < b->coord; });

            size_t i = 0;
            while (i < open.size()) {
                // Cluster anchored at its first (lowest) coordinate: every member is within
                // kOuterClusterNorm of every other.
                size_t j = i;
                double sum_wc = 0.0, sum_w = 0.0;
                while (j < open.size() && open[j]->coord - open[i]->coord <= cluster_px) {
                    sum_wc += open[j]->coord * open[j]->length;
                    sum_w += open[j]->length;
                    ++j;
                }
                const double target = sum_w > 0.0 ? sum_wc / sum_w : open[i]->coord;
                const int target_px = clampi(static_cast<int>(std::lround(target)), 0, dim_px);
                for (size_t k = i; k < j; ++k) move_edge(*open[k], target_px);
                i = j;
            }
        }

        for (size_t p = 0; p < base_polys.size(); ++p) {
            if (touched[p] && std::fabs(cv::contourArea(base_polys[p])) < 1.0) {
                base_polys[p] = original[p];  // never let an alignment destroy a panel
            }
        }
    }

// ---- Page-wide base-panel refinement: parallel gutters ----------------------------
// A directed edge of a base polygon (>= 3 vertices), in a winding where the polygon's
// interior lies on one fixed side, so the outward normal n = (t.y, -t.x) is well defined
// (same convention as extrude_bubble_sides()).
    struct GutterEdge {
        cv::Point2d t;   // unit direction  V[e] -> V[e+1]
        cv::Point2d n;   // unit OUTWARD normal
        double len;      // edge length (px)
        bool valid;      // len > 1 px
        bool fixed;      // outermost screen-parallel edge (or on a screen border): never moved or rotated
    };

    struct GutterPoly {
        std::vector<cv::Point2d> v;
        std::vector<GutterEdge> e;
        double area;     // |polygon area| (px^2)
        bool ok;         // >= 3 vertices, non-degenerate
    };

    struct GutterAccum {
        cv::Point2d dir;   // length-weighted target direction (edge's own orientation)
        double shift;      // weighted sum of outward shifts (px)
        double weight;     // sum of weights (shared span, px)
    };

// True when both endpoints sit on the same screen border (vertices are integer pixels
// held in doubles, so the comparison is exact).
    inline bool screen_bounded_edge(const cv::Point2d& a, const cv::Point2d& b, int width, int height) {
        const double w = static_cast<double>(width);
        const double h = static_cast<double>(height);
        return (a.x == 0.0 && b.x == 0.0) || (a.x == w && b.x == w) ||
               (a.y == 0.0 && b.y == 0.0) || (a.y == h && b.y == h);
    }

// True when the edge a-b (either direction) of panel `panel` is one of its outermost
// screen-parallel edges (see collect_outermost_edges).
    inline bool is_outermost_edge(const std::vector<OuterEdge>& outer, size_t panel,
                                  const cv::Point2d& a, const cv::Point2d& b) {
        for (const OuterEdge& oe : outer) {
            if (oe.panel != panel) continue;
            const cv::Point2d pa(static_cast<double>(oe.pa.x), static_cast<double>(oe.pa.y));
            const cv::Point2d pb(static_cast<double>(oe.pb.x), static_cast<double>(oe.pb.y));
            if ((a == pa && b == pb) || (a == pb && b == pa)) return true;
        }
        return false;
    }



// Counts non-degenerate edges across all extracted base polygons that are diagonal
// (tilted > kAxisSnapDegrees, or drifting past kRectSnapMaxDriftNorm across a wide span).
    int count_page_diagonal_edges(const std::vector<std::vector<cv::Point>>& polys,
                                  int width, int height) {
        int diagonal_edges = 0;
        for (const std::vector<cv::Point>& poly : polys) {
            const size_t n = poly.size();
            if (n < 3) continue;
            for (size_t i = 0; i < n; ++i) {
                const cv::Point2d a(static_cast<double>(poly[i].x), static_cast<double>(poly[i].y));
                const cv::Point2d b(static_cast<double>(poly[(i + 1) % n].x),
                                    static_cast<double>(poly[(i + 1) % n].y));
                const cv::Point2d d = b - a;
                if (d.dot(d) <= 1.0) continue;
                if (!is_axis_aligned_edge(a, b, width, height)) {
                    ++diagonal_edges;
                }
            }
        }
        return diagonal_edges;
    }

// True when at least one non-degenerate edge of the polygon is diagonal (!is_axis_aligned_edge).
    bool polygon_has_diagonal_edge(const std::vector<cv::Point>& poly, int width, int height) {
        const size_t n = poly.size();
        if (n < 3) return false;
        for (size_t i = 0; i < n; ++i) {
            const cv::Point2d a(static_cast<double>(poly[i].x), static_cast<double>(poly[i].y));
            const cv::Point2d b(static_cast<double>(poly[(i + 1) % n].x),
                                static_cast<double>(poly[(i + 1) % n].y));
            const cv::Point2d d = b - a;
            if (d.dot(d) <= 1.0) continue;
            if (!is_axis_aligned_edge(a, b, width, height)) return true;
        }
        return false;
    }

    bool build_gutter_poly(const std::vector<cv::Point>& poly, int width, int height,
                           const std::vector<OuterEdge>& outer, size_t panel_index, GutterPoly& q) {
        q.ok = false;
        q.area = 0.0;
        const size_t n = poly.size();
        if (n < 3) return false;
        q.v.resize(n);
        for (size_t i = 0; i < n; ++i) {
            q.v[i] = cv::Point2d(static_cast<double>(poly[i].x), static_cast<double>(poly[i].y));
        }
        double area2 = 0.0;
        for (size_t i = 0; i < n; ++i) {
            const cv::Point2d& a = q.v[i];
            const cv::Point2d& b = q.v[(i + 1) % n];
            area2 += a.x * b.y - b.x * a.y;
        }
        if (std::fabs(area2) < 2.0) return false;
        if (area2 < 0.0) std::reverse(q.v.begin(), q.v.end());  // clockwise screen winding
        q.area = 0.5 * std::fabs(area2);

        q.e.resize(n);
        for (size_t e = 0; e < n; ++e) {
            const cv::Point2d& a = q.v[e];
            const cv::Point2d& b = q.v[(e + 1) % n];
            const cv::Point2d d = b - a;
            GutterEdge& ed = q.e[e];
            ed.len = std::sqrt(d.dot(d));
            ed.valid = ed.len > 1.0;
            ed.fixed = false;
            ed.t = cv::Point2d(1.0, 0.0);
            ed.n = cv::Point2d(0.0, -1.0);
            if (!ed.valid) continue;
            ed.t = cv::Point2d(d.x / ed.len, d.y / ed.len);
            ed.n = cv::Point2d(ed.t.y, -ed.t.x);
            ed.fixed = screen_bounded_edge(a, b, width, height) || is_outermost_edge(outer, panel_index, a, b);
        }
        q.ok = true;
        return true;
    }

// Passes 2A & 2C. Makes the facing edges of neighbouring base panels PARALLEL at a common
// gutter spacing of kPanelSpacingNorm (x min(width, height) pixels), across both 4-sided
// quads and carved N-gon panels (>= 3 vertices).
//
// Two edges e_p (panel p) and e_q (panel q), p < q, form a gutter pair when
//   * their outward normals point toward each other: n_p . n_q <= -cos(kGutterParallelMaxAngleDeg);
//   * their projections on the shared tangent overlap by >= kGutterMinSharedSpan of the
//     shorter edge;
//   * the signed perpendicular gap g (> 0 gutter, < 0 overlap) lies within
//     +-kGutterMatchMaxDistNorm x min(width, height).
// The pair's target direction is the length-weighted average of the two edge directions
// (snapped to exact horizontal / vertical within kAxisSnapDegrees). Both edges are then
// moved so that they are parallel to it and `target_gap` apart: symmetrically, or - when
// one of them lies on a screen border - with the screen edge kept fixed and ONLY the other
// edge moved. An edge that belongs to several pairs gets the span-weighted mean of its
// targets. Panel vertices are rebuilt by intersecting adjacent edge lines, clamped to the
// page. A panel whose rebuilt outline would jump, invert winding, or change area wildly keeps
// its original outline. Outermost screen-parallel edges (collect_outermost_edges) are fixed:
// never moved or tilted, so their corners stay on the aligned line.
//
// Mixed pairs: when ONE edge is straight (is_axis_aligned_dir) and the other diagonal, the
// angle limit widens to kGutterDiagonalToStraightMaxDeg and the gap limit to
// kGutterDiagonalMaxDistNorm (both the midpoint gap and the closest endpoint's perpendicular
// distance to the straight edge's line are checked). The straight edge is NEVER tilted or
// shifted: its axis-snapped direction is the target and only the diagonal edge is shifted /
// rotated until it is strictly parallel to it at kPanelSpacingNorm. Straight/straight and
// diagonal/diagonal pairs keep the original limits and behaviour.
//
// preserve_diagonals (default false = every regular page, behaviour unchanged) is set ONLY for
// pages with skip_page_snap == true. Then:
//   a) mixed pairs are skipped: a diagonal edge is never flattened against a straight neighbour;
//      diagonal edges only pair with facing diagonal edges, straight with straight;
//   b) snap_direction_to_axis() is only applied to axis-aligned pairs / edges: a diagonal pair
//      keeps the exact length-weighted average direction of its facing edges (its true slope);
//   c) the gap of every diagonal pair is brought to exactly target_gap along the shared diagonal
//      direction. A diagonal edge that faces SEVERAL panels (a long slanted row divider) acts as
//      the reference line ("spine"): it keeps its own direction and position and every single
//      facing edge is moved onto the parallel line target_gap away, so the whole gutter has a
//      uniform width. Otherwise the shifts are symmetric (or only the non-fixed edge moves);
//   d) all guards (kGutterMaxCornerShiftNorm, kGutterMinAreaRatio, kGutterMaxAreaRatio and the
//      is_inset_panel_pair skip) stay as they are.
// The outermost (fixed) edges are then collected with allow_diagonal_outer == false so that they
// are the same set align_outermost_screen_sides(..., false) works on.
    void parallelize_panel_gutters(std::vector<std::vector<cv::Point>>& base_polys, int width,
                                   int height, bool preserve_diagonals = false,
                                   const std::vector<char>* extruded_panels = nullptr) {
        const size_t count = base_polys.size();
        if (count < 2 || width <= 0 || height <= 0) return;

        constexpr double kDegToRad = 3.14159265358979323846 / 180.0;
        const double dim = static_cast<double>(std::min(width, height));
        const double max_dist = static_cast<double>(kGutterMatchMaxDistNorm) * dim;
        const double target_gap = static_cast<double>(kPanelSpacingNorm) * dim;
        const double min_antiparallel = -std::cos(kGutterParallelMaxAngleDeg * kDegToRad);
        const double min_antiparallel_mixed = -std::cos(kGutterDiagonalToStraightMaxDeg * kDegToRad);
        const double max_dist_mixed = static_cast<double>(kGutterDiagonalMaxDistNorm) * dim;
        const double max_corner_shift =
                static_cast<double>(kGutterMaxCornerShiftNorm) * static_cast<double>(std::max(width, height));

        std::vector<OuterEdge> outer;
        collect_outermost_edges(base_polys, width, height, outer, /*allow_diagonal_outer=*/!preserve_diagonals);

        std::vector<GutterPoly> polys_data(count);
        std::vector<size_t> edge_offset(count + 1, 0);
        for (size_t p = 0; p < count; ++p) {
            build_gutter_poly(base_polys[p], width, height, outer, p, polys_data[p]);
            // In post-extrusion mode, allow extruded edges near margins to align with neighbors
            // unless they actually sit flush on the screen border.
            if (extruded_panels != nullptr && p < extruded_panels->size() &&
                (*extruded_panels)[p] != 0 && polys_data[p].ok) {
                const size_t n = polys_data[p].v.size();
                for (size_t e = 0; e < n; ++e) {
                    polys_data[p].e[e].fixed = screen_bounded_edge(
                            polys_data[p].v[e], polys_data[p].v[(e + 1) % n], width, height);
                }
            }
            edge_offset[p + 1] = edge_offset[p] + (polys_data[p].ok ? polys_data[p].v.size() : 0);
        }

        std::vector<GutterAccum> acc(edge_offset[count], GutterAccum{cv::Point2d(0.0, 0.0), 0.0, 0.0});
        bool any_pair = false;
        // preserve_diagonals only: number of facing partner edges every edge has (filled by the counting pass).
        std::vector<int> partners(preserve_diagonals ? edge_offset[count] : 0, 0);
        const bool post_extrusion = (extruded_panels != nullptr);

        // One visit over every candidate pair. count_only (preserve_diagonals only) just counts the
        // partners of each edge; otherwise the pair's shifts / directions are accumulated.
        const auto visit_pairs = [&](bool count_only) {
            for (size_t p = 0; p < count; ++p) {
                if (!polys_data[p].ok) continue;
                const size_t np_edges = polys_data[p].v.size();
                for (size_t q = p + 1; q < count; ++q) {
                    if (!polys_data[q].ok) continue;
                    const bool ext_p = post_extrusion && p < extruded_panels->size() && (*extruded_panels)[p] != 0;
                    const bool ext_q = post_extrusion && q < extruded_panels->size() && (*extruded_panels)[q] != 0;
                    if (post_extrusion && !ext_p && !ext_q) continue;
                    if (is_inset_panel_pair(base_polys[p], base_polys[q])) continue;
                    const size_t nq_edges = polys_data[q].v.size();
                    for (size_t ep = 0; ep < np_edges; ++ep) {
                        const GutterEdge& lp = polys_data[p].e[ep];
                        if (!lp.valid) continue;
                        for (size_t eq = 0; eq < nq_edges; ++eq) {
                            const GutterEdge& lq = polys_data[q].e[eq];
                            if (!lq.valid) continue;
                            if (lp.fixed && lq.fixed) continue;

                            const cv::Point2d& p0 = polys_data[p].v[ep];
                            const cv::Point2d& p1 = polys_data[p].v[(ep + 1) % np_edges];
                            const cv::Point2d& q0 = polys_data[q].v[eq];
                            const cv::Point2d& q1 = polys_data[q].v[(eq + 1) % nq_edges];

                            // One straight + one diagonal edge: wider limits, only the diagonal moves.
                            const bool p_straight = is_axis_aligned_edge(p0, p1, width, height);
                            const bool q_straight = is_axis_aligned_edge(q0, q1, width, height);
                            const bool mixed = p_straight != q_straight;
                            if (preserve_diagonals && mixed) continue;  // never flatten a diagonal edge against a straight one
                            if (mixed && (p_straight ? lq.fixed : lp.fixed)) continue;  // the diagonal edge cannot move

                            // Reference spine selection: in post-extrusion mode anchor the clean neighbor;
                            // otherwise anchor higher-degree diagonal dividers.
                            bool spine_p = false, spine_q = false;
                            if (post_extrusion && ext_p != ext_q) {
                                spine_p = !ext_p;
                                spine_q = !ext_q;
                            } else if (preserve_diagonals && !count_only && !p_straight && !lp.fixed && !lq.fixed) {
                                const int cnt_p = partners[edge_offset[p] + ep];
                                const int cnt_q = partners[edge_offset[q] + eq];
                                spine_p = cnt_p > cnt_q;
                                spine_q = cnt_q > cnt_p;
                            }

                        if (lp.n.dot(lq.n) > (mixed ? min_antiparallel_mixed : min_antiparallel)) continue;  // not facing each other

                        // Target direction (in panel p's edge orientation).
                        cv::Point2d t_target;
                        if (mixed) {
                            // The straight neighbour is never tilted: its axis-snapped direction wins.
                            t_target = p_straight ? lp.t : cv::Point2d(-lq.t.x, -lq.t.y);
                            snap_direction_to_axis(t_target);
                        } else if (lp.fixed) {
                            t_target = lp.t;
                        } else if (lq.fixed) {
                            t_target = cv::Point2d(-lq.t.x, -lq.t.y);
                        } else if (spine_p) {
                            t_target = lp.t;
                        } else if (spine_q) {
                            t_target = cv::Point2d(-lq.t.x, -lq.t.y);
                        } else {
                            const cv::Point2d sum(lp.len * lp.t.x - lq.len * lq.t.x,
                                                  lp.len * lp.t.y - lq.len * lq.t.y);
                            if (!unit_vector(sum, t_target)) continue;
                            // A diagonal pair keeps its exact average slope; only axis-aligned pairs snap.
                            if (!preserve_diagonals || p_straight) snap_direction_to_axis(t_target);
                        }
                        const cv::Point2d n_p(t_target.y, -t_target.x);  // outward normal of p


                        // Longitudinal overlap along the shared tangent.
                        const double a0 = p0.dot(t_target), a1 = p1.dot(t_target);
                        const double b0 = q0.dot(t_target), b1 = q1.dot(t_target);
                        const double a_lo = std::min(a0, a1), a_hi = std::max(a0, a1);
                        const double b_lo = std::min(b0, b1), b_hi = std::max(b0, b1);
                        const double shared = std::min(a_hi, b_hi) - std::max(a_lo, b_lo);
                        const double shorter = std::min(a_hi - a_lo, b_hi - b_lo);
                        if (!(shorter > 1.0) || !(shared >= kGutterMinSharedSpan * shorter)) continue;

                        // Signed perpendicular gap along p's outward normal.
                        const cv::Point2d mp = 0.5 * (p0 + p1);
                        const cv::Point2d mq = 0.5 * (q0 + q1);
                        const double g = (mq - mp).dot(n_p);
                        const double gap_limit = mixed ? max_dist_mixed : max_dist;
                        if (g < -gap_limit || g > gap_limit) continue;
                        if (mixed) {
                            // Closest diagonal endpoint's perpendicular distance to the straight edge's line.
                            const cv::Point2d& s0 = p_straight ? p0 : q0;
                            const cv::Point2d n_s = p_straight ? n_p : cv::Point2d(-n_p.x, -n_p.y);  // straight edge's outward normal
                            const cv::Point2d& d0 = p_straight ? q0 : p0;
                            const cv::Point2d& d1 = p_straight ? q1 : p1;
                            const double e0 = std::fabs((d0 - s0).dot(n_s));
                            const double e1 = std::fabs((d1 - s0).dot(n_s));
                            if (std::min(e0, e1) > max_dist_mixed) continue;
                        }

                        if (count_only) {
                            ++partners[edge_offset[p] + ep];
                            ++partners[edge_offset[q] + eq];
                            continue;
                        }

                        // Outward shifts (px along each edge's own outward normal) that give
                        // a gap of exactly target_gap: both edges move toward each other by
                        // (g - target_gap) / 2, or only the non-screen edge moves.
                        const double gap_err = g - target_gap;
                        double shift_p = 0.0, shift_q = 0.0;
                        if (mixed) {
                            // straight edge: shift 0; ONLY the diagonal edge moves / rotates.
                            if (p_straight) shift_q = gap_err;
                            else shift_p = gap_err;
                        } else if (lp.fixed) {
                            shift_q = gap_err;
                        } else if (lq.fixed) {
                            shift_p = gap_err;
                        } else if (spine_p) {
                            shift_q = gap_err;  // reference edge stays, the facing edge moves onto the parallel line
                        } else if (spine_q) {
                            shift_p = gap_err;
                        } else {
                            shift_p = 0.5 * gap_err;
                            shift_q = 0.5 * gap_err;
                        }

                        if (post_extrusion) {
                            // Never pull an extruded text edge inward (where it could slice off speech bubbles);
                            // allow outward expansion into remaining gutter room or pure parallel angle alignment.
                            if (ext_p && shift_p < 0.0) shift_p = 0.0;
                            if (ext_q && shift_q < 0.0) shift_q = 0.0;
                        }

                        if (!lp.fixed) {
                            GutterAccum& ap = acc[edge_offset[p] + ep];
                            ap.dir += cv::Point2d(t_target.x * shared, t_target.y * shared);
                            ap.shift += shift_p * shared;
                            ap.weight += shared;
                        }
                        if (!lq.fixed) {
                            GutterAccum& aq = acc[edge_offset[q] + eq];
                            aq.dir += cv::Point2d(-t_target.x * shared, -t_target.y * shared);
                            aq.shift += shift_q * shared;
                            aq.weight += shared;
                        }
                        any_pair = true;
                    }
                }
            }
        }
        };  // visit_pairs

        if (preserve_diagonals) visit_pairs(true);
        visit_pairs(false);
        if (!any_pair) return;

        // Rebuild every touched panel from its adjusted edge lines.
        std::vector<cv::Point2d> line_p, line_t;
        std::vector<char> touched;
        for (size_t p = 0; p < count; ++p) {
            const GutterPoly& qd = polys_data[p];
            if (!qd.ok) continue;

            const size_t n = qd.v.size();
            line_p.resize(n);
            line_t.resize(n);
            touched.assign(n, 0);
            bool any_touched = false;
            for (size_t e = 0; e < n; ++e) {
                line_p[e] = qd.v[e];
                line_t[e] = qd.e[e].t;
                const GutterAccum& a = acc[edge_offset[p] + e];
                if (qd.e[e].fixed || !qd.e[e].valid || !(a.weight > 0.0)) continue;
                cv::Point2d d;
                if (!unit_vector(a.dir, d)) continue;
                // A diagonal edge keeps its exact direction; only an axis-aligned edge snaps.
                if (!preserve_diagonals ||
                    is_axis_aligned_edge(qd.v[e], qd.v[(e + 1) % n], width, height)) {
                    snap_direction_to_axis(d);
                }
                const cv::Point2d nrm(d.y, -d.x);
                const double shift = a.shift / a.weight;
                const cv::Point2d mid = 0.5 * (qd.v[e] + qd.v[(e + 1) % n]);
                line_p[e] = cv::Point2d(mid.x + nrm.x * shift, mid.y + nrm.y * shift);
                line_t[e] = d;
                touched[e] = 1;
                any_touched = true;
            }
            if (!any_touched) continue;

            std::vector<cv::Point> rebuilt;
            rebuilt.reserve(n);
            for (size_t i = 0; i < n; ++i) {
                const size_t prev = (i + n - 1) % n;
                cv::Point2d v = qd.v[i];
                if (touched[prev] || touched[i]) {
                    cv::Point2d cand;
                    if (line_intersection(line_p[prev], line_t[prev], line_p[i], line_t[i], cand)) {
                        const cv::Point2d d = cand - qd.v[i];
                        if (std::sqrt(d.dot(d)) <= max_corner_shift) v = cand;
                    }
                }
                v.x = std::max(0.0, std::min(static_cast<double>(width), v.x));
                v.y = std::max(0.0, std::min(static_cast<double>(height), v.y));
                rebuilt.push_back(cv::Point(cvRound(v.x), cvRound(v.y)));
            }

            double new_area2 = 0.0;
            for (size_t i = 0; i < rebuilt.size(); ++i) {
                const cv::Point& a = rebuilt[i];
                const cv::Point& b = rebuilt[(i + 1) % rebuilt.size()];
                new_area2 += static_cast<double>(a.x) * static_cast<double>(b.y) -
                             static_cast<double>(b.x) * static_cast<double>(a.y);
            }
            if (new_area2 <= 2.0) continue;  // folded / inverted winding
            const double new_area = 0.5 * new_area2;
            if (new_area < kGutterMinAreaRatio * qd.area || new_area > kGutterMaxAreaRatio * qd.area) continue;

            // Store in the normalised clockwise winding the polygon was processed in.
            base_polys[p] = rebuilt;
        }
    }

// ---- Page-wide base-panel refinement: two-priority overlap cutting -----------------
    void raster_polygon(cv::Mat& mask, const std::vector<cv::Point>& poly, const cv::Point& origin) {
        const cv::Point* pts = poly.data();
        const int npts = static_cast<int>(poly.size());
        cv::fillPoly(mask, &pts, &npts, 1, cv::Scalar(255), cv::LINE_8, 0,
                     cv::Point(-origin.x, -origin.y));
    }



// Continuous irregularity score of a base polygon (page px); higher = more irregular.
//   rect_deficit    1 - polygon area / bounding-box area (0 for an upright rectangle)
//   vertex_penalty  0.15 per vertex beyond 4 (a carved, notched panel)
//   tilt_penalty    0.25 x the mean |sin(2 a)| over the edges (a = edge angle): 0 for
//                   horizontal / vertical edges, 1 for 45 deg diagonals. |.| keeps both
//                   diagonal directions positive.
    double shape_irregularity(const std::vector<cv::Point>& poly) {
        if (poly.size() < 3) return 4.0;  // degenerate: maximally irregular

        const double rect_deficit =
                1.0 - (std::fabs(cv::contourArea(poly)) /
                       std::max(1.0, static_cast<double>(cv::boundingRect(poly).area())));
        const double vertex_penalty = 0.15 * std::max(0, static_cast<int>(poly.size()) - 4);

        double tilt_sum = 0.0;
        int tilt_edges = 0;
        for (size_t i = 0; i < poly.size(); ++i) {
            const cv::Point& a = poly[i];
            const cv::Point& b = poly[(i + 1) % poly.size()];
            const double dx = static_cast<double>(b.x) - static_cast<double>(a.x);
            const double dy = static_cast<double>(b.y) - static_cast<double>(a.y);
            if (dx == 0.0 && dy == 0.0) continue;  // degenerate edge
            tilt_sum += std::fabs(std::sin(2.0 * std::atan2(dy, dx)));
            ++tilt_edges;
        }
        const double tilt_penalty = tilt_edges > 0 ? 0.25 * (tilt_sum / static_cast<double>(tilt_edges)) : 0.0;
        return rect_deficit + vertex_penalty + tilt_penalty;
    }

// Rasterised base panels on a reduced grid (at most kOverlapGridMaxEdge px per edge), used
// ONLY to measure areas and pairwise overlaps. Both are ratios, so the grid resolution does
// not matter, and it keeps the memory of up to kMaxPanels masks small on 32-bit devices.
// The actual cuts are made at full page resolution (carve_panel_against).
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

        // Adds one more panel (a sub-rectangle appended by the cut decomposition).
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

// Thin-excess trimming of a freshly subtracted cut mask `carved` (CV_8U, in place), shared by
// carve_panel_against() and the Priority 1 non-encapsulated fallback. Off when
// kCutThinExcessMaxThicknessNorm x min(width, height) rounds to < 2 px. `carved` is opened with a
// square kernel k = (max_thick_px | 1) to isolate the main body (largest contour); every
// component the opening removed that is NOT an elongated thin strip (thicker than max_thick_px,
// or shorter than kCutThinExcessMinAspect x its thickness) is drawn back. The trimmed body
// replaces `carved` only when it removes no more than kCutThinExcessMaxAreaRatio of it and still
// keeps min_keep_ratio x ref_area px^2 (ref_area = the panel's area before the cut).
    void trim_thin_cut_excess(cv::Mat& carved, double ref_area, double min_keep_ratio, int width,
                              int height) {
        const int max_thick_px = static_cast<int>(std::lround(
                static_cast<double>(kCutThinExcessMaxThicknessNorm) *
                static_cast<double>(std::min(width, height))));
        if (max_thick_px < 2) return;

        const int k = (max_thick_px | 1);
        cv::Mat body;
        cv::morphologyEx(carved, body, cv::MORPH_OPEN,
                         cv::getStructuringElement(cv::MORPH_RECT, cv::Size(k, k)),
                         cv::Point(-1, -1), 1, cv::BORDER_REPLICATE);

        std::vector<std::vector<cv::Point>> body_contours;
        cv::findContours(body, body_contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE);
        const std::vector<cv::Point>* body_largest = largest_contour(body_contours);
        if (body_largest == nullptr) return;

        // Main panel body: the largest contour of the opened mask, filled (never
        // larger than the cut mask itself).
        cv::Mat core_mask(carved.size(), CV_8U, cv::Scalar(0));
        const std::vector<std::vector<cv::Point>> body_fill{*body_largest};
        cv::drawContours(core_mask, body_fill, 0, cv::Scalar(255), cv::FILLED);
        cv::bitwise_and(core_mask, carved, core_mask);

        // Everything the opening shaved off, component by component.
        cv::Mat excess_mask;
        cv::subtract(carved, core_mask, excess_mask);
        std::vector<std::vector<cv::Point>> excess_contours;
        cv::findContours(excess_mask, excess_contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE);
        for (size_t i = 0; i < excess_contours.size(); ++i) {
            const cv::RotatedRect rr = cv::minAreaRect(excess_contours[i]);
            const float short_side = std::min(rr.size.width, rr.size.height);
            const float long_side = std::max(rr.size.width, rr.size.height);
            const bool thick = short_side > static_cast<float>(max_thick_px);
            const bool stubby = long_side < kCutThinExcessMinAspect * std::max(1.0f, short_side);
            // Not an elongated thin strip: a genuine corner / lobe, keep it.
            if (thick || stubby) {
                cv::drawContours(core_mask, excess_contours, static_cast<int>(i), cv::Scalar(255),
                                 cv::FILLED);
            }
        }

        const double core_area = static_cast<double>(cv::countNonZero(core_mask));
        const double carved_area = static_cast<double>(cv::countNonZero(carved));
        if (carved_area > 0.0 && core_area >= (1.0 - kCutThinExcessMaxAreaRatio) * carved_area &&
            core_area >= min_keep_ratio * ref_area) {
            carved = core_mask;
        }
    }

// Subtracts the union of `cutters` (each dilated by gap_pad px, the gutter half-spacing) from
// polys[target] at FULL page resolution. Right after the subtraction, thin excess strips the
// cut left behind are trimmed (kCutThinExcess*): the cut mask is opened with a square kernel
// of max_thick_px = round(kCutThinExcessMaxThicknessNorm x min(width, height)) px (made odd) to
// isolate the main body (largest contour); what the opening removed is split into connected
// components, and every component that is NOT an elongated thin strip (thicker than
// max_thick_px, or shorter than kCutThinExcessMinAspect x its thickness - e.g. the sharp tip
// of a diagonal / triangular panel or a genuine lobe) is drawn back onto the body. The trimmed
// body replaces the plain cut only when it removes no more than kCutThinExcessMaxAreaRatio of
// the cut panel and still keeps min_keep_ratio of the original area.
// The largest external contour of what is left, simplified with
// approxPolyDP(kExtensionSimplifyEpsilonPx), replaces polys[target] when it has >= 3 vertices
// and keeps at least min_keep_ratio of the original area.
// Returns true when polys[target] was replaced.
    bool carve_panel_against(std::vector<std::vector<cv::Point>>& polys, size_t target,
                             const std::vector<size_t>& cutters, int gap_pad,
                             const cv::Mat& gap_kernel, int width, int height,
                             double min_keep_ratio) {
        if (polys[target].size() < 3 || cutters.empty()) return false;

        const cv::Rect page_rect(0, 0, width, height);
        const double target_area = std::fabs(cv::contourArea(polys[target]));
        const cv::Rect box = cv::boundingRect(polys[target]) & page_rect;
        if (box.empty() || !(target_area > 0.0)) return false;

        // Kernel width (~3.5% of shorter page edge, always < kMinPanelWidth/Height) to shave
        // thin leftover ribbons/prongs after subtracting overlapping neighbors.
        const int thin_k = std::max(
                7, (static_cast<int>(std::lround(0.035 * static_cast<double>(std::min(width, height)))) | 1));
        const int pad = std::max(gap_pad, thin_k / 2) + 1;

        const cv::Rect roi = cv::Rect(box.x - pad, box.y - pad,
                                      box.width + 2 * pad, box.height + 2 * pad) &
                             page_rect;
        if (roi.empty()) return false;

        cv::Mat target_mask(roi.size(), CV_8U, cv::Scalar(0));
        cv::Mat cut_mask(roi.size(), CV_8U, cv::Scalar(0));
        raster_polygon(target_mask, polys[target], roi.tl());
        for (const size_t c : cutters) {
            if (c == target || polys[c].size() < 3) continue;
            raster_polygon(cut_mask, polys[c], roi.tl());
        }
        if (gap_pad > 0) cv::dilate(cut_mask, cut_mask, gap_kernel);

        cv::Mat carved;
        cv::subtract(target_mask, cut_mask, carved);

        // Thin-excess trimming (kCutThinExcessMaxThicknessNorm / kCutThinExcessMinAspect /
        // kCutThinExcessMaxAreaRatio), see trim_thin_cut_excess().
        trim_thin_cut_excess(carved, target_area, min_keep_ratio, width, height);

        const auto extract_clean = [&](const cv::Mat& mask, std::vector<cv::Point>& out_poly) -> bool {
            std::vector<std::vector<cv::Point>> contours;
            cv::findContours(mask, contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE, roi.tl());
            const std::vector<cv::Point>* largest = largest_contour(contours);
            if (largest == nullptr) return false;
            cv::approxPolyDP(*largest, out_poly, kExtensionSimplifyEpsilonPx, true);
            if (out_poly.size() < 3) return false;
            const double area = std::fabs(cv::contourArea(out_poly));
            return area >= 1.0 && area >= min_keep_ratio * target_area;
        };

        cv::Mat opened;
        cv::morphologyEx(carved, opened, cv::MORPH_OPEN,
                         cv::getStructuringElement(cv::MORPH_RECT, cv::Size(thin_k, thin_k)),
                         cv::Point(-1, -1), 1, cv::BORDER_REPLICATE);

        std::vector<cv::Point> cut;
        if (!extract_clean(opened, cut) && !extract_clean(carved, cut)) return false;

        polys[target] = cut;
        return true;
    }

// Removes redundant vertices of a polygon, one at a time (smallest triangle first):
//  * a vertex whose turn angle is < kFirstCutCollinearDeg (interior angle within that many
//    degrees of 180), i.e. two consecutive edges that are practically one straight edge;
//  * a vertex that belongs to an edge shorter than min_edge_px (a chamfer crumb / cut step).
// Stops at 3 vertices. The natural N-gon (L-shape = 6, T-shape = 8, ...) is preserved: nothing
// here ever forces the outline to 4 sides.
    void merge_collinear_vertices(std::vector<cv::Point>& poly, double min_edge_px) {
        constexpr double kRadToDeg = 180.0 / 3.14159265358979323846;
        while (poly.size() > 3) {
            const size_t n = poly.size();
            size_t best = n;
            double best_area2 = std::numeric_limits<double>::infinity();
            for (size_t i = 0; i < n; ++i) {
                const cv::Point& p0 = poly[(i + n - 1) % n];
                const cv::Point& p1 = poly[i];
                const cv::Point& p2 = poly[(i + 1) % n];
                const double ax = static_cast<double>(p1.x) - static_cast<double>(p0.x);
                const double ay = static_cast<double>(p1.y) - static_cast<double>(p0.y);
                const double bx = static_cast<double>(p2.x) - static_cast<double>(p1.x);
                const double by = static_cast<double>(p2.y) - static_cast<double>(p1.y);
                const double la = std::sqrt(ax * ax + ay * ay);
                const double lb = std::sqrt(bx * bx + by * by);

                bool removable = false;
                if (!(la > 1e-9) || !(lb > 1e-9)) {
                    removable = true;  // duplicate point
                } else {
                    const double c = std::max(-1.0, std::min(1.0, (ax * bx + ay * by) / (la * lb)));
                    const double turn_deg = std::acos(c) * kRadToDeg;  // 0 = straight on
                    removable = turn_deg < kFirstCutCollinearDeg || la < min_edge_px || lb < min_edge_px;
                }
                if (!removable) continue;

                const double area2 = std::fabs(ax * by - ay * bx);  // triangle p0 p1 p2 (x2)
                if (area2 < best_area2) {
                    best_area2 = area2;
                    best = i;
                }
            }
            if (best == n) break;
            poly.erase(poly.begin() + static_cast<std::ptrdiff_t>(best));
        }
    }

// Smooths a cut outline and simplifies it to its natural N-gon (NOT forced to 4 sides). `poly`
// is the cut outline (page px).
//  A. Morphological step smoothing: the outline is rasterised on its padded ROI, closed and
//     then opened with a square kernel k = max(3, odd(kFirstCutCleanMorphNorm x min(w, h)));
//     the largest external contour is the smoothed panel.
//  B. Multi-sided simplification: approxPolyDP with
//     eps = max(kExtensionSimplifyEpsilonPx, kFirstCutSimplifyEpsilonNorm x min(w, h)), then
//     merge_collinear_vertices() (turn < kFirstCutCollinearDeg, edges < 1.5% of min(w, h)).
// Returns true and fills `out` when the result has >= 3 vertices and an area of at least
// max(1, min_area) px^2. There is NO acceptance test on the shape itself here: whether the
// cleaned outline is regular enough is decided by is_regular_cut_polygon().
    bool clean_cut_polygon(const std::vector<cv::Point>& poly, double min_area, int width,
                           int height, std::vector<cv::Point>& out) {
        if (poly.size() < 3 || width <= 0 || height <= 0) return false;

        const double scale = static_cast<double>(std::min(width, height));
        const cv::Rect page_rect(0, 0, width, height);
        const cv::Rect box = cv::boundingRect(poly) & page_rect;
        if (box.empty()) return false;

        // ---- Step A: morphological step smoothing --------------------------------------
        const int k = std::max(
                3, (cvRound(static_cast<double>(kFirstCutCleanMorphNorm) * scale) | 1));
        const int pad = k + 2;
        const cv::Rect roi = cv::Rect(box.x - pad, box.y - pad, box.width + 2 * pad,
                                      box.height + 2 * pad) & page_rect;
        if (roi.empty()) return false;

        cv::Mat mask(roi.size(), CV_8U, cv::Scalar(0));
        raster_polygon(mask, poly, roi.tl());
        const cv::Mat kernel = cv::getStructuringElement(cv::MORPH_RECT, cv::Size(k, k));
        cv::morphologyEx(mask, mask, cv::MORPH_CLOSE, kernel, cv::Point(-1, -1), 1,
                         cv::BORDER_REPLICATE);
        cv::morphologyEx(mask, mask, cv::MORPH_OPEN, kernel, cv::Point(-1, -1), 1,
                         cv::BORDER_REPLICATE);

        std::vector<std::vector<cv::Point>> contours;
        cv::findContours(mask, contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE, roi.tl());
        const std::vector<cv::Point>* largest = largest_contour(contours);
        if (largest == nullptr || largest->size() < 3) return false;

        // ---- Step B: multi-sided simplification ----------------------------------------
        const double eps0 = std::max(kExtensionSimplifyEpsilonPx, kFirstCutSimplifyEpsilonNorm * scale);
        const double min_edge_px = 0.015 * scale;
        std::vector<cv::Point> cand;
        cv::approxPolyDP(*largest, cand, eps0, true);
        merge_collinear_vertices(cand, min_edge_px);
        if (cand.size() < 3) return false;

        const double area = std::fabs(cv::contourArea(cand));
        if (!(area >= 1.0) || area < min_area) return false;
        out = cand;
        return true;
    }

// True when a (cleaned) cut outline is already regular and is kept as it is:
// 3..kCutRectTriggerMaxVertices vertices, shape_irregularity <= kCutRectTriggerIrregularity and
// solidity (area / convex hull area) >= kCutRectTriggerMinSolidity.
    bool is_regular_cut_polygon(const std::vector<cv::Point>& poly) {
        if (poly.size() < 3 || static_cast<int>(poly.size()) > kCutRectTriggerMaxVertices) return false;
        const double area = std::fabs(cv::contourArea(poly));
        if (!(area >= 1.0)) return false;
        if (shape_irregularity(poly) > kCutRectTriggerIrregularity) return false;
        std::vector<cv::Point> hull;
        cv::convexHull(poly, hull);
        const double solidity = area / std::max(1.0, std::fabs(cv::contourArea(hull)));
        return solidity >= kCutRectTriggerMinSolidity;
    }

// Largest axis-aligned rectangle made only of non-zero pixels of `mask` (CV_8U): the exact
// O(W x H) "largest rectangle in a histogram" stack algorithm, one histogram per row. Equal areas
// are broken in favour of the squarer rectangle (min side / max side). False when the mask has no
// non-zero pixel.
    bool largest_inscribed_rect(const cv::Mat& mask, cv::Rect& best) {
        if (mask.empty() || mask.type() != CV_8U) return false;
        const int cols = mask.cols;
        const int rows = mask.rows;

        struct Bar {
            int start;
            int h;
        };
        std::vector<int> heights(static_cast<size_t>(cols), 0);
        std::vector<Bar> stack;
        stack.reserve(static_cast<size_t>(cols) + 1);

        long long best_area = 0;
        double best_square = -1.0;
        const auto consider = [&](int x0, int w, int h, int bottom) {
            if (w <= 0 || h <= 0) return;
            const long long area = static_cast<long long>(w) * static_cast<long long>(h);
            const double square = static_cast<double>(std::min(w, h)) / static_cast<double>(std::max(w, h));
            if (area > best_area || (area == best_area && square > best_square)) {
                best_area = area;
                best_square = square;
                best = cv::Rect(x0, bottom - h + 1, w, h);
            }
        };

        for (int y = 0; y < rows; ++y) {
            const uint8_t* row = mask.ptr<uint8_t>(y);
            for (int x = 0; x < cols; ++x) {
                heights[static_cast<size_t>(x)] = row[x] != 0 ? heights[static_cast<size_t>(x)] + 1 : 0;
            }

            stack.clear();
            for (int x = 0; x <= cols; ++x) {
                const int cur = x < cols ? heights[static_cast<size_t>(x)] : 0;  // sentinel flushes the stack
                int start = x;
                while (!stack.empty() && stack.back().h >= cur) {
                    const Bar top = stack.back();
                    stack.pop_back();
                    consider(top.start, x - top.start, top.h, y);
                    start = top.start;
                }
                stack.push_back(Bar{start, cur});
            }
        }
        return best_area > 0;
    }

// Priority 1 FALLBACK (see simplify_irregular_cut_to_single_rect): carves the target WITHOUT
// encapsulating its neighbours. Used only when the grouped-neighbour encapsulation left no valid
// rectangle. The pre-cut region (raw_polys[target], rasterised at full page resolution) loses
// every INDIVIDUAL neighbour q (q != target, !exempt[q], >= 3 vertices) rasterised as its actual
// polygon and dilated by gap_pad - no kCutNeighborClusterGapNorm grouping, no bounding rectangles.
// The result goes through the thin-excess filter (trim_thin_cut_excess), its largest external
// contour through clean_cut_polygon(min_keep_ratio x orig_area), and is kept as its natural
// N-gon (it is NEVER squared into a rectangle, and is_regular_cut_polygon() is not consulted).
// True (out = the N-gon) only when out passes is_valid_panel_bounds() and keeps at least
// min_keep_ratio x orig_area px^2; otherwise false and out is empty.
    bool carve_neighbors_without_encapsulation(
            const std::vector<std::vector<cv::Point>>& polys,
            const std::vector<std::vector<cv::Point>>& raw_polys, size_t target, double orig_area,
            double min_keep_ratio, const std::vector<char>& exempt, int gap_pad, int width,
            int height, std::vector<cv::Point>& out) {
        out.clear();
        if (target >= polys.size() || width <= 0 || height <= 0 || !(orig_area > 0.0)) return false;

        const std::vector<cv::Point>& raw = (target < raw_polys.size() && raw_polys[target].size() >= 3)
                                            ? raw_polys[target]
                                            : polys[target];
        if (raw.size() < 3) return false;

        const cv::Rect page_rect(0, 0, width, height);
        const cv::Rect raw_box = cv::boundingRect(raw) & page_rect;
        if (raw_box.empty()) return false;

        // ROI: the raw panel's box grown past the dilation reach, so a neighbour just outside the
        // box still dilates into it.
        const int pad = std::max(0, gap_pad) + 1;
        const cv::Rect roi = cv::Rect(raw_box.x - pad, raw_box.y - pad, raw_box.width + 2 * pad,
                                      raw_box.height + 2 * pad) &
                             page_rect;
        if (roi.empty()) return false;

        cv::Mat region(roi.size(), CV_8U, cv::Scalar(0));
        cv::Mat cut_mask(roi.size(), CV_8U, cv::Scalar(0));
        raster_polygon(region, raw, roi.tl());
        for (size_t q = 0; q < polys.size(); ++q) {
            if (q == target || polys[q].size() < 3) continue;
            if (q < exempt.size() && exempt[q]) continue;  // a parent that completely contains the target
            raster_polygon(cut_mask, polys[q], roi.tl());
        }
        if (gap_pad > 0) {
            cv::dilate(cut_mask, cut_mask,
                       cv::getStructuringElement(cv::MORPH_ELLIPSE,
                                                 cv::Size(2 * gap_pad + 1, 2 * gap_pad + 1)));
        }

        cv::Mat carved;
        cv::subtract(region, cut_mask, carved);
        if (cv::countNonZero(carved) == 0) return false;  // the neighbours really cover the panel

        trim_thin_cut_excess(carved, orig_area, min_keep_ratio, width, height);

        std::vector<std::vector<cv::Point>> contours;
        cv::findContours(carved, contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE, roi.tl());
        const std::vector<cv::Point>* largest = largest_contour(contours);
        if (largest == nullptr || largest->size() < 3) return false;

        const double min_area = min_keep_ratio * orig_area;
        std::vector<cv::Point> cleaned;
        if (!clean_cut_polygon(*largest, min_area, width, height, cleaned)) return false;
        if (cleaned.size() < 3) return false;

        const cv::Rect b = cv::boundingRect(cleaned) & page_rect;
        if (b.empty() ||
            !is_valid_panel_bounds(static_cast<float>(b.x) / static_cast<float>(width),
                                   static_cast<float>(b.y) / static_cast<float>(height),
                                   static_cast<float>(b.width) / static_cast<float>(width),
                                   static_cast<float>(b.height) / static_cast<float>(height))) {
            return false;
        }
        if (!(std::fabs(cv::contourArea(cleaned)) >= min_area)) return false;

        out = cleaned;
        return true;
    }

// Turns a Priority 1 / Priority 2 cut panel into its final base outline. polys[target] is the
// carved polygon the cut just produced, raw_polys[target] the SAME panel's raw polygon BEFORE any
// cut; `orig_area` is the panel's area BEFORE this cut and `min_keep_ratio` the share of it the
// result must keep.
//  1. clean_cut_polygon(): gentle morphological step smoothing + collinear vertex merging (when the
//     smoothing would eat the panel the raw carved outline is used instead). When the cleaned
//     outline is regular (is_regular_cut_polygon) it is kept as it is (out = cleaned,
//     replaced = false).
//  2. Otherwise (replaced = true) the raw pre-cut panel is encapsulated in ONE rectangle:
//     encap_rect = its bounding box, or the WHOLE PAGE when that box covers >=
//     kCutEncapsulateFullPageRatio of the page area. The active neighbours (>= 3 vertices, not
//     exempt: `exempt[q]` marks the parents that completely contain the target and must never be
//     subtracted) whose bounding boxes touch encap_rect grown by gap_pad are grouped by proximity
//     (connected components: horizontal AND vertical bounding-box gap <=
//     kCutNeighborClusterGapNorm x min(width, height)). Each cluster is encapsulated in ONE
//     rectangle (the union of its members' boxes, so close neighbours become one combined
//     rectangle and far ones stay individual) grown by gap_pad (the half-gutter) and subtracted
//     from free_mask (= encap_rect, 255). The single largest inscribed axis-aligned rectangle of
//     free_mask must pass is_valid_panel_bounds() and keep >= min_keep_ratio x orig_area.
//  3. Priority 1 ONLY (allow_ngon_fallback = true): when step 2 finds no valid rectangle the panel
//     is not given up yet; carve_neighbors_without_encapsulation() subtracts the individual
//     neighbour polygons (no clustering, no encapsulation) from the raw pre-cut region, thin-excess
//     filters it and keeps the natural N-gon (out = N-gon, replaced = false,
//     *used_ngon_fallback = true). A rectangle that step 2 does find is always kept as it is.
//  Returns false (out empty) only when neither a valid rectangle nor (Priority 1) a valid N-gon
//  fits: the caller then clears the panel so it is skipped. A cut panel NEVER creates extra panels.
//  skip_page_snap (default false = regular pages, unchanged): when true, a cleaned outline that
//  still has a diagonal edge (!is_axis_aligned_edge) is NEVER replaced by an axis-aligned rectangle;
//  it is kept as it is when it has >= 3 vertices and area >= min_keep_ratio x orig_area.
    bool simplify_irregular_cut_to_single_rect(const std::vector<std::vector<cv::Point>>& polys,
                                               const std::vector<std::vector<cv::Point>>& raw_polys,
                                               size_t target, double orig_area, double min_keep_ratio,
                                               const std::vector<char>& exempt, int gap_pad,
                                               int width, int height,
                                               std::vector<cv::Point>& out, bool& replaced,
                                               bool skip_page_snap = false,
                                               bool allow_ngon_fallback = false,
                                               bool* used_ngon_fallback = nullptr) {
        out.clear();
        replaced = false;
        if (used_ngon_fallback != nullptr) *used_ngon_fallback = false;
        if (target >= polys.size() || polys[target].size() < 3 || width <= 0 || height <= 0) return false;

        std::vector<cv::Point> cleaned;
        if (!clean_cut_polygon(polys[target], min_keep_ratio * orig_area, width, height, cleaned)) {
            cleaned = polys[target];
        }
        if (is_regular_cut_polygon(cleaned)) {
            out = cleaned;
            return true;
        }
        if (skip_page_snap && cleaned.size() >= 3 && polygon_has_diagonal_edge(cleaned, width, height) &&
            std::fabs(cv::contourArea(cleaned)) >= min_keep_ratio * orig_area) {
            out = cleaned;  // diagonal cut panel: keep its true diagonal outline, never a rectangle
            return true;
        }

        // ---- the cut panel is too irregular: ONE regular rectangle instead of dropping it ----
        replaced = true;

        // Priority 1 only: the encapsulation below found no valid rectangle -> N-gon fallback.
        const auto try_ngon_fallback = [&]() -> bool {
            if (!allow_ngon_fallback) return false;
            std::vector<cv::Point> ngon;
            if (!carve_neighbors_without_encapsulation(polys, raw_polys, target, orig_area,
                                                       min_keep_ratio, exempt, gap_pad, width,
                                                       height, ngon)) {
                return false;
            }
            out = ngon;
            replaced = false;  // an N-gon, not an axis-aligned rectangle
            if (used_ngon_fallback != nullptr) *used_ngon_fallback = true;
            return true;
        };
        const cv::Rect page_rect(0, 0, width, height);
        const double page_area = static_cast<double>(width) * static_cast<double>(height);
        const std::vector<cv::Point>& raw = (target < raw_polys.size() && raw_polys[target].size() >= 3)
                                            ? raw_polys[target]
                                            : polys[target];
        const cv::Rect raw_box = cv::boundingRect(raw) & page_rect;
        if (raw_box.empty()) return try_ngon_fallback();
        const cv::Rect encap_rect =
                (static_cast<double>(raw_box.area()) >= kCutEncapsulateFullPageRatio * page_area) ? page_rect
                                                                                                  : raw_box;
        if (encap_rect.empty()) return try_ngon_fallback();

        // Neighbours whose boxes reach the encapsulated panel (grown by the half-gutter).
        const cv::Rect reach(encap_rect.x - gap_pad, encap_rect.y - gap_pad,
                             encap_rect.width + 2 * gap_pad, encap_rect.height + 2 * gap_pad);
        std::vector<cv::Rect> boxes;
        for (size_t q = 0; q < polys.size(); ++q) {
            if (q == target || polys[q].size() < 3) continue;
            if (q < exempt.size() && exempt[q]) continue;  // a parent that completely contains the target
            const cv::Rect qb = cv::boundingRect(polys[q]) & page_rect;
            if (qb.empty() || (qb & reach).empty()) continue;
            boxes.push_back(qb);
        }

        // Proximity clusters (union-find over the neighbour boxes).
        const size_t nb = boxes.size();
        std::vector<size_t> parent(nb);
        for (size_t i = 0; i < nb; ++i) parent[i] = i;
        const auto find_root = [&parent](size_t i) -> size_t {
            while (parent[i] != i) {
                parent[i] = parent[parent[i]];
                i = parent[i];
            }
            return i;
        };
        const double cluster_gap_px = static_cast<double>(kCutNeighborClusterGapNorm) *
                                      static_cast<double>(std::min(width, height));
        for (size_t i = 0; i < nb; ++i) {
            for (size_t j = i + 1; j < nb; ++j) {
                const cv::Rect& a = boxes[i];
                const cv::Rect& b = boxes[j];
                const int h_gap = std::max(0, std::max(a.x, b.x) - std::min(a.x + a.width, b.x + b.width));
                const int v_gap = std::max(0, std::max(a.y, b.y) - std::min(a.y + a.height, b.y + b.height));
                if (static_cast<double>(h_gap) <= cluster_gap_px && static_cast<double>(v_gap) <= cluster_gap_px) {
                    const size_t ri = find_root(i);
                    const size_t rj = find_root(j);
                    if (ri != rj) parent[rj] = ri;
                }
            }
        }
        std::vector<cv::Rect> cluster_rects(nb);
        std::vector<char> has_rect(nb, 0);
        for (size_t i = 0; i < nb; ++i) {
            const size_t r = find_root(i);
            cluster_rects[r] = has_rect[r] ? (cluster_rects[r] | boxes[i]) : boxes[i];
            has_rect[r] = 1;
        }

        // free_mask = the encapsulated cut panel minus every (half-gutter grown) cluster rectangle.
        cv::Mat free_mask(encap_rect.size(), CV_8U, cv::Scalar(255));
        const cv::Rect free_bounds(0, 0, free_mask.cols, free_mask.rows);
        for (size_t r = 0; r < nb; ++r) {
            if (!has_rect[r]) continue;
            const cv::Rect grown(cluster_rects[r].x - gap_pad - encap_rect.x,
                                 cluster_rects[r].y - gap_pad - encap_rect.y,
                                 cluster_rects[r].width + 2 * gap_pad, cluster_rects[r].height + 2 * gap_pad);
            const cv::Rect clipped = grown & free_bounds;
            if (!clipped.empty()) free_mask(clipped).setTo(cv::Scalar(0));
        }

        cv::Rect best;
        if (!largest_inscribed_rect(free_mask, best)) return try_ngon_fallback();
        const cv::Rect page_r(best.x + encap_rect.x, best.y + encap_rect.y, best.width, best.height);
        if (!is_valid_panel_bounds(static_cast<float>(page_r.x) / static_cast<float>(width),
                                   static_cast<float>(page_r.y) / static_cast<float>(height),
                                   static_cast<float>(page_r.width) / static_cast<float>(width),
                                   static_cast<float>(page_r.height) / static_cast<float>(height))) {
            return try_ngon_fallback();
        }
        if (!(static_cast<double>(page_r.area()) >= min_keep_ratio * orig_area)) {
            return try_ngon_fallback();
        }
        out = rect_corners(page_r);
        return true;
    }

// What the single-rectangle simplification did inside carve_base_panel_overlaps(), for the
// caller's per-panel bookkeeping (masks / boxes):
//  replaced  panels whose outline was replaced by a rectangle (their mask / box must be rebuilt).
//  ngon_fallback  Priority 1 panels kept as a natural N-gon by the non-encapsulated fallback
//            (carve_neighbors_without_encapsulation): their mask / box must be rebuilt from the
//            N-gon itself (fillPoly), NOT from its bounding rectangle.
// base_polys never grows: a cut panel NEVER creates extra child panels.
    struct CutRectLog {
        std::vector<size_t> replaced;
        std::vector<size_t> ngon_fallback;
        bool had_priority1_cut = false;
    };

// Overlap cutting of the BASE panels. Runs BEFORE the speech-bubble extension and never after
// it, so owned bubbles / text boxes stay the only thing allowed to overlap a neighbouring
// panel. Both priorities use gap_pad = round(0.5 x kPanelSpacingNorm x min(width, height)) px
// as the half-gutter every cut leaves, and ignore overlaps <= kPanelOverlapCutThreshold x the
// smaller panel's area.
//
// Priority 1 - multi-panel overlappers first. Up to `count` times: for every panel p collect
// the neighbours q whose overlap exceeds the threshold. A panel that lies COMPLETELY inside
// its neighbour (is_completely_inside, p the smaller one) does not count that parent - a
// panel inside a single parent is never cut. An ENCLOSING panel is NOT exempt: a full-page
// panel behind three smaller panels counts all three. The panel with the most (>= 2)
// overlapped neighbours (ties: largest total overlap) is the target: ALL its overlapped
// neighbours, dilated by gap_pad, are carved out of it at once. No panel with >= 2 -> done.
// Each panel is a target at most once, so a carve that changes nothing cannot repeat.
//
// Priority 2 - remaining 1-on-1 overlaps. Every pair (p < q) above the threshold is
// measured on the CURRENT polygons. Completely-inside pairs are skipped. Otherwise the more
// irregular panel (shape_irregularity; ties within kIrregularityTie: the smaller area, with
// q winning exact ties) yields and is cut against the more regular one (dilated by gap_pad).
// A Priority 2 carve is skipped when it would leave < kCarveMinKeepRatio of the yielding
// panel (Priority 1: < kMultiCarveMinKeepRatio).
//
// After EVERY successful carve (both priorities) the cut panel goes through
// simplify_irregular_cut_to_single_rect(): it keeps its cleaned outline when that is regular,
// otherwise it becomes ONE regular rectangle (raw pre-cut panel encapsulated, proximity-clustered
// neighbours subtracted, largest inscribed rectangle kept) that never overlaps another panel, and
// is logged in `rect_log`. Priority 1 only: when that encapsulation leaves no valid rectangle, the
// panel is instead carved against each individual neighbour polygon (no clustering / encapsulation),
// thin-excess filtered and kept as its natural N-gon, logged in `rect_log.ngon_fallback`. Only when
// neither fits is the panel cleared (< 3 vertices), which makes the caller skip it.
//
// `scores` (detection confidences) are kept in the signature but no longer decide anything:
// irregularity and area do. The cut outlines trace pixel centres, so the caller re-applies
// align_outermost_screen_sides() afterwards to put bleeding edges back flush.
//
// skip_page_snap (default false = regular pages, unchanged) is forwarded to
// simplify_irregular_cut_to_single_rect(): a cut panel that still has diagonal edges keeps its
// cleaned diagonal outline instead of being replaced by an axis-aligned rectangle.
    void carve_base_panel_overlaps(std::vector<std::vector<cv::Point>>& base_polys,
                                   const std::vector<float>& scores, int width, int height,
                                   CutRectLog& rect_log, bool skip_page_snap = false) {
        (void)scores;
        rect_log.replaced.clear();
        rect_log.ngon_fallback.clear();
        rect_log.had_priority1_cut = false;
        // The pre-cut raw polygons: raw_polys[target] is what an irregular cut panel is encapsulated from.
        const std::vector<std::vector<cv::Point>> raw_polys = base_polys;
        if (base_polys.size() < 2 || width <= 0 || height <= 0) return;

        const double scale = static_cast<double>(std::min(width, height));
        const int gap_pad = std::max(
                0, static_cast<int>(std::lround(0.5 * static_cast<double>(kPanelSpacingNorm) * scale)));
        const cv::Mat gap_kernel =
                gap_pad > 0 ? cv::getStructuringElement(cv::MORPH_ELLIPSE,
                                                        cv::Size(2 * gap_pad + 1, 2 * gap_pad + 1))
                            : cv::Mat();

        OverlapGrid grid;
        grid.init(base_polys.size(), width, height);
        for (size_t i = 0; i < base_polys.size(); ++i) grid.set(i, base_polys[i]);

        std::vector<char> was_target(base_polys.size(), 0);
        std::vector<char> exempt;  // exempt[q] = q completely contains the panel about to be cut

        // A panel completely inside a single parent is never cut against that parent, so the
        // parent must not be subtracted from the free area when the panel is decomposed.
        const auto mark_exempt_parents = [&](size_t target) {
            exempt.assign(base_polys.size(), 0);
            if (!(grid.areas[target] > 0.0)) return;
            for (size_t q = 0; q < base_polys.size(); ++q) {
                if (q == target || base_polys[q].size() < 3 || !(grid.areas[q] > 0.0)) continue;
                if (is_completely_inside(grid.areas[target], grid.areas[q], grid.overlap(target, q))) {
                    exempt[q] = 1;
                }
            }
        };

        // Clean / regularise the freshly cut panel (cleaned outline or ONE rectangle); or clear it.
        // allow_ngon_fallback is true for Priority 1 ONLY (default false = Priority 2 unchanged).
        const auto refine_cut = [&](size_t target, double orig_area, double min_keep_ratio,
                                    bool force_strict_snap, bool allow_ngon_fallback = false) {
            std::vector<cv::Point> outline;
            bool replaced = false;
            bool used_ngon_fallback = false;
            if (simplify_irregular_cut_to_single_rect(base_polys, raw_polys, target, orig_area,
                                                      min_keep_ratio, exempt, gap_pad, width, height,
                                                      outline, replaced,
                                                      skip_page_snap && !force_strict_snap,
                                                      allow_ngon_fallback, &used_ngon_fallback)) {
                base_polys[target] = outline;
                if (replaced) rect_log.replaced.push_back(target);
                if (used_ngon_fallback) rect_log.ngon_fallback.push_back(target);
            } else {
                base_polys[target].clear();  // not even one valid rectangle fits: skipped later
            }
            grid.set(target, base_polys[target]);
        };

        // ---- Priority 1: panels that overlap >= 2 other panels -----------------------
        std::vector<size_t> neighbors, target_neighbors;
        for (size_t iter = 0; iter < base_polys.size(); ++iter) {
            const size_t count = base_polys.size();
            size_t target = count;
            size_t target_n = 0;
            double target_total = 0.0;

            for (size_t p = 0; p < count; ++p) {
                if (was_target[p] || base_polys[p].size() < 3 || !(grid.areas[p] > 0.0)) continue;

                neighbors.clear();
                double total = 0.0;
                for (size_t q = 0; q < count; ++q) {
                    if (q == p || base_polys[q].size() < 3 || !(grid.areas[q] > 0.0)) continue;
                    const double overlap = grid.overlap(p, q);
                    const double area_min = std::min(grid.areas[p], grid.areas[q]);
                    if (!(overlap > kPanelOverlapCutThreshold * area_min)) continue;
                    // Complete-inset exception (both directions): an inset is never cut against
                    // its parent, and an enclosing parent is never carved around its own inset.
                    if (is_completely_inside(grid.areas[p], grid.areas[q], overlap)) {
                        continue;
                    }
                    neighbors.push_back(q);
                    total += overlap;
                }
                if (neighbors.size() < 2) continue;

                if (neighbors.size() > target_n ||
                    (neighbors.size() == target_n && total > target_total)) {
                    target = p;
                    target_n = neighbors.size();
                    target_total = total;
                    target_neighbors = neighbors;
                }
            }
            if (target == count) break;  // nobody overlaps >= 2 panels any more

            was_target[target] = 1;
            const double orig_area = std::fabs(cv::contourArea(base_polys[target]));
            mark_exempt_parents(target);
            if (carve_panel_against(base_polys, target, target_neighbors, gap_pad, gap_kernel, width,
                                    height, kMultiCarveMinKeepRatio)) {
                rect_log.had_priority1_cut = true;  // flag page for strict post-carve snapping
                refine_cut(target, orig_area, kMultiCarveMinKeepRatio, /*force_strict_snap=*/true,
                           /*allow_ngon_fallback=*/true);
            }
        }

        // ---- Priority 2: remaining 1-on-1 overlaps, the more irregular panel yields ---
        std::vector<size_t> dominant(1, 0);
        for (size_t p = 0; p < base_polys.size(); ++p) {
            for (size_t q = p + 1; q < base_polys.size(); ++q) {
                if (base_polys[p].size() < 3 || base_polys[q].size() < 3) continue;
                const double area_p = grid.areas[p];
                const double area_q = grid.areas[q];
                if (!(area_p > 0.0) || !(area_q > 0.0)) continue;

                const double overlap = grid.overlap(p, q);
                if (!(overlap > kPanelOverlapCutThreshold * std::min(area_p, area_q))) continue;

                // Complete-inset exception: a panel inside a single parent is never cut.
                if (is_completely_inside(area_p, area_q, overlap)) continue;

                const double irreg_p = shape_irregularity(base_polys[p]);
                const double irreg_q = shape_irregularity(base_polys[q]);
                const size_t yield = irreg_p > irreg_q + kIrregularityTie
                                     ? p
                                     : (irreg_q > irreg_p + kIrregularityTie
                                        ? q
                                        : (area_p < area_q ? p : q));
                dominant[0] = (yield == p) ? q : p;

                const double orig_area = std::fabs(cv::contourArea(base_polys[yield]));
                mark_exempt_parents(yield);
                if (carve_panel_against(base_polys, yield, dominant, gap_pad, gap_kernel, width, height,
                                        kCarveMinKeepRatio)) {
                    // Also strictly snap any subsequent Priority 2 cut if Priority 1 already triggered on this page.
                    refine_cut(yield, orig_area, kCarveMinKeepRatio, rect_log.had_priority1_cut);
                }
            }
        }
    }

// ---- Per-panel polygon -------------------------------------------------------------
// Step A of the old fuse_panel_polygon(): the clean base panel of ONE detection at full
// page resolution (page pixels, never normalised), BEFORE any page-wide refinement.
//  panel_mask160  the panel's own 160x160 binary mask (never modified)
//  box640         the panel's NMS box in 640x640 model space (clamp + rectangle fallback)
// Upscale + binarise, morphological OPENING (shaves thin protrusion spikes: characters /
// border text poking out of the mask; no convex hull, which would stretch to such spikes),
// largest contour -> fit_quadrilateral() -> axis-aligned rectangle when all 4 edges are
// upright and the quad fills its box, otherwise the exact irregular outline clamped to the
// page. An empty result falls back to the NMS box. `base_poly` is empty only for a
// degenerate box.
    void extract_base_panel(const cv::Mat& panel_mask160, const cv::Rect2d& box640, int width,
                            int height, FusionScratch& s, std::vector<cv::Point>& base_poly) {
        base_poly.clear();
        const cv::Size page(width, height);

        cv::resize(panel_mask160, s.full, page, 0, 0, cv::INTER_LINEAR);
        cv::threshold(s.full, s.bin, 127.0, 255.0, cv::THRESH_BINARY);

        const int open_k = std::max(5, ((std::min(width, height) / 90) | 1));
        cv::morphologyEx(s.bin, s.bin, cv::MORPH_OPEN,
                         cv::getStructuringElement(cv::MORPH_RECT, cv::Size(open_k, open_k)));

        std::vector<std::vector<cv::Point>> contours;
        cv::findContours(s.bin, contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE);
        const std::vector<cv::Point>* base = largest_contour(contours);
        if (base == nullptr) {
            // The opening erased a thin / small mask: use the plain thresholded mask instead.
            cv::threshold(s.full, s.bin, 127.0, 255.0, cv::THRESH_BINARY);
            contours.clear();
            cv::findContours(s.bin, contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE);
            base = largest_contour(contours);
        }

        // Page-scaled NMS clamp bounds (2 px margin). They only clamp an axis-aligned
        // RECTANGLE (so it can never bulge over a neighbouring panel). A diagonal
        // quadrilateral is never clamped per vertex to this box (that would bend its
        // slanted edges into kinks); it is only clamped to the page.
        const cv::Rect clamp_rect = scaled_box_rect(box640, width, height, kBoxClampMarginPx, kBoxClampMarginPx);
        const auto clamp_to_page = [&](std::vector<cv::Point>& pts) {
            for (cv::Point& p : pts) {
                p.x = clampi(p.x, 0, width);
                p.y = clampi(p.y, 0, height);
            }
        };

        if (base != nullptr) {
            std::vector<cv::Point> quad;
            if (fit_quadrilateral(*base, quad)) {
                if (is_axis_aligned_rectangle(quad, width, height)) {
                    // All 4 edges upright, small drift and the quad fills its box: exact
                    // axis-aligned rectangle. Each side sits on the MEAN of its two
                    // endpoints (not boundingRect's outer extremes, which would drag an
                    // edge outward across a gutter into the neighbouring panel), then
                    // is clamped to the NMS box.
                    int xs[4], ys[4];
                    for (int i = 0; i < 4; ++i) { xs[i] = quad[i].x; ys[i] = quad[i].y; }
                    const auto mean_side = [&](bool by_x, bool low) {
                        // The two lowest / highest coordinates are one side's endpoints.
                        int v[4];
                        for (int i = 0; i < 4; ++i) v[i] = by_x ? xs[i] : ys[i];
                        std::sort(v, v + 4);
                        return low ? 0.5 * (v[0] + v[1]) : 0.5 * (v[2] + v[3]);
                    };
                    const int x0 = cvRound(mean_side(true, true));
                    const int x1 = cvRound(mean_side(true, false));
                    const int y0 = cvRound(mean_side(false, true));
                    const int y1 = cvRound(mean_side(false, false));
                    const cv::Rect r = cv::Rect(x0, y0, x1 - x0, y1 - y0) & clamp_rect;
                    if (!r.empty()) base_poly = rect_corners(r);
                } else {
                    // At least one edge is diagonal (or a genuine triangle): keep the exact
                    // irregular outline, clamped to the page only.
                    clamp_to_page(quad);
                    base_poly = quad;
                }
            }
            if (base_poly.size() < 3 || cv::contourArea(base_poly) < 1.0) base_poly.clear();
        }

        // rect_polygon fallback: the NMS box itself, so a detected panel is never lost.
        if (base_poly.size() < 3) {
            const cv::Rect r = scaled_box_rect(box640, width, height, 0, 0);
            if (!r.empty()) base_poly = rect_corners(r);
        }
    }

// Steps B + C of the old fuse_panel_polygon(): turns ONE page-refined base polygon into the
// final normalised polygon, adding the panel's OWNED speech bubbles / text boxes.
//  base_poly      the panel's refined (snapped / parallelised / carved) base outline, page px
//  owned_bubbles  the speech bubbles / text boxes OWNED by this panel (box + mask)
//  box640         the panel's NMS box in 640x640 model space (rectangle fallback)
//  neighbors      every OTHER panel of the page (only read when owned_bubbles is non-empty)
// The extension is the ONE thing allowed to overlap neighbouring panels: no overlap cutting
// happens after it. `out` receives the normalised polygon; it is left empty only for a
// degenerate box. When `out_page_poly` is non-null, it also receives the final page-pixel
// polygon so downstream neighbours in Pass 3 see the extruded geometry.
    void fuse_panel_polygon(const std::vector<cv::Point>& base_poly,
                            const std::vector<const BubbleMask*>& owned_bubbles,
                            const cv::Rect2d& box640, int width, int height,
                            const std::vector<NeighborPanel>& neighbors, FusionScratch& s,
                            Polygon& out, std::vector<cv::Point>* out_page_poly = nullptr) {
        out.clear();
        if (out_page_poly != nullptr) out_page_poly->clear();

        // Step B. No bubbles owned: the clean base panel is the result. No hull, no
        //         mask-derived jagged edges, no diagonal spike lines.
        if (owned_bubbles.empty()) {
            if (base_poly.size() >= 3) {
                if (out_page_poly != nullptr) *out_page_poly = base_poly;
                normalize_polygon(base_poly, width, height, out);
            }
            if (out.size() < 3) {
                if (out_page_poly != nullptr) {
                    const cv::Rect r = scaled_box_rect(box640, width, height, 0, 0);
                    if (!r.empty()) *out_page_poly = rect_corners(r);
                }
                rect_polygon(box640, out);
            }
            return;
        }

        // Step C. Panel + owned bubbles / text boxes as one connected outline.
        s.base_canvas.create(height, width, CV_8U);
        s.base_canvas.setTo(cv::Scalar(0));
        const cv::Rect page_rect(0, 0, width, height);
        cv::Rect base_box;  // bounding box of what was drawn for the base panel
        if (base_poly.size() >= 3) {
            const std::vector<std::vector<cv::Point>> fill{base_poly};
            cv::fillPoly(s.base_canvas, fill, cv::Scalar(255));
            base_box = cv::boundingRect(base_poly) & page_rect;
        } else {
            // No usable outline: the NMS box, scaled from 640 space to the page.
            const cv::Rect r = scaled_box_rect(box640, width, height, 0, 0);
            if (!r.empty()) cv::rectangle(s.base_canvas, r, cv::Scalar(255), cv::FILLED);
            base_box = r;
        }

        // Each owned bubble / text box: its detection box scaled to the page and padded so
        // bubble borders and tails are never shaved off. It is NOT drawn as a rectangle of its
        // own: it only decides how far the panel's WHOLE sides it protrudes past are shifted
        // outward, strictly parallel to themselves (extrude_bubble_sides), so the result
        // never gets a triangular wedge, a slanted flank or a stepped partial-edge notch.
        // A bubble floating in the white margin is covered by the shift of the side that
        // faces it, so no separate bridge is needed and the union is ONE connected contour.
        const int pad_x = std::max(4, width / 150);
        const int pad_y = std::max(4, height / 150);
        std::vector<cv::Rect> bubble_rects;
        bubble_rects.reserve(owned_bubbles.size());
        for (const BubbleMask* bm : owned_bubbles) {
            if (bm == nullptr) continue;
            const cv::Rect bubble_rect = scaled_box_rect(bm->box640, width, height, pad_x, pad_y);
            if (!bubble_rect.empty()) bubble_rects.push_back(bubble_rect);
        }

        if (!bubble_rects.empty()) {
            extrude_bubble_sides(s.base_canvas, base_poly, base_box, bubble_rects, neighbors, width, height);
        }

        // Outline of base panel + extensions. approxPolyDP only (no axis-aligned rect_polygon
        // fallback here): every shifted side stays parallel to its original, so a 2 px
        // tolerance keeps every slanted side exact.
        std::vector<std::vector<cv::Point>> contours;
        cv::findContours(s.base_canvas, contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE);
        const std::vector<cv::Point>* largest = largest_contour(contours);

        std::vector<cv::Point> shape;
        if (largest != nullptr) {
            cv::approxPolyDP(*largest, shape, kExtensionSimplifyEpsilonPx, true);

            // findContours traces pixel centres, so an extruded side that sits flush on the
            // screen border (x = 0 / width, y = 0 / height) comes back 1 px inside it
            // (0 -> 0, but width -> width - 1). Any vertex within kExtensionScreenSnapPx of a
            // border is snapped back onto it; duplicate vertices this creates are merged, and
            // the snap is dropped if it would collapse the outline.
            if (shape.size() >= 3) {
                const int snap = static_cast<int>(std::lround(kExtensionScreenSnapPx));
                std::vector<cv::Point> snapped;
                snapped.reserve(shape.size());
                for (const cv::Point& v : shape) {
                    cv::Point q = v;
                    if (q.x <= snap) q.x = 0;
                    if (q.x >= width - snap) q.x = width;
                    if (q.y <= snap) q.y = 0;
                    if (q.y >= height - snap) q.y = height;
                    if (snapped.empty() || snapped.back() != q) snapped.push_back(q);
                }
                while (snapped.size() > 1 && snapped.front() == snapped.back()) snapped.pop_back();
                if (snapped.size() >= 3 && std::fabs(cv::contourArea(snapped)) >= 1.0) {
                    shape.swap(snapped);
                }
            }
        }

        // Fallback only for a degenerate outline (< 3 vertices) or a badly fragmented one
        // (solidity < kMinSolidityWithBubbles). A diagonal panel with bubbles is legitimately
        // concave, so it is NEVER replaced by the panel's axis-aligned box: the fallback is
        // the convex hull of the outline, simplified to <= kMaxHullVertices vertices. A carved
        // multi-vertex base polygon (> 4 vertices) is exempt from the hull replacement.
        bool fallback = shape.size() < 3;
        if (!fallback) {
            // A base polygon with > 4 vertices was intentionally carved around neighbouring
            // panels (carve_base_panel_overlaps): its concavity is the cut, so it must NEVER be
            // replaced by its convex hull, which would regrow it across those neighbours.
            const bool carved_base = base_poly.size() > 4;
            std::vector<cv::Point> hull;
            cv::convexHull(shape, hull);
            const double solidity = cv::contourArea(shape) / std::max(1.0, cv::contourArea(hull));
            if (solidity < kMinSolidityWithBubbles && !carved_base) {
                std::vector<cv::Point> simplified;
                simplify_hull(hull, kMaxHullVertices, simplified);
                if (simplified.size() >= 3) {
                    shape.swap(simplified);
                } else {
                    fallback = true;
                }
            }
        }

        if (fallback) {
            // No usable union outline at all: the clean base panel itself. The NMS box is
            // only the last resort when not even that exists.
            if (base_poly.size() >= 3) {
                shape = base_poly;
            } else {
                if (out_page_poly != nullptr) {
                    const cv::Rect r = scaled_box_rect(box640, width, height, 0, 0);
                    if (!r.empty()) *out_page_poly = rect_corners(r);
                }
                rect_polygon(box640, out);
                return;
            }
        }

        if (out_page_poly != nullptr) *out_page_poly = shape;
        normalize_polygon(shape, width, height, out);
        if (out.size() < 3) rect_polygon(box640, out);
    }

}  // namespace

extern "C" {

// 1. Loads the ONNX model and runs one warm-up inference, so the first real
//    page does not pay for graph setup. Called once, from the Dart worker
//    isolate. Returns 1 when the segmentation model is ready, 0 otherwise (also
//    when the file loads but is not a [1,38,N] + [1,32,160,160] segmentation model).
__attribute__((visibility("default"))) __attribute__((used))
int initYoloModel(const char* model_path_cstr) {
    if (model_path_cstr == nullptr) {
        LOGE("Model path C-string is null.");
        return 0;
    }

    std::lock_guard<std::mutex> lock(g_mutex);
    if (g_net && !g_net->empty()) return 1;

    const std::string model_path(model_path_cstr);
    LOGI("Loading YOLO segmentation model from: %s", model_path.c_str());

    try {
        if (kDnnThreads > 0) cv::setNumThreads(kDnnThreads);

        cv::dnn::Net net = cv::dnn::readNetFromONNX(model_path);
        if (net.empty()) {
            LOGE("OpenCV readNetFromONNX returned an empty network.");
            return 0;
        }
        net.setPreferableBackend(cv::dnn::DNN_BACKEND_OPENCV);
        net.setPreferableTarget(cv::dnn::DNN_TARGET_CPU);

        const std::vector<cv::String> out_names = net.getUnconnectedOutLayersNames();

        // Allocate the pooled buffers now (and warm the net with the same shapes and
        // the same packing code), so the first real page pays no allocation cost.
        g_small_rgba.create(kInputSize, kInputSize, CV_8UC4);
        g_small_rgba.setTo(cv::Scalar(255, 255, 255, 255));
        pack_input_blob(g_small_rgba, g_blob);
        net.setInput(g_blob);

        std::vector<cv::Mat> outs;
        net.forward(outs, out_names);  // warm-up
        const cv::Mat* det = nullptr;
        const cv::Mat* proto = nullptr;
        if (!pick_outputs(outs, det, proto)) {
            g_net.reset();
            return 0;
        }

        g_out_names = out_names;
        g_net.reset(new cv::dnn::Net(net));
        LOGI("YOLO segmentation model loaded and warmed up (threads=%d).", cv::getNumThreads());
        return 1;
    } catch (const cv::Exception& e) {
        LOGE("OpenCV exception during model load: %s", e.what());
    } catch (const std::exception& e) {
        LOGE("Standard exception during model load: %s", e.what());
    } catch (...) {
        LOGE("Unknown exception during model load.");
    }
    g_net.reset();
    return 0;
}

// 2. Dummy stub for document corners
JNIEXPORT jint JNICALL
Java_com_panelshift_engine_PanelShiftNativeBridge_detectDocumentCorners(
        JNIEnv* env, jobject thiz, jlong native_handle) {
    return 1;
}

// 3. Runs YOLOv8n-Seg on an RGBA page buffer (any size) and writes up to
//    min(max_panels, 30) panel polygons, in reading order, in the packed layout
//    described at write_panels() above. Returns the panel count. Never throws and
//    never returns 0 for a valid call: every failure path (and a page without any
//    detection) answers with the full page as one four-vertex polygon.
//
//    out_buffer must have room for max_floats floats; the native side never writes
//    past it (panels that do not fit are skipped).
__attribute__((visibility("default"))) __attribute__((used))
int process_comic_panels(
        uint8_t* pixel_data,
        int width,
        int height,
        float* out_buffer,
        int max_panels,
        int max_floats
) {
    if (pixel_data == nullptr || out_buffer == nullptr || width <= 0 || height <= 0 ||
        max_panels <= 0 || width > kMaxImageEdge || height > kMaxImageEdge || max_floats < 1) {
        LOGE("Invalid arguments passed to native core (w=%d h=%d max=%d floats=%d).", width, height,
             max_panels, max_floats);
        if (out_buffer != nullptr && max_floats >= 1) out_buffer[0] = 0.0f;
        return 0;
    }
    max_panels = std::min(max_panels, kMaxPanels);

    std::lock_guard<std::mutex> lock(g_mutex);

    if (!g_net || g_net->empty()) {
        LOGE("YOLO model not loaded. Falling back to full-page panel.");
        return write_full_page(out_buffer, max_floats);
    }

    // A C++ exception must never cross the FFI boundary: it would abort the app.
    try {
        PS_TICK(t0);

        // --- Pre-processing: ONE resize straight from the caller's buffer into a
        // pooled 640x640 RGBA buffer (stretched, no letterbox), then ONE pass that
        // packs it into the pooled CHW float blob (scale 1/255, crop = false).
        const cv::Mat frame(height, width, CV_8UC4, pixel_data);  // header only, no copy
        const int interpolation =
                (width >= kInputSize && height >= kInputSize) ? cv::INTER_AREA : cv::INTER_LINEAR;
        cv::resize(frame, g_small_rgba, cv::Size(kInputSize, kInputSize), 0, 0, interpolation);
        pack_input_blob(g_small_rgba, g_blob);
        PS_TICK(t1);

        g_net->setInput(g_blob);
        std::vector<cv::Mat> outs;
        g_net->forward(outs, g_out_names);
        PS_TICK(t2);

        const cv::Mat* det_out = nullptr;
        const cv::Mat* proto_out = nullptr;
        if (!pick_outputs(outs, det_out, proto_out)) {
            return write_full_page(out_buffer, max_floats);
        }

        // Contiguous views (a no-op copy of the header in the normal case).
        const cv::Mat det = det_out->isContinuous() ? *det_out : det_out->clone();
        const cv::Mat proto = proto_out->isContinuous() ? *proto_out : proto_out->clone();
        if (!det.isContinuous() || !proto.isContinuous()) {
            LOGE("Model output is not contiguous. Falling back to full page.");
            return write_full_page(out_buffer, max_floats);
        }

        // [1, 38, N] (YOLOv8 default) or the transposed [1, N, 38]. Element (r, c)
        // lives at data[r * stride_r + c * stride_c].
        const int d1 = det.size[1];
        const int d2 = det.size[2];
        const bool transposed = d1 > d2;
        const int cols = transposed ? d1 : d2;  // anchors
        const float* data = reinterpret_cast<const float*>(det.data);
        const size_t stride_r = transposed ? 1 : static_cast<size_t>(cols);
        const size_t stride_c = transposed ? static_cast<size_t>(kDetRows) : 1;
        auto at = [&](int r, int c) -> float {
            return data[static_cast<size_t>(r) * stride_r + static_cast<size_t>(c) * stride_c];
        };

        // --- Raw detections: row 4 = comic_panel, row 5 = speech_bubble ----------
        std::vector<cv::Rect2d> panel_boxes, bubble_boxes;
        std::vector<float> panel_scores, bubble_scores;
        std::vector<int> panel_anchors, bubble_anchors;
        panel_boxes.reserve(128);
        panel_scores.reserve(128);
        panel_anchors.reserve(128);
        bubble_boxes.reserve(128);
        bubble_scores.reserve(128);
        bubble_anchors.reserve(128);

        for (int i = 0; i < cols; ++i) {
            const float p_conf = at(4, i);
            const float b_conf = at(5, i);
            const bool is_panel = (p_conf > kConfThreshold) && (p_conf >= b_conf);
            const bool is_bubble = (b_conf > kBubbleConfThreshold) && (b_conf > p_conf);
            if (!is_panel && !is_bubble) continue;

            const float cx = at(0, i);
            const float cy = at(1, i);
            const float w = at(2, i);
            const float h = at(3, i);
            if (!std::isfinite(cx) || !std::isfinite(cy) || !std::isfinite(w) || !std::isfinite(h)) continue;
            if (!(w > 0.0f) || !(h > 0.0f)) continue;

            const cv::Rect2d box(static_cast<double>(cx - 0.5f * w),
                                 static_cast<double>(cy - 0.5f * h),
                                 static_cast<double>(w), static_cast<double>(h));
            if (is_panel) {
                // Margin / spine / header / footer strips never reach NMS.
                if (!is_valid_panel_box(box)) continue;
                panel_boxes.push_back(box);
                panel_scores.push_back(p_conf);
                panel_anchors.push_back(i);
            } else {
                bubble_boxes.push_back(box);
                bubble_scores.push_back(b_conf);
                bubble_anchors.push_back(i);
            }
        }
        PS_COUNT(n_raw, panel_boxes.size());

        std::vector<int> keep_panels, keep_bubbles;
        cv::dnn::NMSBoxes(panel_boxes, panel_scores, kConfThreshold, kNmsThreshold, keep_panels);
        std::stable_sort(keep_panels.begin(), keep_panels.end(), [&panel_scores](int a, int b) {
            return panel_scores[static_cast<size_t>(a)] > panel_scores[static_cast<size_t>(b)];
        });
        if (keep_panels.size() > static_cast<size_t>(max_panels)) {
            keep_panels.resize(static_cast<size_t>(max_panels));
        }
        PS_COUNT(n_nms, keep_panels.size());

        if (!bubble_boxes.empty()) {
            cv::dnn::NMSBoxes(bubble_boxes, bubble_scores, kBubbleConfThreshold, kNmsThreshold, keep_bubbles);
            std::stable_sort(keep_bubbles.begin(), keep_bubbles.end(), [&bubble_scores](int a, int b) {
                return bubble_scores[static_cast<size_t>(a)] > bubble_scores[static_cast<size_t>(b)];
            });
            if (keep_bubbles.size() > static_cast<size_t>(kMaxBubbles)) {
                keep_bubbles.resize(static_cast<size_t>(kMaxBubbles));
            }
        }

        // --- Masks -> union protruding speech bubbles -> polygons ----------------
        const cv::Mat proto_mat(kMaskCoeffs, kProtoSize * kProtoSize, CV_32F, proto.data);
        cv::Mat coeffs(1, kMaskCoeffs, CV_32F);
        cv::Mat logits;

        // Decode 160x160 binary masks for all surviving speech bubbles
        std::vector<BubbleMask> bubbles;
        bubbles.reserve(keep_bubbles.size());
        for (const int bk : keep_bubbles) {
            const int anchor = bubble_anchors[static_cast<size_t>(bk)];
            float* c = coeffs.ptr<float>(0);
            for (int j = 0; j < kMaskCoeffs; ++j) c[j] = at(kCoeffRow0 + j, anchor);
            logits = coeffs * proto_mat;

            BubbleMask bm;
            decode_proto_mask(logits, bubble_boxes[static_cast<size_t>(bk)], bm.mask160);
            bm.box640 = bubble_boxes[static_cast<size_t>(bk)];
            bm.pixels = cv::countNonZero(bm.mask160);
            if (bm.pixels > 0) bubbles.push_back(std::move(bm));
        }

        // Decode the 160x160 binary masks of ALL surviving panels up front, in
        // keep_panels order (panels[p] <-> keep_panels[p]), so bubble ownership can be
        // decided across the whole page before any polygon is built.
        struct PanelMask {
            cv::Mat mask160;
            int pixels;
            cv::Rect2d box640;
        };
        std::vector<PanelMask> panels;
        panels.reserve(keep_panels.size());
        for (const int pk : keep_panels) {
            const int anchor = panel_anchors[static_cast<size_t>(pk)];
            float* c = coeffs.ptr<float>(0);
            for (int j = 0; j < kMaskCoeffs; ++j) c[j] = at(kCoeffRow0 + j, anchor);
            logits = coeffs * proto_mat;

            PanelMask pm;
            pm.box640 = panel_boxes[static_cast<size_t>(pk)];
            decode_proto_mask(logits, pm.box640, pm.mask160);
            pm.pixels = cv::countNonZero(pm.mask160);
            panels.push_back(std::move(pm));
        }

        // Exclusive ownership: every bubble / text box belongs to AT MOST ONE panel.
        // owner_panel[b] = -1 means "unowned": the bubble is not merged into any panel.
        std::vector<int> owner_panel(bubbles.size(), -1);
        cv::Mat overlap_mat;

        // Tier 1 (interior overlap): the bubble mask overlaps the panel mask itself.
        for (size_t b = 0; b < bubbles.size(); ++b) {
            int best_p = -1;
            int second_best_p = -1;
            int best_pixels = 0;
            int second_best_pixels = 0;
            for (size_t p = 0; p < panels.size(); ++p) {
                cv::bitwise_and(panels[p].mask160, bubbles[b].mask160, overlap_mat);
                const int overlap_pixels = cv::countNonZero(overlap_mat);
                if (overlap_pixels > best_pixels) {
                    second_best_pixels = best_pixels;
                    second_best_p = best_p;
                    best_pixels = overlap_pixels;
                    best_p = static_cast<int>(p);
                } else if (overlap_pixels > second_best_pixels) {
                    second_best_pixels = overlap_pixels;
                    second_best_p = static_cast<int>(p);
                }
            }
            if (best_p < 0) continue;

            const PanelMask& owner = panels[static_cast<size_t>(best_p)];
            // 1. Not a page-spanning artefact: smaller than the owner panel (x1.25).
            const bool size_ok =
                    bubbles[b].pixels < static_cast<int>(owner.pixels * kBubbleOwnerMaxPanelRatio);
            // 2. At least 12% of the bubble really lies inside the owner.
            const bool inside_ok = static_cast<float>(best_pixels) /
                                   static_cast<float>(bubbles[b].pixels) >=
                                   kBubbleOwnerMinInside;
            // 3. Unambiguous: never shared between two panels.
            const bool unique_ok = best_pixels >= second_best_pixels * kBubbleOwnerDominance;
            if (size_ok && inside_ok && unique_ok) owner_panel[b] = best_p;

            // Tail tie-breaker: only for a bubble Tier 1 could not assign because it sits
            // ~50/50 across the centre of two panels (both overlaps meaningful, together
            // >= 25% of the bubble, neither dominating). The panel the bubble's TAIL points
            // into wins; equal tail scores leave the bubble unowned (Tier 2 may still act).
            if (owner_panel[b] == -1 && best_p >= 0 && second_best_p >= 0 &&
                best_pixels >= kTailMinOverlapPixels && second_best_pixels >= kTailMinOverlapPixels &&
                best_pixels < second_best_pixels * kBubbleOwnerDominance &&
                static_cast<float>(best_pixels + second_best_pixels) >=
                kTailMinCombinedOverlap * static_cast<float>(bubbles[b].pixels)) {
                const int tail_pick = pick_panel_by_bubble_tail(
                        bubbles[b].mask160, panels[static_cast<size_t>(best_p)].mask160,
                        panels[static_cast<size_t>(second_best_p)].mask160);
                if (tail_pick >= 0) {
                    const int winner = (tail_pick == 0) ? best_p : second_best_p;
                    if (static_cast<float>(bubbles[b].pixels) <
                        static_cast<float>(panels[static_cast<size_t>(winner)].pixels) *
                        kBubbleOwnerMaxPanelRatio) {
                        owner_panel[b] = winner;
                    }
                }
            }
        }

        // Tier 2 (gutter / white-margin proximity): bubbles still unowned sit in the white
        // space around a panel. Each panel mask is dilated by a 9x9 ellipse (built once,
        // and only when there is an unowned bubble) and the contact pixels with the bubble
        // are counted. A bubble whose centre is ABOVE a panel's centre while it overlaps
        // the panel's X-range gets a 1.35x bonus for that panel, so a bubble floating over
        // a panel attaches to the panel below it, not to the one above it.
        std::vector<cv::Mat> panel_reach;
        for (size_t b = 0; b < bubbles.size(); ++b) {
            if (owner_panel[b] != -1 || panels.empty()) continue;

            if (panel_reach.empty()) {
                const cv::Mat kernel = cv::getStructuringElement(
                        cv::MORPH_ELLIPSE, cv::Size(kBubbleGutterKernel, kBubbleGutterKernel));
                panel_reach.resize(panels.size());
                for (size_t p = 0; p < panels.size(); ++p) {
                    cv::dilate(panels[p].mask160, panel_reach[p], kernel);
                }
            }

            const cv::Rect2d& bb = bubbles[b].box640;
            const double bubble_cy = bb.y + 0.5 * bb.height;

            int best_p = -1;
            float best_weighted = 0.0f;
            float second_best_weighted = 0.0f;
            for (size_t p = 0; p < panels.size(); ++p) {
                cv::bitwise_and(panel_reach[p], bubbles[b].mask160, overlap_mat);
                const int contact = cv::countNonZero(overlap_mat);
                if (contact <= 0) continue;

                float weighted = static_cast<float>(contact);
                const cv::Rect2d& pb = panels[p].box640;
                const double panel_cy = pb.y + 0.5 * pb.height;
                const bool x_overlap =
                        std::max(bb.x, pb.x) < std::min(bb.x + bb.width, pb.x + pb.width);
                if (bubble_cy < panel_cy && x_overlap) weighted *= kBubbleAboveBonus;

                if (weighted > best_weighted) {
                    second_best_weighted = best_weighted;
                    best_weighted = weighted;
                    best_p = static_cast<int>(p);
                } else if (weighted > second_best_weighted) {
                    second_best_weighted = weighted;
                }
            }
            if (best_p < 0) continue;

            const PanelMask& owner = panels[static_cast<size_t>(best_p)];
            const bool size_ok =
                    bubbles[b].pixels < static_cast<int>(owner.pixels * kBubbleOwnerMaxPanelRatio);
            const bool contact_ok = best_weighted >= kBubbleGutterMinContact;
            const bool unique_ok = best_weighted >= second_best_weighted * kBubbleGutterDominance;
            if (size_ok && contact_ok && unique_ok) owner_panel[b] = best_p;
        }

        FusionScratch scratch;

        // Pass 1 (base panel extraction + outermost screen-parallel alignment)
        std::vector<std::vector<cv::Point>> base_polys(panels.size());
        for (size_t p = 0; p < panels.size(); ++p) {
            extract_base_panel(panels[p].mask160, panels[p].box640, width, height, scratch,
                               base_polys[p]);
        }

        const int diag_no_snap_limit = (width > height) ? 2 : kPageDiagonalNoSnapCount;
        bool skip_page_snap =
                count_page_diagonal_edges(base_polys, width, height) >= diag_no_snap_limit;

        if (!skip_page_snap) {
            align_outermost_screen_sides(base_polys, width, height);

            // Pass 2A (parallel gutters)
            parallelize_panel_gutters(base_polys, width, height);
            align_outermost_screen_sides(base_polys, width, height);
        } else {
            // Irregular / diagonal page: only the genuine page-perimeter edges are aligned and
            // diagonal gutters become parallel at kPanelSpacingNorm while keeping their true angle.
            // Pass 1 (outermost alignment, straight rule only)
            align_outermost_screen_sides(base_polys, width, height, false);

            // Pass 2A (diagonal-preserving parallel gutters, before the overlap cut so touching
            // diagonal gutters separate cleanly)
            parallelize_panel_gutters(base_polys, width, height, true);
            align_outermost_screen_sides(base_polys, width, height, false);
        }

        // Pass 2B (two-priority overlap cut): panels overlapping >= 2 others are cut first,
        // then the more irregular panel of every remaining 1-on-1 overlap is cut against the
        // more regular one. Completely inset panels are never cut.
        std::vector<float> keep_scores;
        keep_scores.reserve(keep_panels.size());
        for (const int pk : keep_panels) keep_scores.push_back(panel_scores[static_cast<size_t>(pk)]);
        std::vector<char> had_base(panels.size(), 0);
        for (size_t p = 0; p < panels.size(); ++p) had_base[p] = base_polys[p].size() >= 3 ? 1 : 0;
        CutRectLog cut_log;
        carve_base_panel_overlaps(base_polys, keep_scores, width, height, cut_log, skip_page_snap);

        // Priority 1 carved a multi-panel overlap: revoke diagonal-page exemptions so Pass 2C
        // strictly snaps outer borders and interior gutters across the whole page.
        if (cut_log.had_priority1_cut) {
            skip_page_snap = false;
        }
        // An irregular cut panel was turned into ONE regular rectangle (simplify_irregular_cut_to_single_rect):
        // a panel whose outline became a rectangle gets a matching mask / box (they feed the
        // neighbour-safety check of the extrusion stage and the NMS-box fallbacks). A cut never
        // creates extra panels, so base_polys / panels keep their size.
        // Both masks are rebuilt from the rectangle: 160x160 grid mask + 640x640 model-space box.
        const auto panel_from_poly_bounds = [&](const std::vector<cv::Point>& rect_poly, PanelMask& pm) {
            int min_x = std::numeric_limits<int>::max(), min_y = std::numeric_limits<int>::max();
            int max_x = std::numeric_limits<int>::min(), max_y = std::numeric_limits<int>::min();
            for (const cv::Point& v : rect_poly) {
                min_x = std::min(min_x, v.x);
                max_x = std::max(max_x, v.x);
                min_y = std::min(min_y, v.y);
                max_y = std::max(max_y, v.y);
            }
            const double to_model_x = static_cast<double>(kInputSize) / static_cast<double>(width);
            const double to_model_y = static_cast<double>(kInputSize) / static_cast<double>(height);
            pm.box640 = cv::Rect2d(min_x * to_model_x, min_y * to_model_y,
                                   (max_x - min_x) * to_model_x, (max_y - min_y) * to_model_y);

            const double to_proto_x = static_cast<double>(kProtoSize) / static_cast<double>(width);
            const double to_proto_y = static_cast<double>(kProtoSize) / static_cast<double>(height);
            const int gx0 = clampi(static_cast<int>(std::floor(min_x * to_proto_x)), 0, kProtoSize);
            const int gy0 = clampi(static_cast<int>(std::floor(min_y * to_proto_y)), 0, kProtoSize);
            const int gx1 = clampi(static_cast<int>(std::ceil(max_x * to_proto_x)), 0, kProtoSize);
            const int gy1 = clampi(static_cast<int>(std::ceil(max_y * to_proto_y)), 0, kProtoSize);
            pm.mask160.create(kProtoSize, kProtoSize, CV_8U);
            pm.mask160.setTo(cv::Scalar(0));
            if (gx1 > gx0 && gy1 > gy0) {
                pm.mask160(cv::Rect(gx0, gy0, gx1 - gx0, gy1 - gy0)).setTo(cv::Scalar(255));
            }
            pm.pixels = cv::countNonZero(pm.mask160);
        };
        // A Priority 1 panel kept as a natural N-gon (non-encapsulated fallback) must NOT go
        // through panel_from_poly_bounds() (that fills the whole bounding box): its 160x160 mask
        // is the N-gon itself (fillPoly) and its 640 box the N-gon's bounds, so Pass 3's
        // neighbour-overlap safety checks see the true carved shape. Applied BEFORE the
        // `replaced` loop so a panel Priority 2 later turned into a rectangle keeps that rectangle.
        const auto panel_from_ngon = [&](const std::vector<cv::Point>& ngon, PanelMask& pm) {
            int min_x = std::numeric_limits<int>::max(), min_y = std::numeric_limits<int>::max();
            int max_x = std::numeric_limits<int>::min(), max_y = std::numeric_limits<int>::min();
            for (const cv::Point& v : ngon) {
                min_x = std::min(min_x, v.x);
                max_x = std::max(max_x, v.x);
                min_y = std::min(min_y, v.y);
                max_y = std::max(max_y, v.y);
            }
            const double to_model_x = static_cast<double>(kInputSize) / static_cast<double>(width);
            const double to_model_y = static_cast<double>(kInputSize) / static_cast<double>(height);
            pm.box640 = cv::Rect2d(min_x * to_model_x, min_y * to_model_y,
                                   (max_x - min_x) * to_model_x, (max_y - min_y) * to_model_y);

            // Page px -> 160x160 grid, with 4 fractional bits so thin carved edges keep their position.
            constexpr int kShift = 4;
            const double to_proto_x = static_cast<double>(kProtoSize) / static_cast<double>(width);
            const double to_proto_y = static_cast<double>(kProtoSize) / static_cast<double>(height);
            std::vector<cv::Point> proto_poly;
            proto_poly.reserve(ngon.size());
            for (const cv::Point& v : ngon) {
                proto_poly.emplace_back(
                        clampi(cvRound(static_cast<double>(v.x) * to_proto_x * (1 << kShift)), 0,
                               kProtoSize << kShift),
                        clampi(cvRound(static_cast<double>(v.y) * to_proto_y * (1 << kShift)), 0,
                               kProtoSize << kShift));
            }
            pm.mask160.create(kProtoSize, kProtoSize, CV_8U);
            pm.mask160.setTo(cv::Scalar(0));
            const cv::Point* pts = proto_poly.data();
            const int npts = static_cast<int>(proto_poly.size());
            cv::fillPoly(pm.mask160, &pts, &npts, 1, cv::Scalar(255), cv::LINE_8, kShift);
            pm.pixels = cv::countNonZero(pm.mask160);
        };
        for (const size_t idx : cut_log.ngon_fallback) {
            if (idx < panels.size() && base_polys[idx].size() >= 3) {
                panel_from_ngon(base_polys[idx], panels[idx]);
            }
        }
        for (const size_t idx : cut_log.replaced) {
            if (idx < panels.size() && base_polys[idx].size() >= 3) {
                panel_from_poly_bounds(base_polys[idx], panels[idx]);
            }
        }

        // A cut panel for which not even one valid rectangle fit was cleared: filtered out below.
        std::vector<char> dropped(panels.size(), 0);
        for (size_t p = 0; p < panels.size(); ++p) {
            dropped[p] = (had_base[p] && base_polys[p].size() < 3) ? 1 : 0;
        }

        if (!skip_page_snap) {
            align_outermost_screen_sides(base_polys, width, height);

            // Pass 2C (post-carve parallel gutters + outermost screen alignment)
            parallelize_panel_gutters(base_polys, width, height);
            align_outermost_screen_sides(base_polys, width, height);
        } else {
            // Restore flush perimeter edges after Pass 2B pixel-center contour tracing before
            // measuring Pass 2C diagonal gutter distances, then re-align afterwards.
            align_outermost_screen_sides(base_polys, width, height, false);

            // Pass 2C (post-carve, diagonal-preserving): carved diagonal boundaries also reach a
            // uniform kPanelSpacingNorm parallel gutter at their true angle.
            parallelize_panel_gutters(base_polys, width, height, true);
            align_outermost_screen_sides(base_polys, width, height, false);
        }
        // Pass 2C may have nudged the N-gon's edges: rebuild its mask / box from the final outline.
        for (const size_t idx : cut_log.ngon_fallback) {
            if (idx < panels.size() && !dropped[idx] && base_polys[idx].size() >= 3) {
                panel_from_ngon(base_polys[idx], panels[idx]);
            }
        }
        for (const size_t idx : cut_log.replaced) {
            if (idx < panels.size() && !dropped[idx] && base_polys[idx].size() >= 3) {
                panel_from_poly_bounds(base_polys[idx], panels[idx]);
            }
        }

        // Pass 3 (owned speech bubbles / text boxes, with mutual-bubble awareness):
        // the refined base polygons go straight into the extrusion stage. Each panel reads
        // `final_polys` and `final_masks160` so earlier panels' extruded speech bubbles are
        // respected as real boundaries (stopping at kPanelSpacingNorm rather than crossing
        // over when two facing panels both own bubbles in the same gutter).
        std::vector<std::vector<cv::Point>> final_polys = base_polys;
        std::vector<cv::Mat> final_masks160(panels.size());
        std::vector<int> final_pixels(panels.size(), 0);
        for (size_t p = 0; p < panels.size(); ++p) {
            final_masks160[p] = panels[p].mask160;
            final_pixels[p] = panels[p].pixels;
        }

        std::vector<const BubbleMask*> matched_bubbles;
        std::vector<NeighborPanel> neighbors;
        std::vector<Polygon> polygons;
        polygons.reserve(panels.size());
        Polygon poly;
        std::vector<cv::Point> final_page_poly;
        std::vector<char> has_extrusion(panels.size(), 0);
        bool any_extrusion = false;

        for (size_t p = 0; p < panels.size(); ++p) {
            if (dropped[p]) {
                final_polys[p].clear();
                continue;
            }
            matched_bubbles.clear();
            for (size_t b = 0; b < bubbles.size(); ++b) {
                if (owner_panel[b] == static_cast<int>(p)) matched_bubbles.push_back(&bubbles[b]);
            }

            // The side-extension safety check needs every OTHER panel (only when it will run).
            neighbors.clear();
            if (!matched_bubbles.empty()) {
                for (size_t q = 0; q < panels.size(); ++q) {
                    if (q == p || dropped[q]) continue;
                    neighbors.push_back(NeighborPanel{&final_masks160[q], final_pixels[q],
                                                      panels[q].box640, &final_polys[q]});
                }
            }

            fuse_panel_polygon(base_polys[p], matched_bubbles, panels[p].box640,
                               width, height, neighbors, scratch, poly, &final_page_poly);

            float bx = 0.0f, by = 0.0f, bw = 0.0f, bh = 0.0f;
            if (poly.size() < 3 || !polygon_bounds(poly, bx, by, bw, bh) ||
                !is_valid_panel_bounds(bx, by, bw, bh)) {
                dropped[p] = 1;
                final_polys[p].clear();
                continue;
            }

            if (final_page_poly.size() >= 3) {
                final_polys[p] = std::move(final_page_poly);
            }

            // Update `final_masks160[p]` when this panel extruded bubbles so downstream panels
            // in Pass 3 see its updated boundary, and mark it for post-extrusion paralleling.
            if (!matched_bubbles.empty() && final_polys[p].size() >= 3) {
                has_extrusion[p] = 1;
                any_extrusion = true;
                final_masks160[p].create(kProtoSize, kProtoSize, CV_8U);
                final_masks160[p].setTo(cv::Scalar(0));
                const double sx = static_cast<double>(kProtoSize) / static_cast<double>(width);
                const double sy = static_cast<double>(kProtoSize) / static_cast<double>(height);
                std::vector<cv::Point> pts160;
                pts160.reserve(final_polys[p].size());
                for (const cv::Point& pt : final_polys[p]) {
                    pts160.push_back(cv::Point(clampi(cvRound(pt.x * sx), 0, kProtoSize),
                                               clampi(cvRound(pt.y * sy), 0, kProtoSize)));
                }
                const cv::Point* data160 = pts160.data();
                const int npts160 = static_cast<int>(pts160.size());
                cv::fillPoly(final_masks160[p], &data160, &npts160, 1, cv::Scalar(255));
                final_pixels[p] = cv::countNonZero(final_masks160[p]);
            }
        }

        // Re-run parallel gutter alignment on extruded edges so text protrusions parallel their neighbors.
        if (any_extrusion) {
            parallelize_panel_gutters(final_polys, width, height, skip_page_snap, &has_extrusion);
        }

        for (size_t p = 0; p < panels.size(); ++p) {
            if (dropped[p] || final_polys[p].size() < 3) continue;
            normalize_polygon(final_polys[p], width, height, poly);
            if (poly.size() < 3) rect_polygon(panels[p].box640, poly);
            float bx = 0.0f, by = 0.0f, bw = 0.0f, bh = 0.0f;
            if (poly.size() >= 3 && polygon_bounds(poly, bx, by, bw, bh) &&
                is_valid_panel_bounds(bx, by, bw, bh)) {
                polygons.push_back(poly);
            }
        }

        // --- Reading order, from the polygons' bounding boxes. Box::score carries the
        // polygon's index through the sort (exact for any realistic count), so the
        // polygons can be reordered afterwards.
        {
            std::vector<panelshift::Box> order;
            order.reserve(polygons.size());
            for (size_t i = 0; i < polygons.size(); ++i) {
                float bx = 0.0f, by = 0.0f, bw = 0.0f, bh = 0.0f;
                polygon_bounds(polygons[i], bx, by, bw, bh);
                order.push_back(panelshift::Box{bx, by, bw, bh, static_cast<float>(i), {}});
            }

            panelshift::Params params;
            params.page_aspect = static_cast<float>(width) / static_cast<float>(height);
            params.use_cuts = kCutReadingOrder;
            panelshift::sort_reading_order(order, params);

            std::vector<Polygon> sorted;
            sorted.reserve(polygons.size());
            for (const panelshift::Box& b : order) {
                sorted.push_back(std::move(polygons[static_cast<size_t>(b.score + 0.5f)]));
            }
            polygons.swap(sorted);
        }

        int panel_count = write_panels(out_buffer, max_floats, max_panels, polygons);
        if (panel_count == 0) panel_count = write_full_page(out_buffer, max_floats);

#ifdef PANELSHIFT_PROFILE
            PS_TICK(t3);
        LOGI("panels=%d  input=%dx%d  pre=%.1fms  forward=%.1fms  post=%.1fms", panel_count, width,
             height, PS_MS(t0, t1), PS_MS(t1, t2), PS_MS(t2, t3));
        LOGI("stages raw=%zu nms=%zu polygons=%zu final=%d", n_raw, n_nms, polygons.size(),
             panel_count);
        for (size_t i = 0; i < polygons.size(); ++i) {
            LOGI("  panel %zu: vertices=%zu", i, polygons[i].size());
        }
#else
        LOGI("YOLO-Seg extracted %d comic panels.", panel_count);
#endif
        return panel_count;
    } catch (const cv::Exception& e) {
        LOGE("OpenCV exception during inference: %s", e.what());
    } catch (const std::exception& e) {  // includes std::bad_alloc
        LOGE("Standard exception during inference: %s", e.what());
    } catch (...) {
        LOGE("Unknown exception during inference.");
    }
    return write_full_page(out_buffer, max_floats);
}

}  // extern "C"