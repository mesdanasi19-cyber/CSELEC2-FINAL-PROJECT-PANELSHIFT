#include "panel_irregular_order.h"

#include <opencv2/imgproc.hpp>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <limits>
#include <utility>
#include <vector>

#include "panelshift_internal.h"
#include "panel_layout_align.h"
#include "panel_overlap_carve.h"

namespace panelshift {
    namespace internal {
        namespace {

            using PixelPoly = std::vector<cv::Point>;

// ---- Tunables -------------------------------------------------------------------
// An L-shape's inscribed rectangle must cover at least this share of the polygon.
            constexpr double kInscribedMinAreaRatio = 0.35;
// Light carve: a proxy may lose most of its area, it only has to keep a body.
            constexpr double kProxyCarveMinKeepRatio = 0.15;
// Ignore bounding-box overlaps smaller than this share of the smaller proxy.
            constexpr double kProxyOverlapMinFrac = 0.01;
// Long edge of the raster used for the inscribed-rectangle search.
            constexpr int kInscribedRasterMaxEdge = 512;
// Smallest proxy side, in page pixels.
            constexpr int kMinProxySidePx = 2;

// ---- Adapters to existing project helpers -----------------------------------------

// panel_layout_align.h
            inline bool has_diagonal_edge(const PixelPoly& poly, int width, int height) {
                return polygon_has_diagonal_edge(poly, width, height);
            }

// panel_overlap_carve.h: largest axis-aligned rectangle of non-zero pixels in an 8-bit mask.
            inline bool inscribed_rect_in_mask(const cv::Mat& mask, cv::Rect& out) {
                return largest_inscribed_rect(mask, out);
            }

// panel_overlap_carve.h: removes `cutter` from `victim` in place; false on failure.
            inline bool carve_proxy(PixelPoly& victim, const PixelPoly& cutter, int width, int height,
                                    double min_keep_ratio) {
                std::vector<PixelPoly> pair{victim, cutter};
                const std::vector<size_t> cutters{1};
                if (!carve_panel_against(pair, 0, cutters, /*gap_pad=*/0, cv::Mat(), width, height,
                                         min_keep_ratio)) {
                    return false;
                }
                victim = std::move(pair[0]);
                return true;
            }

// panelshift_internal.h: true when one panel is an intentional inset of the other.
            inline bool is_inset_pair(const PixelPoly& a, const PixelPoly& b) {
                return is_inset_panel_pair(a, b) || is_inset_panel_pair(b, a);
            }

// ---- Local geometry ---------------------------------------------------------------

struct Bounds {
    int x0 = 0, y0 = 0, x1 = 0, y1 = 0;
};

bool bounds_of(const PixelPoly& poly, Bounds& b) {
    if (poly.empty()) return false;
    b.x0 = b.y0 = std::numeric_limits<int>::max();
    b.x1 = b.y1 = std::numeric_limits<int>::min();
    for (const cv::Point& v : poly) {
        b.x0 = std::min(b.x0, v.x);
        b.y0 = std::min(b.y0, v.y);
        b.x1 = std::max(b.x1, v.x);
        b.y1 = std::max(b.y1, v.y);
    }
    return b.x1 > b.x0 && b.y1 > b.y0;
}

PixelPoly rect_poly(int x0, int y0, int x1, int y1) {
    return PixelPoly{{x0, y0}, {x1, y0}, {x1, y1}, {x0, y1}};
}

double poly_area(const PixelPoly& poly) {
    return poly.size() >= 3 ? std::abs(cv::contourArea(poly)) : 0.0;
}

bool proxy_is_valid(const PixelPoly& poly, int width, int height) {
    Bounds b;
    if (poly.size() < 3 || !bounds_of(poly, b)) return false;
    if (b.x1 - b.x0 < kMinProxySidePx || b.y1 - b.y0 < kMinProxySidePx) return false;
    const float fx0 = clamp01(static_cast<float>(b.x0) / static_cast<float>(width));
    const float fy0 = clamp01(static_cast<float>(b.y0) / static_cast<float>(height));
    const float fx1 = clamp01(static_cast<float>(b.x1) / static_cast<float>(width));
    const float fy1 = clamp01(static_cast<float>(b.y1) / static_cast<float>(height));
    return is_valid_panel_bounds(fx0, fy0, fx1 - fx0, fy1 - fy0);
}

// Diagonal panels: every edge is assigned to the side (left / top / right / bottom) its
// outward normal mostly faces, and that side's wall is placed at the length-weighted mean
// position of its edges. A slanted gutter wall thus lands at its midpoint, the same
// line the neighbour across the gutter snaps to from the other side, so the two proxies
// no longer overlap.
bool snap_diagonal_proxy(const PixelPoly& poly, int width, int height, PixelPoly& out) {
    const size_t n = poly.size();
    if (n < 3) return false;

    double area2 = 0.0;
    for (size_t i = 0; i < n; ++i) {
        const cv::Point& a = poly[i];
        const cv::Point& b = poly[(i + 1) % n];
        area2 += static_cast<double>(a.x) * b.y - static_cast<double>(b.x) * a.y;
    }
    if (std::abs(area2) < 1e-6) return false;
    // Outward normal of edge (dx, dy) is s * (dy, -dx) for either winding.
    const double s = area2 > 0.0 ? 1.0 : -1.0;

    enum { kLeft = 0, kTop = 1, kRight = 2, kBottom = 3 };
    double sum[4] = {0.0, 0.0, 0.0, 0.0};
    double weight[4] = {0.0, 0.0, 0.0, 0.0};
    for (size_t i = 0; i < n; ++i) {
        const cv::Point& a = poly[i];
        const cv::Point& b = poly[(i + 1) % n];
        const double dx = static_cast<double>(b.x - a.x);
        const double dy = static_cast<double>(b.y - a.y);
        const double len = std::hypot(dx, dy);
        if (len < 1e-9) continue;
        const double nx = s * dy;
        const double ny = -s * dx;
        int side;
        double coord;
        if (std::abs(nx) >= std::abs(ny)) {
            side = nx < 0.0 ? kLeft : kRight;
            coord = 0.5 * (a.x + b.x);
        } else {
            side = ny < 0.0 ? kTop : kBottom;
            coord = 0.5 * (a.y + b.y);
        }
        sum[side] += coord * len;
        weight[side] += len;
    }

    Bounds bb;
    if (!bounds_of(poly, bb)) return false;
    const int fallback[4] = {bb.x0, bb.y0, bb.x1, bb.y1};
    int wall[4];
    for (int k = 0; k < 4; ++k) {
        wall[k] = weight[k] > 0.0 ? cvRound(sum[k] / weight[k]) : fallback[k];
    }
    wall[kLeft] = std::clamp(wall[kLeft], 0, width);
    wall[kRight] = std::clamp(wall[kRight], 0, width);
    wall[kTop] = std::clamp(wall[kTop], 0, height);
    wall[kBottom] = std::clamp(wall[kBottom], 0, height);

    if (wall[kRight] - wall[kLeft] < kMinProxySidePx ||
        wall[kBottom] - wall[kTop] < kMinProxySidePx) {
        return false;
    }
    out = rect_poly(wall[kLeft], wall[kTop], wall[kRight], wall[kBottom]);
    return true;
}

// Orthogonal L-shaped / stepped / carved panels: the largest inscribed rectangle is the
// panel's main body; its box no longer spans the cut-out.
bool inscribed_body_proxy(const PixelPoly& poly, int width, int height, PixelPoly& out) {
    Bounds bb;
    if (!bounds_of(poly, bb)) return false;
    const int bw = bb.x1 - bb.x0;
    const int bh = bb.y1 - bb.y0;
    if (bw < kMinProxySidePx || bh < kMinProxySidePx) return false;

    const double scale =
            std::min(1.0, static_cast<double>(kInscribedRasterMaxEdge) / std::max(bw, bh));
    const int gw = std::max(1, static_cast<int>(std::ceil(bw * scale)));
    const int gh = std::max(1, static_cast<int>(std::ceil(bh * scale)));

    constexpr int kShift = 4;
    const double fixed = scale * static_cast<double>(1 << kShift);
    std::vector<cv::Point> pts;
    pts.reserve(poly.size());
    for (const cv::Point& v : poly) {
        pts.emplace_back(cvRound((v.x - bb.x0) * fixed), cvRound((v.y - bb.y0) * fixed));
    }
    cv::Mat mask = cv::Mat::zeros(gh, gw, CV_8U);
    const cv::Point* data = pts.data();
    const int npts = static_cast<int>(pts.size());
    cv::fillPoly(mask, &data, &npts, 1, cv::Scalar(255), cv::LINE_8, kShift);

    cv::Rect r;
    if (!inscribed_rect_in_mask(mask, r) || r.width <= 0 || r.height <= 0) return false;

    const int x0 = std::clamp(bb.x0 + cvRound(r.x / scale), bb.x0, bb.x1);
    const int y0 = std::clamp(bb.y0 + cvRound(r.y / scale), bb.y0, bb.y1);
    const int x1 = std::clamp(bb.x0 + cvRound((r.x + r.width) / scale), bb.x0, bb.x1);
    const int y1 = std::clamp(bb.y0 + cvRound((r.y + r.height) / scale), bb.y0, bb.y1);
    if (x1 - x0 < kMinProxySidePx || y1 - y0 < kMinProxySidePx) return false;

    const double area = poly_area(poly);
    const double rect_area = static_cast<double>(x1 - x0) * static_cast<double>(y1 - y0);
    if (area <= 0.0 || rect_area < kInscribedMinAreaRatio * area) return false;

    out = rect_poly(std::clamp(x0, 0, width), std::clamp(y0, 0, height),
                    std::clamp(x1, 0, width), std::clamp(y1, 0, height));
    return true;
}

}  // namespace

void build_regularized_order_polys(const std::vector<std::vector<cv::Point>>& final_polys,
                                   int width, int height,
                                   std::vector<std::vector<cv::Point>>& out_order_polys) {
    out_order_polys = final_polys;
    if (width <= 0 || height <= 0) return;

    const size_t n = final_polys.size();
    std::vector<char> changed(n, 0);
    bool any_changed = false;

    // 1. Per-panel proxy normalization.
    for (size_t i = 0; i < n; ++i) {
        const PixelPoly& src = final_polys[i];
        if (src.size() < 3) continue;

        PixelPoly proxy;
        bool ok = false;
        if (has_diagonal_edge(src, width, height)) {
            ok = snap_diagonal_proxy(src, width, height, proxy);
        } else if (src.size() > 4) {
            ok = inscribed_body_proxy(src, width, height, proxy);
        } else {
            continue;  // 4-vertex axis-aligned: untouched.
        }

        if (ok && proxy_is_valid(proxy, width, height)) {
            out_order_polys[i] = std::move(proxy);
            changed[i] = 1;
            any_changed = true;
        }
    }
    if (!any_changed) return;  // Pure axis-aligned rectangle page: exact no-op.

    // 2. Non-destructive proxy overlap cleanup. Only pairs involving a changed proxy are
    //    touched, so untouched rectangles keep their original boxes.
    for (size_t i = 0; i < n; ++i) {
        for (size_t j = i + 1; j < n; ++j) {
            if (!changed[i] && !changed[j]) continue;
            PixelPoly& pi = out_order_polys[i];
            PixelPoly& pj = out_order_polys[j];
            if (pi.size() < 3 || pj.size() < 3) continue;

            Bounds bi, bj;
            if (!bounds_of(pi, bi) || !bounds_of(pj, bj)) continue;
            const int ix = std::min(bi.x1, bj.x1) - std::max(bi.x0, bj.x0);
            const int iy = std::min(bi.y1, bj.y1) - std::max(bi.y0, bj.y0);
            if (ix <= 0 || iy <= 0) continue;

            const double ai = poly_area(pi);
            const double aj = poly_area(pj);
            const double inter = static_cast<double>(ix) * static_cast<double>(iy);
            if (inter < kProxyOverlapMinFrac * std::min(ai, aj)) continue;

            // True insets are judged on the real outlines, not on the proxies.
            if (is_inset_pair(final_polys[i], final_polys[j])) continue;

            const size_t victim = ai <= aj ? i : j;
            const size_t cutter = victim == i ? j : i;
            PixelPoly backup = out_order_polys[victim];
            const bool ok = carve_proxy(out_order_polys[victim], out_order_polys[cutter], width,
                                        height, kProxyCarveMinKeepRatio);
            if (!ok || !proxy_is_valid(out_order_polys[victim], width, height)) {
                out_order_polys[victim] = std::move(backup);
            } else {
                // If carving turned the proxy into an L-shape, collapse it back to a 4-side box.
                PixelPoly body;
                if (out_order_polys[victim].size() > 4 &&
                    inscribed_body_proxy(out_order_polys[victim], width, height, body) &&
                    proxy_is_valid(body, width, height)) {
                    out_order_polys[victim] = std::move(body);
                }
                changed[victim] = 1;
            }
        }
    }

    // 3. Final guard: any proxy that is not a valid panel reverts to its real outline.
    for (size_t i = 0; i < n; ++i) {
        if (changed[i] && !proxy_is_valid(out_order_polys[i], width, height)) {
            out_order_polys[i] = final_polys[i];
        }
    }
}

}  // namespace internal
}  // namespace panelshift
