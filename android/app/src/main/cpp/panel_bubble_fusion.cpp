#include "panel_bubble_fusion.h"

#include "panel_layout_align.h"
#include "panel_overlap_carve.h"
#include <android/log.h>

#define LOG_TAG "PanelShiftYolo"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
namespace panelshift::internal {

namespace {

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

}  // namespace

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

// ---- Speech-bubble extrusion by full-wall line shifting ------------------------------------
//
// A wall that an owned bubble protrudes past is replaced by a whole shifted line L_new that touches
// the farthest bubble point; every vertex of the polygon is then re-computed as the intersection of
// its two adjacent (shifted or original) walls. Nothing is rasterised, so partial-wall contour
// simplification (stair-steps, bevels) cannot occur. L_new is never pulled back at a neighbour:
// overlapping a neighbouring panel to enclose an owned bubble is allowed.
//
// Winding convention: "CCW" below means a positive shoelace sum (polygon_area2 > 0, the convention of
// the original code in y-down page pixels); the outward unit normal of an edge with tangent t is
// n_out = (t.y, -t.x).

namespace {

    constexpr double kLsDegToRad = 3.14159265358979323846 / 180.0;
    constexpr double kLsBorderNx[4] = {-1.0, 1.0, 0.0, 0.0};  // x = 0, x = width, y = 0, y = height
    constexpr double kLsBorderNy[4] = {0.0, 0.0, -1.0, 1.0};

    struct EdgeFrame {
        cv::Point2d a;
        cv::Point2d b;
        cv::Point2d t;
        cv::Point2d n;
        double len = 0.0;
        bool valid = false;
        bool outer = false;
    };

    struct EdgeProtrusion {
        bool hit = false;
        double d_max = 0.0;
        cv::Point2d v_max;
        std::vector<cv::Point2d> pts;
        double u_lo = 0.0;
        double u_hi = 0.0;
    };

    struct ShiftLine {
        cv::Point2d p;
        cv::Point2d t;
    };

    struct FacingEdge {
        cv::Point2d na;
        cv::Point2d nb;
        cv::Point2d t;
        double span;
        bool protruded;
    };

    struct TangentChoice {
        cv::Point2d t;
        int tier = 0;
        bool ready = false;
    };

    bool prepare_ccw_polygon(const std::vector<cv::Point>& base_poly, const cv::Rect& fallback_box,
                             std::vector<cv::Point2d>& P) {
        P.clear();
        if (base_poly.size() >= 3) {
            P.reserve(base_poly.size());
            for (const cv::Point& pt : base_poly) {
                const cv::Point2d v(pt.x, pt.y);
                if (!P.empty() && P.back() == v) continue;
                P.push_back(v);
            }
            while (P.size() > 1 && P.front() == P.back()) P.pop_back();
        } else if (!fallback_box.empty()) {
            P = {cv::Point2d(fallback_box.x, fallback_box.y),
                 cv::Point2d(fallback_box.x + fallback_box.width, fallback_box.y),
                 cv::Point2d(fallback_box.x + fallback_box.width, fallback_box.y + fallback_box.height),
                 cv::Point2d(fallback_box.x, fallback_box.y + fallback_box.height)};
        }
        if (P.size() < 3) return false;
        const double area2 = polygon_area2(P);
        if (std::fabs(area2) < 2.0) return false;
        if (area2 < 0.0) std::reverse(P.begin(), P.end());
        return true;
    }

    void build_edge_frames(const std::vector<cv::Point2d>& P, std::vector<EdgeFrame>& F) {
        const size_t n = P.size();
        F.assign(n, EdgeFrame());
        for (size_t e = 0; e < n; ++e) {
            EdgeFrame& fe = F[e];
            fe.a = P[e];
            fe.b = P[(e + 1) % n];
            const cv::Point2d ab = fe.b - fe.a;
            fe.len = std::sqrt(ab.dot(ab));
            if (!(fe.len > 1.0)) continue;
            fe.valid = true;
            fe.t = cv::Point2d(ab.x / fe.len, ab.y / fe.len);
            fe.n = cv::Point2d(fe.t.y, -fe.t.x);
            double beyond = -std::numeric_limits<double>::infinity();
            for (const cv::Point2d& v : P) beyond = std::max(beyond, (v - fe.a).dot(fe.n));
            fe.outer = beyond <= kExtensionOuterSideTolPx;
        }
    }

    void reset_protrusion(EdgeProtrusion& pr, const EdgeFrame& fe) {
        pr = EdgeProtrusion();
        pr.u_lo = 0.0;
        pr.u_hi = fe.len;
    }

    // Edge Case #1: protrusion is the scalar projection d = (v - p0) . n_out of the bubble points on
    // each wall's own outward normal (never a distance from the panel centre). For every protruded
    // wall the farthest point v_max and the set of points past the wall are recorded.
    void measure_protrusions(const std::vector<EdgeFrame>& F, const std::vector<BubbleCover>& covers,
                             std::vector<EdgeProtrusion>& prot) {
        const size_t n = F.size();
        prot.assign(n, EdgeProtrusion());
        for (size_t e = 0; e < n; ++e) {
            const EdgeFrame& fe = F[e];
            EdgeProtrusion& pr = prot[e];
            reset_protrusion(pr, fe);
            if (!fe.valid) continue;
            for (const BubbleCover& c : covers) {
                double d_core = -std::numeric_limits<double>::infinity();
                double u_min = std::numeric_limits<double>::infinity();
                double u_max = -std::numeric_limits<double>::infinity();
                for (const cv::Point2d& q : c.core) {
                    const cv::Point2d v = q - fe.a;
                    d_core = std::max(d_core, v.dot(fe.n));
                    const double u = v.dot(fe.t);
                    u_min = std::min(u_min, u);
                    u_max = std::max(u_max, u);
                }
                if (!(d_core > kProtrudeMinPx)) continue;
                if (!(u_max >= -kExtensionSpanSlack * fe.len &&
                      u_min <= (1.0 + kExtensionSpanSlack) * fe.len)) {
                    continue;
                }
                pr.hit = true;
                pr.u_lo = std::min(pr.u_lo, u_min);
                pr.u_hi = std::max(pr.u_hi, u_max);
                for (const cv::Point2d& q : c.padded) {
                    const double d = (q - fe.a).dot(fe.n);
                    if (!(d > 0.0)) continue;
                    pr.pts.push_back(q);
                    if (d > pr.d_max) {
                        pr.d_max = d;
                        pr.v_max = q;
                    }
                }
            }
            if (pr.pts.empty()) pr.hit = false;
        }
    }

    double signed_distance_to_polygon(const std::vector<cv::Point2d>& X, const cv::Point2d& q) {
        const size_t m = X.size();
        bool inside = false;
        double best = std::numeric_limits<double>::infinity();
        for (size_t i = 0, j = m - 1; i < m; j = i++) {
            const cv::Point2d& a = X[j];
            const cv::Point2d& b = X[i];
            if (((a.y > q.y) != (b.y > q.y)) &&
                (q.x < (b.x - a.x) * (q.y - a.y) / (b.y - a.y) + a.x)) {
                inside = !inside;
            }
            const cv::Point2d ab = b - a;
            const double l2 = ab.dot(ab);
            double s = l2 > 1e-12 ? (q - a).dot(ab) / l2 : 0.0;
            s = std::max(0.0, std::min(1.0, s));
            const cv::Point2d d = q - cv::Point2d(a.x + s * ab.x, a.y + s * ab.y);
            best = std::min(best, std::sqrt(d.dot(d)));
        }
        return inside ? best : -best;
    }

    double cross3(const cv::Point2d& o, const cv::Point2d& a, const cv::Point2d& b) {
        return (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x);
    }

    bool segments_properly_cross(const cv::Point2d& a, const cv::Point2d& b, const cv::Point2d& c,
                                 const cv::Point2d& d) {
        const double d1 = cross3(c, d, a);
        const double d2 = cross3(c, d, b);
        const double d3 = cross3(a, b, c);
        const double d4 = cross3(a, b, d);
        return ((d1 > 0.0 && d2 < 0.0) || (d1 < 0.0 && d2 > 0.0)) &&
               ((d3 > 0.0 && d4 < 0.0) || (d3 < 0.0 && d4 > 0.0));
    }

    bool polygon_is_simple(const std::vector<cv::Point2d>& X) {
        const size_t n = X.size();
        for (size_t i = 0; i < n; ++i) {
            for (size_t j = i + 2; j < n; ++j) {
                if (i == 0 && j == n - 1) continue;
                if (segments_properly_cross(X[i], X[(i + 1) % n], X[j], X[(j + 1) % n])) return false;
            }
        }
        return true;
    }

    // Edge Case #3 validation: CCW, non-self-intersecting, no reversed edge, not smaller than the base,
    // still containing every base vertex. `bad` marks the edges to demote to axis projection.
    bool shifted_polygon_ok(const std::vector<cv::Point2d>& X, const std::vector<cv::Point2d>& P,
                            const std::vector<EdgeFrame>& F, std::vector<char>& bad) {
        const size_t n = X.size();
        std::fill(bad.begin(), bad.end(), static_cast<char>(0));
        bool ok = true;
        for (size_t e = 0; e < n; ++e) {
            const cv::Point2d d = X[(e + 1) % n] - X[e];
            if (F[e].valid && d.dot(F[e].t) < -0.5) {
                ok = false;
                bad[e] = 1;
                bad[(e + 1) % n] = 1;
                bad[(e + n - 1) % n] = 1;
            }
        }
        if (!(polygon_area2(X) > 0.0)) ok = false;
        if (polygon_area2(X) < polygon_area2(P) - 2.0) ok = false;
        if (ok && !polygon_is_simple(X)) ok = false;
        if (ok) {
            for (const cv::Point2d& v : P) {
                if (signed_distance_to_polygon(X, v) < -kBubbleCoverTolPx - 0.5) {
                    ok = false;
                    break;
                }
            }
        }
        return ok;
    }

    bool edge_is_protruded(const cv::Point2d& na, const cv::Point2d& nb,
                           const std::vector<ProtrudedSegment>* segs, double dist_tol) {
        if (segs == nullptr) return false;
        const cv::Point2d e = nb - na;
        const double elen = std::sqrt(e.dot(e));
        if (!(elen > 1e-9)) return false;
        const double sin_tol = std::sin(kProtrudedMatchMaxDeg * kLsDegToRad);
        const cv::Point2d mid(0.5 * (na.x + nb.x), 0.5 * (na.y + nb.y));
        for (const ProtrudedSegment& sg : *segs) {
            const cv::Point2d s = sg.b - sg.a;
            const double slen = std::sqrt(s.dot(s));
            if (!(slen > 1e-9)) continue;
            if (std::fabs(e.x * s.y - e.y * s.x) / (elen * slen) > sin_tol) continue;
            if (std::fabs(s.x * (mid.y - sg.a.y) - s.y * (mid.x - sg.a.x)) / slen > dist_tol) continue;
            const double ua = (na - sg.a).dot(s) / slen;
            const double ub = (nb - sg.a).dot(s) / slen;
            const double overlap = std::min(std::max(ua, ub), slen) - std::max(std::min(ua, ub), 0.0);
            if (overlap >= 0.5 * std::min(elen, slen)) return true;
        }
        return false;
    }

}  // namespace

    void bubble_cover_hull(const BubbleMask& bm, int width, int height, BubbleCover& out) {
        out.core.clear();
        out.padded.clear();
        if (width <= 0 || height <= 0) return;
        const double page_w = static_cast<double>(width);
        const double page_h = static_cast<double>(height);
        const double sx = page_w / static_cast<double>(kProtoSize);
        const double sy = page_h / static_cast<double>(kProtoSize);
        const auto to_page = [&](double gx, double gy) {
            return cv::Point2f(static_cast<float>(std::max(0.0, std::min(page_w, gx * sx))),
                               static_cast<float>(std::max(0.0, std::min(page_h, gy * sy))));
        };

        std::vector<cv::Point2f> cloud;
        if (!bm.mask160.empty() && bm.mask160.type() == CV_8U && bm.mask160.rows == kProtoSize &&
            bm.mask160.cols == kProtoSize) {
            cv::Mat bin;
            cv::threshold(bm.mask160, bin, 0.0, 255.0, cv::THRESH_BINARY);
            std::vector<std::vector<cv::Point>> contours;
            cv::findContours(bin, contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE);
            for (const std::vector<cv::Point>& cnt : contours) {
                for (const cv::Point& p : cnt) {
                    // all four corners of the pixel cell, so the hull encloses whole pixels
                    cloud.push_back(to_page(p.x, p.y));
                    cloud.push_back(to_page(p.x + 1.0, p.y));
                    cloud.push_back(to_page(p.x, p.y + 1.0));
                    cloud.push_back(to_page(p.x + 1.0, p.y + 1.0));
                }
            }
        }
        if (cloud.empty()) {
            const cv::Rect r = scaled_box_rect(bm.box640, width, height, 0, 0);
            if (r.empty()) return;
            cloud = {cv::Point2f(static_cast<float>(r.x), static_cast<float>(r.y)),
                     cv::Point2f(static_cast<float>(r.x + r.width), static_cast<float>(r.y)),
                     cv::Point2f(static_cast<float>(r.x + r.width), static_cast<float>(r.y + r.height)),
                     cv::Point2f(static_cast<float>(r.x), static_cast<float>(r.y + r.height))};
        }

        std::vector<cv::Point2f> hull;
        cv::convexHull(cloud, hull);
        if (hull.size() < 3) return;
        out.core.reserve(hull.size());
        for (const cv::Point2f& h : hull) out.core.push_back(cv::Point2d(h.x, h.y));

        const float pad_x = static_cast<float>(std::max(4, width / 150));
        const float pad_y = static_cast<float>(std::max(4, height / 150));
        std::vector<cv::Point2f> inflated;
        inflated.reserve(hull.size() * 4);
        for (const cv::Point2f& h : hull) {
            for (int k = 0; k < 4; ++k) {
                const float dx = (k & 1) ? pad_x : -pad_x;
                const float dy = (k & 2) ? pad_y : -pad_y;
                inflated.push_back(cv::Point2f(
                        std::max(0.0f, std::min(static_cast<float>(page_w), h.x + dx)),
                        std::max(0.0f, std::min(static_cast<float>(page_h), h.y + dy))));
            }
        }
        std::vector<cv::Point2f> hull_padded;
        cv::convexHull(inflated, hull_padded);
        out.padded.reserve(hull_padded.size());
        for (const cv::Point2f& h : hull_padded) out.padded.push_back(cv::Point2d(h.x, h.y));
    }

    void compute_protruded_segments(const std::vector<cv::Point>& base_poly,
                                    const std::vector<const BubbleMask*>& owned_bubbles,
                                    int width, int height, std::vector<ProtrudedSegment>& out) {
        out.clear();
        if (owned_bubbles.empty() || width <= 0 || height <= 0) return;

        std::vector<cv::Point2d> P;
        if (!prepare_ccw_polygon(base_poly, cv::Rect(), P)) return;
        std::vector<EdgeFrame> F;
        build_edge_frames(P, F);

        std::vector<BubbleCover> covers;
        covers.reserve(owned_bubbles.size());
        for (const BubbleMask* bm : owned_bubbles) {
            if (bm == nullptr) continue;
            BubbleCover c;
            bubble_cover_hull(*bm, width, height, c);
            if (!c.padded.empty()) covers.push_back(std::move(c));
        }
        std::vector<EdgeProtrusion> prot;
        measure_protrusions(F, covers, prot);

        const size_t n = P.size();
        const double slant_cos_floor = std::cos(45.0 * kLsDegToRad);
        for (size_t e = 0; e < n; ++e) {
            if (!F[e].valid) continue;
            bool flag = prot[e].hit;
            if (!flag) {
                // already slanted relative to the most opposite wall (kept off axis-aligned walls so
                // a clean wall remains usable as a parallel reference for neighbours)
                size_t opp = n;
                double best = 1.0;
                for (size_t o = 0; o < n; ++o) {
                    if (o == e || !F[o].valid) continue;
                    const double dt = F[e].t.dot(F[o].t);
                    if (dt < best) {
                        best = dt;
                        opp = o;
                    }
                }
                if (opp != n && best <= -slant_cos_floor) {
                    const double ang = std::acos(std::max(-1.0, std::min(1.0, -best))) / kLsDegToRad;
                    if (ang > kProtrudedSlantMinDeg &&
                        !is_axis_aligned_edge(F[e].a, F[e].b, width, height)) {
                        flag = true;
                    }
                }
            }
            if (flag) out.push_back(ProtrudedSegment{F[e].a, F[e].b});
        }
    }

    // Update signature:
    bool extrude_bubble_sides(const std::vector<cv::Point>& base_poly, const cv::Rect& fallback_box,
                              const std::vector<BubbleCover>& covers,
                              const std::vector<NeighborPanel>& neighbors, int width, int height,
                              std::vector<cv::Point>& out_poly,
                              std::vector<ProtrudedSegment>* out_shifted,
                              bool skip_page_snap) {
        out_poly.clear();
        if (out_shifted != nullptr) out_shifted->clear();

        std::vector<cv::Point2d> P;
        if (!prepare_ccw_polygon(base_poly, fallback_box, P)) return false;
        const size_t n = P.size();
        const double page_w = static_cast<double>(width);
        const double page_h = static_cast<double>(height);
        const double dim = static_cast<double>(std::min(width, height));
        const double cos_parallel = std::cos(kExtensionNeighborParallelMaxDeg * kLsDegToRad);
        const double cos_screen = std::cos(kExtensionScreenParallelMaxDeg * kLsDegToRad);
        const double match_tol = std::max(3.0, kProtrudedMatchTolNorm * dim);
        const double min_neighbor_edge = kExtensionMinSideNorm * dim;

        std::vector<EdgeFrame> F;
        build_edge_frames(P, F);
        std::vector<EdgeProtrusion> prot;
        measure_protrusions(F, covers, prot);

        // Edge Case #3: stepped / L-shaped polygons (> 4 vertices) only shift outer perimeter walls.
        std::vector<char> flagged(n, 0);
        for (size_t e = 0; e < n; ++e) {
            if (!prot[e].hit) continue;
            if (n > 4 && !F[e].outer) {
                reset_protrusion(prot[e], F[e]);
                continue;
            }
            flagged[e] = 1;
        }

        // Allowed vertex region: bbox(union(base polygon, owned bubbles)) + margin, inside the page.
        double bx0 = P[0].x, by0 = P[0].y, bx1 = P[0].x, by1 = P[0].y;
        for (const cv::Point2d& v : P) {
            bx0 = std::min(bx0, v.x); by0 = std::min(by0, v.y);
            bx1 = std::max(bx1, v.x); by1 = std::max(by1, v.y);
        }
        for (const BubbleCover& c : covers) {
            for (const cv::Point2d& v : c.padded) {
                bx0 = std::min(bx0, v.x); by0 = std::min(by0, v.y);
                bx1 = std::max(bx1, v.x); by1 = std::max(by1, v.y);
            }
        }
        bx0 = std::max(0.0, bx0 - kExtensionBoundsMarginPx);
        by0 = std::max(0.0, by0 - kExtensionBoundsMarginPx);
        bx1 = std::min(page_w, bx1 + kExtensionBoundsMarginPx);
        by1 = std::min(page_h, by1 + kExtensionBoundsMarginPx);
        // Plain quads may legitimately tilt (Tier 1 / 2) past the bubble's bbox at the far end of a
        // wall, so only stepped polygons (> 4 vertices, Edge Case #3) are held to the tight bbox.
        const double vx0 = n > 4 ? bx0 : 0.0;
        const double vy0 = n > 4 ? by0 : 0.0;
        const double vx1 = n > 4 ? bx1 : page_w;
        const double vy1 = n > 4 ? by1 : page_h;

        // ---- 3-tier orientation of L_new ------------------------------------------------------
        std::vector<FacingEdge> facing;
        const auto collect_facing = [&](size_t e) {
            facing.clear();
            const EdgeFrame& fe = F[e];
            const EdgeProtrusion& pr = prot[e];
            for (const NeighborPanel& nbp : neighbors) {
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
                    if (fe.n.dot(n_nb) > -cos_parallel) continue;
                    const cv::Point2d mid(0.5 * (pa.x + pb.x), 0.5 * (pa.y + pb.y));
                    if ((mid - fe.a).dot(fe.n) <= -kExtensionOuterSideTolPx) continue;
                    const double ua = (pa - fe.a).dot(fe.t);
                    const double ub = (pb - fe.a).dot(fe.t);
                    const double n_lo = std::min(ua, ub);
                    const double n_hi = std::max(ua, ub);
                    const double overlap = std::min(n_hi, pr.u_hi) - std::max(n_lo, pr.u_lo);
                    const double shorter = std::min(pr.u_hi - pr.u_lo, n_hi - n_lo);
                    if (!(shorter > 1.0) || !(overlap >= kExtensionNeighborMinSpan * shorter)) continue;
                    facing.push_back(FacingEdge{pa, pb, t_nb, overlap,
                                                edge_is_protruded(pa, pb, nbp.protruded, match_tol)});
                }
            }
        };

        std::vector<TangentChoice> choice(n);
        const auto resolve_tangent = [&](size_t e) -> const TangentChoice& {
            TangentChoice& ch = choice[e];
            if (ch.ready) return ch;
            ch.ready = true;
            const EdgeFrame& fe = F[e];
            collect_facing(e);

            // Tier 1: facing neighbor wall that is NOT bubble-distorted -> parallel to it.
            bool tier1_tried = false;
            cv::Point2d t_sum(0.0, 0.0);
            for (const FacingEdge& fc : facing) {
                if (fc.protruded) continue;
                tier1_tried = true;
                const double sgn = fc.t.dot(fe.t) >= 0.0 ? 1.0 : -1.0;
                t_sum.x += sgn * fc.span * fc.t.x;
                t_sum.y += sgn * fc.span * fc.t.y;
            }
            if (tier1_tried) {
                cv::Point2d t_target;
                if (unit_vector(t_sum, t_target)) {
                    snap_direction_to_axis(t_target);
                    if (!skip_page_snap && is_axis_aligned_edge(fe.a, fe.b, width, height)) {
                        t_target = fe.t;
                    }
                    if (t_target.dot(fe.t) < 0.0) t_target = cv::Point2d(-t_target.x, -t_target.y);
                    const cv::Point2d n_target(t_target.y, -t_target.x);
                    if (fe.n.dot(n_target) >= cos_parallel) {
                        ch.t = t_target;
                        ch.tier = 1;
                        return ch;
                    }
                }
            }

            // Tier 2: the facing neighbor wall is distorted -> parallel to this panel's own most
            // opposite wall (exactly axis-aligned when that wall is within the axis-snap tolerance).
            if (!facing.empty()) {
                size_t opp = n;
                double best = 1.0;
                for (size_t o = 0; o < n; ++o) {
                    if (o == e || !F[o].valid) continue;
                    const double dt = fe.t.dot(F[o].t);
                    if (dt < best) {
                        best = dt;
                        opp = o;
                    }
                }
                if (opp != n && best <= -cos_parallel) {
                    cv::Point2d t_target(-F[opp].t.x, -F[opp].t.y);
                    snap_direction_to_axis(t_target);
                    if (t_target.dot(fe.t) < 0.0) t_target = cv::Point2d(-t_target.x, -t_target.y);
                    ch.t = t_target;
                    ch.tier = 2;
                    return ch;
                }
            }

            // Tier 3: no usable neighbor -> parallel to the nearest facing screen border.
            int best_border = -1;
            double best_dot = cos_screen;
            for (int k = 0; k < 4; ++k) {
                const double dt = fe.n.x * kLsBorderNx[k] + fe.n.y * kLsBorderNy[k];
                if (dt >= best_dot) {
                    best_dot = dt;
                    best_border = k;
                }
            }
            if (best_border >= 0) {
                ch.t = cv::Point2d(-kLsBorderNy[best_border], kLsBorderNx[best_border]);
                ch.tier = 3;
                return ch;
            }

            // Nothing to align to: plain parallel shift of the wall itself.
            ch.t = fe.t;
            ch.tier = 4;
            return ch;
        };

        const auto axis_normal = [](const cv::Point2d& nrm) {
            if (std::fabs(nrm.x) >= std::fabs(nrm.y)) return cv::Point2d(nrm.x >= 0.0 ? 1.0 : -1.0, 0.0);
            return cv::Point2d(0.0, nrm.y >= 0.0 ? 1.0 : -1.0);
        };

        // L_new for wall e: orientation by tier (or the axis projection fallback), pushed outward until
        // it touches the farthest enclosed point along its own normal; never pulled back at neighbors.
        const auto make_line = [&](size_t e, bool axis_mode) -> ShiftLine {
            const EdgeFrame& fe = F[e];
            cv::Point2d t;
            if (axis_mode) {
                const cv::Point2d an = axis_normal(fe.n);
                t = cv::Point2d(-an.y, an.x);
            } else {
                t = resolve_tangent(e).t;
            }
            if (t.dot(fe.t) < 0.0) t = cv::Point2d(-t.x, -t.y);
            const cv::Point2d nn(t.y, -t.x);
            double off = std::max(0.0, (fe.b - fe.a).dot(nn));
            for (const cv::Point2d& q : prot[e].pts) off = std::max(off, (q - fe.a).dot(nn));
            cv::Point2d p(fe.a.x + off * nn.x, fe.a.y + off * nn.y);
            if (std::fabs(t.y) < 1e-9) {
                p.y = std::max(0.0, std::min(page_h, p.y));
            } else if (std::fabs(t.x) < 1e-9) {
                p.x = std::max(0.0, std::min(page_w, p.x));
            }
            return ShiftLine{p, t};
        };

        // ---- build / validate / repair --------------------------------------------------------
        std::vector<cv::Point2d> X(n);
        std::vector<char> axis_mode(n, 0);
        std::vector<char> bad(n, 0);
        bool success = false;

        for (int round = 0; round < kExtensionMaxRepairRounds; ++round) {
            std::vector<ShiftLine> L(n);
            for (size_t e = 0; e < n; ++e) {
                if (flagged[e]) L[e] = make_line(e, axis_mode[e] != 0);
            }

            std::fill(bad.begin(), bad.end(), static_cast<char>(0));
            bool built = true;
            for (size_t i = 0; i < n; ++i) {
                const size_t pe = (i + n - 1) % n;
                const size_t ce = i;
                if (!flagged[pe] && !flagged[ce]) {
                    X[i] = P[i];
                    continue;
                }
                if (!F[pe].valid || !F[ce].valid) {
                    built = false;
                    bad[pe] = bad[ce] = 1;
                    continue;
                }
                const ShiftLine lp = flagged[pe] ? L[pe] : ShiftLine{F[pe].a, F[pe].t};
                const ShiftLine lc = flagged[ce] ? L[ce] : ShiftLine{F[ce].a, F[ce].t};
                cv::Point2d x;
                if (!line_intersection(lp.p, lp.t, lc.p, lc.t, x) || !std::isfinite(x.x) ||
                    !std::isfinite(x.y) || x.x < vx0 - 1e-6 || x.x > vx1 + 1e-6 ||
                    x.y < vy0 - 1e-6 || x.y > vy1 + 1e-6) {
                    built = false;
                    bad[pe] = bad[ce] = 1;
                    continue;
                }
                X[i] = x;
            }

            bool demote_all = false;
            if (built) {
                built = shifted_polygon_ok(X, P, F, bad);
                if (!built) {
                    bool any_bad = false;
                    for (size_t e = 0; e < n; ++e) any_bad = any_bad || bad[e] != 0;
                    demote_all = !any_bad;
                }
            }
            if (!built) {
                bool changed = false;
                for (size_t e = 0; e < n; ++e) {
                    if (flagged[e] && !axis_mode[e] && (bad[e] || demote_all)) {
                        axis_mode[e] = 1;
                        changed = true;
                    }
                }
                if (!changed) break;
                continue;
            }

            // Coverage repair: any owned-bubble point still outside flags the most violated wall.
            bool repaired = false;
            for (const BubbleCover& c : covers) {
                for (const cv::Point2d& v : c.padded) {
                    if (signed_distance_to_polygon(X, v) >= -0.5) continue;
                    size_t worst = n;
                    double worst_d = 0.0;
                    for (size_t e = 0; e < n; ++e) {
                        const cv::Point2d d = X[(e + 1) % n] - X[e];
                        const double l = std::sqrt(d.dot(d));
                        if (!(l > 1e-6)) continue;
                        const double sd = (v - X[e]).dot(cv::Point2d(d.y / l, -d.x / l));
                        if (sd > worst_d) {
                            worst_d = sd;
                            worst = e;
                        }
                    }
                    if (worst == n || !F[worst].valid) continue;
                    prot[worst].pts.push_back(v);
                    prot[worst].hit = true;
                    const double u = (v - F[worst].a).dot(F[worst].t);
                    prot[worst].u_lo = std::min(prot[worst].u_lo, u);
                    prot[worst].u_hi = std::max(prot[worst].u_hi, u);
                    flagged[worst] = 1;
                    choice[worst].ready = false;
                    repaired = true;
                }
            }
            if (!repaired) {
                success = true;
                break;
            }
        }

        bool any_flagged = false;
        for (size_t e = 0; e < n; ++e) any_flagged = any_flagged || flagged[e] != 0;

        const auto emit = [&](const std::vector<cv::Point2d>& poly) {
            out_poly.clear();
            for (const cv::Point2d& v : poly) {
                const cv::Point q(clampi(cvRound(v.x), 0, width), clampi(cvRound(v.y), 0, height));
                if (out_poly.empty() || out_poly.back() != q) out_poly.push_back(q);
            }
            while (out_poly.size() > 1 && out_poly.front() == out_poly.back()) out_poly.pop_back();
        };

        if (success) {
            emit(X);
            if (out_poly.size() >= 3) {
                for (size_t e = 0; e < n; ++e) {
                    if (!flagged[e]) continue;
                    const cv::Point2d d = X[(e + 1) % n] - X[e];
                    if (std::sqrt(d.dot(d)) < 1.0) continue;
                    if (out_shifted != nullptr) out_shifted->push_back(ProtrudedSegment{X[e], X[(e + 1) % n]});
                    const int tier = axis_mode[e] ? 5 : resolve_tangent(e).tier;
                    static_cast<void>(tier);
                    LOGI("extrude_bubble_sides: wall %d shifted %.1fpx (tier %d)", static_cast<int>(e),
                         prot[e].d_max, tier);
                }
                return any_flagged;
            }
        }

        // Last resort: axis-aligned bounding box of union(base polygon, owned bubbles).
        LOGI("extrude_bubble_sides: bounding-box fallback (%d vertices)", static_cast<int>(n));
        const std::vector<cv::Point2d> box = {cv::Point2d(bx0, by0), cv::Point2d(bx1, by0),
                                              cv::Point2d(bx1, by1), cv::Point2d(bx0, by1)};
        emit(box);
        if (out_poly.size() < 3) {
            out_poly = base_poly;
            return false;
        }
        if (out_shifted != nullptr) {
            for (size_t e = 0; e < 4; ++e) out_shifted->push_back(ProtrudedSegment{box[e], box[(e + 1) % 4]});
        }
        return true;
    }

    void restore_uncovered_bubble_walls(std::vector<std::vector<cv::Point>>& polys,
                                        const std::vector<std::vector<cv::Point>>& reference,
                                        const std::vector<std::vector<cv::Point2d>>& protect_pts,
                                        const std::vector<char>& dropped) {
        const auto covers_all = [&](const std::vector<cv::Point>& poly,
                                    const std::vector<cv::Point2d>& pts) -> bool {
            if (poly.size() < 3) return false;
            std::vector<cv::Point2d> X;
            X.reserve(poly.size());
            for (const cv::Point& v : poly) X.push_back(cv::Point2d(v.x, v.y));
            for (const cv::Point2d& q : pts) {
                if (signed_distance_to_polygon(X, q) < -kBubbleCoverTolPx) return false;
            }
            return true;
        };
        const size_t count = std::min(polys.size(), std::min(reference.size(), protect_pts.size()));
        for (size_t p = 0; p < count; ++p) {
            if (protect_pts[p].empty() || (p < dropped.size() && dropped[p])) continue;
            if (reference[p].size() < 3 || polys[p] == reference[p]) continue;
            if (!covers_all(reference[p], protect_pts[p])) continue;
            if (covers_all(polys[p], protect_pts[p])) continue;
            LOGI("restore_uncovered_bubble_walls: panel %d, %d -> %d vertices (bubble coverage kept)",
                 static_cast<int>(p), static_cast<int>(polys[p].size()),
                 static_cast<int>(reference[p].size()));
            polys[p] = reference[p];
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
                            Polygon& out, std::vector<cv::Point>* out_page_poly,
                            std::vector<ProtrudedSegment>* out_shifted,
                            bool skip_page_snap) {
        (void)s;  // the raster scratch is no longer needed: walls are shifted analytically
        out.clear();
        if (out_page_poly != nullptr) out_page_poly->clear();
        if (out_shifted != nullptr) out_shifted->clear();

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

        const cv::Rect page_rect(0, 0, width, height);
        const cv::Rect base_box = base_poly.size() >= 3
                                          ? (cv::boundingRect(base_poly) & page_rect)
                                          : scaled_box_rect(box640, width, height, 0, 0);

        std::vector<BubbleCover> covers;
        covers.reserve(owned_bubbles.size());
        for (const BubbleMask* bm : owned_bubbles) {
            if (bm == nullptr) continue;
            BubbleCover cover;
            bubble_cover_hull(*bm, width, height, cover);
            if (!cover.padded.empty()) covers.push_back(std::move(cover));
        }

        std::vector<cv::Point> shape;
        if (!covers.empty()) {
            extrude_bubble_sides(base_poly, base_box, covers, neighbors, width, height, shape,
                                 out_shifted, skip_page_snap);
        } else if (base_poly.size() >= 3) {
            shape = base_poly;
        }

        if (shape.size() >= 3) {
            // Walls within a couple of pixels of the page border are set flush (only ever outward).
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

        if (shape.size() < 3) {
            if (base_poly.size() >= 3) {
                shape = base_poly;
                if (out_shifted != nullptr) out_shifted->clear();
            } else {
                if (out_page_poly != nullptr) {
                    const cv::Rect r = scaled_box_rect(box640, width, height, 0, 0);
                    if (!r.empty()) *out_page_poly = rect_corners(r);
                }
                if (out_shifted != nullptr) out_shifted->clear();
                rect_polygon(box640, out);
                return;
            }
        }

        if (out_page_poly != nullptr) *out_page_poly = shape;
        normalize_polygon(shape, width, height, out);
        if (out.size() < 3) rect_polygon(box640, out);
    }

// ---- Post-refinement helpers ----------------------------------------------------------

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

// ---- Pass 4 helpers: diagonal edges that slice an owned / shared bubble -------------

    // Defined further below (Case 2 helper); needed by the bubble-slice gating.
    bool has_parallel_gutter_partner(
            const std::vector<std::vector<cv::Point>>& polys,
            const std::vector<char>& dropped,
            size_t self_panel,
            const cv::Point2d& A,
            const cv::Point2d& B,
            const cv::Point2d& nrm,
            int width, int height,
            const std::vector<std::vector<cv::Point2d>>* self_bubble_hulls = nullptr);

namespace {

    // A corner diagonal that slices an owned / shared bubble may square outward even when that
    // pushes slightly into a neighbor: the extra neighbor contact may be at most this share of the
    // area the squaring adds (see bubble_square_contact_ok).
    constexpr double kBubbleSquareMaxContactGrowth = 0.85;

    // Page-space cover hulls (core points) of every bubble `p` owns. The Pass 4 caller passes
    // primary AND secondary (shared) owners as separate owner entries, so both are included here.
    void collect_owned_bubble_hulls(const std::vector<BubbleMask>& bubbles,
                                    const std::vector<int>& owner_panel, size_t p, int width,
                                    int height, std::vector<std::vector<cv::Point2d>>& hulls) {
        hulls.clear();
        for (size_t b = 0; b < bubbles.size() && b < owner_panel.size(); ++b) {
            if (owner_panel[b] != static_cast<int>(p)) continue;
            BubbleCover cover;
            bubble_cover_hull(bubbles[b], width, height, cover);
            if (!cover.core.empty()) hulls.push_back(cover.core);
        }
    }

    // True when diagonal edge V[ia] -> V[ia + 1] (V is the de-duplicated CCW outline, so the outward
    // normal is (dy, -dx)) is a corner diagonal (at least one neighbouring edge is axis-aligned)
    // that cuts through an owned bubble: a bubble cover point lies OUTSIDE the outline, beyond this
    // edge, within the edge's span.
    bool diagonal_slices_owned_bubble(const std::vector<cv::Point2d>& V, size_t ia,
                                      const std::vector<std::vector<cv::Point2d>>& hulls,
                                      int width, int height) {
        const size_t n = V.size();
        if (n < 3 || hulls.empty() || ia >= n) return false;
        const cv::Point2d& A = V[ia];
        const cv::Point2d& B = V[(ia + 1) % n];
        const cv::Point2d& P0 = V[(ia + n - 1) % n];
        const cv::Point2d& N1 = V[(ia + 2) % n];
        const cv::Point2d ab = B - A;
        const double len = std::sqrt(ab.dot(ab));
        if (len <= 1.0 || is_axis_aligned_edge(A, B, width, height)) return false;
        if (!is_axis_aligned_edge(P0, A, width, height) &&
            !is_axis_aligned_edge(B, N1, width, height)) {
            return false;  // not a corner cut
        }
        const cv::Point2d dir(ab.x / len, ab.y / len);
        const cv::Point2d nrm(dir.y, -dir.x);
        const double slack = kExtensionSpanSlack * len;
        for (const std::vector<cv::Point2d>& hull : hulls) {
            for (const cv::Point2d& q : hull) {
                const double d = (q - A).dot(nrm);
                if (d <= kProtrudeMinPx) continue;
                const double u = (q - A).dot(dir);
                if (u < -slack || u > len + slack) continue;
                if (signed_distance_to_polygon(V, q) < -kBubbleCoverTolPx) return true;
            }
        }
        return false;
    }

    // Relaxed neighbor test for squaring a bubble-slicing corner outward. Passes when (a) no single
    // neighbor ends up covered by more than kExtensionNeighborMaxOverlap of its area (the neighbor
    // is never swallowed) and (b) the extra neighbor contact stays within kBubbleSquareMaxContactGrowth
    // of the corner area gained.
    bool bubble_square_contact_ok(const std::vector<std::vector<cv::Point>>& polys,
                                  const std::vector<char>& dropped, size_t self,
                                  const std::vector<cv::Point>& cur,
                                  const std::vector<cv::Point>& cand) {
        if (cur.size() < 3 || cand.size() < 3) return false;
        const cv::Rect box = cv::boundingRect(cur) | cv::boundingRect(cand);
        double growth = 0.0;
        cv::Mat m_cur, m_cand, m_nb, tmp;
        for (size_t q = 0; q < polys.size(); ++q) {
            if (q == self || q >= dropped.size() || dropped[q] || polys[q].size() < 3) continue;
            const double nb_area = std::fabs(cv::contourArea(polys[q]));
            if (!(nb_area > 1.0)) continue;
            const cv::Rect roi = box & cv::boundingRect(polys[q]);
            if (roi.empty()) continue;

            m_nb.create(roi.size(), CV_8U);
            m_nb.setTo(cv::Scalar(0));
            raster_polygon(m_nb, polys[q], roi.tl());
            m_cand.create(roi.size(), CV_8U);
            m_cand.setTo(cv::Scalar(0));
            raster_polygon(m_cand, cand, roi.tl());
            cv::bitwise_and(m_cand, m_nb, tmp);
            const double ov_cand = static_cast<double>(cv::countNonZero(tmp));
            m_cur.create(roi.size(), CV_8U);
            m_cur.setTo(cv::Scalar(0));
            raster_polygon(m_cur, cur, roi.tl());
            cv::bitwise_and(m_cur, m_nb, tmp);
            const double ov_cur = static_cast<double>(cv::countNonZero(tmp));

            if (ov_cand <= ov_cur) continue;
            if (ov_cand > kExtensionNeighborMaxOverlap * nb_area) return false;
            growth += ov_cand - ov_cur;
        }
        const double added = std::fabs(cv::contourArea(cand)) - std::fabs(cv::contourArea(cur));
        return growth <= kBubbleSquareMaxContactGrowth * std::max(added, 1.0);
    }

}  // namespace

// ---- Final orthogonal corner cleanup (regular pages, speech bubbles NOT excluded) ----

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
    // Update signature:
    void square_diagonal_corners(std::vector<std::vector<cv::Point>>& final_polys,
                                 const std::vector<char>& dropped,
                                 const std::vector<BubbleMask>& bubbles,
                                 const std::vector<int>& owner_panel, int width, int height,
                                 bool skip_page_snap,
                                 const std::vector<std::vector<cv::Point2d>>* protect_pts) {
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

        // Cover hulls of the bubbles each panel owns (primary and shared owners alike).
        std::vector<std::vector<std::vector<cv::Point2d>>> panel_hulls(final_polys.size());
        for (size_t q = 0; q < final_polys.size(); ++q) {
            collect_owned_bubble_hulls(bubbles, owner_panel, q, width, height, panel_hulls[q]);
        }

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
                bool slices_bubble;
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
                    // Case C input: corner diagonal that cuts through a bubble this panel owns / shares.
                    const bool slices = diagonal_slices_owned_bubble(clean_v, i, panel_hulls[q], width, height);
                    page_diags.push_back(PageDiagEdge{q, a, b, cv::Point2d(0.5 * (a.x + b.x), 0.5 * (a.y + b.y)),
                                                      dir, cv::Point2d(dir.y, -dir.x), len, false, slices});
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

            // 4) New Case C: a corner diagonal that slices an owned / shared bubble is squared too,
            //    unless it is one side of a real parallel diagonal gutter with a neighbor.
            for (PageDiagEdge& d : page_diags) {
                if (d.is_artifact || !d.slices_bubble) continue;
                if (has_parallel_gutter_partner(final_polys, dropped, d.panel, d.a, d.b, d.nrm,
                                                width, height)) {
                    continue;
                }
                d.is_artifact = true;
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
                const auto is_valid = [&](const std::vector<cv::Point>& cand, bool outward,
                                          bool relax_contact) {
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
                        // A corner diagonal slicing an owned / shared bubble may square outward
                        // (X1 / outward elbow) into a neighbor slightly, never swallowing it.
                        if (!(relax_contact &&
                              bubble_square_contact_ok(final_polys, dropped, p, cur, cand))) {
                            return false;
                        }
                    }
                    for (size_t k = 0; k < owned_rects.size(); ++k) {
                        if (polygon_rect_overlap_px(cand, owned_rects[k], width, height) <
                            cur_overlaps[k]) {
                            return false;
                        }
                    }
                    if (protect_pts != nullptr && p < protect_pts->size() &&
                        !(*protect_pts)[p].empty()) {
                        std::vector<cv::Point2d> cand_d;
                        cand_d.reserve(cand.size());
                        for (const cv::Point& v : cand) cand_d.push_back(cv::Point2d(v.x, v.y));
                        for (const cv::Point2d& q : (*protect_pts)[p]) {
                            if (signed_distance_to_polygon(cand_d, q) < -kBubbleCoverTolPx) {
                                return false;
                            }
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

                    const bool slices_bubble =
                            diagonal_slices_owned_bubble(V, ia, panel_hulls[p], width, height);

                    std::vector<cv::Point> cand;
                    for (size_t ci = 0; ci < n_cand; ++ci) {
                        const Candidate& c = order[ci];
                        if (!build(ia, ib, c.replace_ab, c.x, cand)) continue;
                        if (cand == cur || !is_valid(cand, c.outward, c.outward && slices_bubble)) {
                            continue;
                        }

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
    // Helper (Case 2): Deepened screen-edge and screen-corner diagonal snapping on regular pages.
    // Returns true if diagonal edge (A, B) with outward normal `nrm` faces a parallel diagonal
    // edge on a neighboring panel (a real diagonal comic gutter, |n1 . n2| >= 0.85).
    // When `self_bubble_hulls` is provided, facing corner cutouts that bracket an owned/shared
    // speech bubble sitting in the gap between them are NOT treated as a real diagonal gutter.
    bool has_parallel_gutter_partner(
            const std::vector<std::vector<cv::Point>>& polys,
            const std::vector<char>& dropped,
            size_t self_panel,
            const cv::Point2d& A,
            const cv::Point2d& B,
            const cv::Point2d& nrm,
            int width, int height,
            const std::vector<std::vector<cv::Point2d>>* self_bubble_hulls) {
        const cv::Point2d ab = B - A;
        const double ab_len = std::sqrt(ab.dot(ab));
        if (ab_len <= 1.0) return false;
        const cv::Point2d dir(ab.x / ab_len, ab.y / ab_len);
        const cv::Point2d mid(0.5 * (A.x + B.x), 0.5 * (A.y + B.y));
        const double max_gutter_gap = 0.14 * static_cast<double>(std::min(width, height));

        for (size_t q = 0; q < polys.size(); ++q) {
            if (q == self_panel || q >= dropped.size() || dropped[q] || polys[q].size() < 3) {
                continue;
            }
            std::vector<cv::Point2d> V;
            V.reserve(polys[q].size());
            for (const cv::Point& pt : polys[q]) {
                const cv::Point2d v(pt.x, pt.y);
                if (!V.empty() && std::sqrt((v - V.back()).dot(v - V.back())) <= 1.0) continue;
                V.push_back(v);
            }
            while (V.size() > 1 &&
                   std::sqrt((V.front() - V.back()).dot(V.front() - V.back())) <= 1.0) {
                V.pop_back();
            }
            if (V.size() < 3) continue;
            if (polygon_area2(V) < 0.0) std::reverse(V.begin(), V.end());

            const size_t m = V.size();
            for (size_t i = 0; i < m; ++i) {
                const cv::Point2d& qa = V[i];
                const cv::Point2d& qb = V[(i + 1) % m];
                const cv::Point2d qd = qb - qa;
                const double qlen = std::sqrt(qd.dot(qd));
                if (qlen <= 1.0 || is_axis_aligned_edge(qa, qb, width, height)) continue;

                const cv::Point2d qdir(qd.x / qlen, qd.y / qlen);
                const cv::Point2d qnrm(qdir.y, -qdir.x);
                // Parallel walls facing opposite directions across a gutter.
                if (nrm.dot(qnrm) > -0.85) continue;

                const cv::Point2d qmid(0.5 * (qa.x + qb.x), 0.5 * (qa.y + qb.y));
                const double gap = (qmid - mid).dot(nrm);
                if (gap < -4.0 || gap > max_gutter_gap) continue;

                const double u0 = (qa - A).dot(dir);
                const double u1 = (qb - A).dot(dir);
                const double overlap =
                        std::min(std::max(u0, u1), ab_len) - std::max(std::min(u0, u1), 0.0);
                if (overlap < 0.25 * std::min(ab_len, qlen)) continue;

                // If an owned/shared bubble sits in the gap between (A, B) and (qa, qb), both
                // diagonals are corner cutouts caused by that bubble rather than a diagonal gutter.
                bool caused_by_bubble = false;
                if (self_bubble_hulls != nullptr) {
                    const double slack = kExtensionSpanSlack * ab_len;
                    for (const std::vector<cv::Point2d>& hull : *self_bubble_hulls) {
                        for (const cv::Point2d& pt : hull) {
                            const double d_self = (pt - A).dot(nrm);
                            const double d_other = (pt - qa).dot(qnrm);
                            const double u_self = (pt - A).dot(dir);
                            if (d_self > 0.0 && d_other > -kBubbleCoverTolPx &&
                                u_self >= -slack && u_self <= ab_len + slack) {
                                caused_by_bubble = true;
                                break;
                            }
                        }
                        if (caused_by_bubble) break;
                    }
                }
                if (!caused_by_bubble) return true;
            }
        }
        return false;
    }

    // Helper (Case 2): Deepened screen-edge and screen-corner diagonal snapping on regular pages.
    void snap_regular_page_edge_corner_diagonals(
            std::vector<std::vector<cv::Point>>& final_polys,
            const std::vector<char>& dropped,
            const std::vector<BubbleMask>& bubbles,
            const std::vector<int>& owner_panel,
            const std::vector<std::vector<cv::Point2d>>& protect_pts,
            int width, int height) {
        const double dim = static_cast<double>(std::min(width, height));
        const double w = static_cast<double>(width);
        const double h = static_cast<double>(height);
        const double near_band = 0.16 * dim;
        const double far_band = 0.28 * dim;
        const double between_tol = 0.01 * dim;
        const double cos_facing = std::cos(42.0 * 3.14159265358979323846 / 180.0);

        struct PanelExtent {
            bool valid = false;
            double min_x = 0.0, min_y = 0.0, max_x = 0.0, max_y = 0.0;
        };
        std::vector<PanelExtent> ext(final_polys.size());
        for (size_t q = 0; q < final_polys.size(); ++q) {
            if (q >= dropped.size() || dropped[q] || final_polys[q].size() < 3) continue;
            PanelExtent& pe = ext[q];
            pe.valid = true;
            pe.min_x = pe.min_y = std::numeric_limits<double>::infinity();
            pe.max_x = pe.max_y = -std::numeric_limits<double>::infinity();
            for (const cv::Point& pt : final_polys[q]) {
                pe.min_x = std::min(pe.min_x, static_cast<double>(pt.x));
                pe.max_x = std::max(pe.max_x, static_cast<double>(pt.x));
                pe.min_y = std::min(pe.min_y, static_cast<double>(pt.y));
                pe.max_y = std::max(pe.max_y, static_cast<double>(pt.y));
            }
        }

        std::vector<std::vector<cv::Point2d>> hulls_p;
        for (size_t p = 0; p < final_polys.size(); ++p) {
            if (!ext[p].valid) continue;
            collect_owned_bubble_hulls(bubbles, owner_panel, p, width, height, hulls_p);
            const double panel_w = std::max(1.0, ext[p].max_x - ext[p].min_x);
            const double panel_h = std::max(1.0, ext[p].max_y - ext[p].min_y);

            for (int pass = 0; pass < 4; ++pass) {
                const std::vector<cv::Point> cur = final_polys[p];
                const double cur_area = std::fabs(cv::contourArea(cur));
                if (!(cur_area >= 1.0)) break;

                std::vector<cv::Point2d> V;
                V.reserve(cur.size());
                for (const cv::Point& pt : cur) {
                    const cv::Point2d v(pt.x, pt.y);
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
                if (V.size() < 3) break;
                const double area2 = polygon_area2(V);
                if (std::fabs(area2) < 2.0) break;
                const bool reversed = area2 < 0.0;
                if (reversed) std::reverse(V.begin(), V.end());

                const size_t n = V.size();
                size_t target_e = n;
                for (size_t i = 0; i < n; ++i) {
                    const cv::Point2d& A = V[i];
                    const cv::Point2d& B = V[(i + 1) % n];
                    const cv::Point2d ab = B - A;
                    const double len = std::sqrt(ab.dot(ab));
                    if (len <= 1.0) continue;
                    if (is_axis_aligned_edge(A, B, width, height)) continue;

                    const cv::Point2d dir(ab.x / len, ab.y / len);
                    const cv::Point2d nrm(dir.y, -dir.x);

                    // Do not touch real diagonal gutters shared with a neighbor.
                    if (has_parallel_gutter_partner(final_polys, dropped, p, A, B, nrm, width,
                                                    height)) {
                        continue;
                    }

                    // Only snap corner/edge clips, not full-panel diagonal slashes.
                    if (std::fabs(ab.x) > 0.45 * panel_w && std::fabs(ab.y) > 0.45 * panel_h) {
                        continue;
                    }

                    const cv::Point2d mid(0.5 * (A.x + B.x), 0.5 * (A.y + B.y));
                    bool edge_or_corner = false;
                    for (int side = 0; side < 4 && !edge_or_corner; ++side) {
                        double toward = 0.0, da = 0.0, db = 0.0;
                        switch (side) {
                            case 0: toward = -nrm.x; da = A.x;     db = B.x;     break;
                            case 1: toward = nrm.x;  da = w - A.x; db = w - B.x; break;
                            case 2: toward = -nrm.y; da = A.y;     db = B.y;     break;
                            default: toward = nrm.y; da = h - A.y; db = h - B.y; break;
                        }
                        if (toward < cos_facing) continue;
                        if (!(std::min(da, db) <= near_band && std::max(da, db) <= far_band)) {
                            continue;
                        }

                        const bool vertical_side = side < 2;
                        const double lo = vertical_side ? std::min(A.y, B.y) : std::min(A.x, B.x);
                        const double hi = vertical_side ? std::max(A.y, B.y) : std::max(A.x, B.x);
                        const double span = std::max(hi - lo, 1.0);
                        const double coord = vertical_side ? mid.x : mid.y;

                        bool blocked = false;
                        for (size_t q = 0; q < ext.size() && !blocked; ++q) {
                            if (q == p || !ext[q].valid) continue;
                            const double q_lo = vertical_side ? ext[q].min_y : ext[q].min_x;
                            const double q_hi = vertical_side ? ext[q].max_y : ext[q].max_x;
                            const double along = std::min(hi, q_hi) - std::max(lo, q_lo);
                            if (along < 0.25 * span) continue;
                            switch (side) {
                                case 0:  blocked = ext[q].max_x <= coord + between_tol; break;
                                case 1:  blocked = ext[q].min_x >= coord - between_tol; break;
                                case 2:  blocked = ext[q].max_y <= coord + between_tol; break;
                                default: blocked = ext[q].min_y >= coord - between_tol; break;
                            }
                        }
                        if (!blocked) edge_or_corner = true;
                    }
                    // A corner diagonal slicing an owned / shared bubble qualifies even when a
                    // neighboring panel sits between it and the screen border.
                    if (!edge_or_corner && diagonal_slices_owned_bubble(V, i, hulls_p, width, height)) {
                        edge_or_corner = true;
                    }

                    if (edge_or_corner) {
                        target_e = i;
                        break;
                    }
                }
                if (target_e >= n) break;
                const bool target_slices =
                        diagonal_slices_owned_bubble(V, target_e, hulls_p, width, height);

                const size_t ia = target_e;
                const size_t ib = (target_e + 1) % n;
                const size_t ip = (target_e + n - 1) % n;
                const size_t in_ = (target_e + 2) % n;
                const cv::Point2d& P0 = V[ip];
                const cv::Point2d& A = V[ia];
                const cv::Point2d& B = V[ib];
                const cv::Point2d& N1 = V[in_];
                const cv::Point2d ab = B - A;
                const double ab_len = std::sqrt(ab.dot(ab));
                const cv::Point2d nrm(ab.y / ab_len, -ab.x / ab_len);

                const auto cleanup_poly = [&](std::vector<cv::Point>& out) -> bool {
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
                    if (out.size() < 3) return false;
                    if (reversed) std::reverse(out.begin(), out.end());
                    return true;
                };

                std::vector<std::vector<cv::Point>> candidates;

                // Candidate 1: Outer wall intersection (X1).
                if (n >= 4 && is_axis_aligned_edge(P0, A, width, height) &&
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
                        if ((X1 - A).dot(tp) > 0.5 && (B - X1).dot(tn) > 0.5 &&
                            (X1 - A).dot(nrm) > 0.25) {
                            std::vector<cv::Point> c;
                            for (size_t i = 0; i < n; ++i) {
                                if (i == ib) continue;
                                const cv::Point2d v = (i == ia) ? X1 : V[i];
                                const cv::Point vi(clampi(cvRound(v.x), 0, width),
                                                   clampi(cvRound(v.y), 0, height));
                                if (c.empty() || c.back() != vi) c.push_back(vi);
                            }
                            if (cleanup_poly(c)) candidates.push_back(std::move(c));
                        }
                    }
                }

                // Candidate 2: Outward right-angle elbow (E_out).
                {
                    const cv::Point2d E1(B.x, A.y);
                    const cv::Point2d E2(A.x, B.y);
                    const cv::Point2d E_out = ((E1 - A).dot(nrm) >= (E2 - A).dot(nrm)) ? E1 : E2;
                    if ((E_out - A).dot(nrm) > 0.25) {
                        std::vector<cv::Point> c;
                        for (size_t i = 0; i < n; ++i) {
                            const cv::Point vi(clampi(cvRound(V[i].x), 0, width),
                                               clampi(cvRound(V[i].y), 0, height));
                            if (c.empty() || c.back() != vi) c.push_back(vi);
                            if (i == ia) {
                                const cv::Point ei(clampi(cvRound(E_out.x), 0, width),
                                                   clampi(cvRound(E_out.y), 0, height));
                                if (c.empty() || c.back() != ei) c.push_back(ei);
                            }
                        }
                        if (cleanup_poly(c)) candidates.push_back(std::move(c));
                    }
                }

                std::vector<cv::Rect> owned_rects;
                std::vector<long long> cur_overlaps;
                for (size_t b = 0; b < bubbles.size() && b < owner_panel.size(); ++b) {
                    if (owner_panel[b] != static_cast<int>(p)) continue;
                    const cv::Rect r = scaled_box_rect(bubbles[b].box640, width, height, 0, 0);
                    if (!r.empty()) {
                        owned_rects.push_back(r);
                        cur_overlaps.push_back(polygon_rect_overlap_px(cur, r, width, height));
                    }
                }

                const long long cur_contact =
                        neighbor_contact_px(final_polys, dropped, p, cur, 0, width, height);
                bool applied = false;
                for (std::vector<cv::Point>& cand : candidates) {
                    if (cand.size() < 3 || cand == cur) continue;
                    const double new_area = std::fabs(cv::contourArea(cand));
                    if (new_area < cur_area - 1.0 ||
                        new_area > kCornerSnapMaxGrowth * cur_area + 1.0) {
                        continue;
                    }
                    Polygon norm;
                    normalize_polygon(cand, width, height, norm);
                    float bx = 0.0f, by = 0.0f, bw = 0.0f, bh = 0.0f;
                    if (norm.size() < 3 || !polygon_bounds(norm, bx, by, bw, bh) ||
                        !is_valid_panel_bounds(bx, by, bw, bh)) {
                        continue;
                    }
                    if (neighbor_contact_px(final_polys, dropped, p, cand, 0, width, height) >
                        cur_contact) {
                        if (!(target_slices &&
                              bubble_square_contact_ok(final_polys, dropped, p, cur, cand))) {
                            continue;
                        }
                    }
                    bool bubbles_ok = true;
                    for (size_t k = 0; k < owned_rects.size(); ++k) {
                        if (polygon_rect_overlap_px(cand, owned_rects[k], width, height) <
                            cur_overlaps[k]) {
                            bubbles_ok = false;
                            break;
                        }
                    }
                    if (!bubbles_ok) continue;
                    if (p < protect_pts.size() && !protect_pts[p].empty()) {
                        std::vector<cv::Point2d> cand_d;
                        cand_d.reserve(cand.size());
                        for (const cv::Point& v : cand) cand_d.push_back(cv::Point2d(v.x, v.y));
                        for (const cv::Point2d& q : protect_pts[p]) {
                            if (signed_distance_to_polygon(cand_d, q) < -kBubbleCoverTolPx) {
                                bubbles_ok = false;
                                break;
                            }
                        }
                        if (!bubbles_ok) continue;
                    }

                    LOGI("snap_regular_page_edge_corner_diagonals: panel %d squared",
                         static_cast<int>(p));
                    final_polys[p] = std::move(cand);
                    ext[p].min_x = ext[p].min_y = std::numeric_limits<double>::infinity();
                    ext[p].max_x = ext[p].max_y = -std::numeric_limits<double>::infinity();
                    for (const cv::Point& pt : final_polys[p]) {
                        ext[p].min_x = std::min(ext[p].min_x, static_cast<double>(pt.x));
                        ext[p].max_x = std::max(ext[p].max_x, static_cast<double>(pt.x));
                        ext[p].min_y = std::min(ext[p].min_y, static_cast<double>(pt.y));
                        ext[p].max_y = std::max(ext[p].max_y, static_cast<double>(pt.y));
                    }
                    applied = true;
                    break;
                }
                if (!applied) break;
            }
        }
    }

    void resolve_regular_page_single_diagonal(
            std::vector<std::vector<cv::Point>>& final_polys,
            const std::vector<char>& dropped,
            const std::vector<BubbleMask>& bubbles,
            const std::vector<int>& owner_panel,
            const std::vector<std::vector<cv::Point2d>>& protect_pts,
            int width, int height, bool skip_page_snap) {
        if (skip_page_snap || final_polys.empty() || width <= 0 || height <= 0) return;

        const auto is_active = [&](size_t q) {
            return q < dropped.size() && !dropped[q] && final_polys[q].size() >= 3;
        };

        const auto count_diagonals = [&](const std::vector<cv::Point>& poly) -> int {
            std::vector<cv::Point2d> clean_v;
            clean_v.reserve(poly.size());
            for (const cv::Point& pt : poly) {
                const cv::Point2d v(pt.x, pt.y);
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
            if (clean_v.size() < 3) return 0;
            int count = 0;
            const size_t m = clean_v.size();
            for (size_t i = 0; i < m; ++i) {
                const cv::Point2d& a = clean_v[i];
                const cv::Point2d& b = clean_v[(i + 1) % m];
                const cv::Point2d d = b - a;
                if (std::sqrt(d.dot(d)) <= 1.0) continue;
                if (!is_axis_aligned_edge(a, b, width, height)) ++count;
            }
            return count;
        };

        // bubble_only: Case 4 mode. Only a corner diagonal that slices an owned / shared bubble (and is
        // not part of a real diagonal gutter) is squared, with the relaxed neighbor test; any other
        // diagonal is left exactly as it is.
        const auto snap_single_diag_panel_outward = [&](size_t p, bool allow_overlap,
                                                        bool bubble_only) -> bool {
            if (!is_active(p)) return false;
            const std::vector<cv::Point> cur = final_polys[p];
            const double cur_area = std::fabs(cv::contourArea(cur));
            if (!(cur_area >= 1.0)) return false;

            std::vector<cv::Point2d> V;
            V.reserve(cur.size());
            for (const cv::Point& pt : cur) {
                const cv::Point2d v(pt.x, pt.y);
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
            if (V.size() < 3) return false;
            const double area2 = polygon_area2(V);
            if (std::fabs(area2) < 2.0) return false;
            const bool reversed = area2 < 0.0;
            if (reversed) std::reverse(V.begin(), V.end());

            const size_t n = V.size();
            size_t diag_idx = n;
            int clean_diags = 0;
            for (size_t i = 0; i < n; ++i) {
                const cv::Point2d d = V[(i + 1) % n] - V[i];
                if (std::sqrt(d.dot(d)) <= 1.0) continue;
                if (!is_axis_aligned_edge(V[i], V[(i + 1) % n], width, height)) {
                    diag_idx = i;
                    ++clean_diags;
                }
            }
            if (clean_diags != 1 || diag_idx >= n) return false;

            const size_t ia = diag_idx;
            const size_t ib = (diag_idx + 1) % n;
            const size_t ip = (diag_idx + n - 1) % n;
            const size_t in_ = (diag_idx + 2) % n;
            const cv::Point2d& P0 = V[ip];
            const cv::Point2d& A = V[ia];
            const cv::Point2d& B = V[ib];
            const cv::Point2d& N1 = V[in_];
            const cv::Point2d ab = B - A;
            const double ab_len = std::sqrt(ab.dot(ab));
            if (ab_len <= 1.0) return false;
            const cv::Point2d nrm(ab.y / ab_len, -ab.x / ab_len);

            const auto cleanup_poly = [&](std::vector<cv::Point>& out) -> bool {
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
                if (out.size() < 3) return false;
                if (reversed) std::reverse(out.begin(), out.end());
                return true;
            };

            std::vector<std::vector<cv::Point>> candidates;

            // Candidate 1: Outer wall intersection (X1).
            if (n >= 4 && is_axis_aligned_edge(P0, A, width, height) &&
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
                    if ((X1 - A).dot(tp) > 0.5 && (B - X1).dot(tn) > 0.5 &&
                        (X1 - A).dot(nrm) > 0.25) {
                        std::vector<cv::Point> c;
                        for (size_t i = 0; i < n; ++i) {
                            if (i == ib) continue;
                            const cv::Point2d v = (i == ia) ? X1 : V[i];
                            const cv::Point vi(clampi(cvRound(v.x), 0, width),
                            clampi(cvRound(v.y), 0, height));
                            if (c.empty() || c.back() != vi) c.push_back(vi);
                        }
                        if (cleanup_poly(c)) candidates.push_back(std::move(c));
                    }
                }
            }

            // Candidate 2: Outward right-angle elbow (E_out).
            {
                const cv::Point2d E1(B.x, A.y);
                const cv::Point2d E2(A.x, B.y);
                const cv::Point2d E_out = ((E1 - A).dot(nrm) >= (E2 - A).dot(nrm)) ? E1 : E2;
                if ((E_out - A).dot(nrm) > 0.25) {
                    std::vector<cv::Point> c;
                    for (size_t i = 0; i < n; ++i) {
                        const cv::Point vi(clampi(cvRound(V[i].x), 0, width),
                        clampi(cvRound(V[i].y), 0, height));
                        if (c.empty() || c.back() != vi) c.push_back(vi);
                        if (i == ia) {
                            const cv::Point ei(clampi(cvRound(E_out.x), 0, width),
                            clampi(cvRound(E_out.y), 0, height));
                            if (c.empty() || c.back() != ei) c.push_back(ei);
                        }
                    }
                    if (cleanup_poly(c)) candidates.push_back(std::move(c));
                }
            }

            // Candidate 3: Outward single-side axis line projection.
            {
                constexpr double kRadToDeg = 180.0 / 3.14159265358979323846;
                const double dots[4] = {-nrm.x, nrm.x, -nrm.y, nrm.y};
                int best = 0;
                for (int k = 1; k < 4; ++k) {
                    if (dots[k] > dots[best]) best = k;
                }
                const double dev_deg =
                        std::acos(std::max(-1.0, std::min(1.0, dots[best]))) * kRadToDeg;
                if (dev_deg <= 35.0) {
                    const bool vert = best < 2;
                    const double target = (best == 0) ? std::min(A.x, B.x)
                                                      : (best == 1) ? std::max(A.x, B.x)
                                                                    : (best == 2) ? std::min(A.y, B.y)
                                                                                  : std::max(A.y, B.y);
                    const cv::Point2d tp = vert ? cv::Point2d(target, 0.0) : cv::Point2d(0.0, target);
                    const cv::Point2d tt = vert ? cv::Point2d(0.0, 1.0) : cv::Point2d(1.0, 0.0);
                    const auto proj = [&](const cv::Point2d& v, const cv::Point2d& nb,
                                          cv::Point2d& out) {
                        cv::Point2d d = v - nb;
                        const double l = std::sqrt(d.dot(d));
                        if (l <= 1e-9) return false;
                        d = cv::Point2d(d.x / l, d.y / l);
                        return line_intersection(v, d, tp, tt, out);
                    };
                    cv::Point2d na, nb_pt;
                    if (proj(A, P0, na) && proj(B, N1, nb_pt)) {
                        std::vector<cv::Point> c;
                        for (size_t i = 0; i < n; ++i) {
                            const cv::Point2d v = (i == ia) ? na : (i == ib) ? nb_pt : V[i];
                            const cv::Point vi(clampi(cvRound(v.x), 0, width),
                            clampi(cvRound(v.y), 0, height));
                            if (c.empty() || c.back() != vi) c.push_back(vi);
                        }
                        if (cleanup_poly(c)) candidates.push_back(std::move(c));
                    }
                }
            }

            std::vector<cv::Rect> owned_rects;
            std::vector<long long> cur_overlaps;
            for (size_t b = 0; b < bubbles.size() && b < owner_panel.size(); ++b) {
                if (owner_panel[b] != static_cast<int>(p)) continue;
                const cv::Rect r = scaled_box_rect(bubbles[b].box640, width, height, 0, 0);
                if (!r.empty()) {
                    owned_rects.push_back(r);
                    cur_overlaps.push_back(polygon_rect_overlap_px(cur, r, width, height));
                }
            }

            const auto passes_geometry_and_bubbles = [&](const std::vector<cv::Point>& cand) -> bool {
                if (cand.size() < 3 || cand == cur) return false;
                if (polygon_has_diagonal_edge(cand, width, height)) return false;
                const double new_area = std::fabs(cv::contourArea(cand));
                if (new_area < cur_area - 1.0 || new_area > kCornerSnapMaxGrowth * cur_area + 1.0) {
                    return false;
                }
                Polygon norm;
                normalize_polygon(cand, width, height, norm);
                float bx = 0.0f, by = 0.0f, bw = 0.0f, bh = 0.0f;
                if (norm.size() < 3 || !polygon_bounds(norm, bx, by, bw, bh) ||
                    !is_valid_panel_bounds(bx, by, bw, bh)) {
                    return false;
                }
                for (size_t k = 0; k < owned_rects.size(); ++k) {
                    if (polygon_rect_overlap_px(cand, owned_rects[k], width, height) <
                        cur_overlaps[k]) {
                        return false;
                    }
                }
                if (p < protect_pts.size() && !protect_pts[p].empty()) {
                    std::vector<cv::Point2d> cand_d;
                    cand_d.reserve(cand.size());
                    for (const cv::Point& v : cand) cand_d.push_back(cv::Point2d(v.x, v.y));
                    for (const cv::Point2d& q : protect_pts[p]) {
                        if (signed_distance_to_polygon(cand_d, q) < -kBubbleCoverTolPx) return false;
                    }
                }
                return true;
            };

            const long long cur_contact =
                    neighbor_contact_px(final_polys, dropped, p, cur, 0, width, height);

            std::vector<std::vector<cv::Point2d>> hulls;
            collect_owned_bubble_hulls(bubbles, owner_panel, p, width, height, hulls);
            const bool slices_bubble = diagonal_slices_owned_bubble(V, diag_idx, hulls, width, height);

            if (bubble_only) {
                if (!slices_bubble) return false;
                if (has_parallel_gutter_partner(final_polys, dropped, p, A, B, nrm, width, height)) {
                    return false;
                }
                for (std::vector<cv::Point>& cand : candidates) {
                    if (!passes_geometry_and_bubbles(cand)) continue;
                    if (neighbor_contact_px(final_polys, dropped, p, cand, 0, width, height) >
                                cur_contact &&
                        !bubble_square_contact_ok(final_polys, dropped, p, cur, cand)) {
                        continue;
                    }
                    final_polys[p] = std::move(cand);
                    return true;
                }
                return false;
            }

            for (std::vector<cv::Point>& cand : candidates) {
                if (!passes_geometry_and_bubbles(cand)) continue;
                if (neighbor_contact_px(final_polys, dropped, p, cand, 0, width, height) <=
                    cur_contact) {
                    final_polys[p] = std::move(cand);
                    return true;
                }
            }

            if (allow_overlap) {
                for (std::vector<cv::Point>& cand : candidates) {
                    if (!passes_geometry_and_bubbles(cand)) continue;
                    final_polys[p] = std::move(cand);
                    return true;
                }
            }
            return false;
        };

        // ---- Case 1: Irregular panels with >= 3 diagonals -> snap into encapsulated rectangle ----
        // Exclude clean 4-vertex quads or panels whose diagonals are paired diagonal gutters.
        const cv::Rect page_rect(0, 0, width, height);
        for (size_t q = 0; q < final_polys.size(); ++q) {
            if (!is_active(q)) continue;
            if (count_diagonals(final_polys[q]) < 3) continue;

            std::vector<cv::Point2d> V;
            for (const cv::Point& pt : final_polys[q]) {
                const cv::Point2d v(pt.x, pt.y);
                if (!V.empty() && std::sqrt((v - V.back()).dot(v - V.back())) <= 1.0) continue;
                V.push_back(v);
            }
            while (V.size() > 1 &&
                   std::sqrt((V.front() - V.back()).dot(V.front() - V.back())) <= 1.0) {
                V.pop_back();
            }
            if (V.size() < 5) continue;  // Preserve intentional 4-vertex diagonal quads.
            if (polygon_area2(V) < 0.0) std::reverse(V.begin(), V.end());

            bool has_real_gutter = false;
            for (size_t i = 0; i < V.size() && !has_real_gutter; ++i) {
                const cv::Point2d d = V[(i + 1) % V.size()] - V[i];
                const double len = std::sqrt(d.dot(d));
                if (len <= 1.0 || is_axis_aligned_edge(V[i], V[(i + 1) % V.size()], width, height)) {
                    continue;
                }
                const cv::Point2d nrm(d.y / len, -d.x / len);
                if (has_parallel_gutter_partner(final_polys, dropped, q, V[i], V[(i + 1) % V.size()],
                                                nrm, width, height)) {
                    has_real_gutter = true;
                }
            }
            if (has_real_gutter) continue;

            const cv::Rect bbox = cv::boundingRect(final_polys[q]) & page_rect;
            if (bbox.empty()) continue;
            std::vector<cv::Point> rect_poly = rect_corners(bbox);
            const double cur_area = std::fabs(cv::contourArea(final_polys[q]));
            const double rect_area = std::fabs(cv::contourArea(rect_poly));
            if (!(rect_area >= cur_area - 1.0) ||
                rect_area > kCornerSnapMaxGrowth * cur_area + 1.0) {
                continue;
            }

            Polygon norm;
            normalize_polygon(rect_poly, width, height, norm);
            float bx = 0.0f, by = 0.0f, bw = 0.0f, bh = 0.0f;
            if (norm.size() < 3 || !polygon_bounds(norm, bx, by, bw, bh) ||
                !is_valid_panel_bounds(bx, by, bw, bh)) {
                continue;
            }

            LOGI("resolve_regular_page_single_diagonal: panel %d (>=3 diags) -> encapsulated rect",
                 static_cast<int>(q));
            final_polys[q] = std::move(rect_poly);
        }

        // ---- Case 2: Deepened screen-edge / corner diagonal snapping on regular pages ----
        snap_regular_page_edge_corner_diagonals(final_polys, dropped, bubbles, owner_panel,
                                                protect_pts, width, height);

        // ---- Case 3: Two single-diagonal panels intersecting or about to intersect -> snap both outward ----
        {
            struct SingleDiagInfo {
                size_t panel;
                cv::Point2d a, b, mid, dir, nrm;
                double len;
                cv::Rect bbox;
            };
            std::vector<SingleDiagInfo> single_diags;
            for (size_t q = 0; q < final_polys.size(); ++q) {
                if (!is_active(q)) continue;
                if (count_diagonals(final_polys[q]) != 1) continue;

                std::vector<cv::Point2d> V;
                for (const cv::Point& pt : final_polys[q]) {
                    const cv::Point2d v(pt.x, pt.y);
                    if (!V.empty() && std::sqrt((v - V.back()).dot(v - V.back())) <= 1.0) continue;
                    V.push_back(v);
                }
                while (V.size() > 1 &&
                       std::sqrt((V.front() - V.back()).dot(V.front() - V.back())) <= 1.0) {
                    V.pop_back();
                }
                if (V.size() < 3) continue;
                if (polygon_area2(V) < 0.0) std::reverse(V.begin(), V.end());

                for (size_t i = 0; i < V.size(); ++i) {
                    const cv::Point2d d = V[(i + 1) % V.size()] - V[i];
                    const double len = std::sqrt(d.dot(d));
                    if (len <= 1.0 || is_axis_aligned_edge(V[i], V[(i + 1) % V.size()], width, height)) {
                        continue;
                    }
                    const cv::Point2d dir(d.x / len, d.y / len);
                    const cv::Point2d nrm(dir.y, -dir.x);
                    // Skip if this diagonal is part of a clean parallel gutter with a neighbor.
                    if (has_parallel_gutter_partner(final_polys, dropped, q, V[i],
                                                    V[(i + 1) % V.size()], nrm, width, height)) {
                        break;
                    }
                    single_diags.push_back(SingleDiagInfo{
                            q,
                            V[i],
                            V[(i + 1) % V.size()],
                            cv::Point2d(0.5 * (V[i].x + V[(i + 1) % V.size()].x),
                                        0.5 * (V[i].y + V[(i + 1) % V.size()].y)),
                            dir,
                            nrm,
                            len,
                            cv::boundingRect(final_polys[q]) & page_rect});
                    break;
                }
            }

            const double dim = static_cast<double>(std::min(width, height));
            const int prox_pad = std::max(6, cvRound(0.025 * dim));
            const double edge_prox_max = 0.06 * dim;

            std::vector<char> force_outward(final_polys.size(), 0);
            for (size_t i = 0; i < single_diags.size(); ++i) {
                for (size_t j = i + 1; j < single_diags.size(); ++j) {
                    const SingleDiagInfo& d1 = single_diags[i];
                    const SingleDiagInfo& d2 = single_diags[j];

                    const cv::Rect grown1(d1.bbox.x - prox_pad, d1.bbox.y - prox_pad,
                                          d1.bbox.width + 2 * prox_pad,
                                          d1.bbox.height + 2 * prox_pad);
                    if ((grown1 & d2.bbox).empty()) continue;

                    const bool already_overlapping =
                            neighbor_contact_px(final_polys, dropped, d1.panel, final_polys[d2.panel],
                                                0, width, height) > 0;

                    // Non-parallel diagonals (opposing/crossing wedges) facing or crossing closely.
                    const bool non_parallel = std::fabs(d1.nrm.dot(d2.nrm)) < 0.85;
                    const double mid_dist = std::hypot(d2.mid.x - d1.mid.x, d2.mid.y - d1.mid.y);
                    const bool facing_near =
                            non_parallel && mid_dist <= edge_prox_max &&
                            (d2.mid - d1.mid).dot(d1.nrm) > 0.0 &&
                            (d1.mid - d2.mid).dot(d2.nrm) > 0.0;

                    bool crossing_near = false;
                    if (non_parallel && !already_overlapping && !facing_near) {
                        cv::Point2d X;
                        if (line_intersection(d1.a, d1.dir, d2.a, d2.dir, X)) {
                            const double reach = 1.25 * std::max(d1.len, d2.len);
                            crossing_near = std::hypot(X.x - d1.mid.x, X.y - d1.mid.y) <= reach &&
                                            std::hypot(X.x - d2.mid.x, X.y - d2.mid.y) <= reach;
                        }
                    }

                    if (already_overlapping || facing_near || crossing_near) {
                        force_outward[d1.panel] = 1;
                        force_outward[d2.panel] = 1;
                    }
                }
            }

            for (size_t q = 0; q < final_polys.size(); ++q) {
                if (!force_outward[q]) continue;
                if (snap_single_diag_panel_outward(q, /*allow_overlap=*/true, /*bubble_only=*/false)) {
                    LOGI("resolve_regular_page_single_diagonal: panel %d snapped outward (pair conflict)",
                         static_cast<int>(q));
                }
            }
        }

        // ---- Case 4: single corner diagonal slicing an owned / shared bubble -> square it outward ----
        // Primary and shared (secondary) owners both count. Only panels with exactly one diagonal are
        // touched, and only when that diagonal really cuts through one of their bubbles.
        for (size_t q = 0; q < final_polys.size(); ++q) {
            if (!is_active(q) || count_diagonals(final_polys[q]) != 1) continue;
            if (snap_single_diag_panel_outward(q, /*allow_overlap=*/false, /*bubble_only=*/true)) {
                LOGI("resolve_regular_page_single_diagonal: panel %d squared (diagonal slices bubble)",
                     static_cast<int>(q));
            }
        }

        // ---- Preserved Rule: Strictly ONE leftover diagonal edge on the regular page ----
        int total_diags = 0;
        size_t target_p = final_polys.size();
        for (size_t q = 0; q < final_polys.size(); ++q) {
            if (!is_active(q)) continue;
            const int d = count_diagonals(final_polys[q]);
            if (d > 0) {
                total_diags += d;
                target_p = q;
            }
        }
        if (total_diags != 1 || target_p >= final_polys.size()) return;

        if (snap_single_diag_panel_outward(target_p, /*allow_overlap=*/true, /*bubble_only=*/false)) {
            LOGI("resolve_regular_page_single_diagonal: panel %d squared (single-diagonal rule)",
                 static_cast<int>(target_p));
        }
    }

}  // namespace panelshift::internal

