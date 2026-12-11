#include "panel_bubble_crop.h"

#include <opencv2/imgproc.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <exception>
#include <limits>
#include <numeric>
#include <utility>

using namespace panelshift::internal;

namespace panelshift::bubblecrop {

namespace {

// A bubble candidate plus the bookkeeping the dedup needs.
struct Candidate {
    PageBubble pb;
    float rank = 0.0f;     // dedup priority inside a source (seam fragments are penalised)
    int source_panel = -1; // sorted panel whose crop found it (-1 = legacy full-page pass)
    int tile_id = -1;      // unique per tile, only meaningful for crop candidates
    int seam_axis = 0;     // 1 = seam along x, 2 = seam along y, 0 = none
    bool seamed = false;   // touches an interior tile seam (possibly truncated)
};

// ---- model input packing (same layout as the full-page pass: NCHW, RGB, 0..1) ------------
inline void pack_row(const uint8_t* __restrict src, float* __restrict c0, float* __restrict c1,
                     float* __restrict c2, int n) {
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

void pack_tile_blob(const cv::Mat& rgba, cv::Mat& blob) {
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

// ---- one crop / tile through the network -------------------------------------------------
// Appends the bubble candidates of `tile` (page pixel coordinates) to `out`. Returns false when the
// network output is unusable; cv::Exception / std::exception propagate to the caller.
    bool detect_tile(cv::dnn::Net& net, const std::vector<cv::String>& out_names, const cv::Mat& frame,
                     const Tile& tile, int axis, int tile_id, int source_panel, Scratch& s,
                     std::vector<Candidate>& out, int& raw_detections) {
        const cv::Mat roi = frame(tile.rect);
        cv::resize(roi, s.tile_rgba, cv::Size(kInputSize, kInputSize), 0, 0, cv::INTER_LINEAR);
        pack_tile_blob(s.tile_rgba, s.blob);

        // Only request the box output layer ("output0") so OpenCV skips computing the unused 160x160 mask tensor.
        std::vector<cv::String> det_only;
        if (!out_names.empty()) det_only.push_back(out_names.front());

        net.setInput(s.blob);
        net.forward(s.outs, det_only.empty() ? out_names : det_only);

    const cv::Mat* det = nullptr;
    for (const cv::Mat& m : s.outs) {
        if (!m.empty() && m.depth() == CV_32F && m.dims == 3) {
            det = &m;
            break;
        }
    }
    if (det == nullptr) return false;

    const int d1 = det->size[1];
    const int d2 = det->size[2];
    const bool transposed = d1 > d2;
    const int rows = transposed ? d2 : d1;
    const int cols = transposed ? d1 : d2;
    if (det->size[0] != 1 || rows != kDetRows || cols <= 0 || cols > kMaxAnchors) return false;

    if (!det->isContinuous()) {
        s.det_copy = det->clone();
        det = &s.det_copy;
    }
    const float* data = reinterpret_cast<const float*>(det->data);
    const size_t stride_r = transposed ? 1 : static_cast<size_t>(cols);
    const size_t stride_c = transposed ? static_cast<size_t>(kDetRows) : 1;
    const auto at = [&](int r, int c) -> float {
        return data[static_cast<size_t>(r) * stride_r + static_cast<size_t>(c) * stride_c];
    };

    constexpr double kModel = static_cast<double>(kInputSize);
    s.boxes.clear();
    s.scores.clear();
    for (int i = 0; i < cols; ++i) {
        const float p_conf = at(4, i);
        const float b_conf = at(5, i);
        // Same class decision as the full-page pass, with the stricter crop threshold.
        if (!(b_conf > kCropBubbleConfThreshold) || !(b_conf > p_conf)) continue;

        const float cx = at(0, i);
        const float cy = at(1, i);
        const float w = at(2, i);
        const float h = at(3, i);
        if (!std::isfinite(cx) || !std::isfinite(cy) || !std::isfinite(w) || !std::isfinite(h)) continue;
        if (!(w > 0.0f) || !(h > 0.0f)) continue;

        const double x0 = std::max(0.0, static_cast<double>(cx) - 0.5 * static_cast<double>(w));
        const double y0 = std::max(0.0, static_cast<double>(cy) - 0.5 * static_cast<double>(h));
        const double x1 = std::min(kModel, static_cast<double>(cx) + 0.5 * static_cast<double>(w));
        const double y1 = std::min(kModel, static_cast<double>(cy) + 0.5 * static_cast<double>(h));
        if (!(x1 > x0) || !(y1 > y0)) continue;
        s.boxes.emplace_back(x0, y0, x1 - x0, y1 - y0);
        s.scores.push_back(b_conf);
    }
    if (s.boxes.empty()) return true;

    cv::dnn::NMSBoxes(s.boxes, s.scores, kCropBubbleConfThreshold, kBubbleNmsThreshold, s.keep);
    std::stable_sort(s.keep.begin(), s.keep.end(), [&s](int a, int b) {
        return s.scores[static_cast<size_t>(a)] > s.scores[static_cast<size_t>(b)];
    });
    if (s.keep.size() > static_cast<size_t>(kMaxBubbles)) s.keep.resize(static_cast<size_t>(kMaxBubbles));

    const double sx = static_cast<double>(tile.rect.width) / kModel;
    const double sy = static_cast<double>(tile.rect.height) / kModel;
    const double tile_area = static_cast<double>(tile.rect.width) * static_cast<double>(tile.rect.height);
    for (const int k : s.keep) {
        const cv::Rect2d& b = s.boxes[static_cast<size_t>(k)];
        const double bw = b.width * sx;
        const double bh = b.height * sy;
        if (bw < kMinBubbleSidePx || bh < kMinBubbleSidePx) continue;
        if (bw * bh > static_cast<double>(kCropBubbleMaxAreaFrac) * tile_area) continue;
        ++raw_detections;

        Candidate c;
        c.pb.box = cv::Rect2d(static_cast<double>(tile.rect.x) + b.x * sx,
                              static_cast<double>(tile.rect.y) + b.y * sy, bw, bh);
        c.pb.score = s.scores[static_cast<size_t>(k)];
        c.pb.from_crop = true;
        c.source_panel = source_panel;
        c.tile_id = tile_id;

        // Does the box touch an interior seam (it may be a truncated fragment)?
        if (axis != 0) {
            const double lo = (axis == 1) ? b.x : b.y;
            const double hi = (axis == 1) ? b.x + b.width : b.y + b.height;
            const bool touch_lo = tile.seam_lo && lo <= static_cast<double>(kSeamTouch640);
            const bool touch_hi = tile.seam_hi && hi >= kModel - static_cast<double>(kSeamTouch640);
            if (touch_lo || touch_hi) {
                c.seamed = true;
                c.seam_axis = axis;
            }
        }
        c.rank = c.pb.score * (c.seamed ? kSeamScorePenalty : 1.0f);
        out.push_back(std::move(c));
    }
    return true;
}

// ---- geometry helpers --------------------------------------------------------------------
inline double rect_area(const cv::Rect2d& r) { return std::max(0.0, r.width) * std::max(0.0, r.height); }

inline double rect_intersection(const cv::Rect2d& a, const cv::Rect2d& b) {
    const double iw = std::min(a.x + a.width, b.x + b.width) - std::max(a.x, b.x);
    const double ih = std::min(a.y + a.height, b.y + b.height) - std::max(a.y, b.y);
    return (iw > 0.0 && ih > 0.0) ? iw * ih : 0.0;
}

inline cv::Rect2d rect_union(const cv::Rect2d& a, const cv::Rect2d& b) {
    const double x0 = std::min(a.x, b.x);
    const double y0 = std::min(a.y, b.y);
    const double x1 = std::max(a.x + a.width, b.x + b.width);
    const double y1 = std::max(a.y + a.height, b.y + b.height);
    return cv::Rect2d(x0, y0, x1 - x0, y1 - y0);
}

// Re-joins the two halves of one bubble that two adjacent tiles each saw truncated at their shared
// seam: both are seam fragments of the same panel's crop, from different tiles, nearly touching
// along the seam axis and overlapping across it.
void merge_seam_fragments(std::vector<Candidate>& c) {
    bool changed = true;
    for (int pass = 0; changed && pass < 8; ++pass) {
        changed = false;
        for (size_t i = 0; i < c.size(); ++i) {
            size_t j = i + 1;
            while (j < c.size()) {
                Candidate& a = c[i];
                const Candidate& b = c[j];
                bool merge = false;
                if (a.seamed && b.seamed && a.seam_axis != 0 && a.seam_axis == b.seam_axis &&
                    a.source_panel == b.source_panel && a.tile_id != b.tile_id) {
                    const bool ax = (a.seam_axis == 1);
                    const double a0 = ax ? a.pb.box.x : a.pb.box.y;
                    const double a1 = a0 + (ax ? a.pb.box.width : a.pb.box.height);
                    const double b0 = ax ? b.pb.box.x : b.pb.box.y;
                    const double b1 = b0 + (ax ? b.pb.box.width : b.pb.box.height);
                    const double gap = std::max(a0, b0) - std::min(a1, b1);  // < 0: they overlap along the seam axis

                    const double ca0 = ax ? a.pb.box.y : a.pb.box.x;
                    const double ca1 = ca0 + (ax ? a.pb.box.height : a.pb.box.width);
                    const double cb0 = ax ? b.pb.box.y : b.pb.box.x;
                    const double cb1 = cb0 + (ax ? b.pb.box.height : b.pb.box.width);
                    const double cross = std::min(ca1, cb1) - std::max(ca0, cb0);
                    const double cross_min = std::min(ca1 - ca0, cb1 - cb0);
                    merge = gap <= kSeamMergeGapPx && cross_min > 0.0 &&
                            cross >= kSeamMergeMinCrossOverlap * cross_min;
                }
                if (merge) {
                    a.pb.box = rect_union(a.pb.box, b.pb.box);
                    a.pb.score = std::max(a.pb.score, b.pb.score);
                    a.seamed = false;  // re-joined: no longer a fragment, ranks at full score
                    a.rank = a.pb.score;
                    c.erase(c.begin() + static_cast<std::ptrdiff_t>(j));
                    changed = true;
                } else {
                    ++j;
                }
            }
        }
    }
}

// Priority NMS: crop detections beat full-page ones, then higher rank wins. A candidate is
// suppressed by a kept one when the IoU is high or when it lies mostly inside it. Returns the kept
// candidates in priority order.
std::vector<Candidate> dedup_candidates(std::vector<Candidate> c) {
    std::stable_sort(c.begin(), c.end(), [](const Candidate& a, const Candidate& b) {
        if (a.pb.from_crop != b.pb.from_crop) return a.pb.from_crop;
        return a.rank > b.rank;
    });
    std::vector<Candidate> kept;
    kept.reserve(c.size());
    for (Candidate& cand : c) {
        const double area_c = rect_area(cand.pb.box);
        if (!(area_c > 0.0)) continue;
        bool suppressed = false;
        for (const Candidate& k : kept) {
            const double inter = rect_intersection(cand.pb.box, k.pb.box);
            if (inter <= 0.0) continue;
            const double area_k = rect_area(k.pb.box);
            const double uni = area_c + area_k - inter;
            const double iou = uni > 0.0 ? inter / uni : 0.0;
            const double contain = inter / std::min(area_c, area_k);
            if (iou > static_cast<double>(kBubbleDedupIoU) ||
                contain >= static_cast<double>(kBubbleDedupContain)) {
                suppressed = true;
                break;
            }
        }
        if (!suppressed) kept.push_back(std::move(cand));
    }
    return kept;
}

// ---- ownership ---------------------------------------------------------------------------
// Links a bubble box to a sorted panel. Primary rule: the panel outline that holds the largest part
// of the box (at least kBubbleOwnerPanelMinInside of it); the panel whose crop found the bubble
// (`pref`) wins near-ties. Fallback for bubbles that sit in a gutter: the nearest outline to the
// box centre within kBubbleOwnerGutterReachNorm of the page, if it is clearly nearest.
int pick_owner(const cv::Rect2d& box, int pref, const std::vector<std::vector<cv::Point>>& polys,
               const std::vector<cv::Rect>& poly_boxes, int page_w, int page_h, Scratch& s) {
    const cv::Rect page(0, 0, page_w, page_h);
    const int rx0 = static_cast<int>(std::floor(box.x));
    const int ry0 = static_cast<int>(std::floor(box.y));
    const int rx1 = static_cast<int>(std::ceil(box.x + box.width));
    const int ry1 = static_cast<int>(std::ceil(box.y + box.height));
    const cv::Rect r = cv::Rect(rx0, ry0, rx1 - rx0, ry1 - ry0) & page;
    if (r.empty()) return -1;
    const double area = static_cast<double>(r.area());

    int best = -1;
    int best_inside = 0;
    int pref_inside = 0;
    for (size_t p = 0; p < polys.size(); ++p) {
        if (poly_boxes[p].empty() || (poly_boxes[p] & r).empty()) continue;
        s.owner_mask.create(r.size(), CV_8U);
        s.owner_mask.setTo(cv::Scalar(0));
        raster_polygon(s.owner_mask, polys[p], r.tl());
        const int inside = cv::countNonZero(s.owner_mask);
        if (static_cast<int>(p) == pref) pref_inside = inside;
        if (inside > best_inside) {
            best_inside = inside;
            best = static_cast<int>(p);
        }
    }
    const double min_frac = static_cast<double>(kBubbleOwnerPanelMinInside);
    if (best >= 0 && static_cast<double>(best_inside) / area >= min_frac) {
        if (pref >= 0 && static_cast<double>(pref_inside) / area >= min_frac &&
            static_cast<double>(pref_inside) >= 0.9 * static_cast<double>(best_inside)) {
            return pref;
        }
        return best;
    }

    // Gutter fallback.
    const cv::Point2f centre(static_cast<float>(box.x + 0.5 * box.width),
                             static_cast<float>(box.y + 0.5 * box.height));
    const double reach = static_cast<double>(kBubbleOwnerGutterReachNorm) *
                         static_cast<double>(std::min(page_w, page_h));
    double d1 = -std::numeric_limits<double>::infinity();
    double d2 = -std::numeric_limits<double>::infinity();
    int p1 = -1;
    int p2 = -1;
    for (size_t p = 0; p < polys.size(); ++p) {
        if (polys[p].size() < 3) continue;
        const double d = cv::pointPolygonTest(polys[p], centre, true);  // > 0 inside, < 0 outside
        if (d > d1) {
            d2 = d1;
            p2 = p1;
            d1 = d;
            p1 = static_cast<int>(p);
        } else if (d > d2) {
            d2 = d;
            p2 = static_cast<int>(p);
        }
    }
    if (p1 < 0 || d1 < -reach) return -1;
    if (p2 >= 0 && (d1 - d2) < static_cast<double>(kBubbleOwnerUniqueMarginPx)) {
        if (pref >= 0 && (pref == p1 || pref == p2)) return pref;
        return -1;
    }
    return p1;
}

}  // namespace

// ---- public: tiling ------------------------------------------------------------------------
bool plan_panel_tiles(const cv::Rect& region, std::vector<Tile>& tiles, int& axis) {
    tiles.clear();
    axis = 0;
    if (region.width <= 0 || region.height <= 0) return false;

    const bool along_x = region.width >= region.height;
    const int long_len = along_x ? region.width : region.height;
    const int short_len = along_x ? region.height : region.width;
    const double aspect = static_cast<double>(long_len) / static_cast<double>(short_len);

    if (!(aspect > kTileAspectTrigger)) {
        Tile t;
        t.rect = region;
        tiles.push_back(t);
        return true;
    }

    // n tiles of length t with overlap fraction ov cover n*t - (n-1)*ov*t = t * (n*(1-ov) + ov).
    const double ov = kTileOverlapFrac;
    const double t0 = static_cast<double>(short_len) * kTileTargetAspect;
    int n = static_cast<int>(std::ceil((static_cast<double>(long_len) / t0 - ov) / (1.0 - ov)));
    n = clampi(n, 2, kMaxTilesPerPanel);
    const double t_exact = static_cast<double>(long_len) / (static_cast<double>(n) - (n - 1) * ov);
    const int tile_len = std::min(long_len, static_cast<int>(std::ceil(t_exact)));
    const double step = static_cast<double>(long_len - tile_len) / static_cast<double>(n - 1);

    axis = along_x ? 1 : 2;
    tiles.reserve(static_cast<size_t>(n));
    for (int i = 0; i < n; ++i) {
        const int start = (i == n - 1) ? (long_len - tile_len)
                                       : static_cast<int>(std::lround(static_cast<double>(i) * step));
        Tile t;
        t.rect = along_x ? cv::Rect(region.x + start, region.y, tile_len, region.height)
                         : cv::Rect(region.x, region.y + start, region.width, tile_len);
        t.seam_lo = i > 0;
        t.seam_hi = i < n - 1;
        tiles.push_back(t);
    }
    return true;
}

double tile_resolution_gain(const cv::Rect& tile, int page_w, int page_h) {
    if (tile.width <= 0 || tile.height <= 0) return 0.0;
    return std::max(static_cast<double>(page_w) / static_cast<double>(tile.width),
                    static_cast<double>(page_h) / static_cast<double>(tile.height));
}

// ---- public: reading order ---------------------------------------------------------------
void order_bubbles_reading_order(std::vector<PageBubble>& bubbles, int page_w, int page_h) {
    if (bubbles.size() < 2 || page_w <= 0 || page_h <= 0) return;

    const auto group_key = [&bubbles](size_t i) {
        return bubbles[i].owner >= 0 ? bubbles[i].owner : std::numeric_limits<int>::max();
    };
    std::vector<size_t> idx(bubbles.size());
    std::iota(idx.begin(), idx.end(), static_cast<size_t>(0));
    std::stable_sort(idx.begin(), idx.end(),
                     [&group_key](size_t a, size_t b) { return group_key(a) < group_key(b); });

    const panelshift::Params params = panelshift::make_bubble_order_params(
            static_cast<float>(page_w) / static_cast<float>(page_h), kCutReadingOrder);
    const float inv_w = 1.0f / static_cast<float>(page_w);
    const float inv_h = 1.0f / static_cast<float>(page_h);

    std::vector<PageBubble> ordered;
    ordered.reserve(bubbles.size());
    std::vector<panelshift::Box> boxes;
    size_t i = 0;
    while (i < idx.size()) {
        const int key = group_key(idx[i]);
        size_t j = i;
        while (j < idx.size() && group_key(idx[j]) == key) ++j;

        boxes.clear();
        for (size_t k = i; k < j; ++k) {
            const cv::Rect2d& b = bubbles[idx[k]].box;
            boxes.push_back(panelshift::Box{static_cast<float>(b.x) * inv_w, static_cast<float>(b.y) * inv_h,
                                            static_cast<float>(b.width) * inv_w,
                                            static_cast<float>(b.height) * inv_h, 0.0f, {}});
        }
        const std::vector<size_t> perm = panelshift::reading_order_permutation(boxes, params);
        for (const size_t p : perm) {
            if (p < boxes.size()) ordered.push_back(bubbles[idx[i + p]]);
        }
        i = j;
    }
    if (ordered.size() == bubbles.size()) bubbles.swap(ordered);
}

// ---- public: the whole stage --------------------------------------------------------------
StageStats run_panel_bubble_stage(cv::dnn::Net& net, const std::vector<cv::String>& out_names,
                                  const cv::Mat& frame,
                                  const std::vector<std::vector<cv::Point>>& sorted_panel_polys,
                                  std::vector<PageBubble>& bubbles, Scratch& scratch) {
    StageStats st;
    const int page_w = frame.cols;
    const int page_h = frame.rows;
    if (page_w <= 0 || page_h <= 0) {
        st.final_count = static_cast<int>(bubbles.size());
        return st;
    }
        const cv::Rect page(0, 0, page_w, page_h);
        const bool can_crop = !frame.empty() && frame.type() == CV_8UC4;

        // Pick only the 3D detection box output name (usually "output0") to skip mask decoding on tiles.
        std::vector<cv::String> box_out_names;
        for (const cv::String& name : out_names) {
            if (name == "output0") {
                box_out_names.push_back(name);
                break;
            }
        }
        const std::vector<cv::String>& active_out_names = box_out_names.empty() ? out_names : box_out_names;

        // ---- 1. crop / tile / infer every valid panel -------------------------------------------
        std::vector<Candidate> cands;
        cands.reserve(bubbles.size() + 32);
        std::vector<cv::Rect> covered;  // regions whose crop pass completed successfully
        std::vector<Tile> tiles;
        int tile_counter = 0;
        int consecutive_failures = 0;

        // Sort panel indices by smallest bounding-box area first so the limited inference budget
        // goes to small/crowded panels where full-page bubbles are hardest to see.
        std::vector<size_t> panel_order(sorted_panel_polys.size());
        std::iota(panel_order.begin(), panel_order.end(), static_cast<size_t>(0));
        std::stable_sort(panel_order.begin(), panel_order.end(),
                         [&sorted_panel_polys, &page](size_t a, size_t b) {
                             const cv::Rect ra = (sorted_panel_polys[a].size() >= 3)
                                                 ? (cv::boundingRect(sorted_panel_polys[a]) & page)
                                                 : cv::Rect();
                             const cv::Rect rb = (sorted_panel_polys[b].size() >= 3)
                                                 ? (cv::boundingRect(sorted_panel_polys[b]) & page)
                                                 : cv::Rect();
                             return ra.area() < rb.area();
                         });

        for (size_t idx = 0; can_crop && idx < panel_order.size(); ++idx) {
            const size_t s = panel_order[idx];
            const std::vector<cv::Point>& poly = sorted_panel_polys[s];
            if (poly.size() < 3) continue;
            if (consecutive_failures >= 2) break;  // the network keeps failing: stop wasting time

            const cv::Rect bb = cv::boundingRect(poly) & page;
            if (bb.width < kCropMinSidePx || bb.height < kCropMinSidePx) {
                ++st.panels_skipped;
                continue;
            }

            // Skip cropping if the full-page pass already found clear bubbles here and zero borderline ones.
            int confident_hits = 0;
            int borderline_hits = 0;
            for (const PageBubble& legacy : bubbles) {
                const cv::Point2d centre(legacy.box.x + 0.5 * legacy.box.width,
                                         legacy.box.y + 0.5 * legacy.box.height);
                if (centre.x >= bb.x && centre.x < bb.x + bb.width &&
                    centre.y >= bb.y && centre.y < bb.y + bb.height) {
                    if (legacy.score >= 0.50f) {
                        ++confident_hits;
                    } else {
                        ++borderline_hits;
                    }
                }
            }
            if (confident_hits > 0 && borderline_hits == 0) {
                ++st.panels_skipped;
                continue;
            }
        const int pad = std::max(kCropMinPadPx,
                                 cvRound(static_cast<double>(kCropPadNorm) *
                                         static_cast<double>(std::max(bb.width, bb.height))));
        const cv::Rect region =
                cv::Rect(bb.x - pad, bb.y - pad, bb.width + 2 * pad, bb.height + 2 * pad) & page;

        int axis = 0;
        if (!plan_panel_tiles(region, tiles, axis) || tiles.empty()) {
            ++st.panels_skipped;
            continue;
        }
        // Not sampled meaningfully finer than the full-page pass (e.g. one panel == the whole page).
        if (tile_resolution_gain(tiles.front().rect, page_w, page_h) < kCropMinGain) {
            ++st.panels_skipped;
            continue;
        }
        if (st.inferences + static_cast<int>(tiles.size()) > kMaxCropInferences) {
            ++st.panels_skipped;
            continue;
        }

        const size_t before = cands.size();
        const int detections_before = st.crop_detections;
        bool ok = true;
        try {
            for (const Tile& tile : tiles) {
                ++st.inferences;
                int raw = 0;
                if (!detect_tile(net, active_out_names, frame, tile, axis, tile_counter++, static_cast<int>(s),
                                 scratch, cands, raw)) {
                    ok = false;
                    break;
                }
                st.crop_detections += raw;
            }
        } catch (const std::exception&) {
            ok = false;
        } catch (...) {
            ok = false;
        }
        if (!ok) {
            // Keep the legacy bubbles of this panel: forget its partial crop results.
            cands.resize(before);
            st.crop_detections = detections_before;
            ++consecutive_failures;
            ++st.panels_skipped;
            continue;
        }
        consecutive_failures = 0;
        ++st.panels_cropped;
        covered.push_back(region);
    }

        // ---- 2. legacy full-page bubbles join the pool ------------------------------------------
        for (const PageBubble& legacy : bubbles) {
            if (!(rect_area(legacy.box) > 0.0)) continue;
            const cv::Point2d centre(legacy.box.x + 0.5 * legacy.box.width, legacy.box.y + 0.5 * legacy.box.height);
            bool in_cropped_panel = false;
            for (const cv::Rect& r : covered) {
                if (centre.x >= r.x && centre.x < r.x + r.width && centre.y >= r.y && centre.y < r.y + r.height) {
                    in_cropped_panel = true;
                    break;
                }
            }
            // Inside a panel already re-examined at high resolution, trust the crisp crop pass
            // exclusively so low-res false positives do not override it. Outside cropped panels
            // (small panels / gutters), require at least kCropBubbleConfThreshold to block 0.15 noise.
            if (in_cropped_panel || legacy.score < kCropBubbleConfThreshold) {
                ++st.full_page_dropped;
                continue;
            }
            Candidate c;
            c.pb = legacy;
            c.pb.from_crop = false;
            c.rank = legacy.score;
            cands.push_back(std::move(c));
        }

    // ---- 3. seam repair + cross-tile / cross-pass NMS ---------------------------------------
    merge_seam_fragments(cands);
    std::vector<Candidate> kept = dedup_candidates(std::move(cands));
    if (kept.size() > static_cast<size_t>(kMaxBubbles)) kept.resize(static_cast<size_t>(kMaxBubbles));

    // ---- 4. ownership ------------------------------------------------------------------------
    std::vector<cv::Rect> poly_boxes(sorted_panel_polys.size());
    for (size_t p = 0; p < sorted_panel_polys.size(); ++p) {
        if (sorted_panel_polys[p].size() >= 3) poly_boxes[p] = cv::boundingRect(sorted_panel_polys[p]);
    }
    std::vector<PageBubble> result;
    result.reserve(kept.size());
    for (Candidate& c : kept) {
        PageBubble pb = c.pb;
        // Legacy bubbles keep the owner chosen by the mask-based legacy logic when it is still valid.
        const bool legacy_owner_ok = !pb.from_crop && pb.owner >= 0 &&
                                     static_cast<size_t>(pb.owner) < sorted_panel_polys.size() &&
                                     sorted_panel_polys[static_cast<size_t>(pb.owner)].size() >= 3;
        if (!legacy_owner_ok) {
            pb.owner = pick_owner(pb.box, pb.from_crop ? c.source_panel : -1, sorted_panel_polys,
                                  poly_boxes, page_w, page_h, scratch);
        }
        result.push_back(pb);
    }

    // ---- 5. reading order --------------------------------------------------------------------
    order_bubbles_reading_order(result, page_w, page_h);
    st.final_count = static_cast<int>(result.size());
    bubbles.swap(result);
    return st;
}

}  // namespace panelshift::bubblecrop
