#include "panel_border_trim.h"
#include "panel_layout_align.h"

#include <opencv2/imgproc.hpp>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <limits>
#include <utility>
#include <vector>

namespace panelshift::internal {

namespace {

// Local (non-tunable) implementation limits.
constexpr double kSpanStart = 0.10;          // sample the middle 80% of an edge: skip the corners
constexpr double kSpanEnd = 0.90;
constexpr int kMinSamplesPerLine = 8;
constexpr int kMaxSamplesPerLine = 512;      // bounds the cost of one scanline on very large pages
constexpr double kMinEdgeLengthPx = 16.0;    // shorter edges are not scanned
constexpr double kCornerShiftPerDepth = 6.0; // a corner may slide at most this x depth (+ pad) along its neighbor
constexpr double kCornerShiftPadPx = 4.0;
constexpr int kBubblePadPx = 3;              // padding of an owned bubble box (scaled_box_rect)

// Outward border retracing.
constexpr int kMaxBridgePx = 2;              // anti-aliased gray pixels tolerated between gutter and frame
constexpr int kGutterMinRunPx = 3;           // white run required immediately outside the frame line
constexpr int kGutterProbePx = 3;            // gutter pixels probed per column when measuring the white support
constexpr int kMinFitInliers = 6;
constexpr int kMinPairSeparationPx = 6;
constexpr int kMaxRansacSeeds = 40;
constexpr double kFitInlierTolPx = 1.5;
constexpr double kMaxBorderTiltTan = 0.577;  // a retraced border may tilt at most ~30 deg off its edge
constexpr double kMinExpandPx = 2.0;         // an end must be clipped by more than this to be expanded
constexpr double kMinFitSpanFrac = 0.08;     // the fitted border must cover this fraction of the edge (>= 8 px)
constexpr double kEndSupportFrac = 0.25;     // the fit "reaches" an edge end when it ends within this fraction
constexpr double kSplitMarginPx = 3.0;       // a 2-segment split needs the crossing this far from both ends

struct EdgeScan {
    size_t index = 0;        // edge i runs from vertex i to vertex i + 1
    bool horizontal = true;  // true: scanlines are rows (top / bottom edge); false: columns
    int sign = 1;            // inward direction along the scan axis (+1 = increasing y / x)
    cv::Point2d a;
    cv::Point2d b;
    int max_depth = 0;       // scan depth limit, in scanlines
    int samples = 0;         // pixels sampled per scanline
};

struct LineStat {
    double white = 0.0;      // fraction of sampled pixels >= kBorderTrimWhiteMinLuma
    double black = 0.0;      // fraction of sampled pixels <= kBorderTrimBlackMaxLuma
    bool valid = false;
};

struct Line2 {
    cv::Point2d p;
    cv::Point2d d;
};

// ---- Shared edge helpers -----------------------------------------------------------------------

// Fills the axis / sign of edge i of `v`. false: diagonal edge or too short (not scanned).
bool make_edge_scan(const std::vector<cv::Point2d>& v, size_t i, double area2, int width, int height,
                    EdgeScan& e) {
    const size_t n = v.size();
    const cv::Point2d& a = v[i];
    const cv::Point2d& b = v[(i + 1) % n];
    if (!is_axis_aligned_edge(a, b, width, height)) return false;  // diagonals stay untouched

    e = EdgeScan();
    e.index = i;
    e.a = a;
    e.b = b;
    const cv::Point2d d = b - a;
    e.horizontal = std::fabs(d.x) >= std::fabs(d.y);
    const double span = e.horizontal ? std::fabs(d.x) : std::fabs(d.y);
    if (span < kMinEdgeLengthPx) return false;

    // The interior lies to the left of every edge for a positive shoelace area.
    const double nx = (area2 > 0.0) ? -d.y : d.y;
    const double ny = (area2 > 0.0) ? d.x : -d.x;
    e.sign = (e.horizontal ? ny : nx) > 0.0 ? 1 : -1;
    return true;
}

// Rebuilds an integer polygon from the shifted vertices; false when it degenerates.
bool finalize_polygon(const std::vector<cv::Point2d>& v, int width, int height,
                      std::vector<cv::Point>& out) {
    out.clear();
    out.reserve(v.size());
    for (const cv::Point2d& p : v) {
        const cv::Point q(clampi(cvRound(p.x), 0, width), clampi(cvRound(p.y), 0, height));
        if (out.empty() || q != out.back()) out.push_back(q);
    }
    while (out.size() > 1 && out.front() == out.back()) out.pop_back();
    return out.size() >= 3;
}

// ---- Self-intersection test (integer, exact) ---------------------------------------------------

long long cross_ll(const cv::Point& o, const cv::Point& a, const cv::Point& b) {
    return static_cast<long long>(a.x - o.x) * static_cast<long long>(b.y - o.y) -
           static_cast<long long>(a.y - o.y) * static_cast<long long>(b.x - o.x);
}

int sgn_ll(long long v) { return (v > 0) - (v < 0); }

bool on_segment(const cv::Point& a, const cv::Point& b, const cv::Point& c) {
    return std::min(a.x, b.x) <= c.x && c.x <= std::max(a.x, b.x) &&
           std::min(a.y, b.y) <= c.y && c.y <= std::max(a.y, b.y);
}

// True when the closed segments ab and cd share at least one point.
bool segments_touch(const cv::Point& a, const cv::Point& b, const cv::Point& c, const cv::Point& d) {
    const int o1 = sgn_ll(cross_ll(a, b, c));
    const int o2 = sgn_ll(cross_ll(a, b, d));
    const int o3 = sgn_ll(cross_ll(c, d, a));
    const int o4 = sgn_ll(cross_ll(c, d, b));
    if (o1 != o2 && o3 != o4) return true;
    if (o1 == 0 && on_segment(a, b, c)) return true;
    if (o2 == 0 && on_segment(a, b, d)) return true;
    if (o3 == 0 && on_segment(c, d, a)) return true;
    if (o4 == 0 && on_segment(c, d, b)) return true;
    return false;
}

// True when no two non-adjacent edges of the closed polygon touch.
bool polygon_is_simple(const std::vector<cv::Point>& poly) {
    const size_t n = poly.size();
    if (n < 3) return false;
    for (size_t i = 0; i < n; ++i) {
        for (size_t j = i + 1; j < n; ++j) {
            if (j == i + 1 || (i == 0 && j == n - 1)) continue;  // adjacent edges share a vertex
            if (segments_touch(poly[i], poly[(i + 1) % n], poly[j], poly[(j + 1) % n])) return false;
        }
    }
    return true;
}

// ---- Owned-bubble helpers ----------------------------------------------------------------------

// Bubble boxes (page pixels, padded) of every panel, built once per call.
void collect_panel_bubble_rects(size_t panel_count, const std::vector<BubbleMask>& bubbles,
                                const std::vector<int>& owner_panel, int width, int height,
                                std::vector<std::vector<cv::Rect>>& out) {
    out.assign(panel_count, std::vector<cv::Rect>());
    for (size_t b = 0; b < bubbles.size() && b < owner_panel.size(); ++b) {
        const int owner = owner_panel[b];
        if (owner < 0 || static_cast<size_t>(owner) >= panel_count) continue;
        const cv::Rect r = scaled_box_rect(bubbles[b].box640, width, height, kBubblePadPx, kBubblePadPx);
        if (!r.empty()) out[static_cast<size_t>(owner)].push_back(r);
    }
}

// Smallest inward distance (px) from the edge line to an owned bubble box whose extent overlaps the
// edge's span. <= 0: a bubble sits on or outside the edge. INT_MAX: no bubble flanks the edge.
int bubble_clearance_px(const EdgeScan& e, const std::vector<cv::Rect>& rects) {
    int best = std::numeric_limits<int>::max();
    const double ua = e.horizontal ? e.a.x : e.a.y;
    const double ub = e.horizontal ? e.b.x : e.b.y;
    const double wa = e.horizontal ? e.a.y : e.a.x;
    const double wb = e.horizontal ? e.b.y : e.b.x;
    const double du = ub - ua;
    if (std::fabs(du) < 1e-9) return best;
    const double u_min = std::min(ua, ub);
    const double u_max = std::max(ua, ub);

    for (const cv::Rect& r : rects) {
        const double r_u0 = e.horizontal ? r.x : r.y;
        const double r_u1 = e.horizontal ? (r.x + r.width) : (r.y + r.height);
        const double lo = std::max(u_min, r_u0);
        const double hi = std::min(u_max, r_u1);
        if (!(hi - lo > 0.0)) continue;  // the bubble is not alongside this edge

        // Edge position (first inside pixel, as the scanlines see it) over the overlap.
        const int w_lo = cvRound(wa + (lo - ua) * (wb - wa) / du);
        const int w_hi = cvRound(wa + (hi - ua) * (wb - wa) / du);
        const int r_w0 = e.horizontal ? r.y : r.x;
        const int r_w1 = e.horizontal ? (r.y + r.height) : (r.x + r.width);
        const int dist = (e.sign > 0) ? (r_w0 - std::max(w_lo, w_hi))
                                      : (std::min(w_lo, w_hi) - r_w1);
        best = std::min(best, dist);
    }
    return best;
}

// A point that a bubble box covered before must still be covered afterwards.
bool keeps_bubble_coverage(const std::vector<cv::Rect>& rects, const std::vector<cv::Point>& before,
                           const std::vector<cv::Point>& after) {
    for (const cv::Rect& r : rects) {
        const cv::Point2f probes[5] = {
                cv::Point2f(static_cast<float>(r.x), static_cast<float>(r.y)),
                cv::Point2f(static_cast<float>(r.x + r.width), static_cast<float>(r.y)),
                cv::Point2f(static_cast<float>(r.x + r.width), static_cast<float>(r.y + r.height)),
                cv::Point2f(static_cast<float>(r.x), static_cast<float>(r.y + r.height)),
                cv::Point2f(static_cast<float>(r.x) + 0.5f * static_cast<float>(r.width),
                            static_cast<float>(r.y) + 0.5f * static_cast<float>(r.height))};
        for (const cv::Point2f& pt : probes) {
            if (cv::pointPolygonTest(before, pt, false) >= 0.0 &&
                cv::pointPolygonTest(after, pt, false) < 0.0) {
                return false;
            }
        }
    }
    return true;
}

// ================================================================================================
// Phase 1: inward trimming of white gutter strips / thin black frame lines
// ================================================================================================

// Fractions of white / black pixels on scanline `depth` (0 = the first pixel row / column that lies
// inside the edge). Pixel (x, y) covers [x, x + 1) x [y, y + 1), so an edge at coordinate c has its
// first inside pixel at c (inward +1) or at c - 1 (inward -1).
LineStat sample_scanline(const cv::Mat& gray, const EdgeScan& e, int depth) {
    LineStat st;
    st.valid = true;
    if (e.samples <= 0) return st;

    int white_n = 0;
    int black_n = 0;
    for (int s = 0; s < e.samples; ++s) {
        const double t = kSpanStart + (kSpanEnd - kSpanStart) * (static_cast<double>(s) + 0.5) /
                                      static_cast<double>(e.samples);
        const double px = e.a.x + t * (e.b.x - e.a.x);
        const double py = e.a.y + t * (e.b.y - e.a.y);

        int x = 0;
        int y = 0;
        if (e.horizontal) {
            x = cvRound(px);
            const int edge_y = cvRound(py);
            y = (e.sign > 0) ? (edge_y + depth) : (edge_y - 1 - depth);
        } else {
            y = cvRound(py);
            const int edge_x = cvRound(px);
            x = (e.sign > 0) ? (edge_x + depth) : (edge_x - 1 - depth);
        }
        x = clampi(x, 0, gray.cols - 1);
        y = clampi(y, 0, gray.rows - 1);

        const int luma = gray.ptr<uint8_t>(y)[x];
        if (luma >= kBorderTrimWhiteMinLuma) ++white_n;
        if (luma <= kBorderTrimBlackMaxLuma) ++black_n;
    }
    st.white = static_cast<double>(white_n) / static_cast<double>(e.samples);
    st.black = static_cast<double>(black_n) / static_cast<double>(e.samples);
    return st;
}

// Depth (in pixels) by which the edge can be moved inward: the white gutter strip, plus a thin black
// frame band that directly follows it and is followed by brighter interior artwork. 0 = leave as is.
int detect_edge_trim_depth(const cv::Mat& gray, const EdgeScan& e, int max_frame_px) {
    if (e.max_depth < 1 || e.samples < kMinSamplesPerLine) return 0;

    std::vector<LineStat> cache(static_cast<size_t>(e.max_depth) + 1);
    const auto stat = [&](int k) -> const LineStat& {
        LineStat& st = cache[static_cast<size_t>(k)];
        if (!st.valid) st = sample_scanline(gray, e, k);
        return st;
    };

    // 1) Consecutive white / off-white gutter scanlines
    int k = 0;
    while (k < e.max_depth && stat(k).white >= kBorderTrimLineUniformRatio) ++k;
    const int white_depth = k;

    // 2) Bridge up to 2 anti-aliased gray transition lines between white gutter and black ink
    int frame_probe = k;
    int bridge = 0;
    while (frame_probe < e.max_depth && bridge < 2 &&
           stat(frame_probe).white < kBorderTrimLineUniformRatio &&
           stat(frame_probe).black < kBorderTrimLineUniformRatio) {
        ++frame_probe;
        ++bridge;
    }

    // 3) Thin black frame band, capped at max_frame_px
    int black_depth = 0;
    if (frame_probe < e.max_depth && stat(frame_probe).black >= kBorderTrimLineUniformRatio) {
        int j = frame_probe;
        while (j < e.max_depth && (j - frame_probe) < max_frame_px &&
               stat(j).black >= kBorderTrimLineUniformRatio) {
            ++j;
        }
        // Skip up to 1 trailing anti-aliased gray line on the inner side of the black border
        if (j < e.max_depth && stat(j).black < kBorderTrimLineUniformRatio &&
            stat(j).white < kBorderTrimLineUniformRatio) {
            ++j;
        }
        // Confirm brighter interior artwork follows (protects dark/night panels)
        if (stat(j).black < kBorderTrimLineUniformRatio) {
            black_depth = j - white_depth;
        }
    }

    return std::min(white_depth + black_depth, e.max_depth);
}

// Moves edge `edge.index` inward by `depth` px and recomputes its two corner vertices by intersecting
// the shifted line with the lines of the adjacent edges (they only slide along their own lines).
bool shift_edge(std::vector<cv::Point2d>& v, const EdgeScan& edge, int depth) {
    const size_t n = v.size();
    if (n < 3 || depth <= 0) return false;

    const size_t i = edge.index;
    const size_t j = (i + 1) % n;
    const size_t prev = (i + n - 1) % n;
    const size_t next = (j + 1) % n;

    const cv::Point2d shift = edge.horizontal ? cv::Point2d(0.0, static_cast<double>(edge.sign * depth))
                                              : cv::Point2d(static_cast<double>(edge.sign * depth), 0.0);
    const cv::Point2d old_i = v[i];
    const cv::Point2d old_j = v[j];
    const cv::Point2d dir = old_j - old_i;

    cv::Point2d new_i;
    cv::Point2d new_j;
    if (!line_intersection(old_i + shift, dir, v[prev], old_i - v[prev], new_i)) return false;
    if (!line_intersection(old_i + shift, dir, old_j, v[next] - old_j, new_j)) return false;

    const double cap = kCornerShiftPerDepth * static_cast<double>(depth) + kCornerShiftPadPx;
    const cv::Point2d di = new_i - old_i;
    const cv::Point2d dj = new_j - old_j;
    if (std::sqrt(di.dot(di)) > cap || std::sqrt(dj.dot(dj)) > cap) return false;

    v[i] = new_i;
    v[j] = new_j;
    return true;
}

// Trims the axis-aligned edges of polys[p] inward. Edges next to an owned bubble are not skipped:
// their trim depth is clamped to the clearance between the edge line and the nearest bubble box.
void trim_panel_inward(const cv::Mat& gray, std::vector<std::vector<cv::Point>>& polys, size_t p,
                       const std::vector<cv::Rect>& bubble_rects, int width, int height,
                       int max_frame_px) {
    const std::vector<cv::Point>& poly = polys[p];
    const size_t n = poly.size();

    std::vector<cv::Point2d> v(n);
    for (size_t i = 0; i < n; ++i) v[i] = cv::Point2d(poly[i].x, poly[i].y);

    const double area2 = polygon_area2(v);
    if (!(std::fabs(area2) > 1.0)) return;
    const double pre_area = std::fabs(cv::contourArea(poly));
    const double pre_signed_area = cv::contourArea(poly, true);
    const cv::Rect pb = cv::boundingRect(poly);
    if (pb.empty() || !(pre_area > 0.0)) return;

    // ---- Detect the trim depth of every axis-aligned edge on the ORIGINAL polygon ----------
    std::vector<EdgeScan> trims;
    std::vector<int> depths;
    for (size_t i = 0; i < n; ++i) {
        EdgeScan e;
        if (!make_edge_scan(v, i, area2, width, height, e)) continue;

        const double span = e.horizontal ? std::fabs(e.b.x - e.a.x) : std::fabs(e.b.y - e.a.y);
        const int extent = e.horizontal ? pb.height : pb.width;
        e.max_depth = static_cast<int>(
                std::floor(static_cast<double>(kBorderTrimMaxBandNorm) * static_cast<double>(extent)));
        e.samples = clampi(cvRound(span * (kSpanEnd - kSpanStart)), kMinSamplesPerLine,
                           kMaxSamplesPerLine);

        // Distance-clamped speech-bubble protection: the edge may only move as far as the nearest
        // owned bubble lies inside the panel (<= 0: the bubble is on / outside the edge -> untouched).
        if (!bubble_rects.empty()) {
            const int clearance = bubble_clearance_px(e, bubble_rects);
            if (clearance != std::numeric_limits<int>::max()) {
                e.max_depth = std::min(e.max_depth, std::max(0, clearance));
            }
        }
        if (e.max_depth < 1) continue;

        const int depth = detect_edge_trim_depth(gray, e, max_frame_px);
        if (depth <= 0) continue;
        trims.push_back(e);
        depths.push_back(depth);
    }
    if (trims.empty()) return;

    // ---- Shift the trimmed edges and recompute their corners ------------------------------
    std::vector<cv::Point2d> shifted = v;
    bool ok = true;
    for (size_t t = 0; t < trims.size() && ok; ++t) ok = shift_edge(shifted, trims[t], depths[t]);
    if (!ok) return;

    // ---- Validate; otherwise keep the pre-trim polygon ------------------------------------
    std::vector<cv::Point> trimmed;
    if (!finalize_polygon(shifted, width, height, trimmed)) return;

    const double new_area = std::fabs(cv::contourArea(trimmed));
    const double new_signed_area = cv::contourArea(trimmed, true);
    if (new_area < kBorderTrimMinKeepAreaRatio * pre_area) return;
    if (new_area > pre_area + 1.0) return;                          // trimming must never grow a panel
    if ((new_signed_area > 0.0) != (pre_signed_area > 0.0)) return;  // winding flipped

    Polygon norm;
    normalize_polygon(trimmed, width, height, norm);
    float bx = 0.0f, by = 0.0f, bw = 0.0f, bh = 0.0f;
    if (!(norm.size() >= 3 && polygon_bounds(norm, bx, by, bw, bh) &&
          is_valid_panel_bounds(bx, by, bw, bh))) {
        return;
    }
    if (!keeps_bubble_coverage(bubble_rects, poly, trimmed)) return;

    polys[p] = std::move(trimmed);
}

// ================================================================================================
// Phase 2: smart outward retracing of clipped borders
// ================================================================================================

enum PixClass : int8_t { kPxOther = 0, kPxWhite = 1, kPxBlack = 2, kPxBlocked = 3 };

struct BorderHit {
    bool found = false;
    int k_in = 0;         // first interior pixel after the frame: the border sits at edge_w + sign * k_in
    int k_white_end = 0;  // innermost pixel of the white gutter outside the frame
};

bool in_any_rect(const std::vector<cv::Rect>& rects, int x, int y) {
    for (const cv::Rect& r : rects) {
        if (x >= r.x && y >= r.y && x < r.x + r.width && y < r.y + r.height) return true;
    }
    return false;
}

// Scans one perpendicular profile through along-axis pixel `u` (offsets k > 0 inward, k < 0 outward of
// the edge line at edge_w; pixel at k is edge_w + k for sign > 0 and edge_w - 1 - k otherwise) for the
// pattern  white gutter | thin black frame | brighter interior. Because the white run has to sit
// immediately on the OUTER side of the black line, interior artwork lines (black outside, art inside)
// and dark panels (black run longer than max_frame_px) are ignored. Of all matches the one closest to
// the edge wins. Pixels inside an owned bubble box never take part in a match.
BorderHit find_border_hit(const cv::Mat& gray, bool horizontal, int sign, int u, int edge_w,
                          int range_px, int max_frame_px, const std::vector<cv::Rect>& blocked,
                          std::vector<int8_t>& cls) {
    BorderHit best;
    const int dim = horizontal ? gray.rows : gray.cols;
    int k_lo = (sign > 0) ? -edge_w : (edge_w - dim);
    int k_hi = (sign > 0) ? (dim - 1 - edge_w) : (edge_w - 1);
    k_lo = std::max(k_lo, -range_px);
    k_hi = std::min(k_hi, range_px);
    const int n = k_hi - k_lo + 1;
    if (n < kGutterMinRunPx + 3) return best;

    cls.resize(static_cast<size_t>(n));
    for (int i = 0; i < n; ++i) {
        const int k = k_lo + i;
        const int w_idx = (sign > 0) ? (edge_w + k) : (edge_w - 1 - k);
        const int x = horizontal ? u : w_idx;
        const int y = horizontal ? w_idx : u;
        if (!blocked.empty() && in_any_rect(blocked, x, y)) {
            cls[static_cast<size_t>(i)] = kPxBlocked;
            continue;
        }
        const int luma = gray.ptr<uint8_t>(y)[x];
        cls[static_cast<size_t>(i)] = (luma >= kBorderTrimWhiteMinLuma)
                                              ? kPxWhite
                                              : ((luma <= kBorderTrimBlackMaxLuma) ? kPxBlack : kPxOther);
    }

    for (int i = 0; i < n;) {
        if (cls[static_cast<size_t>(i)] != kPxBlack) {
            ++i;
            continue;
        }
        int j = i;
        while (j < n && cls[static_cast<size_t>(j)] == kPxBlack) ++j;
        const int run_start = i;
        const int run_end = j;  // exclusive
        i = j;
        if (run_end - run_start > max_frame_px) continue;  // not a thin frame line

        // Outer side: up to kMaxBridgePx anti-aliased pixels, then a uniform white gutter.
        int q = run_start - 1;
        int bridge = 0;
        while (q >= 0 && cls[static_cast<size_t>(q)] == kPxOther && bridge < kMaxBridgePx) {
            --q;
            ++bridge;
        }
        int white_run = 0;
        while (q - white_run >= 0 && cls[static_cast<size_t>(q - white_run)] == kPxWhite) ++white_run;
        if (white_run < kGutterMinRunPx) continue;

        // Inner side: skip one anti-aliased line, the next pixel is interior artwork.
        int inner = run_end;
        if (inner < n && cls[static_cast<size_t>(inner)] == kPxOther) ++inner;
        if (inner >= n) continue;

        const int k_in = k_lo + inner;
        const bool closer = !best.found || std::abs(k_in) < std::abs(best.k_in) ||
                            (std::abs(k_in) == std::abs(best.k_in) && k_in < best.k_in);
        if (closer) {
            best.found = true;
            best.k_in = k_in;
            best.k_white_end = k_lo + q;
        }
    }
    return best;
}

struct HitPoint {
    double u = 0.0;       // pixel-center coordinate along the edge
    double w = 0.0;       // border (inner boundary of the frame) coordinate across the edge
    int gap = 0;          // k_in - k_white_end: bridge + frame + skipped anti-aliased pixel
};

struct BorderFit {
    double m = 0.0;       // border line: w = m * u + q in the scan axes (u along, w across the edge)
    double q = 0.0;
    int span_lo = 0;      // u extent of the inlier columns
    int span_hi = 0;
};

// Fits the straight border line that crosses / runs beside edge `e`: every column of the edge votes
// with the position of the frame line found in its profile, a deterministic RANSAC picks the dominant
// line (stepped borders keep their longest straight run), and the white support behind the fitted
// line is verified. false: no trustworthy border.
bool fit_border_line(const cv::Mat& gray, const EdgeScan& e, int range_px, int max_frame_px,
                     const std::vector<cv::Rect>& blocked, BorderFit& fit) {
    const double ua = e.horizontal ? e.a.x : e.a.y;
    const double ub = e.horizontal ? e.b.x : e.b.y;
    const double wa = e.horizontal ? e.a.y : e.a.x;
    const double wb = e.horizontal ? e.b.y : e.b.x;
    const double du = ub - ua;
    if (std::fabs(du) < kMinEdgeLengthPx) return false;
    const double slope_e = (wb - wa) / du;

    const int extent = e.horizontal ? gray.cols : gray.rows;
    const int u0 = clampi(cvRound(std::min(ua, ub)), 0, extent);
    const int u1 = clampi(cvRound(std::max(ua, ub)), 0, extent);
    const int len = u1 - u0;
    if (len < static_cast<int>(kMinEdgeLengthPx)) return false;
    const int stride = std::max(1, (len + kMaxSamplesPerLine - 1) / kMaxSamplesPerLine);
    const auto edge_w_at = [&](int u) { return cvRound(wa + (static_cast<double>(u) + 0.5 - ua) * slope_e); };

    // 1) One frame-line observation per column.
    std::vector<int8_t> cls;
    std::vector<HitPoint> pts;
    for (int u = u0; u < u1; u += stride) {
        const int edge_w = edge_w_at(u);
        const BorderHit hit = find_border_hit(gray, e.horizontal, e.sign, u, edge_w, range_px,
                                              max_frame_px, blocked, cls);
        if (!hit.found) continue;
        HitPoint h;
        h.u = static_cast<double>(u) + 0.5;
        h.w = static_cast<double>(edge_w + e.sign * hit.k_in);
        h.gap = hit.k_in - hit.k_white_end;
        pts.push_back(h);
    }
    const int npts = static_cast<int>(pts.size());
    if (npts < kMinFitInliers) return false;

    // 2) Deterministic RANSAC over evenly spaced seed points.
    const int seed_step = std::max(1, npts / kMaxRansacSeeds);
    double best_m = 0.0;
    double best_q = 0.0;
    int best_count = 0;
    for (int a = 0; a < npts; a += seed_step) {
        for (int b = a + 1; b < npts; b += seed_step) {
            const double dun = pts[static_cast<size_t>(b)].u - pts[static_cast<size_t>(a)].u;
            if (dun < static_cast<double>(kMinPairSeparationPx)) continue;
            const double m = (pts[static_cast<size_t>(b)].w - pts[static_cast<size_t>(a)].w) / dun;
            if (std::fabs(m) > kMaxBorderTiltTan) continue;
            const double q = pts[static_cast<size_t>(a)].w - m * pts[static_cast<size_t>(a)].u;
            int count = 0;
            for (const HitPoint& h : pts) {
                if (std::fabs(h.w - (m * h.u + q)) <= kFitInlierTolPx) ++count;
            }
            if (count > best_count) {
                best_count = count;
                best_m = m;
                best_q = q;
            }
        }
    }
    if (best_count < kMinFitInliers) return false;

    // 3) Least-squares refit on the inliers, then recount.
    double su = 0.0, sw = 0.0, suu = 0.0, suw = 0.0;
    int cnt = 0;
    for (const HitPoint& h : pts) {
        if (std::fabs(h.w - (best_m * h.u + best_q)) > kFitInlierTolPx) continue;
        su += h.u;
        sw += h.w;
        suu += h.u * h.u;
        suw += h.u * h.w;
        ++cnt;
    }
    double m = best_m;
    double q = best_q;
    const double denom = static_cast<double>(cnt) * suu - su * su;
    if (cnt >= 2 && std::fabs(denom) > 1e-6) {
        m = (static_cast<double>(cnt) * suw - su * sw) / denom;
        q = (sw - m * su) / static_cast<double>(cnt);
    }
    if (std::fabs(m) > kMaxBorderTiltTan) return false;

    std::vector<int> gaps;
    double lo = std::numeric_limits<double>::max();
    double hi = std::numeric_limits<double>::lowest();
    for (const HitPoint& h : pts) {
        if (std::fabs(h.w - (m * h.u + q)) > kFitInlierTolPx) continue;
        gaps.push_back(h.gap);
        lo = std::min(lo, h.u);
        hi = std::max(hi, h.u);
    }
    if (static_cast<int>(gaps.size()) < kMinFitInliers) return false;
    if (hi - lo < std::max(8.0, kMinFitSpanFrac * static_cast<double>(len))) return false;
    std::nth_element(gaps.begin(), gaps.begin() + static_cast<std::ptrdiff_t>(gaps.size() / 2), gaps.end());
    const int gap_med = gaps[gaps.size() / 2];

    // 4) White support: along the whole fitted span, the gutter pixels directly outside the black
    //    frame line must be white (>= kBorderExpandMinWhiteSupport of them).
    long long total = 0;
    long long white = 0;
    for (int u = u0; u < u1; u += stride) {
        const double uc = static_cast<double>(u) + 0.5;
        if (uc < lo - 0.5 || uc > hi + 0.5) continue;
        const int edge_w = edge_w_at(u);
        const int k_line = cvRound(static_cast<double>(e.sign) * ((m * uc + q) - static_cast<double>(edge_w)));
        for (int j = 0; j < kGutterProbePx; ++j) {
            const int k = k_line - gap_med - j;
            const int w_idx = (e.sign > 0) ? (edge_w + k) : (edge_w - 1 - k);
            const int x = e.horizontal ? u : w_idx;
            const int y = e.horizontal ? w_idx : u;
            if (x < 0 || y < 0 || x >= gray.cols || y >= gray.rows) continue;
            if (!blocked.empty() && in_any_rect(blocked, x, y)) continue;
            ++total;
            if (gray.ptr<uint8_t>(y)[x] >= kBorderTrimWhiteMinLuma) ++white;
        }
    }
    if (total <= 0) return false;
    if (static_cast<double>(white) / static_cast<double>(total) < kBorderExpandMinWhiteSupport) return false;

    fit.m = m;
    fit.q = q;
    fit.span_lo = static_cast<int>(std::floor(lo));
    fit.span_hi = static_cast<int>(std::ceil(hi));
    return true;
}

// What to do with one polygon edge. `split` = the border crosses the edge: the clipped end follows
// the border line and the rest of the edge is kept (2-segment corner); otherwise the whole edge is
// replaced by the border line.
struct EdgeFix {
    bool has = false;
    bool split = false;
    bool clipped_at_start = false;  // split only: the clipped end is vertex i (else vertex i + 1)
    Line2 line;
};

// Decides whether edge i of `v` is clipped by a fitted border, and how to retrace it.
bool propose_edge_fix(const cv::Mat& gray, const std::vector<cv::Point2d>& v, size_t i, double area2,
                      int width, int height, int range_px, int max_frame_px,
                      const std::vector<cv::Rect>& blocked, EdgeFix& fix) {
    const size_t n = v.size();
    const size_t j = (i + 1) % n;
    const size_t prev = (i + n - 1) % n;
    const size_t next = (j + 1) % n;

    EdgeScan e;
    if (!make_edge_scan(v, i, area2, width, height, e)) return false;

    BorderFit fit;
    if (!fit_border_line(gray, e, range_px, max_frame_px, blocked, fit)) return false;

    // Border line in page coordinates.
    Line2 L;
    if (e.horizontal) {
        L.p = cv::Point2d(0.0, fit.q);
        L.d = cv::Point2d(1.0, fit.m);
    } else {
        L.p = cv::Point2d(fit.q, 0.0);
        L.d = cv::Point2d(fit.m, 1.0);
    }

    const cv::Point2d dE = v[j] - v[i];
    // Outward offset of a point from this edge's line (positive = farther out than the edge).
    const auto outward = [&](const cv::Point2d& P) -> double {
        if (e.horizontal) {
            const double ey = v[i].y + (P.x - v[i].x) * dE.y / dE.x;
            return -static_cast<double>(e.sign) * (P.y - ey);
        }
        const double ex = v[i].x + (P.y - v[i].y) * dE.x / dE.y;
        return -static_cast<double>(e.sign) * (P.x - ex);
    };

    // Where the border meets the lines of the two adjacent edges.
    cv::Point2d Pa;
    cv::Point2d Pb;
    if (!line_intersection(L.p, L.d, v[prev], v[i] - v[prev], Pa)) return false;
    if (!line_intersection(L.p, L.d, v[j], v[next] - v[j], Pb)) return false;
    const double da = outward(Pa);
    const double db = outward(Pb);
    const bool clip_a = da > kMinExpandPx;
    const bool clip_b = db > kMinExpandPx;
    if (!clip_a && !clip_b) return false;  // the edge is not clipped (inward cases are Phase 1's job)

    fix = EdgeFix();
    fix.has = true;
    fix.line = L;
    if (clip_a && clip_b) return true;  // the border lies outside the edge everywhere: move the edge

    // Exactly one end is clipped. Look at the other one.
    const bool start_clipped = clip_a;
    const double d_other = start_clipped ? db : da;
    if (d_other >= -kMinExpandPx) return true;  // the border meets the edge there: move the edge

    // The border cuts INTO the edge at the other end (the edge runs through gutter + frame there).
    // If the fitted run reaches that end, the whole edge follows the border (the gutter end is
    // trimmed along it too); otherwise only the clipped end is retraced and the edge is split.
    const double ua = e.horizontal ? e.a.x : e.a.y;
    const double ub = e.horizontal ? e.b.x : e.b.y;
    const double len = std::fabs(ub - ua);
    const double other_u = start_clipped ? ub : ua;
    const double dist_to_fit = std::max({0.0, static_cast<double>(fit.span_lo) - other_u,
                                         other_u - static_cast<double>(fit.span_hi)});
    if (dist_to_fit <= std::max(6.0, kEndSupportFrac * len)) return true;

    cv::Point2d X;
    if (!line_intersection(L.p, L.d, v[i], dE, X)) {
        fix = EdgeFix();
        return false;
    }
    const double dE2 = dE.dot(dE);
    const double tX = (X - v[i]).dot(dE) / dE2;
    const double margin = kSplitMarginPx / std::sqrt(dE2);
    if (!(tX > margin && tX < 1.0 - margin)) {
        fix = EdgeFix();
        return false;
    }
    fix.split = true;
    fix.clipped_at_start = start_clipped;
    return true;
}

struct Seg {
    cv::Point2d p;
    cv::Point2d d;
    bool modified = false;
    size_t edge = 0;
    bool last_of_edge = true;
};

// Rebuilds the vertex list from the polygon's edge lines with the fixes applied: every vertex is the
// intersection of its two neighboring lines (vertices between untouched lines stay where they were).
// old_index[k] = the original vertex a new vertex descends from (-1 for an inserted split corner).
bool build_expanded_vertices(const std::vector<cv::Point2d>& v, const std::vector<EdgeFix>& fixes,
                             std::vector<cv::Point2d>& out, std::vector<int>& old_index) {
    const size_t n = v.size();
    std::vector<Seg> segs;
    segs.reserve(n + 2);
    for (size_t i = 0; i < n; ++i) {
        const size_t j = (i + 1) % n;
        Seg own;
        own.p = v[i];
        own.d = v[j] - v[i];
        own.edge = i;
        if (!(own.d.dot(own.d) > 1e-9)) return false;

        if (!fixes[i].has) {
            segs.push_back(own);
            continue;
        }
        Seg moved;
        moved.p = fixes[i].line.p;
        moved.d = fixes[i].line.d;
        moved.modified = true;
        moved.edge = i;
        if (!fixes[i].split) {
            segs.push_back(moved);
        } else if (fixes[i].clipped_at_start) {
            moved.last_of_edge = false;
            segs.push_back(moved);
            segs.push_back(own);
        } else {
            own.last_of_edge = false;
            segs.push_back(own);
            segs.push_back(moved);
        }
    }

    out.clear();
    old_index.clear();
    const size_t m = segs.size();
    for (size_t s = 0; s < m; ++s) {
        const Seg& A = segs[s];
        const Seg& B = segs[(s + 1) % m];
        const int old_idx = A.last_of_edge ? static_cast<int>((A.edge + 1) % n) : -1;
        if (!A.modified && !B.modified) {
            if (old_idx < 0) return false;  // cannot happen: a split always contains a moved line
            out.push_back(v[static_cast<size_t>(old_idx)]);
        } else {
            cv::Point2d pt;
            if (!line_intersection(A.p, A.d, B.p, B.d, pt)) return false;
            out.push_back(pt);
        }
        old_index.push_back(old_idx);
    }
    return out.size() >= 3;
}

// Expands the edges of polys[p] that are clipped across an angled / stepped border. The polygon is
// replaced only when every safeguard passes (otherwise the whole expansion of this panel is dropped).
void expand_panel_outward(const cv::Mat& gray, std::vector<std::vector<cv::Point>>& polys,
                          const std::vector<char>& dropped, size_t p,
                          const std::vector<cv::Rect>& bubble_rects, int width, int height,
                          int max_frame_px) {
    const std::vector<cv::Point>& poly = polys[p];
    const size_t n = poly.size();

    const int min_dim = std::max(1, std::min(width, height));
    const int range_px = cvRound(static_cast<double>(kBorderExpandMaxShiftNorm) * static_cast<double>(min_dim));
    if (range_px < kGutterMinRunPx + 2) return;

    std::vector<cv::Point2d> v(n);
    for (size_t i = 0; i < n; ++i) v[i] = cv::Point2d(poly[i].x, poly[i].y);
    const double area2 = polygon_area2(v);
    if (!(std::fabs(area2) > 1.0)) return;

    const double pre_area = std::fabs(cv::contourArea(poly));
    const double pre_signed_area = cv::contourArea(poly, true);
    if (!(pre_area > 0.0)) return;

    // ---- Inspect every axis-aligned edge of the (already inward-trimmed) polygon ------------------
    std::vector<EdgeFix> fixes(n);
    bool any = false;
    for (size_t i = 0; i < n; ++i) {
        EdgeFix fix;
        if (propose_edge_fix(gray, v, i, area2, width, height, range_px, max_frame_px, bubble_rects, fix) &&
            fix.has) {
            fixes[i] = fix;
            any = true;
        }
    }
    if (!any) return;

    // ---- Retrace: new corners = intersections of the border lines with their neighbors ------------
    std::vector<cv::Point2d> ev;
    std::vector<int> old_index;
    if (!build_expanded_vertices(v, fixes, ev, old_index)) return;

    // Safeguard 1: no vertex farther than the shift cap, none outside the page.
    const double cap = static_cast<double>(kBorderExpandMaxShiftNorm) * static_cast<double>(min_dim);
    for (size_t k = 0; k < ev.size(); ++k) {
        const cv::Point2d& pt = ev[k];
        if (!(pt.x >= 0.0 && pt.x <= static_cast<double>(width) && pt.y >= 0.0 &&
              pt.y <= static_cast<double>(height))) {
            return;
        }
        if (old_index[k] >= 0) {
            const cv::Point2d dv = pt - v[static_cast<size_t>(old_index[k])];
            if (std::sqrt(dv.dot(dv)) > cap) return;
        }
    }

    std::vector<cv::Point> expanded;
    if (!finalize_polygon(ev, width, height, expanded)) return;

    // Safeguard 2: bounded growth, same winding, still a simple polygon.
    const double new_area = std::fabs(cv::contourArea(expanded));
    const double new_signed_area = cv::contourArea(expanded, true);
    if (!(new_area > 0.0)) return;
    if (new_area > kBorderExpandMaxAreaGrowth * pre_area) return;
    if (new_area < kBorderTrimMinKeepAreaRatio * pre_area) return;
    if ((new_signed_area > 0.0) != (pre_signed_area > 0.0)) return;  // winding flipped
    if (!polygon_is_simple(expanded)) return;

    Polygon norm;
    normalize_polygon(expanded, width, height, norm);
    float bx = 0.0f, by = 0.0f, bw = 0.0f, bh = 0.0f;
    if (!(norm.size() >= 3 && polygon_bounds(norm, bx, by, bw, bh) &&
          is_valid_panel_bounds(bx, by, bw, bh))) {
        return;
    }
    if (!keeps_bubble_coverage(bubble_rects, poly, expanded)) return;

    // Safeguard 3: never crowd or overlap a neighboring panel more than before.
    const int clear_px = gutter_clear_px(width, height);
    const long long contact_after = neighbor_contact_px(polys, dropped, p, expanded, clear_px, width, height);
    const long long contact_before = neighbor_contact_px(polys, dropped, p, poly, clear_px, width, height);
    if (contact_after > contact_before) return;

    polys[p] = std::move(expanded);
}

}  // namespace

void trim_panel_border_outlines(const cv::Mat& rgba_frame,
                                std::vector<std::vector<cv::Point>>& polys,
                                const std::vector<char>& dropped,
                                const std::vector<BubbleMask>& bubbles,
                                const std::vector<int>& owner_panel,
                                int width, int height) {
    if (width <= 0 || height <= 0) return;
    if (rgba_frame.empty() || rgba_frame.type() != CV_8UC4 || rgba_frame.cols != width ||
        rgba_frame.rows != height) {
        return;
    }

    const auto is_active = [&](size_t p) {
        return !(p < dropped.size() && dropped[p]) && polys[p].size() >= 3;
    };

    bool any_active = false;
    for (size_t p = 0; p < polys.size() && !any_active; ++p) any_active = is_active(p);
    if (!any_active) return;

    // One grayscale conversion for the whole call.
    cv::Mat gray;
    cv::cvtColor(rgba_frame, gray, cv::COLOR_RGBA2GRAY);

    const int max_frame_px = std::max(
            1, cvRound(static_cast<double>(kBorderTrimMaxFrameNorm) *
                       static_cast<double>(std::min(width, height))));

    std::vector<std::vector<cv::Rect>> panel_bubbles;
    collect_panel_bubble_rects(polys.size(), bubbles, owner_panel, width, height, panel_bubbles);

    // Phase 1 (inward) runs for every panel first, so Phase 2 measures neighbor contact against
    // already-trimmed outlines.
    for (size_t p = 0; p < polys.size(); ++p) {
        if (!is_active(p)) continue;
        trim_panel_inward(gray, polys, p, panel_bubbles[p], width, height, max_frame_px);
    }

    // Phase 2 (outward retracing of clipped borders): only runs when the page has diagonal edges,
    // keeping standard rectangular pages strictly inward-trimmed.
    if (count_page_diagonal_edges(polys, width, height) > 0) {
        for (size_t p = 0; p < polys.size(); ++p) {
            if (!is_active(p)) continue;
            expand_panel_outward(gray, polys, dropped, p, panel_bubbles[p], width, height, max_frame_px);
        }
    }
}

}  // namespace panelshift::internal
