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
#define PS_MS(a, b) (0.0)
#define PS_COUNT(name, expr) ((void)0)
#endif

namespace {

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
    constexpr float kBubbleConfThreshold = 0.45f;
    constexpr float kNmsThreshold = 0.45f;
    constexpr int kMaxPanels = 30;
    constexpr int kMaxBubbles = 64;
    constexpr float kMaskThreshold = 0.5f;

// ---- Speech-bubble / text-box ownership ---------------------------------------
    constexpr float kBubbleOwnerMaxPanelRatio = 1.25f;
    constexpr float kBubbleOwnerMinInside = 0.12f;
    constexpr int kBubbleOwnerDominance = 2;
    constexpr int kBubbleGutterKernel = 9;
    constexpr float kBubbleAboveBonus = 1.35f;
    constexpr float kBubbleGutterMinContact = 3.0f;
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

// ---- Shared state & thread-safety audit ---------------------------------------
    std::mutex g_mutex;
    std::unique_ptr<cv::dnn::Net> g_net;
    std::vector<cv::String> g_out_names;

    cv::Mat g_blob;
    cv::Mat g_small_rgba;

    using Polygon = std::vector<cv::Point2f>;

    inline float clamp01(float v) { return std::max(0.0f, std::min(1.0f, v)); }
    inline int clampi(int v, int lo, int hi) { return std::max(lo, std::min(hi, v)); }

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
            if (needed > capacity - pos) continue;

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

    int write_full_page(float* out_buffer, int max_floats) {
        const std::vector<Polygon> page{
                Polygon{{0.0f, 0.0f}, {1.0f, 0.0f}, {1.0f, 1.0f}, {0.0f, 1.0f}}};
        return write_panels(out_buffer, max_floats, 1, page);
    }

    inline void pack_row(const uint8_t* __restrict src, float* __restrict c0,
                         float* __restrict c1, float* __restrict c2, int n) {
        constexpr float kScale = static_cast<float>(1.0 / 255.0);
        constexpr int kSrc0 = kSwapRB ? 2 : 0;
        constexpr int kSrc2 = kSwapRB ? 0 : 2;
        for (int x = 0; x < n; ++x) {
            const uint8_t* p = src + 4 * x;
            c0[x] = static_cast<float>(p[kSrc0]) * kScale;
            c1[x] = static_cast<float>(p[1]) * kScale;
            c2[x] = static_cast<float>(p[kSrc2]) * kScale;
        }
    }

    void pack_input_blob(const cv::Mat& rgba, cv::Mat& blob) {
        constexpr int kPlane = kInputSize * kInputSize;
        const int sizes[4] = {1, 3, kInputSize, kInputSize};
        blob.create(4, sizes, CV_32F);
        float* const plane0 = reinterpret_cast<float*>(blob.data);
        for (int y = 0; y < kInputSize; ++y) {
            const size_t row = static_cast<size_t>(y) * kInputSize;
            pack_row(rgba.ptr<uint8_t>(y), plane0 + row, plane0 + kPlane + row,
                     plane0 + 2 * kPlane + row, kInputSize);
        }
    }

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

    bool is_valid_panel_bounds(float x, float y, float w, float h) {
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

    bool is_valid_panel_box(const cv::Rect2d& box640) {
        constexpr float kInv = 1.0f / static_cast<float>(kInputSize);
        const float x0 = clamp01(static_cast<float>(box640.x) * kInv);
        const float y0 = clamp01(static_cast<float>(box640.y) * kInv);
        const float x1 = clamp01(static_cast<float>(box640.x + box640.width) * kInv);
        const float y1 = clamp01(static_cast<float>(box640.y + box640.height) * kInv);
        return is_valid_panel_bounds(x0, y0, x1 - x0, y1 - y0);
    }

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

    bool fit_quadrilateral(const std::vector<cv::Point>& contour, std::vector<cv::Point>& quad_out) {
        quad_out.clear();
        if (contour.size() < 3) return false;
        const double area_base = std::max(1.0, cv::contourArea(contour));
        const double peri = cv::arcLength(contour, true);
        if (!(peri > 0.0) || cv::contourArea(contour) < 1.0) return false;

        std::vector<cv::Point> approx;
        std::vector<cv::Point> best_quad;
        std::vector<cv::Point> triangle;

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
            if (consider(hi) <= 4) {
                for (int it = 0; it < kQuadSearchIterations && (hi - lo) > 1e-4; ++it) {
                    const double mid = 0.5 * (lo + hi);
                    if (consider(mid) > 4) {
                        lo = mid;
                    } else {
                        hi = mid;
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
            if (dx == 0.0 && dy == 0.0) return false;
            const double angle = std::atan2(dy, dx) * kRadToDeg;
            if (std::min(angle, 90.0 - angle) > kAxisSnapDegrees) return false;
            const double drift = (angle < 45.0) ? dy : dx;
            if (drift > max_drift_px) return false;
        }
        const double quad_area = cv::contourArea(quad);
        const double box_area = static_cast<double>(cv::boundingRect(quad).area());
        return quad_area / std::max(1.0, box_area) >= kRectSnapMinRectangularity;
    }

    bool is_completely_inside(double area_a, double area_b, double overlap_area) {
        const double small_area = std::min(area_a, area_b);
        const double big_area = std::max(area_a, area_b);
        return overlap_area >= kInsideOverlapRatio * small_area && big_area > kInsideAreaRatio * small_area;
    }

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

    std::vector<cv::Point> rect_corners(const cv::Rect& r) {
        return std::vector<cv::Point>{cv::Point(r.x, r.y), cv::Point(r.x + r.width, r.y),
                                      cv::Point(r.x + r.width, r.y + r.height),
                                      cv::Point(r.x, r.y + r.height)};
    }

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

    inline void snap_direction_to_axis(cv::Point2d& t) {
        constexpr double kRadToDeg = 180.0 / 3.14159265358979323846;
        const double ang = std::atan2(std::fabs(t.y), std::fabs(t.x)) * kRadToDeg;
        if (ang <= kAxisSnapDegrees) {
            t = cv::Point2d(t.x >= 0.0 ? 1.0 : -1.0, 0.0);
        } else if (90.0 - ang <= kAxisSnapDegrees) {
            t = cv::Point2d(0.0, t.y >= 0.0 ? 1.0 : -1.0);
        }
    }

    struct NeighborPanel {
        const cv::Mat* mask160;
        int pixels;
        cv::Rect2d box640;
        const std::vector<cv::Point>* poly;
    };

    inline bool unit_vector(const cv::Point2d& v, cv::Point2d& out) {
        const double len = std::sqrt(v.dot(v));
        if (!(len > 1e-9)) return false;
        out = cv::Point2d(v.x / len, v.y / len);
        return true;
    }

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

    inline bool line_intersection(const cv::Point2d& p0, const cv::Point2d& t0,
                                  const cv::Point2d& p1, const cv::Point2d& t1, cv::Point2d& out) {
        const double cross = t0.x * t1.y - t0.y * t1.x;
        if (std::fabs(cross) < 1e-3) return false;
        const cv::Point2d d = p1 - p0;
        const double s = (d.x * t1.y - d.y * t1.x) / cross;
        out = cv::Point2d(p0.x + s * t0.x, p0.y + s * t0.y);
        return true;
    }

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

    double polygon_area2(const std::vector<cv::Point2d>& v) {
        double area2 = 0.0;
        for (size_t i = 0; i < v.size(); ++i) {
            const cv::Point2d& a = v[i];
            const cv::Point2d& b = v[(i + 1) % v.size()];
            area2 += a.x * b.y - b.x * a.y;
        }
        return area2;
    }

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

        const double base_area2 = polygon_area2(P);
        if (std::fabs(base_area2) < 2.0) return;
        if (base_area2 < 0.0) std::reverse(P.begin(), P.end());
        const size_t n_edges = P.size();

        struct Side {
            cv::Point2d a, b;
            cv::Point2d tan_v;
            cv::Point2d nrm;
            double len = 0.0;
            double h = 0.0;
            bool valid = false;
            bool outer = false;
            bool primary = false;
            double u_lo = 0.0;
            double u_hi = 0.0;
            std::vector<size_t> hits;
            cv::Point2d lt;
            cv::Point2d ln;
            double ld = 0.0;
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

            double beyond = -kInf;
            for (const cv::Point2d& v : P) beyond = std::max(beyond, (v - sd.a).dot(sd.nrm));
            sd.outer = beyond <= kExtensionOuterSideTolPx;
            sd.primary = sd.outer && sd.len >= min_primary_len;
        }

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

        const double cos_parallel = std::cos(kExtensionNeighborParallelMaxDeg * kDegToRad);
        const double min_page_edge = static_cast<double>(std::min(width, height));
        const double target_gap = static_cast<double>(kPanelSpacingNorm) * min_page_edge;
        const double min_neighbor_edge = kExtensionMinSideNorm * min_page_edge;

        struct FacingEdge {
            cv::Point2d na, nb;
            cv::Point2d t;
            double span;
            size_t neighbor;
        };
        std::vector<FacingEdge> facing;

        const auto align_to_neighbors = [&](Side& sd) -> int {
            facing.clear();
            for (size_t ni = 0; ni < neighbors.size(); ++ni) {
                const NeighborPanel& nbp = neighbors[ni];
                if (nbp.poly == nullptr || nbp.poly->size() < 3) continue;
                const std::vector<cv::Point>& np = *nbp.poly;
                const size_t m = np.size();

                double np_area2 = 0.0;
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
                    if (std::sqrt(edge.dot(edge)) < min_neighbor_edge) continue;
                    cv::Point2d t_nb;
                    if (!unit_vector(edge, t_nb)) continue;
                    const cv::Point2d n_nb(wind * t_nb.y, -wind * t_nb.x);

                    if (sd.nrm.dot(n_nb) > -cos_parallel) continue;
                    const cv::Point2d mid(0.5 * (pa.x + pb.x), 0.5 * (pa.y + pb.y));
                    if ((mid - sd.a).dot(sd.nrm) <= -kExtensionOuterSideTolPx) continue;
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
            const cv::Point2d n_target(t_target.y, -t_target.x);
            if (sd.nrm.dot(n_target) < 0.5) return 0;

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

            const double d_base_min = std::max(0.0, (sd.b - sd.a).dot(n_target));
            const double d_enclose = std::max(d_bubble, d_base_min);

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
                const double d_max_allowed = d_neighbor - target_gap;
                if (d_max_allowed >= d_enclose) {
                    d_extruded = d_max_allowed;
                } else if (d_max_allowed >= d_base_min + kExtensionMinOffsetPx) {
                    d_extruded = d_max_allowed;
                } else {
                    return 2;
                }
            } else {
                d_extruded = d_enclose;
            }
            if (!(d_extruded >= d_base_min + kExtensionMinOffsetPx)) return 2;

            d_extruded = shorten_offset(sd, n_target, d_base_min, d_extruded);
            if (!(d_extruded >= d_base_min + kExtensionMinOffsetPx)) return 2;

            sd.lt = t_target;
            sd.ln = n_target;
            sd.ld = d_extruded;
            return 1;
        };

        const cv::Point2d kBorderNormals[4] = {cv::Point2d(-1.0, 0.0), cv::Point2d(1.0, 0.0),
                                               cv::Point2d(0.0, -1.0), cv::Point2d(0.0, 1.0)};
        const double cos_screen = std::cos(kExtensionScreenParallelMaxDeg * kDegToRad);
        const double screen_flush_px = kExtensionScreenFlushSnapNorm * min_page_edge;
        const cv::Rect page_bounds(0, 0, width, height);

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
                if ((cv::boundingRect(outline) & roi).empty()) continue;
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

        const auto align_to_screen_border = [&](Side& sd) -> int {
            if (sd.hits.empty()) return 0;
            for (int border = 0; border < 4; ++border) {
                const cv::Point2d bn = kBorderNormals[border];
                if (sd.nrm.dot(bn) < cos_screen) continue;

                double d_screen;
                switch (border) {
                    case 0:  d_screen = sd.a.x; break;
                    case 1:  d_screen = static_cast<double>(width) - sd.a.x; break;
                    case 2:  d_screen = sd.a.y; break;
                    default: d_screen = static_cast<double>(height) - sd.a.y; break;
                }
                if (!(d_screen > kExtensionMinOffsetPx)) continue;
                if (screen_corridor_blocked(sd, border)) continue;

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

                const double d_base_min = std::max(0.0, (sd.b - sd.a).dot(n_target));

                double d_extruded = std::min(std::max(d_bubble, d_base_min), d_screen);
                if (d_bubble >= d_screen - screen_flush_px) d_extruded = d_screen;
                const double d_floor = std::max(d_base_min, kExtensionMinOffsetPx);
                if (!(d_extruded >= d_floor)) continue;

                d_extruded = shorten_offset(sd, n_target, d_base_min, d_extruded);
                if (!(d_extruded >= d_floor)) continue;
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
                aligned = neighbors.empty() ? 0 : align_to_neighbors(sd);
                if (aligned == 0) aligned = align_to_screen_border(sd);
            }
            if (aligned == 1) {
                any_shift = true;
                continue;
            }
            if (aligned == 2) continue;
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

        if (n_edges == 4) {
            bool all_outer = true;
            for (const Side& sd : sides) all_outer = all_outer && sd.valid && sd.outer;
            if (all_outer) {
                std::vector<cv::Point2d> R(4);
                bool ok = true;
                for (size_t i = 0; i < 4 && ok; ++i) {
                    const Side& sp = sides[(i + 3) % 4];
                    const Side& sc = sides[i];
                    if (!(sp.ld > 0.0) && !(sc.ld > 0.0)) {
                        R[i] = P[i];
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
                    if (std::sqrt(d.dot(d)) > 6.0 * (sp.ld + sc.ld) + 2.0) {
                        ok = false;
                        break;
                    }
                    R[i] = x;
                }
                if (ok && polygon_area2(R) >= polygon_area2(P) - 1.0) {
                    fill_page_polygon(canvas, R, width, height);
                    return;
                }
            }
        }

        for (const Side& sd : sides) {
            if (!(sd.ld > 0.0)) continue;
            cv::Point2d q[4];
            extension_quad(sd, sd.ln, sd.ld, q);
            fill_page_polygon(canvas, {q[0], q[1], q[2], q[3]}, width, height);
        }

        for (size_t e = 0; e < n_edges; ++e) {
            const Side& se = sides[e];
            if (!(se.ld > 0.0)) continue;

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
            if (cross < kExtensionCornerMinSin) continue;

            const cv::Point2d le(se.a.x + se.ld * se.ln.x, se.a.y + se.ld * se.ln.y);
            const cv::Point2d lf(sf.a.x + sf.ld * sf.ln.x, sf.a.y + sf.ld * sf.ln.y);
            cv::Point2d x;
            if (!line_intersection(le, se.lt, lf, sf.lt, x)) continue;
            const cv::Point2d d = x - se.b;
            if (std::sqrt(d.dot(d)) > 6.0 * (se.ld + sf.ld) + 2.0) continue;

            cv::Point2d qe[4], qf[4];
            extension_quad(se, se.ln, se.ld, qe);
            extension_quad(sf, sf.ln, sf.ld, qf);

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
    enum OuterSide { kOuterLeft = 0, kOuterRight = 1, kOuterTop = 2, kOuterBottom = 3 };

    struct OuterEdge {
        size_t panel;
        size_t edge;
        int side;
        cv::Point pa;
        cv::Point pb;
        double coord;
        double length;
        double da;
        double db;
    };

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

            double area2 = 0.0;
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
                if (!(len > 1.0)) continue;

                const double nx = winding * dy / len;
                const double ny = -winding * dx / len;
                const double adx = std::fabs(dx);
                const double ady = std::fabs(dy);

                for (int side = 0; side < 4; ++side) {
                    const bool vertical_side = side == kOuterLeft || side == kOuterRight;

                    const double tilt = (vertical_side ? std::atan2(adx, ady) : std::atan2(ady, adx)) * kRadToDeg;
                    if (tilt > (allow_diagonal_outer ? kOuterDiagonalMaxTiltDeg : kOuterMaxTiltDeg)) continue;

                    double toward = 0.0;
                    double da = 0.0, db = 0.0, band = 0.0;
                    double diag_band = 0.0;
                    double coord = 0.0, lo = 0.0, hi = 0.0;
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
                        default:
                            toward = ny;
                            da = h - static_cast<double>(a.y);
                            db = h - static_cast<double>(b.y);
                            band = band_y;
                            diag_band = diag_band_y;
                            break;
                    }
                    if (toward < 0.5) continue;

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
                    move_edge(oe, static_cast<int>(border));
                } else {
                    open.push_back(&oe);
                }
            }
            if (open.empty()) continue;

            std::sort(open.begin(), open.end(),
                      [](const OuterEdge* a, const OuterEdge* b) { return a->coord < b->coord; });

            size_t i = 0;
            while (i < open.size()) {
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
                base_polys[p] = original[p];
            }
        }
    }

// ---- Page-wide base-panel refinement: parallel gutters ----------------------------
    struct GutterEdge {
        cv::Point2d t;
        cv::Point2d n;
        double len;
        bool valid;
        bool fixed;
    };

    struct GutterPoly {
        std::vector<cv::Point2d> v;
        std::vector<GutterEdge> e;
        double area;
        bool ok;
    };

    struct GutterAccum {
        cv::Point2d dir;
        double shift;
        double weight;
    };

    inline bool screen_bounded_edge(const cv::Point2d& a, const cv::Point2d& b, int width, int height) {
        const double w = static_cast<double>(width);
        const double h = static_cast<double>(height);
        return (a.x == 0.0 && b.x == 0.0) || (a.x == w && b.x == w) ||
               (a.y == 0.0 && b.y == 0.0) || (a.y == h && b.y == h);
    }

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

    inline int page_diagonal_limit(int width, int height) {
        return (width > height) ? 2 : kPageDiagonalNoSnapCount;
    }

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
        if (area2 < 0.0) std::reverse(q.v.begin(), q.v.end());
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
        std::vector<int> partners(preserve_diagonals ? edge_offset[count] : 0, 0);
        const bool post_extrusion = (extruded_panels != nullptr);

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

                            const bool p_straight = is_axis_aligned_edge(p0, p1, width, height);
                            const bool q_straight = is_axis_aligned_edge(q0, q1, width, height);
                            const bool mixed = p_straight != q_straight;
                            if (preserve_diagonals && mixed) continue;
                            if (mixed && (p_straight ? lq.fixed : lp.fixed)) continue;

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

                            if (lp.n.dot(lq.n) > (mixed ? min_antiparallel_mixed : min_antiparallel)) continue;

                            cv::Point2d t_target;
                            if (mixed) {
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
                                if (!preserve_diagonals || p_straight) snap_direction_to_axis(t_target);
                            }
                            const cv::Point2d n_p(t_target.y, -t_target.x);

                            const double a0 = p0.dot(t_target), a1 = p1.dot(t_target);
                            const double b0 = q0.dot(t_target), b1 = q1.dot(t_target);
                            const double a_lo = std::min(a0, a1), a_hi = std::max(a0, a1);
                            const double b_lo = std::min(b0, b1), b_hi = std::max(b0, b1);
                            const double shared = std::min(a_hi, b_hi) - std::max(a_lo, b_lo);
                            const double shorter = std::min(a_hi - a_lo, b_hi - b_lo);
                            if (!(shorter > 1.0) || !(shared >= kGutterMinSharedSpan * shorter)) continue;

                            const cv::Point2d mp = 0.5 * (p0 + p1);
                            const cv::Point2d mq = 0.5 * (q0 + q1);
                            const double g = (mq - mp).dot(n_p);
                            const double gap_limit = mixed ? max_dist_mixed : max_dist;
                            if (g < -gap_limit || g > gap_limit) continue;
                            if (mixed) {
                                const cv::Point2d& s0 = p_straight ? p0 : q0;
                                const cv::Point2d n_s = p_straight ? n_p : cv::Point2d(-n_p.x, -n_p.y);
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

                            const double gap_err = g - target_gap;
                            double shift_p = 0.0, shift_q = 0.0;
                            if (mixed) {
                                if (p_straight) shift_q = gap_err;
                                else shift_p = gap_err;
                            } else if (lp.fixed) {
                                shift_q = gap_err;
                            } else if (lq.fixed) {
                                shift_p = gap_err;
                            } else if (spine_p) {
                                shift_q = gap_err;
                            } else if (spine_q) {
                                shift_p = gap_err;
                            } else {
                                shift_p = 0.5 * gap_err;
                                shift_q = 0.5 * gap_err;
                            }

                            if (post_extrusion) {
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
        };

        if (preserve_diagonals) visit_pairs(true);
        visit_pairs(false);
        if (!any_pair) return;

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
            if (new_area2 <= 2.0) continue;
            const double new_area = 0.5 * new_area2;
            if (new_area < kGutterMinAreaRatio * qd.area || new_area > kGutterMaxAreaRatio * qd.area) continue;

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

    double shape_irregularity(const std::vector<cv::Point>& poly) {
        if (poly.size() < 3) return 4.0;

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
            if (dx == 0.0 && dy == 0.0) continue;
            tilt_sum += std::fabs(std::sin(2.0 * std::atan2(dy, dx)));
            ++tilt_edges;
        }
        const double tilt_penalty = tilt_edges > 0 ? 0.25 * (tilt_sum / static_cast<double>(tilt_edges)) : 0.0;
        return rect_deficit + vertex_penalty + tilt_penalty;
    }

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

        cv::Mat core_mask(carved.size(), CV_8U, cv::Scalar(0));
        const std::vector<std::vector<cv::Point>> body_fill{*body_largest};
        cv::drawContours(core_mask, body_fill, 0, cv::Scalar(255), cv::FILLED);
        cv::bitwise_and(core_mask, carved, core_mask);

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

    bool carve_panel_against(std::vector<std::vector<cv::Point>>& polys, size_t target,
                             const std::vector<size_t>& cutters, int gap_pad,
                             const cv::Mat& gap_kernel, int width, int height,
                             double min_keep_ratio) {
        if (polys[target].size() < 3 || cutters.empty()) return false;

        const cv::Rect page_rect(0, 0, width, height);
        const double target_area = std::fabs(cv::contourArea(polys[target]));
        const cv::Rect box = cv::boundingRect(polys[target]) & page_rect;
        if (box.empty() || !(target_area > 0.0)) return false;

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
                    removable = true;
                } else {
                    const double c = std::max(-1.0, std::min(1.0, (ax * bx + ay * by) / (la * lb)));
                    const double turn_deg = std::acos(c) * kRadToDeg;
                    removable = turn_deg < kFirstCutCollinearDeg || la < min_edge_px || lb < min_edge_px;
                }
                if (!removable) continue;

                const double area2 = std::fabs(ax * by - ay * bx);
                if (area2 < best_area2) {
                    best_area2 = area2;
                    best = i;
                }
            }
            if (best == n) break;
            poly.erase(poly.begin() + static_cast<std::ptrdiff_t>(best));
        }
    }

    bool orthogonalize_regular_cut(std::vector<cv::Point>& poly, int width, int height) {
        constexpr double kRadToDeg = 180.0 / 3.14159265358979323846;
        if (poly.size() < 3 || width <= 0 || height <= 0) return false;

        const double scale = static_cast<double>(std::min(width, height));
        const double orig_area = std::fabs(cv::contourArea(poly));
        if (!(orig_area >= 1.0)) return false;
        const std::vector<cv::Point> original = poly;

        const auto signed_area2 = [](const std::vector<cv::Point>& v) {
            double a2 = 0.0;
            for (size_t i = 0; i < v.size(); ++i) {
                const cv::Point& a = v[i];
                const cv::Point& b = v[(i + 1) % v.size()];
                a2 += static_cast<double>(a.x) * b.y - static_cast<double>(b.x) * a.y;
            }
            return a2;
        };

        {
            const size_t n = poly.size();
            struct Line {
                cv::Point2d p;
                cv::Point2d d;
            };
            std::vector<Line> lines(n);
            bool any_snapped = false;
            for (size_t i = 0; i < n; ++i) {
                const cv::Point2d a(poly[i].x, poly[i].y);
                const cv::Point2d b(poly[(i + 1) % n].x, poly[(i + 1) % n].y);
                const cv::Point2d d = b - a;
                lines[i] = Line{a, d};
                const double dx = std::fabs(d.x);
                const double dy = std::fabs(d.y);
                if (dx == 0.0 && dy == 0.0) continue;
                const double ang = std::atan2(dy, dx) * kRadToDeg;
                if (ang <= kCutOrthoSnapDeg) {
                    if (dy != 0.0) any_snapped = true;
                    lines[i] = Line{cv::Point2d(0.5 * (a.x + b.x), 0.5 * (a.y + b.y)), cv::Point2d(1.0, 0.0)};
                } else if (90.0 - ang <= kCutOrthoSnapDeg) {
                    if (dx != 0.0) any_snapped = true;
                    lines[i] = Line{cv::Point2d(0.5 * (a.x + b.x), 0.5 * (a.y + b.y)), cv::Point2d(0.0, 1.0)};
                }
            }

            if (any_snapped) {
                std::vector<cv::Point> snapped(n);
                bool ok = true;
                const double max_shift = kCutOrthoMaxShiftNorm * scale;
                for (size_t i = 0; i < n && ok; ++i) {
                    const Line& l0 = lines[(i + n - 1) % n];
                    const Line& l1 = lines[i];
                    const double len0 = std::hypot(l0.d.x, l0.d.y);
                    const double len1 = std::hypot(l1.d.x, l1.d.y);
                    const cv::Point2d v(poly[i].x, poly[i].y);
                    if (!(len0 > 1e-9) || !(len1 > 1e-9)) {
                        snapped[i] = poly[i];
                        continue;
                    }
                    const double cross = l0.d.x * l1.d.y - l0.d.y * l1.d.x;
                    cv::Point2d q;
                    if (std::fabs(cross) > 1e-6 * len0 * len1) {
                        const cv::Point2d w = l1.p - l0.p;
                        const double t = (w.x * l1.d.y - w.y * l1.d.x) / cross;
                        q = l0.p + l0.d * t;
                    } else {
                        const cv::Point2d u(l0.d.x / len0, l0.d.y / len0);
                        const cv::Point2d w = v - l0.p;
                        q = l0.p + u * (w.x * u.x + w.y * u.y);
                    }
                    if (!std::isfinite(q.x) || !std::isfinite(q.y) ||
                        std::hypot(q.x - v.x, q.y - v.y) > max_shift) {
                        ok = false;
                        break;
                    }
                    snapped[i] = cv::Point(cvRound(q.x), cvRound(q.y));
                    if (snapped[i].x < 0 || snapped[i].y < 0 || snapped[i].x > width || snapped[i].y > height) {
                        ok = false;
                    }
                }
                if (ok) {
                    const double a = std::fabs(cv::contourArea(snapped));
                    ok = a >= 1.0 && std::fabs(a - orig_area) <= kCutOrthoMaxAreaChange * orig_area &&
                         cv::boundingRect(snapped).area() > 0;
                }
                if (ok) poly = snapped;
            }
        }

        {
            const double max_len = kCutOrthoChamferMaxLenNorm * scale;
            for (size_t guard = 0; guard < 2 * poly.size() + 8; ++guard) {
                const size_t n = poly.size();
                if (n < 3) break;

                cv::Point2d centroid(0.0, 0.0);
                for (const cv::Point& v : poly) {
                    centroid.x += v.x;
                    centroid.y += v.y;
                }
                centroid.x /= static_cast<double>(n);
                centroid.y /= static_cast<double>(n);

                const double base_a2 = signed_area2(poly);
                const double base_area = std::fabs(base_a2);
                bool replaced_one = false;
                for (size_t i = 0; i < n && !replaced_one; ++i) {
                    const cv::Point A = poly[i];
                    const cv::Point B = poly[(i + 1) % n];
                    if (A.x == B.x || A.y == B.y) continue;
                    if (std::hypot(static_cast<double>(B.x - A.x), static_cast<double>(B.y - A.y)) > max_len) continue;

                    const cv::Point c1(B.x, A.y);
                    const cv::Point c2(A.x, B.y);
                    const auto dist2 = [&](const cv::Point& c) {
                        const double dx = c.x - centroid.x;
                        const double dy = c.y - centroid.y;
                        return dx * dx + dy * dy;
                    };
                    const cv::Point order[2] = {dist2(c1) <= dist2(c2) ? c1 : c2,
                                                dist2(c1) <= dist2(c2) ? c2 : c1};
                    for (const cv::Point& c : order) {
                        std::vector<cv::Point> trial = poly;
                        trial.insert(trial.begin() + static_cast<std::ptrdiff_t>(i + 1), c);
                        const double a2 = signed_area2(trial);
                        if (!(a2 * base_a2 > 0.0) || std::fabs(a2) > base_area + 1e-6) continue;
                        if (std::fabs(a2) < 1.0) continue;
                        poly = trial;
                        replaced_one = true;
                        break;
                    }
                    if (replaced_one) break;
                }
                if (!replaced_one) break;
            }
            merge_collinear_vertices(poly, kFirstCutMinEdgeNorm * scale);
        }

        if (poly.size() < 3 || !(std::fabs(cv::contourArea(poly)) >= 1.0) ||
            std::fabs(cv::contourArea(poly)) < (1.0 - kCutOrthoMaxAreaChange) * orig_area) {
            poly = original;
            return false;
        }
        return poly != original;
    }

    bool clean_cut_polygon(const std::vector<cv::Point>& poly, double min_area, int width,
                           int height, std::vector<cv::Point>& out,
                           bool allow_orthogonalize = false) {
        if (poly.size() < 3 || width <= 0 || height <= 0) return false;

        const double scale = static_cast<double>(std::min(width, height));
        const cv::Rect page_rect(0, 0, width, height);
        const cv::Rect box = cv::boundingRect(poly) & page_rect;
        if (box.empty()) return false;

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

        const double eps0 = std::max(kExtensionSimplifyEpsilonPx, kFirstCutSimplifyEpsilonNorm * scale);
        const double min_edge_px = kFirstCutMinEdgeNorm * scale;
        std::vector<cv::Point> cand;
        cv::approxPolyDP(*largest, cand, eps0, true);
        merge_collinear_vertices(cand, min_edge_px);
        if (cand.size() < 3) return false;

        if (allow_orthogonalize) {
            orthogonalize_regular_cut(cand, width, height);
            if (cand.size() < 3) return false;
        }

        const double area = std::fabs(cv::contourArea(cand));
        if (!(area >= 1.0) || area < min_area) return false;
        out = cand;
        return true;
    }

    double cut_polygon_solidity(const std::vector<cv::Point>& poly) {
        if (poly.size() < 3) return 0.0;
        const double area = std::fabs(cv::contourArea(poly));
        std::vector<cv::Point> hull;
        cv::convexHull(poly, hull);
        return area / std::max(1.0, std::fabs(cv::contourArea(hull)));
    }

    bool is_regular_cut_polygon(const std::vector<cv::Point>& poly) {
        if (poly.size() < 3 || static_cast<int>(poly.size()) > kCutRectTriggerMaxVertices) return false;
        const double area = std::fabs(cv::contourArea(poly));
        if (!(area >= 1.0)) return false;
        if (shape_irregularity(poly) > kCutRectTriggerIrregularity) return false;
        return cut_polygon_solidity(poly) >= kCutRectTriggerMinSolidity;
    }

    bool is_bogus_cut_fragment(const std::vector<cv::Point>& poly) {
        if (poly.size() < 3) return false;
        return static_cast<int>(poly.size()) > kCutRectTriggerMaxVertices &&
               cut_polygon_solidity(poly) < kCutRectTriggerMinSolidity;
    }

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
                const int cur = x < cols ? heights[static_cast<size_t>(x)] : 0;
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

    bool carve_neighbors_without_encapsulation(
            const std::vector<std::vector<cv::Point>>& polys,
            const std::vector<std::vector<cv::Point>>& raw_polys, size_t target, double orig_area,
            double min_keep_ratio, const std::vector<char>& exempt, int gap_pad, int width,
            int height, std::vector<cv::Point>& out, bool skip_page_snap = false,
            bool apply_regular_gate = true) {
        out.clear();
        if (target >= polys.size() || width <= 0 || height <= 0 || !(orig_area > 0.0)) return false;

        const std::vector<cv::Point>& raw = (target < raw_polys.size() && raw_polys[target].size() >= 3)
                                            ? raw_polys[target]
                                            : polys[target];
        if (raw.size() < 3) return false;

        const cv::Rect page_rect(0, 0, width, height);
        const cv::Rect raw_box = cv::boundingRect(raw) & page_rect;
        if (raw_box.empty()) return false;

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
            if (q < exempt.size() && exempt[q]) continue;
            raster_polygon(cut_mask, polys[q], roi.tl());
        }
        if (gap_pad > 0) {
            cv::dilate(cut_mask, cut_mask,
                       cv::getStructuringElement(cv::MORPH_RECT,
                                                 cv::Size(2 * gap_pad + 1, 2 * gap_pad + 1)));
        }

        cv::Mat carved;
        cv::subtract(region, cut_mask, carved);
        if (cv::countNonZero(carved) == 0) return false;

        trim_thin_cut_excess(carved, orig_area, min_keep_ratio, width, height);

        std::vector<std::vector<cv::Point>> contours;
        cv::findContours(carved, contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE, roi.tl());
        const std::vector<cv::Point>* largest = largest_contour(contours);
        if (largest == nullptr || largest->size() < 3) return false;

        const double min_area = min_keep_ratio * orig_area;
        std::vector<cv::Point> cleaned;
        const bool allow_orthogonalize = !skip_page_snap && !polygon_has_diagonal_edge(raw, width, height);
        if (!clean_cut_polygon(*largest, min_area, width, height, cleaned, allow_orthogonalize)) return false;
        if (cleaned.size() < 3) return false;
        if (!skip_page_snap && apply_regular_gate && !is_regular_cut_polygon(cleaned)) return false;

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

    bool simplify_irregular_cut_to_single_rect(const std::vector<std::vector<cv::Point>>& polys,
                                               const std::vector<std::vector<cv::Point>>& raw_polys,
                                               size_t target, double orig_area, double min_keep_ratio,
                                               const std::vector<char>& exempt, int gap_pad,
                                               int width, int height,
                                               std::vector<cv::Point>& out, bool& replaced,
                                               bool skip_page_snap = false,
                                               bool allow_ngon_fallback = false,
                                               bool* used_ngon_fallback = nullptr,
                                               bool preserve_diagonal_edges = false,
                                               bool apply_bogus_guards = true) {
        out.clear();
        replaced = false;
        if (used_ngon_fallback != nullptr) *used_ngon_fallback = false;
        if (target >= polys.size() || polys[target].size() < 3 || width <= 0 || height <= 0) return false;

        const std::vector<cv::Point>& raw = (target < raw_polys.size() && raw_polys[target].size() >= 3)
                                            ? raw_polys[target]
                                            : polys[target];
        const bool raw_has_diagonal = polygon_has_diagonal_edge(raw, width, height);
        const bool allow_orthogonalize = !skip_page_snap && !raw_has_diagonal;

        std::vector<cv::Point> cleaned;
        if (!clean_cut_polygon(polys[target], min_keep_ratio * orig_area, width, height, cleaned,
                               allow_orthogonalize)) {
            cleaned = polys[target];
        }
        // A beveled diagonal introduced by smoothing a 90 degree step must not pass as "regular"
        // on a regular page whose raw outline had no diagonal edge.
        if (is_regular_cut_polygon(cleaned) &&
            !(allow_orthogonalize && polygon_has_diagonal_edge(cleaned, width, height))) {
            out = cleaned;
            return true;
        }
        if ((skip_page_snap || (preserve_diagonal_edges && raw_has_diagonal)) && cleaned.size() >= 3 &&
            polygon_has_diagonal_edge(cleaned, width, height) &&
            std::fabs(cv::contourArea(cleaned)) >= min_keep_ratio * orig_area) {
            out = cleaned;
            return true;
        }

        replaced = true;

        const auto try_ngon_fallback = [&]() -> bool {
            if (!allow_ngon_fallback) return false;
            std::vector<cv::Point> ngon;
            if (!carve_neighbors_without_encapsulation(polys, raw_polys, target, orig_area,
                                                       min_keep_ratio, exempt, gap_pad, width,
                                                       height, ngon, skip_page_snap,
                                                       apply_bogus_guards)) {
                return false;
            }
            out = ngon;
            replaced = false;
            if (used_ngon_fallback != nullptr) *used_ngon_fallback = true;
            return true;
        };
        const cv::Rect page_rect(0, 0, width, height);
        const double page_area = static_cast<double>(width) * static_cast<double>(height);
        const cv::Rect raw_box = cv::boundingRect(raw) & page_rect;
        if (raw_box.empty()) return try_ngon_fallback();
        const cv::Rect encap_rect =
                (static_cast<double>(raw_box.area()) >= kCutEncapsulateFullPageRatio * page_area) ? page_rect
                                                                                                  : raw_box;
        if (encap_rect.empty()) return try_ngon_fallback();

        const cv::Rect reach(encap_rect.x - gap_pad, encap_rect.y - gap_pad,
                             encap_rect.width + 2 * gap_pad, encap_rect.height + 2 * gap_pad);
        std::vector<cv::Rect> boxes;
        for (size_t q = 0; q < polys.size(); ++q) {
            if (q == target || polys[q].size() < 3) continue;
            if (q < exempt.size() && exempt[q]) continue;
            const cv::Rect qb = cv::boundingRect(polys[q]) & page_rect;
            if (qb.empty() || (qb & reach).empty()) continue;
            boxes.push_back(qb);
        }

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
        if (apply_bogus_guards &&
            !(static_cast<double>(page_r.area()) >=
              kCutRescueMinRectAreaRatio * std::fabs(cv::contourArea(polys[target])))) {
            return try_ngon_fallback();
        }
        out = rect_corners(page_r);
        return true;
    }

    struct CutRectLog {
        std::vector<size_t> replaced;
        std::vector<size_t> ngon_fallback;
        std::vector<size_t> cut_panels;
        bool had_priority1_cut = false;
    };

    // Defined below (Post-refinement helpers); used by the Priority 2 step-cut guard.
    long long neighbor_contact_px(const std::vector<std::vector<cv::Point>>& polys,
                                  const std::vector<char>& dropped, size_t self,
                                  const std::vector<cv::Point>& poly, int clear_px, int width,
                                  int height);

    void carve_base_panel_overlaps(std::vector<std::vector<cv::Point>>& base_polys,
                                   const std::vector<float>& scores, int width, int height,
                                   CutRectLog& rect_log, bool skip_page_snap = false,
                                   const std::vector<const cv::Mat*>* panel_masks160 = nullptr) {
        (void)scores;
        rect_log.replaced.clear();
        rect_log.ngon_fallback.clear();
        rect_log.cut_panels.clear();
        rect_log.had_priority1_cut = false;
        const std::vector<std::vector<cv::Point>> raw_polys = base_polys;
        if (base_polys.size() < 2 || width <= 0 || height <= 0) return;

        const double scale = static_cast<double>(std::min(width, height));
        const int gap_pad = std::max(
                0, static_cast<int>(std::lround(0.5 * static_cast<double>(kPanelSpacingNorm) * scale)));
        const cv::Mat gap_kernel =
                gap_pad > 0 ? cv::getStructuringElement(cv::MORPH_RECT,
                                                        cv::Size(2 * gap_pad + 1, 2 * gap_pad + 1))
                            : cv::Mat();

        OverlapGrid grid;
        grid.init(base_polys.size(), width, height);
        for (size_t i = 0; i < base_polys.size(); ++i) grid.set(i, base_polys[i]);

        std::vector<char> was_target(base_polys.size(), 0);
        std::vector<char> exempt;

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

        const auto erase_logged = [](std::vector<size_t>& log, size_t idx) {
            log.erase(std::remove(log.begin(), log.end(), idx), log.end());
        };
        const auto refine_cut = [&](size_t target, double orig_area, double min_keep_ratio,
                                    bool force_strict_snap, bool allow_ngon_fallback = false,
                                    bool preserve_diagonal_edges = false,
                                    bool clear_on_fail = true,
                                    bool apply_bogus_guards = true) -> bool {
            std::vector<cv::Point> outline;
            bool replaced = false;
            bool used_ngon_fallback = false;
            if (simplify_irregular_cut_to_single_rect(base_polys, raw_polys, target, orig_area,
                                                      min_keep_ratio, exempt, gap_pad, width, height,
                                                      outline, replaced,
                                                      skip_page_snap && !force_strict_snap,
                                                      allow_ngon_fallback, &used_ngon_fallback,
                                                      preserve_diagonal_edges, apply_bogus_guards)) {
                base_polys[target] = outline;
                erase_logged(rect_log.replaced, target);
                erase_logged(rect_log.ngon_fallback, target);
                erase_logged(rect_log.cut_panels, target);
                rect_log.cut_panels.push_back(target);
                if (replaced) rect_log.replaced.push_back(target);
                if (used_ngon_fallback) rect_log.ngon_fallback.push_back(target);
                grid.set(target, base_polys[target]);
                return true;
            }
            if (clear_on_fail) {
                base_polys[target].clear();
                grid.set(target, base_polys[target]);
            }
            return false;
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
            if (target == count) break;

            was_target[target] = 1;
            const double orig_area = std::fabs(cv::contourArea(base_polys[target]));
            mark_exempt_parents(target);
            if (carve_panel_against(base_polys, target, target_neighbors, gap_pad, gap_kernel, width,
                                    height, kMultiCarveMinKeepRatio)) {
                rect_log.had_priority1_cut = true;
                refine_cut(target, orig_area, kMultiCarveMinKeepRatio, /*force_strict_snap=*/true,
                        /*allow_ngon_fallback=*/true, /*preserve_diagonal_edges=*/false,
                        /*clear_on_fail=*/true, /*apply_bogus_guards=*/false);
            }
        }

        // ---- Priority 2: remaining 1-on-1 overlaps -------------------------------------
        cv::Mat bleed_poly160, bleed_mask160, bleed_out160;
        const cv::Mat bleed_kernel = cv::getStructuringElement(cv::MORPH_RECT, cv::Size(3, 3));
        const auto bleed_fraction = [&](size_t i) -> double {
            if (panel_masks160 == nullptr || i >= panel_masks160->size()) return -1.0;
            const cv::Mat* m = (*panel_masks160)[i];
            if (m == nullptr || m->empty() || m->type() != CV_8U || m->rows != kProtoSize ||
                m->cols != kProtoSize) {
                return -1.0;
            }
            if (i >= base_polys.size() || base_polys[i].size() < 3) return -1.0;

            constexpr int kShift = 4;
            const double sx = static_cast<double>(kProtoSize) / static_cast<double>(width);
            const double sy = static_cast<double>(kProtoSize) / static_cast<double>(height);
            std::vector<cv::Point> pts;
            pts.reserve(base_polys[i].size());
            for (const cv::Point& v : base_polys[i]) {
                pts.emplace_back(
                        clampi(cvRound(static_cast<double>(v.x) * sx * (1 << kShift)), 0,
                               kProtoSize << kShift),
                        clampi(cvRound(static_cast<double>(v.y) * sy * (1 << kShift)), 0,
                               kProtoSize << kShift));
            }
            bleed_poly160.create(kProtoSize, kProtoSize, CV_8U);
            bleed_poly160.setTo(cv::Scalar(0));
            const cv::Point* data = pts.data();
            const int npts = static_cast<int>(pts.size());
            cv::fillPoly(bleed_poly160, &data, &npts, 1, cv::Scalar(255), cv::LINE_8, kShift);
            const int poly_px = cv::countNonZero(bleed_poly160);
            if (poly_px <= 0) return -1.0;

            cv::dilate(*m, bleed_mask160, bleed_kernel);
            cv::subtract(bleed_poly160, bleed_mask160, bleed_out160);
            return static_cast<double>(cv::countNonZero(bleed_out160)) / static_cast<double>(poly_px);
        };

        const auto pick_yield = [&](size_t p, size_t q, double overlap) -> size_t {
            const double area_p = grid.areas[p];
            const double area_q = grid.areas[q];
            const double bleed_p = bleed_fraction(p);
            const double bleed_q = bleed_fraction(q);
            if (bleed_p >= 0.0 && bleed_q >= 0.0) {
                if (bleed_p > bleed_q + kYieldBleedTie) return p;
                if (bleed_q > bleed_p + kYieldBleedTie) return q;
            } else {
                const double loss_p = overlap / area_p;
                const double loss_q = overlap / area_q;
                if (loss_p < loss_q - kYieldBleedTie) return p;
                if (loss_q < loss_p - kYieldBleedTie) return q;
            }
            const double irreg_p = shape_irregularity(base_polys[p]);
            const double irreg_q = shape_irregularity(base_polys[q]);
            if (irreg_p > irreg_q + kIrregularityTie) return p;
            if (irreg_q > irreg_p + kIrregularityTie) return q;
            return area_p < area_q ? p : q;
        };

        std::vector<size_t> dominant(1, 0);

        // Trapezoid / clipped-corner restoration (Priority 2, regular pages only).
        // A 4/5-vertex panel `who` whose outline is axis-aligned everywhere except for ONE diagonal
        // edge (A, B) (the bevel that appears when it wraps around a rectangular inset panel `other`)
        // gets its missing outer corner X back: X is the intersection of the line through the edge
        // before A (P0 -> A) with the line through the edge after B (B -> N1), both snapped to exact
        // horizontal / vertical. (A, B) is replaced by X, giving a clean axis-aligned outer polygon
        // (NOT the bounding rectangle of `backup`, which would swallow panels on unrelated sides).
        // `other` (+ gap_pad) is then subtracted from that polygon with plain rasterisation. No
        // MORPH_OPEN and no short-edge vertex merging is run, so the short legs of the resulting L
        // are kept and the inner 90 degree corner is NOT re-chamfered into a diagonal.
        // Returns true when the clean L was accepted; otherwise base_polys[who] is left equal to
        // `backup` and the caller continues with the unchanged Priority 2 logic.
        const auto try_encapsulated_l_cut = [&](size_t who, size_t other,
                                                const std::vector<cv::Point>& backup,
                                                double orig_area) -> bool {
            const size_t n = backup.size();
            if (n != 4 && n != 5) return false;
            if (base_polys[other].size() != 4) return false;

            // Tilt of an edge off its nearest axis in degrees (0 = axis-aligned, 45 = worst);
            // negative for a zero-length edge.
            const auto edge_tilt_deg = [](const cv::Point& a, const cv::Point& b) -> double {
                constexpr double kRadToDeg = 180.0 / 3.14159265358979323846;
                const double dx = std::fabs(static_cast<double>(b.x) - static_cast<double>(a.x));
                const double dy = std::fabs(static_cast<double>(b.y) - static_cast<double>(a.y));
                if (dx == 0.0 && dy == 0.0) return -1.0;
                const double angle_deg = std::atan2(dy, dx) * kRadToDeg;
                return std::min(angle_deg, 90.0 - angle_deg);
            };

            // `other` must be a rectangle: 4 vertices, every edge roughly horizontal / vertical.
            for (size_t i = 0; i < 4; ++i) {
                const double t = edge_tilt_deg(base_polys[other][i], base_polys[other][(i + 1) % 4]);
                if (t < 0.0 || t > kOuterMaxTiltDeg) return false;
            }

            // `backup` must have exactly ONE diagonal edge; all remaining edges roughly axis-aligned.
            size_t diag_edge = n;
            for (size_t i = 0; i < n; ++i) {
                const double t = edge_tilt_deg(backup[i], backup[(i + 1) % n]);
                if (t < 0.0) return false;
                if (t > kOuterMaxTiltDeg) {
                    if (diag_edge != n) return false;
                    diag_edge = i;
                }
            }
            if (diag_edge == n) return false;

            const size_t ia = diag_edge;
            const size_t ib = (diag_edge + 1) % n;
            const size_t ip = (diag_edge + n - 1) % n;
            const size_t in1 = (diag_edge + 2) % n;
            const cv::Point2d P0(static_cast<double>(backup[ip].x), static_cast<double>(backup[ip].y));
            const cv::Point2d A(static_cast<double>(backup[ia].x), static_cast<double>(backup[ia].y));
            const cv::Point2d B(static_cast<double>(backup[ib].x), static_cast<double>(backup[ib].y));
            const cv::Point2d N1(static_cast<double>(backup[in1].x), static_cast<double>(backup[in1].y));

            // Snap an almost-axis-aligned edge to an exact horizontal / vertical line through its
            // midpoint (the edge tilt was verified <= kOuterMaxTiltDeg above).
            const auto snapped_line = [](const cv::Point2d& a, const cv::Point2d& b,
                                         cv::Point2d& point, cv::Point2d& dir) {
                point = cv::Point2d(0.5 * (a.x + b.x), 0.5 * (a.y + b.y));
                dir = (std::fabs(b.x - a.x) >= std::fabs(b.y - a.y)) ? cv::Point2d(1.0, 0.0)
                                                                     : cv::Point2d(0.0, 1.0);
            };
            cv::Point2d prev_p, prev_t, next_p, next_t;
            snapped_line(P0, A, prev_p, prev_t);
            snapped_line(N1, B, next_p, next_t);

            cv::Point2d X;
            if (!line_intersection(prev_p, prev_t, next_p, next_t, X)) return false;

            // Clamp the restored corner to the union of both bounding boxes and the page.
            const cv::Rect page_rect(0, 0, width, height);
            const cv::Rect reach = cv::boundingRect(backup) | cv::boundingRect(base_polys[other]);
            const double x_lo = std::max(0.0, static_cast<double>(reach.x));
            const double x_hi = std::min(static_cast<double>(width),
                                         static_cast<double>(reach.x + reach.width - 1));
            const double y_lo = std::max(0.0, static_cast<double>(reach.y));
            const double y_hi = std::min(static_cast<double>(height),
                                         static_cast<double>(reach.y + reach.height - 1));
            if (x_lo > x_hi || y_lo > y_hi) return false;
            X.x = std::max(x_lo, std::min(x_hi, X.x));
            X.y = std::max(y_lo, std::min(y_hi, X.y));
            const cv::Point X_i(cvRound(X.x), cvRound(X.y));

            // restored = backup with (A, B) replaced by X.
            std::vector<cv::Point> restored;
            restored.reserve(n);
            for (size_t i = 0; i < n; ++i) {
                if (i == ib) continue;
                const cv::Point v = (i == ia) ? X_i : backup[i];
                if (restored.empty() || restored.back() != v) restored.push_back(v);
            }
            while (restored.size() > 1 && restored.front() == restored.back()) restored.pop_back();
            if (restored.size() < 3) return false;

            // X must be an OUTER corner: restoring it has to add area (rejects a reflex notch).
            const double restored_area = std::fabs(cv::contourArea(restored));
            if (!(restored_area > orig_area + 1.0)) return false;

            // The restored outer polygon must not overlap any third panel.
            const cv::Rect rbox = cv::boundingRect(restored) & page_rect;
            if (rbox.empty()) return false;
            {
                cv::Mat r_mask(rbox.size(), CV_8U, cv::Scalar(0));
                raster_polygon(r_mask, restored, rbox.tl());
                cv::Mat q_mask;
                for (size_t q = 0; q < base_polys.size(); ++q) {
                    if (q == who || q == other || base_polys[q].size() < 3) continue;
                    const double area_q = std::fabs(cv::contourArea(base_polys[q]));
                    if (!(area_q > 0.0)) continue;
                    if ((rbox & cv::boundingRect(base_polys[q])).empty()) continue;
                    q_mask.create(rbox.size(), CV_8U);
                    q_mask.setTo(cv::Scalar(0));
                    raster_polygon(q_mask, base_polys[q], rbox.tl());
                    cv::bitwise_and(q_mask, r_mask, q_mask);
                    const double overlap = static_cast<double>(cv::countNonZero(q_mask));
                    if (overlap > kPanelOverlapCutThreshold * std::min(restored_area, area_q)) {
                        return false;
                    }
                }
            }

            // Subtract `other` (+ gap_pad) from the restored polygon. Deliberately no MORPH_OPEN and
            // no 0.025 * scale vertex merging: both collapse short L legs back into a diagonal.
            const int pad = gap_pad + 1;
            const cv::Rect roi = cv::Rect(rbox.x - pad, rbox.y - pad, rbox.width + 2 * pad,
                                          rbox.height + 2 * pad) &
                                 page_rect;
            if (roi.empty()) return false;

            cv::Mat region(roi.size(), CV_8U, cv::Scalar(0));
            cv::Mat cut_mask(roi.size(), CV_8U, cv::Scalar(0));
            raster_polygon(region, restored, roi.tl());
            raster_polygon(cut_mask, base_polys[other], roi.tl());
            if (gap_pad > 0) cv::dilate(cut_mask, cut_mask, gap_kernel);
            cv::Mat carved;
            cv::subtract(region, cut_mask, carved);

            std::vector<std::vector<cv::Point>> contours;
            cv::findContours(carved, contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE, roi.tl());
            const std::vector<cv::Point>* largest = largest_contour(contours);
            if (largest == nullptr) return false;

            std::vector<cv::Point> l_poly;
            cv::approxPolyDP(*largest, l_poly, kExtensionSimplifyEpsilonPx, true);
            if (l_poly.size() < 3) return false;

            orthogonalize_regular_cut(l_poly, width, height);
            merge_collinear_vertices(l_poly, 2.0);

            bool ok = l_poly.size() >= 4 && !polygon_has_diagonal_edge(l_poly, width, height);
            if (ok) {
                const double l_area = std::fabs(cv::contourArea(l_poly));
                const cv::Rect lb = cv::boundingRect(l_poly) & page_rect;
                ok = l_area >= 1.0 && l_area >= kCarveMinKeepRatio * orig_area && !lb.empty() &&
                     is_valid_panel_bounds(static_cast<float>(lb.x) / static_cast<float>(width),
                                           static_cast<float>(lb.y) / static_cast<float>(height),
                                           static_cast<float>(lb.width) / static_cast<float>(width),
                                           static_cast<float>(lb.height) / static_cast<float>(height));
            }
            if (ok) {
                std::vector<char> only_other(base_polys.size(), 1);
                only_other[other] = 0;
                ok = neighbor_contact_px(base_polys, only_other, who, l_poly, 0, width, height) == 0;
            }
            if (!ok) {
                base_polys[who] = backup;
                return false;
            }

            base_polys[who] = l_poly;
            erase_logged(rect_log.replaced, who);
            erase_logged(rect_log.ngon_fallback, who);
            erase_logged(rect_log.cut_panels, who);
            rect_log.cut_panels.push_back(who);
            rect_log.ngon_fallback.push_back(who);
            grid.set(who, base_polys[who]);
            LOGI("try_encapsulated_l_cut: panel %zu carved cleanly around %zu (%zu vertices)", who,
                 other, l_poly.size());
            return true;
        };

        const auto try_carve_p2 = [&](size_t who, size_t other) -> bool {
            const std::vector<cv::Point> backup = base_polys[who];
            const double orig_area = std::fabs(cv::contourArea(backup));
            dominant[0] = other;
            mark_exempt_parents(who);
            const bool p1_cut_panel = was_target[who] != 0;
            const bool diagonal_page = skip_page_snap && !rect_log.had_priority1_cut;

            // Trapezoid / clipped-corner panel wrapping a rectangular inset: encapsulate, then carve
            // to a clean orthogonal L (regular pages only). Falls through unchanged on any failure.
            if (!(skip_page_snap && !rect_log.had_priority1_cut) &&
                try_encapsulated_l_cut(who, other, backup, orig_area)) {
                return true;
            }

            // Direct orthogonal carve: on a regular page, when neither the raw outline nor the current
            // outline has a diagonal edge, subtract `other` (+ gap_pad) straight from the rectangle
            // WITHOUT MORPH_CLOSE / MORPH_OPEN (both bevel inner L-corners into diagonals) and keep
            // the crisp 90 degree result. Falls through to carve_panel_against on any failure.
            if (!diagonal_page && !polygon_has_diagonal_edge(raw_polys[who], width, height) &&
                !polygon_has_diagonal_edge(backup, width, height)) {
                const cv::Rect page_rect(0, 0, width, height);
                const cv::Rect bbox = cv::boundingRect(backup) & page_rect;
                const int pad = gap_pad + 1;
                const cv::Rect roi = cv::Rect(bbox.x - pad, bbox.y - pad, bbox.width + 2 * pad,
                                              bbox.height + 2 * pad) &
                                     page_rect;
                if (!bbox.empty() && !roi.empty()) {
                    cv::Mat region(roi.size(), CV_8U, cv::Scalar(0));
                    cv::Mat cut_mask(roi.size(), CV_8U, cv::Scalar(0));
                    raster_polygon(region, backup, roi.tl());
                    raster_polygon(cut_mask, base_polys[other], roi.tl());
                    if (gap_pad > 0) cv::dilate(cut_mask, cut_mask, gap_kernel);
                    cv::Mat carved;
                    cv::subtract(region, cut_mask, carved);

                    std::vector<std::vector<cv::Point>> ortho_contours;
                    cv::findContours(carved, ortho_contours, cv::RETR_EXTERNAL,
                                     cv::CHAIN_APPROX_SIMPLE, roi.tl());
                    const std::vector<cv::Point>* largest = largest_contour(ortho_contours);
                    if (largest != nullptr && largest->size() >= 3) {
                        std::vector<cv::Point> ortho_poly;
                        cv::approxPolyDP(*largest, ortho_poly, kExtensionSimplifyEpsilonPx, true);
                        if (ortho_poly.size() >= 3) {
                            orthogonalize_regular_cut(ortho_poly, width, height);
                            merge_collinear_vertices(ortho_poly, 2.0);
                        }

                        bool ortho_ok = ortho_poly.size() >= 4 &&
                                        !polygon_has_diagonal_edge(ortho_poly, width, height) &&
                                        std::fabs(cv::contourArea(ortho_poly)) >=
                                        kCarveMinKeepRatio * orig_area;
                        if (ortho_ok) {
                            const cv::Rect ob = cv::boundingRect(ortho_poly) & page_rect;
                            ortho_ok = !ob.empty() &&
                                       is_valid_panel_bounds(
                                               static_cast<float>(ob.x) / static_cast<float>(width),
                                               static_cast<float>(ob.y) / static_cast<float>(height),
                                               static_cast<float>(ob.width) / static_cast<float>(width),
                                               static_cast<float>(ob.height) /
                                               static_cast<float>(height));
                        }
                        if (ortho_ok) {
                            std::vector<char> only_other(base_polys.size(), 1);
                            only_other[other] = 0;
                            ortho_ok = neighbor_contact_px(base_polys, only_other, who, ortho_poly, 0,
                                                           width, height) == 0;
                        }
                        if (ortho_ok) {
                            base_polys[who] = std::move(ortho_poly);
                            erase_logged(rect_log.replaced, who);
                            erase_logged(rect_log.ngon_fallback, who);
                            erase_logged(rect_log.cut_panels, who);
                            rect_log.cut_panels.push_back(who);
                            rect_log.ngon_fallback.push_back(who);
                            grid.set(who, base_polys[who]);
                            return true;
                        }
                    }
                }
            }

            if (!carve_panel_against(base_polys, who, dominant, gap_pad, gap_kernel, width, height,
                                     kCarveMinKeepRatio)) {
                return false;
            }

            // Step-cut guard: carving against ONE neighbor (dominant[0] = other) can leave a 90 degree
            // step that clean_cut_polygon's smoothing turns into a diagonal bevel which is NOT in
            // raw_polys[who] and which then slips through is_regular_cut_polygon. When the panel's raw
            // outline has no diagonal edge, keep the crisp orthogonal L / step cutout instead (one
            // gap_pad away from the neighbor) and re-verify it does not intrude into `other`.
            // If no clean orthogonal cutout can be built, the existing flow below runs unchanged.
            if (!polygon_has_diagonal_edge(raw_polys[who], width, height)) {
                std::vector<cv::Point> smoothed;
                if (!clean_cut_polygon(base_polys[who], kCarveMinKeepRatio * orig_area, width, height,
                                       smoothed, /*allow_orthogonalize=*/!diagonal_page)) {
                    smoothed = base_polys[who];
                }
                if (smoothed.size() >= 3 && polygon_has_diagonal_edge(smoothed, width, height) &&
                    is_regular_cut_polygon(smoothed)) {
                    std::vector<cv::Point> step_poly;
                    std::vector<char> only_other(base_polys.size(), 1);
                    only_other[other] = 0;
                    if (carve_neighbors_without_encapsulation(
                            base_polys, raw_polys, who, orig_area, kCarveMinKeepRatio, exempt,
                            gap_pad, width, height, step_poly, /*skip_page_snap=*/false,
                            /*apply_regular_gate=*/false) &&
                        !polygon_has_diagonal_edge(step_poly, width, height) &&
                        neighbor_contact_px(base_polys, only_other, who, step_poly, 0, width,
                                            height) == 0) {
                        base_polys[who] = step_poly;
                        erase_logged(rect_log.replaced, who);
                        erase_logged(rect_log.ngon_fallback, who);
                        erase_logged(rect_log.cut_panels, who);
                        rect_log.cut_panels.push_back(who);
                        rect_log.ngon_fallback.push_back(who);
                        grid.set(who, base_polys[who]);
                        return true;
                    }
                }
            }

            bool carved_is_bogus = false;
            if (!diagonal_page && !p1_cut_panel) {
                const bool allow_ortho = !polygon_has_diagonal_edge(raw_polys[who], width, height);
                std::vector<cv::Point> fragment;
                if (!clean_cut_polygon(base_polys[who], 0.0, width, height, fragment, allow_ortho)) {
                    fragment = base_polys[who];
                }
                carved_is_bogus = is_bogus_cut_fragment(fragment);
            }
            if (refine_cut(who, orig_area, kCarveMinKeepRatio, rect_log.had_priority1_cut,
                    /*allow_ngon_fallback=*/true, /*preserve_diagonal_edges=*/true,
                    /*clear_on_fail=*/false, /*apply_bogus_guards=*/!p1_cut_panel)) {
                return true;
            }
            if (carved_is_bogus && is_regular_cut_polygon(base_polys[other])) {
                base_polys[who].clear();
                grid.set(who, base_polys[who]);
                erase_logged(rect_log.replaced, who);
                erase_logged(rect_log.ngon_fallback, who);
                erase_logged(rect_log.cut_panels, who);
                return true;
            }
            base_polys[who] = backup;
            return false;
        };

        struct PairCand {
            size_t p;
            size_t q;
            double share;
        };
        std::vector<PairCand> pairs;
        for (size_t p = 0; p < base_polys.size(); ++p) {
            for (size_t q = p + 1; q < base_polys.size(); ++q) {
                if (base_polys[p].size() < 3 || base_polys[q].size() < 3) continue;
                const double area_p = grid.areas[p];
                const double area_q = grid.areas[q];
                if (!(area_p > 0.0) || !(area_q > 0.0)) continue;

                const double area_min = std::min(area_p, area_q);
                const double overlap = grid.overlap(p, q);
                if (!(overlap > kPanelOverlapCutThreshold * area_min)) continue;
                if (is_completely_inside(area_p, area_q, overlap)) continue;
                pairs.push_back(PairCand{p, q, overlap / area_min});
            }
        }
        std::sort(pairs.begin(), pairs.end(), [](const PairCand& a, const PairCand& b) {
            if (a.share != b.share) return a.share > b.share;
            if (a.p != b.p) return a.p < b.p;
            return a.q < b.q;
        });

        for (const PairCand& pc : pairs) {
            const size_t p = pc.p;
            const size_t q = pc.q;
            if (base_polys[p].size() < 3 || base_polys[q].size() < 3) continue;
            const double area_p = grid.areas[p];
            const double area_q = grid.areas[q];
            if (!(area_p > 0.0) || !(area_q > 0.0)) continue;

            const double overlap = grid.overlap(p, q);
            if (!(overlap > kPanelOverlapCutThreshold * std::min(area_p, area_q))) continue;
            if (is_completely_inside(area_p, area_q, overlap)) continue;

            const size_t yield = pick_yield(p, q, overlap);
            const size_t other = (yield == p) ? q : p;
            if (!try_carve_p2(yield, other)) {
                try_carve_p2(other, yield);
            }
        }
    }

// ---- 3-side-flush duplicate sub-panel merge ------------------------------------------
    // A detection that is (almost) entirely inside a larger one and shares >= 3 bounding-box sides
    // with it is a duplicate fragment of that panel: its speech bubbles move to the larger panel and
    // its polygon is cleared. Pairs with <= 2 flush sides (true nested / inset / corner panels) are
    // never touched.
    void merge_three_sided_duplicate_panels(std::vector<std::vector<cv::Point>>& polys,
                                            std::vector<int>* owner_panel, int width, int height) {
        const size_t n = polys.size();
        if (n < 2 || width <= 0 || height <= 0) return;

        struct Extent {
            int min_x, max_x, min_y, max_y;
        };
        OverlapGrid grid;
        grid.init(n, width, height);
        std::vector<Extent> ext(n, Extent{0, 0, 0, 0});
        const auto refresh = [&](size_t i) {
            grid.set(i, polys[i]);
            if (polys[i].size() < 3) return;
            Extent e{std::numeric_limits<int>::max(), std::numeric_limits<int>::min(),
                     std::numeric_limits<int>::max(), std::numeric_limits<int>::min()};
            for (const cv::Point& v : polys[i]) {
                e.min_x = std::min(e.min_x, v.x);
                e.max_x = std::max(e.max_x, v.x);
                e.min_y = std::min(e.min_y, v.y);
                e.max_y = std::max(e.max_y, v.y);
            }
            ext[i] = e;
        };
        for (size_t i = 0; i < n; ++i) refresh(i);

        const double tol_px = kDupSideTolNorm * static_cast<double>(std::min(width, height));
        const double sc = grid.scale;
        const int tol_g = std::max(1, static_cast<int>(std::lround(tol_px * sc)));
        const cv::Rect grid_rect(0, 0, grid.size.width, grid.size.height);
        const auto to_g = [&](int v) { return static_cast<int>(std::lround(static_cast<double>(v) * sc)); };

        // Side ids: 0 = left, 1 = right, 2 = top, 3 = bottom.
        // True when `small`'s mask fills the band along that side across >= kDupSideSpanMin of the
        // extent it shares with `big` (so a lone vertex touching the line never counts as flush).
        cv::Mat line;
        const auto side_spans = [&](size_t s, size_t b, int side) -> bool {
            const Extent& es = ext[s];
            const Extent& eb = ext[b];
            cv::Rect strip;
            if (side < 2) {
                const int lo = to_g(std::max(es.min_y, eb.min_y));
                const int hi = to_g(std::min(es.max_y, eb.max_y));
                if (hi <= lo) return false;
                const int x0 = (side == 0) ? to_g(es.min_x) : to_g(es.max_x) - tol_g;
                strip = cv::Rect(x0, lo, tol_g + 1, hi - lo + 1);
            } else {
                const int lo = to_g(std::max(es.min_x, eb.min_x));
                const int hi = to_g(std::min(es.max_x, eb.max_x));
                if (hi <= lo) return false;
                const int y0 = (side == 2) ? to_g(es.min_y) : to_g(es.max_y) - tol_g;
                strip = cv::Rect(lo, y0, hi - lo + 1, tol_g + 1);
            }
            const int full_len = (side < 2) ? strip.height : strip.width;
            strip &= grid_rect;
            if (strip.empty() || full_len <= 0) return false;
            cv::reduce(grid.masks[s](strip), line, side < 2 ? 1 : 0, cv::REDUCE_MAX, CV_8U);
            const double filled = static_cast<double>(cv::countNonZero(line));
            return filled >= kDupSideSpanMin * static_cast<double>(full_len);
        };

        std::vector<size_t> order(n);
        for (size_t i = 0; i < n; ++i) order[i] = i;
        std::stable_sort(order.begin(), order.end(), [&](size_t a, size_t b) {
            return grid.areas[a] < grid.areas[b];
        });

        bool changed = true;
        while (changed) {
            changed = false;
            for (const size_t s : order) {
                if (polys[s].size() < 3 || !(grid.areas[s] > 0.0)) continue;

                size_t best = n;
                int best_flush = 0;
                double best_area = 0.0;
                for (size_t b = 0; b < n; ++b) {
                    if (b == s || polys[b].size() < 3 || !(grid.areas[b] > 0.0)) continue;
                    if (!(grid.areas[b] > kDupMinAreaRatio * grid.areas[s])) continue;
                    if (grid.overlap(s, b) < kDupMinContainment * grid.areas[s]) continue;

                    const Extent& es = ext[s];
                    const Extent& eb = ext[b];
                    const bool near_side[4] = {
                            std::fabs(static_cast<double>(es.min_x - eb.min_x)) <= tol_px,
                            std::fabs(static_cast<double>(es.max_x - eb.max_x)) <= tol_px,
                            std::fabs(static_cast<double>(es.min_y - eb.min_y)) <= tol_px,
                            std::fabs(static_cast<double>(es.max_y - eb.max_y)) <= tol_px};
                    int flush = 0;
                    for (int side = 0; side < 4; ++side) {
                        if (near_side[side] && side_spans(s, b, side)) ++flush;
                    }
                    if (flush < kDupMinFlushSides) continue;

                    if (best == n || flush > best_flush ||
                        (flush == best_flush && grid.areas[b] < best_area)) {
                        best = b;
                        best_flush = flush;
                        best_area = grid.areas[b];
                    }
                }
                if (best == n) continue;

                if (owner_panel != nullptr) {
                    for (int& o : *owner_panel) {
                        if (o == static_cast<int>(s)) o = static_cast<int>(best);
                    }
                }
                polys[s].clear();
                refresh(s);
                changed = true;
            }
        }
    }

// ---- Per-panel polygon -------------------------------------------------------------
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
            cv::threshold(s.full, s.bin, 127.0, 255.0, cv::THRESH_BINARY);
            contours.clear();
            cv::findContours(s.bin, contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE);
            base = largest_contour(contours);
        }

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
                    int xs[4], ys[4];
                    for (int i = 0; i < 4; ++i) { xs[i] = quad[i].x; ys[i] = quad[i].y; }
                    const auto mean_side = [&](bool by_x, bool low) {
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
                    clamp_to_page(quad);
                    base_poly = quad;
                }
            }
            if (base_poly.size() < 3 || cv::contourArea(base_poly) < 1.0) base_poly.clear();
        }

        if (base_poly.size() < 3) {
            const cv::Rect r = scaled_box_rect(box640, width, height, 0, 0);
            if (!r.empty()) base_poly = rect_corners(r);
        }
    }

    void fuse_panel_polygon(const std::vector<cv::Point>& base_poly,
                            const std::vector<const BubbleMask*>& owned_bubbles,
                            const cv::Rect2d& box640, int width, int height,
                            const std::vector<NeighborPanel>& neighbors, FusionScratch& s,
                            Polygon& out, std::vector<cv::Point>* out_page_poly = nullptr) {
        out.clear();
        if (out_page_poly != nullptr) out_page_poly->clear();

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

        s.base_canvas.create(height, width, CV_8U);
        s.base_canvas.setTo(cv::Scalar(0));
        const cv::Rect page_rect(0, 0, width, height);
        cv::Rect base_box;
        if (base_poly.size() >= 3) {
            const std::vector<std::vector<cv::Point>> fill{base_poly};
            cv::fillPoly(s.base_canvas, fill, cv::Scalar(255));
            base_box = cv::boundingRect(base_poly) & page_rect;
        } else {
            const cv::Rect r = scaled_box_rect(box640, width, height, 0, 0);
            if (!r.empty()) cv::rectangle(s.base_canvas, r, cv::Scalar(255), cv::FILLED);
            base_box = r;
        }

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

        std::vector<std::vector<cv::Point>> contours;
        cv::findContours(s.base_canvas, contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE);
        const std::vector<cv::Point>* largest = largest_contour(contours);

        std::vector<cv::Point> shape;
        if (largest != nullptr) {
            cv::approxPolyDP(*largest, shape, kExtensionSimplifyEpsilonPx, true);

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

        bool fallback = shape.size() < 3;
        if (!fallback) {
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

// ---- Post-refinement helpers ----------------------------------------------------------
    inline int gutter_clear_px(int width, int height) {
        const double dim = static_cast<double>(std::min(width, height));
        return std::max(1, static_cast<int>(std::lround(static_cast<double>(kPanelSpacingNorm) * dim)) - 1);
    }

    long long neighbor_contact_px(const std::vector<std::vector<cv::Point>>& polys,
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

    bool outward_snap_is_valid(const std::vector<std::vector<cv::Point>>& polys,
                               const std::vector<char>& dropped, size_t p,
                               const std::vector<cv::Point>& old_poly,
                               const std::vector<cv::Point>& cand, int width, int height) {
        if (cand.size() < 3) return false;
        for (const cv::Point& v : cand) {
            if (v.x < 0 || v.y < 0 || v.x > width || v.y > height) return false;
        }
        const double old_area = std::fabs(cv::contourArea(old_poly));
        const double new_area = std::fabs(cv::contourArea(cand));
        if (!(new_area >= 1.0) || new_area < old_area - 1.0) return false;
        if (new_area > kCornerSnapMaxGrowth * old_area + 1.0) return false;

        Polygon norm;
        normalize_polygon(cand, width, height, norm);
        float bx = 0.0f, by = 0.0f, bw = 0.0f, bh = 0.0f;
        if (norm.size() < 3 || !polygon_bounds(norm, bx, by, bw, bh) ||
            !is_valid_panel_bounds(bx, by, bw, bh)) {
            return false;
        }
        if (neighbor_contact_px(polys, dropped, p, cand, 0, width, height) >
            neighbor_contact_px(polys, dropped, p, old_poly, 0, width, height)) {
            return false;
        }
        const int clear_px = gutter_clear_px(width, height);
        return neighbor_contact_px(polys, dropped, p, cand, clear_px, width, height) <=
               neighbor_contact_px(polys, dropped, p, old_poly, clear_px, width, height);
    }

    bool straighten_cut_residual_edges(const std::vector<std::vector<cv::Point>>& polys,
                                       const std::vector<char>& dropped, size_t p, int width,
                                       int height, double snap_deg, std::vector<cv::Point>& out) {
        out.clear();
        if (p >= polys.size() || width <= 0 || height <= 0) return false;
        const std::vector<cv::Point>& poly = polys[p];
        const size_t n = poly.size();
        if (n < 3) return false;

        constexpr double kRadToDeg = 180.0 / 3.14159265358979323846;
        const double scale = static_cast<double>(std::min(width, height));
        const double orig_area = std::fabs(cv::contourArea(poly));
        if (!(orig_area >= 1.0)) return false;

        struct Line { cv::Point2d p, d; };
        std::vector<Line> lines(n);
        bool any_tilted = false;
        for (size_t i = 0; i < n; ++i) {
            const cv::Point2d a(poly[i].x, poly[i].y);
            const cv::Point2d b(poly[(i + 1) % n].x, poly[(i + 1) % n].y);
            const cv::Point2d d = b - a;
            lines[i] = Line{a, d};
            const double dx = std::fabs(d.x), dy = std::fabs(d.y);
            if (dx == 0.0 && dy == 0.0) continue;
            const double ang = std::atan2(dy, dx) * kRadToDeg;
            const cv::Point2d mid(0.5 * (a.x + b.x), 0.5 * (a.y + b.y));
            if (ang <= snap_deg) {
                if (dy != 0.0) any_tilted = true;
                lines[i] = Line{mid, cv::Point2d(1.0, 0.0)};
            } else if (90.0 - ang <= snap_deg) {
                if (dx != 0.0) any_tilted = true;
                lines[i] = Line{mid, cv::Point2d(0.0, 1.0)};
            }
        }
        if (!any_tilted) return false;

        const double max_shift = kCutOrthoMaxShiftNorm * scale;
        std::vector<cv::Point> snapped;
        snapped.reserve(n);
        for (size_t i = 0; i < n; ++i) {
            const Line& l0 = lines[(i + n - 1) % n];
            const Line& l1 = lines[i];
            const cv::Point2d v(poly[i].x, poly[i].y);
            cv::Point2d q = v, t0, t1, x;
            if (unit_vector(l0.d, t0) && unit_vector(l1.d, t1)) {
                if (line_intersection(l0.p, t0, l1.p, t1, x)) {
                    q = x;
                } else {
                    const cv::Point2d w = v - l0.p;
                    q = l0.p + t0 * (w.x * t0.x + w.y * t0.y);
                }
            }
            if (!std::isfinite(q.x) || !std::isfinite(q.y) ||
                std::hypot(q.x - v.x, q.y - v.y) > max_shift) {
                return false;
            }
            const cv::Point vi(clampi(cvRound(q.x), 0, width), clampi(cvRound(q.y), 0, height));
            if (snapped.empty() || snapped.back() != vi) snapped.push_back(vi);
        }
        while (snapped.size() > 1 && snapped.front() == snapped.back()) snapped.pop_back();
        merge_collinear_vertices(snapped, kFirstCutMinEdgeNorm * scale);
        if (snapped.size() < 3 || snapped == poly) return false;

        const double new_area = std::fabs(cv::contourArea(snapped));
        if (!(new_area >= 1.0) || std::fabs(new_area - orig_area) > kCutOrthoMaxAreaChange * orig_area) {
            return false;
        }
        const cv::Rect b = cv::boundingRect(snapped);
        if (!is_valid_panel_bounds(static_cast<float>(b.x) / static_cast<float>(width),
                                   static_cast<float>(b.y) / static_cast<float>(height),
                                   static_cast<float>(b.width) / static_cast<float>(width),
                                   static_cast<float>(b.height) / static_cast<float>(height))) {
            return false;
        }
        if (neighbor_contact_px(polys, dropped, p, snapped, 0, width, height) >
            neighbor_contact_px(polys, dropped, p, poly, 0, width, height)) {
            return false;
        }
        out = std::move(snapped);
        return true;
    }

    bool snap_corner_two_sided(std::vector<std::vector<cv::Point>>& polys,
                               const std::vector<char>& dropped, size_t p, int width, int height) {
        if (p >= polys.size() || polys[p].size() < 4) return false;
        const double dim = static_cast<double>(std::min(width, height));
        const double max_leg = kCornerSnapMaxLegNorm * dim;
        bool changed = false;

        for (size_t guard = 0; guard < 8; ++guard) {
            const std::vector<cv::Point> cur = polys[p];

            std::vector<cv::Point2d> V;
            V.reserve(cur.size());
            for (const cv::Point& pt : cur) {
                const cv::Point2d v(static_cast<double>(pt.x), static_cast<double>(pt.y));
                if (!V.empty()) {
                    const cv::Point2d d = v - V.back();
                    if (std::sqrt(d.dot(d)) <= 1.0) continue;
                }
                V.push_back(v);
            }
            while (V.size() > 1) {
                const cv::Point2d d = V.front() - V.back();
                if (std::sqrt(d.dot(d)) > 1.0) break;
                V.pop_back();
            }
            if (V.size() < 4) break;
            const double area2 = polygon_area2(V);
            if (std::fabs(area2) < 2.0) break;
            const bool reversed = area2 < 0.0;
            if (reversed) std::reverse(V.begin(), V.end());
            const size_t n = V.size();

            double min_x = V[0].x, max_x = V[0].x, min_y = V[0].y, max_y = V[0].y;
            for (const cv::Point2d& v : V) {
                min_x = std::min(min_x, v.x); max_x = std::max(max_x, v.x);
                min_y = std::min(min_y, v.y); max_y = std::max(max_y, v.y);
            }

            bool applied = false;
            for (size_t e = 0; e < n && !applied; ++e) {
                const size_t ia = e, ib = (e + 1) % n, ip = (e + n - 1) % n, in_ = (e + 2) % n;
                const cv::Point2d& P0 = V[ip];
                const cv::Point2d& A = V[ia];
                const cv::Point2d& B = V[ib];
                const cv::Point2d& N1 = V[in_];

                const cv::Point2d ab = B - A;
                const double ab_len = std::sqrt(ab.dot(ab));
                if (ab_len <= 1.0 || is_axis_aligned_edge(A, B, width, height)) continue;
                if (!is_axis_aligned_edge(P0, A, width, height) ||
                    !is_axis_aligned_edge(B, N1, width, height)) {
                    continue;
                }
                const bool prev_h = std::fabs(A.x - P0.x) >= std::fabs(A.y - P0.y);
                const bool next_h = std::fabs(N1.x - B.x) >= std::fabs(N1.y - B.y);
                if (prev_h == next_h) continue;

                const cv::Point2d tp = prev_h ? cv::Point2d(A.x >= P0.x ? 1.0 : -1.0, 0.0)
                                              : cv::Point2d(0.0, A.y >= P0.y ? 1.0 : -1.0);
                const cv::Point2d tn = next_h ? cv::Point2d(N1.x >= B.x ? 1.0 : -1.0, 0.0)
                                              : cv::Point2d(0.0, N1.y >= B.y ? 1.0 : -1.0);
                if (tp.x * tn.y - tp.y * tn.x <= 0.5) continue;

                const cv::Point2d X = prev_h ? cv::Point2d(0.5 * (B.x + N1.x), 0.5 * (P0.y + A.y))
                                             : cv::Point2d(0.5 * (P0.x + A.x), 0.5 * (B.y + N1.y));
                if ((X - A).dot(tp) <= 0.5 || (B - X).dot(tn) <= 0.5) continue;
                const cv::Point2d nrm(ab.y / ab_len, -ab.x / ab_len);
                if ((X - A).dot(nrm) <= 1.0) continue;
                const cv::Point2d xa = X - A, xb = X - B;
                if (std::sqrt(xa.dot(xa)) > max_leg || std::sqrt(xb.dot(xb)) > max_leg) continue;

                const double tol = kCornerSnapBBoxTolPx;
                const bool on_x = std::fabs(X.x - min_x) <= tol || std::fabs(X.x - max_x) <= tol;
                const bool on_y = std::fabs(X.y - min_y) <= tol || std::fabs(X.y - max_y) <= tol;
                if (!on_x || !on_y) continue;

                std::vector<cv::Point> cand;
                cand.reserve(n);
                for (size_t i = 0; i < n; ++i) {
                    if (i == ib) continue;
                    cv::Point2d v = (i == ia) ? X : V[i];
                    v.x = std::max(0.0, std::min(static_cast<double>(width), v.x));
                    v.y = std::max(0.0, std::min(static_cast<double>(height), v.y));
                    const cv::Point vi(cvRound(v.x), cvRound(v.y));
                    if (cand.empty() || cand.back() != vi) cand.push_back(vi);
                }
                while (cand.size() > 1 && cand.front() == cand.back()) cand.pop_back();
                if (cand.size() < 3) continue;
                if (reversed) std::reverse(cand.begin(), cand.end());

                if (!outward_snap_is_valid(polys, dropped, p, cur, cand, width, height)) continue;

                LOGI("snap_corner_two_sided: panel %d, %d -> %d vertices, corner (%.0f, %.0f)",
                     static_cast<int>(p), static_cast<int>(cur.size()), static_cast<int>(cand.size()),
                     X.x, X.y);
                polys[p] = std::move(cand);
                changed = true;
                applied = true;
            }
            if (!applied) break;
        }
        return changed;
    }

// ---- Post-extrusion outward snap of an isolated single diagonal edge ----------------
    void snap_single_diagonal_single_side(std::vector<std::vector<cv::Point>>& final_polys,
                                          const std::vector<char>& dropped,
                                          const std::vector<char>& has_extrusion,
                                          int width, int height, bool skip_page_snap) {
        if (skip_page_snap || final_polys.empty() || width <= 0 || height <= 0) return;

        constexpr double kRadToDeg = 180.0 / 3.14159265358979323846;
        constexpr double kMaxNormalDeviationDeg = 35.0;
        constexpr double kParallelTolPx = 1.0;
        constexpr double kCollinearTolPx = 1.0;
        constexpr double kAreaSlackPx = 1.0;

        const auto is_active = [&](size_t q) {
            return q < dropped.size() && !dropped[q] && final_polys[q].size() >= 3;
        };
        const auto int_area2 = [](const std::vector<cv::Point>& v) {
            double area2 = 0.0;
            for (size_t i = 0; i < v.size(); ++i) {
                const cv::Point& a = v[i];
                const cv::Point& b = v[(i + 1) % v.size()];
                area2 += static_cast<double>(a.x) * static_cast<double>(b.y) -
                         static_cast<double>(b.x) * static_cast<double>(a.y);
            }
            return area2;
        };

        int panels_with_diag = 0;
        int diag_count = 0;
        size_t p = 0;
        for (size_t q = 0; q < final_polys.size(); ++q) {
            if (!is_active(q)) continue;
            const std::vector<cv::Point>& poly = final_polys[q];
            const size_t n = poly.size();
            int diag = 0;
            for (size_t i = 0; i < n; ++i) {
                const cv::Point2d a(static_cast<double>(poly[i].x), static_cast<double>(poly[i].y));
                const cv::Point2d b(static_cast<double>(poly[(i + 1) % n].x),
                                    static_cast<double>(poly[(i + 1) % n].y));
                const cv::Point2d d = b - a;
                if (std::sqrt(d.dot(d)) <= 1.0) continue;
                if (!is_axis_aligned_edge(a, b, width, height)) ++diag;
            }
            if (diag == 0) continue;
            if (++panels_with_diag > 1) return;
            p = q;
            diag_count = diag;
        }
        if (panels_with_diag != 1 || diag_count != 1) return;
        if (p >= has_extrusion.size() || has_extrusion[p] == 0) return;

        const std::vector<cv::Point> old_poly = final_polys[p];
        std::vector<cv::Point2d> V;
        V.reserve(old_poly.size());
        for (const cv::Point& pt : old_poly) {
            const cv::Point2d v(static_cast<double>(pt.x), static_cast<double>(pt.y));
            if (!V.empty()) {
                const cv::Point2d d = v - V.back();
                if (std::sqrt(d.dot(d)) <= 1.0) continue;
            }
            V.push_back(v);
        }
        while (V.size() > 1) {
            const cv::Point2d d = V.front() - V.back();
            if (std::sqrt(d.dot(d)) > 1.0) break;
            V.pop_back();
        }
        if (V.size() < 3) return;

        const double base_area2 = polygon_area2(V);
        if (std::fabs(base_area2) < 2.0) return;
        const bool reversed = base_area2 < 0.0;
        if (reversed) std::reverse(V.begin(), V.end());

        const size_t n = V.size();
        size_t e = n;
        int diag_after_clean = 0;
        for (size_t i = 0; i < n; ++i) {
            if (!is_axis_aligned_edge(V[i], V[(i + 1) % n], width, height)) {
                e = i;
                ++diag_after_clean;
            }
        }
        if (diag_after_clean != 1) return;

        const size_t ia = e, ib = (e + 1) % n;
        const size_t ip = (e + n - 1) % n, in_ = (e + 2) % n;
        const cv::Point2d A = V[ia];
        const cv::Point2d B = V[ib];
        const cv::Point2d ab = B - A;
        const double ab_len = std::sqrt(ab.dot(ab));
        if (ab_len <= 1.0) return;
        const cv::Point2d t(ab.x / ab_len, ab.y / ab_len);
        const cv::Point2d nrm(t.y, -t.x);

        const double dots[4] = {-nrm.x, nrm.x, -nrm.y, nrm.y};
        int best = 0;
        for (int k = 1; k < 4; ++k) {
            if (dots[k] > dots[best]) best = k;
        }
        const double deviation_deg =
                std::acos(std::max(-1.0, std::min(1.0, dots[best]))) * kRadToDeg;
        if (deviation_deg > kMaxNormalDeviationDeg) return;

        const bool vertical_target = best < 2;
        double target = 0.0;
        switch (best) {
            case 0: target = std::min(A.x, B.x); break;
            case 1: target = std::max(A.x, B.x); break;
            case 2: target = std::min(A.y, B.y); break;
            default: target = std::max(A.y, B.y); break;
        }
        const cv::Point2d target_p = vertical_target ? cv::Point2d(target, 0.0) : cv::Point2d(0.0, target);
        const cv::Point2d target_t = vertical_target ? cv::Point2d(0.0, 1.0) : cv::Point2d(1.0, 0.0);

        const auto snap_vertex = [&](const cv::Point2d& v, const cv::Point2d& neighbour,
                                     cv::Point2d& out) {
            cv::Point2d d = v - neighbour;
            const double len = std::sqrt(d.dot(d));
            if (len <= 1e-9) return false;
            d = cv::Point2d(d.x / len, d.y / len);
            const bool neighbour_vertical = std::fabs(d.x) < std::fabs(d.y);
            if (neighbour_vertical == vertical_target) {
                const double offset = vertical_target ? v.x - target : v.y - target;
                if (std::fabs(offset) > kParallelTolPx) return false;
                out = v;
                if (vertical_target) out.x = target; else out.y = target;
                return true;
            }
            return line_intersection(v, d, target_p, target_t, out);
        };
        cv::Point2d new_a, new_b;
        if (!snap_vertex(A, V[ip], new_a)) return;
        if (!snap_vertex(B, V[in_], new_b)) return;

        std::vector<cv::Point> C;
        std::vector<char> touched(n, 0);
        C.reserve(n);
        for (size_t i = 0; i < n; ++i) {
            cv::Point2d v = V[i];
            if (i == ia) v = new_a;
            if (i == ib) v = new_b;
            v.x = std::max(0.0, std::min(static_cast<double>(width), v.x));
            v.y = std::max(0.0, std::min(static_cast<double>(height), v.y));
            C.push_back(cv::Point(cvRound(v.x), cvRound(v.y)));
        }
        touched[ip] = touched[ia] = touched[ib] = touched[in_] = 1;

        for (bool changed = true; changed && C.size() >= 3;) {
            changed = false;
            for (size_t i = 0; i < C.size() && C.size() >= 3;) {
                const size_t m = C.size();
                const cv::Point prv = C[(i + m - 1) % m];
                const cv::Point cur = C[i];
                const cv::Point nxt = C[(i + 1) % m];
                bool drop = (cur == prv);
                if (!drop && touched[i]) {
                    const double dpx = static_cast<double>(cur.x - prv.x);
                    const double dpy = static_cast<double>(cur.y - prv.y);
                    if (std::sqrt(dpx * dpx + dpy * dpy) <= 1.0) {
                        drop = true;
                    } else {
                        const double cx = static_cast<double>(nxt.x - prv.x);
                        const double cy = static_cast<double>(nxt.y - prv.y);
                        const double chord = std::sqrt(cx * cx + cy * cy);
                        const double dist = chord <= 1e-9 ? 0.0 : std::fabs(dpx * cy - dpy * cx) / chord;
                        drop = dist <= kCollinearTolPx;
                    }
                }
                if (drop) {
                    C.erase(C.begin() + static_cast<std::ptrdiff_t>(i));
                    touched.erase(touched.begin() + static_cast<std::ptrdiff_t>(i));
                    changed = true;
                } else {
                    ++i;
                }
            }
        }

        if (C.size() < 3) return;
        const double new_area2 = int_area2(C);
        if (new_area2 <= 2.0) return;
        const double new_area = 0.5 * new_area2;
        const double old_area = 0.5 * std::fabs(int_area2(old_poly));
        if (new_area < old_area - kAreaSlackPx) return;

        Polygon norm;
        normalize_polygon(C, width, height, norm);
        float bx = 0.0f, by = 0.0f, bw = 0.0f, bh = 0.0f;
        if (norm.size() < 3 || !polygon_bounds(norm, bx, by, bw, bh) ||
            !is_valid_panel_bounds(bx, by, bw, bh)) {
            return;
        }

        const cv::Rect page_rect(0, 0, width, height);
        const cv::Rect p_box = (cv::boundingRect(old_poly) | cv::boundingRect(C)) & page_rect;
        if (p_box.width <= 0 || p_box.height <= 0) return;
        for (size_t q = 0; q < final_polys.size(); ++q) {
            if (q == p || !is_active(q)) continue;
            const cv::Rect roi = p_box & cv::boundingRect(final_polys[q]) & page_rect;
            if (roi.width <= 0 || roi.height <= 0) continue;
            cv::Mat m_old(roi.size(), CV_8U, cv::Scalar(0));
            cv::Mat m_new(roi.size(), CV_8U, cv::Scalar(0));
            cv::Mat m_q(roi.size(), CV_8U, cv::Scalar(0));
            raster_polygon(m_old, old_poly, roi.tl());
            raster_polygon(m_new, C, roi.tl());
            raster_polygon(m_q, final_polys[q], roi.tl());
            cv::Mat ov_old, ov_new;
            cv::bitwise_and(m_old, m_q, ov_old);
            cv::bitwise_and(m_new, m_q, ov_new);
            if (cv::countNonZero(ov_new) > cv::countNonZero(ov_old)) return;
        }

        LOGI("snap_single_diagonal_outward: panel %d, %d -> %d vertices, outward %s at %.0f",
             static_cast<int>(p), static_cast<int>(old_poly.size()), static_cast<int>(C.size()),
             best == 0 ? "LEFT" : best == 1 ? "RIGHT" : best == 2 ? "TOP" : "BOTTOM", target);
        if (reversed) std::reverse(C.begin(), C.end());
        final_polys[p] = std::move(C);
    }

    void snap_single_diagonal_outward(std::vector<std::vector<cv::Point>>& final_polys,
                                      const std::vector<char>& dropped,
                                      const std::vector<char>& has_extrusion,
                                      int width, int height, bool skip_page_snap) {
        if (skip_page_snap || final_polys.empty() || width <= 0 || height <= 0) return;

        const auto is_active = [&](size_t q) {
            return q < dropped.size() && !dropped[q] && final_polys[q].size() >= 3;
        };

        size_t straight_panels = 0, diagonal_panels = 0;
        for (size_t q = 0; q < final_polys.size(); ++q) {
            if (!is_active(q)) continue;
            if (polygon_has_diagonal_edge(final_polys[q], width, height)) ++diagonal_panels;
            else ++straight_panels;
        }

        if (straight_panels > diagonal_panels) {
            for (size_t p = 0; p < final_polys.size(); ++p) {
                if (!is_active(p) || p >= has_extrusion.size() || has_extrusion[p] == 0) continue;
                if (!polygon_has_diagonal_edge(final_polys[p], width, height)) continue;
                snap_corner_two_sided(final_polys, dropped, p, width, height);
            }
        }

        snap_single_diagonal_single_side(final_polys, dropped, has_extrusion, width, height,
                                         skip_page_snap);
    }

// ---- Final orthogonal corner cleanup (regular pages, speech bubbles NOT excluded) ----
    // Number of pixels of `poly` that fall inside `rect` (page-clamped).
    long long polygon_rect_overlap_px(const std::vector<cv::Point>& poly, const cv::Rect& rect,
                                      int width, int height) {
        if (poly.size() < 3 || rect.empty()) return 0;
        const cv::Rect roi = rect & cv::boundingRect(poly) & cv::Rect(0, 0, width, height);
        if (roi.empty()) return 0;
        cv::Mat mask(roi.size(), CV_8U, cv::Scalar(0));
        raster_polygon(mask, poly, roi.tl());
        return static_cast<long long>(cv::countNonZero(mask));
    }

    // Squares every remaining diagonal edge on regular pages into 90-degree corners (speech-bubble
    // curves, rounded contours and protruding text boxes included; owned bubbles are NOT excluded,
    // they are protected by the overlap check in is_valid instead).
    // ANY diagonal edge (A, B) is handled; its neighbours (P0, A) and (B, N1) may have any direction.
    // Candidates are tried in priority order, the first one that passes is_valid is applied:
    //   1. X1    full outer wall intersection of the snapped lines of (P0, A) and (B, N1), replaces A
    //            and B. Only when (P0, A) and (B, N1) are axis-aligned AND perpendicular, X1 makes
    //            forward progress along both walls and lies on the outward side of A -> B.
    //   2. E_out outward right-angle elbow: the corner of the A-B bounding box on the outward side of
    //            A -> B, inserted between A and B (adds the triangle A, E, B).
    //   3. E_in  inward right-angle elbow: the opposite bounding-box corner, inserted between A and B
    //            (forms a 90-degree inner step).
    // build() removes duplicate / exactly collinear vertices, so an elbow inserted next to an already
    // straight side collapses into one clean corner. Several passes (kMaxEditsPerPanel) square multi-
    // segment curves one edge at a time.
    // Page-level gating:
    //   * exactly ONE diagonal edge on the whole page: the original single-diagonal logic runs
    //     unchanged (one edit, no endpoint filtering).
    //   * MORE than one diagonal edge on the page: only edges matching one of two artifact cases
    //     are squared (A: unblocked diagonal facing a screen edge / corner, B: two diagonals with
    //     opposite slopes and non-parallel normals that face each other or cross nearby).
    void square_diagonal_corners(std::vector<std::vector<cv::Point>>& final_polys,
                                 const std::vector<char>& dropped,
                                 const std::vector<BubbleMask>& bubbles,
                                 const std::vector<int>& owner_panel, int width, int height,
                                 bool skip_page_snap) {
        if (skip_page_snap || final_polys.empty() || width <= 0 || height <= 0) return;

        // Only run when the entire regular page has a single leftover diagonal edge.
        int total_page_diagonals = 0;
        for (size_t q = 0; q < final_polys.size(); ++q) {
            if (q >= dropped.size() || dropped[q] || final_polys[q].size() < 3) continue;

            std::vector<cv::Point2d> clean_v;
            clean_v.reserve(final_polys[q].size());
            for (const cv::Point& pt : final_polys[q]) {
                const cv::Point2d v(static_cast<double>(pt.x), static_cast<double>(pt.y));
                if (!clean_v.empty()) {
                    const cv::Point2d d = v - clean_v.back();
                    if (std::sqrt(d.dot(d)) <= 1.0) continue;
                }
                clean_v.push_back(v);
            }
            while (clean_v.size() > 1) {
                const cv::Point2d d = clean_v.front() - clean_v.back();
                if (std::sqrt(d.dot(d)) > 1.0) break;
                clean_v.pop_back();
            }
            if (clean_v.size() < 3) continue;

            const size_t m = clean_v.size();
            for (size_t i = 0; i < m; ++i) {
                const cv::Point2d& a = clean_v[i];
                const cv::Point2d& b = clean_v[(i + 1) % m];
                const cv::Point2d d = b - a;
                if (std::sqrt(d.dot(d)) <= 1.0) continue;
                if (!is_axis_aligned_edge(a, b, width, height)) {
                    ++total_page_diagonals;
                }
            }
        }
        if (total_page_diagonals == 0) return;

        // total_page_diagonals == 1: the exact original single-diagonal path (one edit per panel,
        // NO endpoint filtering). total_page_diagonals > 1: only artifact edges are squared.
        const bool single_diagonal_page = (total_page_diagonals == 1);
        constexpr size_t kMaxEditsPerPanel = 1;

        // Artifact edges (endpoint pairs) per panel; only filled when total_page_diagonals > 1.
        std::vector<std::vector<std::pair<cv::Point2d, cv::Point2d>>> artifact_edges(
                final_polys.size());

        if (!single_diagonal_page) {
            struct PageDiagEdge {
                size_t panel;
                cv::Point2d a, b, mid, dir, nrm;
                double len;
                bool is_artifact;
            };
            std::vector<PageDiagEdge> page_diags;

            // Axis-aligned bounding box of every active panel (for the Case A blocking test).
            struct PanelExtent {
                bool valid;
                double min_x, min_y, max_x, max_y;
            };
            std::vector<PanelExtent> ext(final_polys.size(), PanelExtent{false, 0.0, 0.0, 0.0, 0.0});

            // 1) Every diagonal edge of every active panel, on the de-duplicated CCW vertex list so
            //    that nrm = (dir.y, -dir.x) always points outward from the panel.
            for (size_t q = 0; q < final_polys.size(); ++q) {
                if (q >= dropped.size() || dropped[q] || final_polys[q].size() < 3) continue;

                std::vector<cv::Point2d> clean_v;
                clean_v.reserve(final_polys[q].size());
                for (const cv::Point& pt : final_polys[q]) {
                    const cv::Point2d v(static_cast<double>(pt.x), static_cast<double>(pt.y));
                    if (!clean_v.empty()) {
                        const cv::Point2d d = v - clean_v.back();
                        if (std::sqrt(d.dot(d)) <= 1.0) continue;
                    }
                    clean_v.push_back(v);
                }
                while (clean_v.size() > 1) {
                    const cv::Point2d d = clean_v.front() - clean_v.back();
                    if (std::sqrt(d.dot(d)) > 1.0) break;
                    clean_v.pop_back();
                }
                if (clean_v.size() < 3) continue;

                PanelExtent& pe = ext[q];
                pe.valid = true;
                pe.min_x = pe.min_y = std::numeric_limits<double>::infinity();
                pe.max_x = pe.max_y = -std::numeric_limits<double>::infinity();
                for (const cv::Point2d& v : clean_v) {
                    pe.min_x = std::min(pe.min_x, v.x);
                    pe.max_x = std::max(pe.max_x, v.x);
                    pe.min_y = std::min(pe.min_y, v.y);
                    pe.max_y = std::max(pe.max_y, v.y);
                }

                if (polygon_area2(clean_v) < 0.0) std::reverse(clean_v.begin(), clean_v.end());

                const size_t m = clean_v.size();
                for (size_t i = 0; i < m; ++i) {
                    const cv::Point2d& a = clean_v[i];
                    const cv::Point2d& b = clean_v[(i + 1) % m];
                    const cv::Point2d d = b - a;
                    const double len = std::sqrt(d.dot(d));
                    if (len <= 1.0 || is_axis_aligned_edge(a, b, width, height)) continue;
                    const cv::Point2d dir(d.x / len, d.y / len);
                    page_diags.push_back(PageDiagEdge{q, a, b, cv::Point2d(0.5 * (a.x + b.x), 0.5 * (a.y + b.y)),
                                                      dir, cv::Point2d(dir.y, -dir.x), len, false});
                }
            }

            const double dim = static_cast<double>(std::min(width, height));
            const double w = static_cast<double>(width);
            const double h = static_cast<double>(height);

            // 2) New Case A: unblocked diagonal facing a screen edge or corner.
            {
                const double cos_facing = std::cos(38.0 * 3.14159265358979323846 / 180.0);
                const double near_band = 0.08 * dim;
                const double far_band = 0.14 * dim;
                const double between_tol = 0.005 * dim;

                for (PageDiagEdge& d : page_diags) {
                    for (int side = 0; side < 4 && !d.is_artifact; ++side) {
                        // side: 0 = left, 1 = right, 2 = top, 3 = bottom
                        double toward = 0.0, da = 0.0, db = 0.0;
                        switch (side) {
                            case 0: toward = -d.nrm.x; da = d.a.x;     db = d.b.x;     break;
                            case 1: toward = d.nrm.x;  da = w - d.a.x; db = w - d.b.x; break;
                            case 2: toward = -d.nrm.y; da = d.a.y;     db = d.b.y;     break;
                            default: toward = d.nrm.y; da = h - d.a.y; db = h - d.b.y; break;
                        }
                        if (toward < cos_facing) continue;
                        if (!(std::min(da, db) <= near_band && std::max(da, db) <= far_band)) continue;

                        const bool vertical_side = side < 2;  // left / right border: span runs along y
                        const double lo = vertical_side ? std::min(d.a.y, d.b.y) : std::min(d.a.x, d.b.x);
                        const double hi = vertical_side ? std::max(d.a.y, d.b.y) : std::max(d.a.x, d.b.x);
                        const double span = std::max(hi - lo, 1.0);
                        const double coord = vertical_side ? d.mid.x : d.mid.y;

                        bool blocked = false;
                        for (size_t q = 0; q < ext.size() && !blocked; ++q) {
                            if (q == d.panel || !ext[q].valid) continue;
                            const double q_lo = vertical_side ? ext[q].min_y : ext[q].min_x;
                            const double q_hi = vertical_side ? ext[q].max_y : ext[q].max_x;
                            const double along = std::min(hi, q_hi) - std::max(lo, q_lo);
                            if (along < 0.30 * span) continue;
                            switch (side) {
                                case 0:  blocked = ext[q].max_x <= coord + between_tol; break;
                                case 1:  blocked = ext[q].min_x >= coord - between_tol; break;
                                case 2:  blocked = ext[q].max_y <= coord + between_tol; break;
                                default: blocked = ext[q].min_y >= coord - between_tol; break;
                            }
                        }
                        if (!blocked) d.is_artifact = true;
                    }
                }
            }

            // 3) New Case B: two diagonals facing each other at opposite / crossing angles.
            {
                for (size_t i = 0; i < page_diags.size(); ++i) {
                    for (size_t j = i + 1; j < page_diags.size(); ++j) {
                        PageDiagEdge& di = page_diags[i];
                        PageDiagEdge& dj = page_diags[j];

                        // Opposite slopes.
                        if (!((di.dir.x * dj.dir.x) * (di.dir.y * dj.dir.y) < 0.0)) continue;
                        // Non-parallel normals (parallel diagonal gutters, |n1 . n2| ~ 1, never match).
                        if (!(std::fabs(di.nrm.dot(dj.nrm)) < 0.85)) continue;

                        const cv::Point2d between = dj.mid - di.mid;
                        const bool facing_close =
                                std::hypot(dj.mid.x - di.mid.x, dj.mid.y - di.mid.y) <= 0.25 * dim &&
                                between.dot(di.nrm) > 0.0 && (di.mid - dj.mid).dot(dj.nrm) > 0.0;

                        bool crossing = false;
                        if (!facing_close) {
                            cv::Point2d X;
                            if (line_intersection(di.a, di.dir, dj.a, dj.dir, X)) {
                                const double reach = 1.5 * std::max(di.len, dj.len);
                                crossing = std::hypot(X.x - di.mid.x, X.y - di.mid.y) <= reach &&
                                           std::hypot(X.x - dj.mid.x, X.y - dj.mid.y) <= reach;
                            }
                        }

                        if (facing_close || crossing) {
                            di.is_artifact = true;
                            dj.is_artifact = true;
                        }
                    }
                }
            }

            bool any_artifact = false;
            for (const PageDiagEdge& d : page_diags) {
                if (!d.is_artifact) continue;
                any_artifact = true;
                artifact_edges[d.panel].emplace_back(d.a, d.b);
            }
            if (!any_artifact) return;
        }

        // Edge (A, B) matches one of the panel's artifact edges (endpoints within 2 px, either order).
        const auto is_artifact_edge = [&](size_t panel, const cv::Point2d& A, const cv::Point2d& B) {
            const auto near_pt = [](const cv::Point2d& u, const cv::Point2d& v) {
                return std::hypot(u.x - v.x, u.y - v.y) <= 2.0;
            };
            for (const auto& e : artifact_edges[panel]) {
                if ((near_pt(A, e.first) && near_pt(B, e.second)) ||
                    (near_pt(A, e.second) && near_pt(B, e.first))) {
                    return true;
                }
            }
            return false;
        };

        for (size_t p = 0; p < final_polys.size(); ++p) {
            if (p >= dropped.size() || dropped[p] || final_polys[p].size() < 3) continue;
            if (!single_diagonal_page && artifact_edges[p].empty()) continue;
            if (!polygon_has_diagonal_edge(final_polys[p], width, height)) continue;

            const double orig_area = std::fabs(cv::contourArea(final_polys[p]));
            if (!(orig_area >= 1.0)) continue;

            // Single-diagonal pages: one edit. Multi-diagonal pages: one edit per artifact edge.
            const size_t max_edits =
                    single_diagonal_page ? kMaxEditsPerPanel : artifact_edges[p].size();

            // Scaled rects of every speech bubble owned by this panel.
            std::vector<cv::Rect> owned_rects;
            for (size_t b = 0; b < bubbles.size() && b < owner_panel.size(); ++b) {
                if (owner_panel[b] != static_cast<int>(p)) continue;
                const cv::Rect r = scaled_box_rect(bubbles[b].box640, width, height, 0, 0);
                if (!r.empty()) owned_rects.push_back(r);
            }

            for (size_t guard = 0; guard < max_edits; ++guard) {
                const std::vector<cv::Point> cur = final_polys[p];

                // De-duplicated, counter-clockwise (area2 > 0) working copy.
                std::vector<cv::Point2d> V;
                V.reserve(cur.size());
                for (const cv::Point& pt : cur) {
                    const cv::Point2d v(static_cast<double>(pt.x), static_cast<double>(pt.y));
                    if (!V.empty()) {
                        const cv::Point2d d = v - V.back();
                        if (std::sqrt(d.dot(d)) <= 1.0) continue;
                    }
                    V.push_back(v);
                }
                while (V.size() > 1) {
                    const cv::Point2d d = V.front() - V.back();
                    if (std::sqrt(d.dot(d)) > 1.0) break;
                    V.pop_back();
                }
                if (V.size() < 4) break;
                const double area2 = polygon_area2(V);
                if (std::fabs(area2) < 2.0) break;
                const bool reversed = area2 < 0.0;
                if (reversed) std::reverse(V.begin(), V.end());
                const size_t n = V.size();

                const double cur_area = std::fabs(cv::contourArea(cur));
                const long long cur_contact =
                        neighbor_contact_px(final_polys, dropped, p, cur, 0, width, height);
                std::vector<long long> cur_overlaps;
                cur_overlaps.reserve(owned_rects.size());
                for (const cv::Rect& r : owned_rects) {
                    cur_overlaps.push_back(polygon_rect_overlap_px(cur, r, width, height));
                }

                // Builds the polygon where edge (A, B) is replaced by the corner vertex X
                // (replace_ab = true) or where X is inserted between A and B (replace_ab = false).
                const auto build = [&](size_t ia, size_t ib, bool replace_ab, const cv::Point2d& X,
                                       std::vector<cv::Point>& out) {
                    out.clear();
                    const auto push = [&](cv::Point2d v) {
                        v.x = std::max(0.0, std::min(static_cast<double>(width), v.x));
                        v.y = std::max(0.0, std::min(static_cast<double>(height), v.y));
                        const cv::Point vi(cvRound(v.x), cvRound(v.y));
                        if (out.empty() || out.back() != vi) out.push_back(vi);
                    };
                    for (size_t i = 0; i < n; ++i) {
                        if (replace_ab) {
                            if (i == ib) continue;
                            push(i == ia ? X : V[i]);
                        } else {
                            push(V[i]);
                            if (i == ia) push(X);
                        }
                    }
                    // Duplicate and exactly-collinear point removal (cyclic).
                    bool changed = true;
                    while (changed && out.size() >= 3) {
                        changed = false;
                        for (size_t i = 0; i < out.size(); ++i) {
                            const size_t m = out.size();
                            const cv::Point& a = out[(i + m - 1) % m];
                            const cv::Point& b = out[i];
                            const cv::Point& c = out[(i + 1) % m];
                            const long long cross =
                                    static_cast<long long>(b.x - a.x) * (c.y - b.y) -
                                    static_cast<long long>(b.y - a.y) * (c.x - b.x);
                            if (a == b || cross == 0) {
                                out.erase(out.begin() + static_cast<std::ptrdiff_t>(i));
                                changed = true;
                                break;
                            }
                        }
                    }
                    if (out.size() < 3) {
                        out.clear();
                        return false;
                    }
                    if (reversed) std::reverse(out.begin(), out.end());
                    return true;
                };

                // Validity of a squared candidate (area, bounds, neighbour overlap, owned bubbles).
                const auto is_valid = [&](const std::vector<cv::Point>& cand, bool outward) {
                    if (cand.size() < 3) return false;
                    const double new_area = std::fabs(cv::contourArea(cand));
                    if (!(new_area >= 1.0) || new_area < kCarveMinKeepRatio * orig_area) return false;
                    if (outward && (new_area < cur_area - 1.0 ||
                                    new_area > kCornerSnapMaxGrowth * orig_area + 1.0)) {
                        return false;
                    }
                    if (!outward && new_area > cur_area + 1.0) return false;

                    Polygon norm;
                    normalize_polygon(cand, width, height, norm);
                    float bx = 0.0f, by = 0.0f, bw = 0.0f, bh = 0.0f;
                    if (norm.size() < 3 || !polygon_bounds(norm, bx, by, bw, bh) ||
                        !is_valid_panel_bounds(bx, by, bw, bh)) {
                        return false;
                    }
                    if (neighbor_contact_px(final_polys, dropped, p, cand, 0, width, height) >
                        cur_contact) {
                        return false;
                    }
                    for (size_t k = 0; k < owned_rects.size(); ++k) {
                        if (polygon_rect_overlap_px(cand, owned_rects[k], width, height) <
                            cur_overlaps[k]) {
                            return false;
                        }
                    }
                    return true;
                };

                bool applied = false;
                for (size_t e = 0; e < n && !applied; ++e) {
                    const size_t ia = e, ib = (e + 1) % n, ip = (e + n - 1) % n, in_ = (e + 2) % n;
                    const cv::Point2d& P0 = V[ip];
                    const cv::Point2d& A = V[ia];
                    const cv::Point2d& B = V[ib];
                    const cv::Point2d& N1 = V[in_];

                    const cv::Point2d ab = B - A;
                    const double ab_len = std::sqrt(ab.dot(ab));
                    // Any diagonal edge qualifies; the neighbours' directions are NOT restricted.
                    if (ab_len <= 1.0 || is_axis_aligned_edge(A, B, width, height)) continue;
                    // Multi-diagonal pages: only the flagged artifact edges are squared.
                    if (!single_diagonal_page && !is_artifact_edge(p, A, B)) continue;

                    // Outward = right of A->B on the CCW working copy (increases polygon area).
                    const cv::Point2d nrm(ab.y / ab_len, -ab.x / ab_len);

                    struct Candidate {
                        cv::Point2d x;
                        bool replace_ab;  // true: X replaces A and B; false: X is inserted between them
                        bool outward;
                        const char* kind;
                    };
                    Candidate order[3];
                    size_t n_cand = 0;

                    // 1) X1: full outer wall intersection. Only when (P0, A) and (B, N1) are both
                    //    axis-aligned and perpendicular to each other.
                    if (is_axis_aligned_edge(P0, A, width, height) &&
                        is_axis_aligned_edge(B, N1, width, height)) {
                        const bool prev_h = std::fabs(A.x - P0.x) >= std::fabs(A.y - P0.y);
                        const bool next_h = std::fabs(N1.x - B.x) >= std::fabs(N1.y - B.y);
                        if (prev_h != next_h) {
                            const cv::Point2d tp = prev_h ? cv::Point2d(A.x >= P0.x ? 1.0 : -1.0, 0.0)
                                                          : cv::Point2d(0.0, A.y >= P0.y ? 1.0 : -1.0);
                            const cv::Point2d tn = next_h ? cv::Point2d(N1.x >= B.x ? 1.0 : -1.0, 0.0)
                                                          : cv::Point2d(0.0, N1.y >= B.y ? 1.0 : -1.0);
                            const cv::Point2d X1 =
                                    prev_h ? cv::Point2d(0.5 * (B.x + N1.x), 0.5 * (P0.y + A.y))
                                           : cv::Point2d(0.5 * (P0.x + A.x), 0.5 * (B.y + N1.y));
                            // Forward progress along both walls rules out S-shaped / folded shapes.
                            if ((X1 - A).dot(tp) > 0.5 && (B - X1).dot(tn) > 0.5 &&
                                (X1 - A).dot(nrm) > 0.25) {
                                order[n_cand++] = Candidate{X1, true, true, "outer-wall"};
                            }
                        }
                    }

                    // 2) / 3) Right-angle elbows: the two axis-aligned corners of the A-B bounding
                    //    box. They lie on opposite sides of A -> B, so one is outward and one inward;
                    //    both stay inside the bounding box (no overshoot past A or B).
                    const cv::Point2d E1(B.x, A.y);
                    const cv::Point2d E2(A.x, B.y);
                    const double dE1 = (E1 - A).dot(nrm);
                    const double dE2 = (E2 - A).dot(nrm);
                    if (dE1 > 0.25) order[n_cand++] = Candidate{E1, false, true, "outward elbow"};
                    else if (dE2 > 0.25) order[n_cand++] = Candidate{E2, false, true, "outward elbow"};
                    if (dE1 < -0.25) order[n_cand++] = Candidate{E1, false, false, "inward elbow"};
                    else if (dE2 < -0.25) order[n_cand++] = Candidate{E2, false, false, "inward elbow"};

                    std::vector<cv::Point> cand;
                    for (size_t ci = 0; ci < n_cand; ++ci) {
                        const Candidate& c = order[ci];
                        if (!build(ia, ib, c.replace_ab, c.x, cand)) continue;
                        if (cand == cur || !is_valid(cand, c.outward)) continue;

                        LOGI("square_diagonal_corners: panel %d, %d -> %d vertices, %s (%.0f, %.0f)",
                             static_cast<int>(p), static_cast<int>(cur.size()),
                             static_cast<int>(cand.size()), c.kind, c.x.x, c.x.y);
                        final_polys[p] = std::move(cand);
                        applied = true;
                        break;
                    }
                }
                if (!applied) break;
            }
        }
    }

}  // namespace

extern "C" {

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

        g_small_rgba.create(kInputSize, kInputSize, CV_8UC4);
        g_small_rgba.setTo(cv::Scalar(255, 255, 255, 255));
        pack_input_blob(g_small_rgba, g_blob);
        net.setInput(g_blob);

        std::vector<cv::Mat> outs;
        net.forward(outs, out_names);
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

JNIEXPORT jint JNICALL
Java_com_panelshift_engine_PanelShiftNativeBridge_detectDocumentCorners(
        JNIEnv* env, jobject thiz, jlong native_handle) {
    return 1;
}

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

    try {
        PS_TICK(t0);

        const cv::Mat frame(height, width, CV_8UC4, pixel_data);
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

        const cv::Mat det = det_out->isContinuous() ? *det_out : det_out->clone();
        const cv::Mat proto = proto_out->isContinuous() ? *proto_out : proto_out->clone();
        if (!det.isContinuous() || !proto.isContinuous()) {
            LOGE("Model output is not contiguous. Falling back to full page.");
            return write_full_page(out_buffer, max_floats);
        }

        const int d1 = det.size[1];
        const int d2 = det.size[2];
        const bool transposed = d1 > d2;
        const int cols = transposed ? d1 : d2;
        const float* data = reinterpret_cast<const float*>(det.data);
        const size_t stride_r = transposed ? 1 : static_cast<size_t>(cols);
        const size_t stride_c = transposed ? static_cast<size_t>(kDetRows) : 1;
        auto at = [&](int r, int c) -> float {
            return data[static_cast<size_t>(r) * stride_r + static_cast<size_t>(c) * stride_c];
        };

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

        const cv::Mat proto_mat(kMaskCoeffs, kProtoSize * kProtoSize, CV_32F, proto.data);
        cv::Mat coeffs(1, kMaskCoeffs, CV_32F);
        cv::Mat logits;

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

        std::vector<int> owner_panel(bubbles.size(), -1);
        cv::Mat overlap_mat;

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
            const bool size_ok =
                    bubbles[b].pixels < static_cast<int>(owner.pixels * kBubbleOwnerMaxPanelRatio);
            const bool inside_ok = static_cast<float>(best_pixels) /
                                   static_cast<float>(bubbles[b].pixels) >=
                                   kBubbleOwnerMinInside;
            const bool unique_ok = best_pixels >= second_best_pixels * kBubbleOwnerDominance;
            if (size_ok && inside_ok && unique_ok) owner_panel[b] = best_p;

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

        const int diag_no_snap_limit = page_diagonal_limit(width, height);
        bool skip_page_snap =
                count_page_diagonal_edges(base_polys, width, height) >= diag_no_snap_limit;

        // Merge 3-side-flush duplicate sub-panels (bubbles move to the larger panel). A merged panel
        // is flagged so it stays dropped even though had_base below is computed after the merge.
        std::vector<char> merged_dup(panels.size(), 0);
        const auto merge_duplicates = [&]() {
            std::vector<char> was_active(base_polys.size(), 0);
            for (size_t p = 0; p < base_polys.size(); ++p) was_active[p] = base_polys[p].size() >= 3 ? 1 : 0;
            merge_three_sided_duplicate_panels(base_polys, &owner_panel, width, height);
            for (size_t p = 0; p < base_polys.size(); ++p) {
                if (was_active[p] && base_polys[p].size() < 3) merged_dup[p] = 1;
            }
        };

        if (!skip_page_snap) {
            align_outermost_screen_sides(base_polys, width, height);
            merge_duplicates();

            // Pass 2A (parallel gutters)
            parallelize_panel_gutters(base_polys, width, height);
            align_outermost_screen_sides(base_polys, width, height);
        } else {
            align_outermost_screen_sides(base_polys, width, height, false);
            merge_duplicates();
            parallelize_panel_gutters(base_polys, width, height, true);
            align_outermost_screen_sides(base_polys, width, height, false);
        }

        // Pass 2B (two-priority overlap cut)
        std::vector<float> keep_scores;
        keep_scores.reserve(keep_panels.size());
        for (const int pk : keep_panels) keep_scores.push_back(panel_scores[static_cast<size_t>(pk)]);
        std::vector<char> had_base(panels.size(), 0);
        for (size_t p = 0; p < panels.size(); ++p) had_base[p] = base_polys[p].size() >= 3 ? 1 : 0;
        CutRectLog cut_log;
        std::vector<const cv::Mat*> panel_mask_ptrs(panels.size(), nullptr);
        for (size_t p = 0; p < panels.size(); ++p) panel_mask_ptrs[p] = &panels[p].mask160;
        carve_base_panel_overlaps(base_polys, keep_scores, width, height, cut_log, skip_page_snap,
                                  &panel_mask_ptrs);

        // Priority 1 carved a multi-panel overlap: revoke diagonal-page exemptions (unchanged).
        // Otherwise the pre-cut classification is stale (it was counted on raw mask-fit quads, before
        // any alignment or cut): recount on the CURRENT outlines.
        if (cut_log.had_priority1_cut) {
            skip_page_snap = false;
        } else if (skip_page_snap &&
                   count_page_diagonal_edges(base_polys, width, height) <
                   page_diagonal_limit(width, height)) {
            skip_page_snap = false;
        }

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

        std::vector<char> dropped(panels.size(), 0);
        for (size_t p = 0; p < panels.size(); ++p) {
            dropped[p] = ((had_base[p] && base_polys[p].size() < 3) || merged_dup[p]) ? 1 : 0;
        }

        if (!skip_page_snap) {
            // Straighten residual tilted edges of every panel a cut changed.
            for (const size_t idx : cut_log.cut_panels) {
                if (idx >= panels.size() || dropped[idx] || base_polys[idx].size() < 3) continue;
                std::vector<cv::Point> straightened;
                if (straighten_cut_residual_edges(base_polys, dropped, idx, width, height,
                                                  kPostCutResidualSnapDeg, straightened)) {
                    base_polys[idx] = std::move(straightened);
                }
            }
            align_outermost_screen_sides(base_polys, width, height);

            // Pass 2C (post-carve parallel gutters + outermost screen alignment)
            parallelize_panel_gutters(base_polys, width, height);
            align_outermost_screen_sides(base_polys, width, height);

            // Second sweep: rotating cut edges changes the gaps their neighbours measured in the first.
            if (!cut_log.cut_panels.empty()) {
                parallelize_panel_gutters(base_polys, width, height);
                align_outermost_screen_sides(base_polys, width, height);
            }
        } else {
            align_outermost_screen_sides(base_polys, width, height, false);
            parallelize_panel_gutters(base_polys, width, height, true);
            align_outermost_screen_sides(base_polys, width, height, false);
        }

        // Second duplicate merge (after Pass 2C): the cut / aligned outlines may now be flush.
        merge_duplicates();
        for (size_t p = 0; p < panels.size(); ++p) {
            if (merged_dup[p]) dropped[p] = 1;
        }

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

        // Pass 3 (owned speech bubbles / text boxes, with mutual-bubble awareness)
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

            neighbors.clear();
            if (!matched_bubbles.empty()) {
                for (size_t q = 0; q < panels.size(); ++q) {
                    if (q == p || dropped[q]) continue;
                    neighbors.push_back(NeighborPanel{&final_masks160[q], final_pixels[q],
                                                      panels[q].box640, &final_polys[q]});
                }
            }

            bool extruded = !matched_bubbles.empty();
            fuse_panel_polygon(base_polys[p], matched_bubbles, panels[p].box640,
                               width, height, neighbors, scratch, poly, &final_page_poly);

            float bx = 0.0f, by = 0.0f, bw = 0.0f, bh = 0.0f;
            bool valid = poly.size() >= 3 && polygon_bounds(poly, bx, by, bw, bh) &&
                         is_valid_panel_bounds(bx, by, bw, bh);

            if (!valid && extruded && base_polys[p].size() >= 3) {
                extruded = false;
                final_page_poly = base_polys[p];
                normalize_polygon(final_page_poly, width, height, poly);
                valid = poly.size() >= 3 && polygon_bounds(poly, bx, by, bw, bh) &&
                        is_valid_panel_bounds(bx, by, bw, bh);
            }

            if (!valid) {
                dropped[p] = 1;
                final_polys[p].clear();
                continue;
            }

            if (final_page_poly.size() >= 3) {
                final_polys[p] = std::move(final_page_poly);
            }

            if (extruded && final_polys[p].size() >= 3) {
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

        if (any_extrusion) {
            parallelize_panel_gutters(final_polys, width, height, skip_page_snap, &has_extrusion);
        }

        snap_single_diagonal_outward(final_polys, dropped, has_extrusion, width, height, skip_page_snap);

        // Final orthogonal corner cleanup: square leftover diagonal edges (speech-bubble panels included).
        square_diagonal_corners(final_polys, dropped, bubbles, owner_panel, width, height,
                                skip_page_snap);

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

        // Reading order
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
    } catch (const std::exception& e) {
        LOGE("Standard exception during inference: %s", e.what());
    } catch (...) {
        LOGE("Unknown exception during inference.");
    }
    return write_full_page(out_buffer, max_floats);
}

}  // extern "C"