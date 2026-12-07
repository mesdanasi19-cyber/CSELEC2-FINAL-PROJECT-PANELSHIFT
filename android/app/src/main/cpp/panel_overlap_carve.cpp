#include "panel_overlap_carve.h"

#include "panel_layout_align.h"

#include <android/log.h>

// LOGI is used by carve_base_panel_overlaps (try_encapsulated_l_cut); same definitions as
// in panelshift_core.cpp.
#define LOG_TAG "PanelShiftYolo"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)

namespace panelshift::internal {

// ---- Page-wide base-panel refinement: two-priority overlap cutting -----------------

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
                           bool allow_orthogonalize) {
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
            int height, std::vector<cv::Point>& out, bool skip_page_snap,
            bool apply_regular_gate) {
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
                                               bool skip_page_snap,
                                               bool allow_ngon_fallback,
                                               bool* used_ngon_fallback,
                                               bool preserve_diagonal_edges,
                                               bool apply_bogus_guards) {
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

    void carve_base_panel_overlaps(std::vector<std::vector<cv::Point>>& base_polys,
                                   const std::vector<float>& scores, int width, int height,
                                   CutRectLog& rect_log, bool skip_page_snap,
                                   const std::vector<const cv::Mat*>* panel_masks160) {
        (void) scores;
        rect_log.replaced.clear();
        rect_log.ngon_fallback.clear();
        rect_log.cut_panels.clear();
        rect_log.had_priority1_cut = false;
        const std::vector<std::vector<cv::Point>> raw_polys = base_polys;
        if (base_polys.size() < 2 || width <= 0 || height <= 0) return;

        const double scale = static_cast<double>(std::min(width, height));
        const int gap_pad = std::max(
                0, static_cast<int>(std::lround(
                        0.5 * static_cast<double>(kPanelSpacingNorm) * scale)));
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
                if (is_completely_inside(grid.areas[target], grid.areas[q],
                                         grid.overlap(target, q))) {
                    exempt[q] = 1;
                }
            }
        };

        const auto erase_logged = [](std::vector<size_t> &log, size_t idx) {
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
                                                      min_keep_ratio, exempt, gap_pad, width,
                                                      height,
                                                      outline, replaced,
                                                      skip_page_snap && !force_strict_snap,
                                                      allow_ngon_fallback, &used_ngon_fallback,
                                                      preserve_diagonal_edges,
                                                      apply_bogus_guards)) {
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
        // Panels overlapping >= 2 neighbors that do NOT sit along the page border are treated as
        // floating center overlays: Priority 1 skips them, and Priority 2 makes the surrounding
        // grid panels yield around them instead of carving the center panel into pieces.
        const double edge_near_tol = std::max(6.0, 0.045 * scale);
        const auto has_side_near_page_edge = [&](const std::vector<cv::Point>& poly) -> bool {
            if (poly.size() < 3) return false;
            const cv::Rect b = cv::boundingRect(poly);
            return b.x <= edge_near_tol ||
                   b.y <= edge_near_tol ||
                   (b.x + b.width) >= static_cast<double>(width) - edge_near_tol ||
                   (b.y + b.height) >= static_cast<double>(height) - edge_near_tol;
        };

        std::vector<char> is_center_overlay(base_polys.size(), 0);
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

                if (!has_side_near_page_edge(base_polys[p])) {
                    is_center_overlay[p] = 1;
                    continue;
                }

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
            if (carve_panel_against(base_polys, target, target_neighbors, gap_pad, gap_kernel,
                                    width,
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
            const cv::Mat *m = (*panel_masks160)[i];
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
            for (const cv::Point &v: base_polys[i]) {
                pts.emplace_back(
                        clampi(cvRound(static_cast<double>(v.x) * sx * (1 << kShift)), 0,
                               kProtoSize << kShift),
                        clampi(cvRound(static_cast<double>(v.y) * sy * (1 << kShift)), 0,
                               kProtoSize << kShift));
            }
            bleed_poly160.create(kProtoSize, kProtoSize, CV_8U);
            bleed_poly160.setTo(cv::Scalar(0));
            const cv::Point *data = pts.data();
            const int npts = static_cast<int>(pts.size());
            cv::fillPoly(bleed_poly160, &data, &npts, 1, cv::Scalar(255), cv::LINE_8, kShift);
            const int poly_px = cv::countNonZero(bleed_poly160);
            if (poly_px <= 0) return -1.0;

            cv::dilate(*m, bleed_mask160, bleed_kernel);
            cv::subtract(bleed_poly160, bleed_mask160, bleed_out160);
            return static_cast<double>(cv::countNonZero(bleed_out160)) /
                   static_cast<double>(poly_px);
        };

        // Priority 2 yield choice: the SMALLER panel cuts through the BIGGER one by default, i.e. the
        // larger-area panel yields, whenever the areas differ meaningfully
        // (big_area > kYieldBigAreaRatio * small_area). Bleed-fraction safety override: if the
        // smaller panel bleeds outside its own raw 160x160 mask by more than
        // kYieldSmallBleedOverride more than the larger one, the smaller (bloated / hallucinated)
        // panel yields instead so it cannot carve into a clean main panel. Near-equal areas keep the
        // bleed_fraction -> shape_irregularity -> smaller-area tie-breakers.
        const bool diagonal_page_p2 = skip_page_snap && !rect_log.had_priority1_cut;

        const auto pick_yield = [&](size_t p, size_t q, double overlap) -> size_t {
            if (is_center_overlay[p] != is_center_overlay[q]) {
                return is_center_overlay[p] ? q : p;
            }            const double area_p = grid.areas[p];
            const double area_q = grid.areas[q];
            const double bleed_p = bleed_fraction(p);
            const double bleed_q = bleed_fraction(q);
            const double irreg_p = shape_irregularity(base_polys[p]);
            const double irreg_q = shape_irregularity(base_polys[q]);

            const size_t big = area_p >= area_q ? p : q;
            const size_t small = (big == p) ? q : p;
            const double big_area = std::max(area_p, area_q);
            const double small_area = std::min(area_p, area_q);
            const bool neither_p1 = (was_target[p] == 0 && was_target[q] == 0);
            if (neither_p1 && big_area > kYieldBigAreaRatio * small_area) {
                const double bleed_big = (big == p) ? bleed_p : bleed_q;
                const double bleed_small = (small == p) ? bleed_p : bleed_q;
                if (bleed_big >= 0.0 && bleed_small >= 0.0 &&
                    bleed_small - bleed_big > kYieldSmallBleedOverride) {
                    return small;
                }
                const double irreg_big = (big == p) ? irreg_p : irreg_q;
                const double irreg_small = (small == p) ? irreg_p : irreg_q;
                if (!diagonal_page_p2 &&
                    irreg_small - irreg_big > kYieldSmallIrregOverride) {
                    return small;
                }
                return big;
            }

            if (bleed_p >= 0.0 && bleed_q >= 0.0) {
                if (bleed_p > bleed_q + kYieldBleedTie) return p;
                if (bleed_q > bleed_p + kYieldBleedTie) return q;
            } else {
                const double loss_p = overlap / area_p;
                const double loss_q = overlap / area_q;
                if (loss_p < loss_q - kYieldBleedTie) return p;
                if (loss_q < loss_p - kYieldBleedTie) return q;
            }
            if (irreg_p > irreg_q + kIrregularityTie) return p;
            if (irreg_q > irreg_p + kIrregularityTie) return q;
            return area_p < area_q ? p : q;
        };

        // True when subtracting `other` (+ gap_pad) from `who` would NOT open a notch in who's outer
        // outline: other sits in who's interior, so the cut only punches a hole that RETR_EXTERNAL
        // ignores (the outline area barely changes while the overlap is large) and the carve would
        // either be a silent no-op or corrupt who. Callers fall back to the swapped roles / leave the
        // inset alone.
        const auto carve_leaves_interior_hole = [&](size_t who, size_t other) -> bool {
            if (base_polys[who].size() < 3 || base_polys[other].size() < 3) return false;
            const cv::Rect page_rect(0, 0, width, height);
            const cv::Rect bbox = cv::boundingRect(base_polys[who]) & page_rect;
            if (bbox.empty()) return false;
            const int pad = gap_pad + 1;
            const cv::Rect roi = cv::Rect(bbox.x - pad, bbox.y - pad, bbox.width + 2 * pad,
                                          bbox.height + 2 * pad) &
                                 page_rect;
            if (roi.empty()) return false;

            cv::Mat region(roi.size(), CV_8U, cv::Scalar(0));
            cv::Mat cut_mask(roi.size(), CV_8U, cv::Scalar(0));
            raster_polygon(region, base_polys[who], roi.tl());
            raster_polygon(cut_mask, base_polys[other], roi.tl());
            if (gap_pad > 0) cv::dilate(cut_mask, cut_mask, gap_kernel);

            cv::Mat overlap_mask;
            cv::bitwise_and(region, cut_mask, overlap_mask);
            const double overlap_px = static_cast<double>(cv::countNonZero(overlap_mask));
            if (!(overlap_px > 0.0)) return false;

            cv::Mat carved;
            cv::subtract(region, cut_mask, carved);

            const auto external_area = [&](const cv::Mat &mask) -> double {
                std::vector<std::vector<cv::Point>> contours;
                cv::findContours(mask, contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE,
                                 roi.tl());
                double sum = 0.0;
                for (const std::vector<cv::Point> &ct: contours) {
                    sum += std::fabs(cv::contourArea(ct));
                }
                return sum;
            };
            const double removed = external_area(region) - external_area(carved);
            return removed < kInteriorHoleMinRemovalRatio * overlap_px;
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
                                                const std::vector<cv::Point> &backup,
                                                double orig_area) -> bool {
            const size_t n = backup.size();
            if (n != 4 && n != 5) return false;
            if (base_polys[other].size() != 4) return false;

            // Tilt of an edge off its nearest axis in degrees (0 = axis-aligned, 45 = worst);
            // negative for a zero-length edge.
            const auto edge_tilt_deg = [](const cv::Point &a, const cv::Point &b) -> double {
                constexpr double kRadToDeg = 180.0 / 3.14159265358979323846;
                const double dx = std::fabs(static_cast<double>(b.x) - static_cast<double>(a.x));
                const double dy = std::fabs(static_cast<double>(b.y) - static_cast<double>(a.y));
                if (dx == 0.0 && dy == 0.0) return -1.0;
                const double angle_deg = std::atan2(dy, dx) * kRadToDeg;
                return std::min(angle_deg, 90.0 - angle_deg);
            };

            // `other` must be a rectangle: 4 vertices, every edge roughly horizontal / vertical.
            for (size_t i = 0; i < 4; ++i) {
                const double t = edge_tilt_deg(base_polys[other][i],
                                               base_polys[other][(i + 1) % 4]);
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
            const cv::Point2d P0(static_cast<double>(backup[ip].x),
                                 static_cast<double>(backup[ip].y));
            const cv::Point2d A(static_cast<double>(backup[ia].x),
                                static_cast<double>(backup[ia].y));
            const cv::Point2d B(static_cast<double>(backup[ib].x),
                                static_cast<double>(backup[ib].y));
            const cv::Point2d N1(static_cast<double>(backup[in1].x),
                                 static_cast<double>(backup[in1].y));

            // Snap an almost-axis-aligned edge to an exact horizontal / vertical line through its
            // midpoint (the edge tilt was verified <= kOuterMaxTiltDeg above).
            const auto snapped_line = [](const cv::Point2d &a, const cv::Point2d &b,
                                         cv::Point2d &point, cv::Point2d &dir) {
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
            cv::findContours(carved, contours, cv::RETR_EXTERNAL, cv::CHAIN_APPROX_SIMPLE,
                             roi.tl());
            const std::vector<cv::Point> *largest = largest_contour(contours);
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
                                           static_cast<float>(lb.height) /
                                           static_cast<float>(height));
            }
            if (ok) {
                std::vector<char> only_other(base_polys.size(), 1);
                only_other[other] = 0;
                ok = neighbor_contact_px(base_polys, only_other, who, l_poly, 0, width, height) ==
                     0;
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

        const auto try_carve_p2 = [&](size_t who, size_t other,
                                      bool* interior_hole_blocked = nullptr) -> bool {
            if (interior_hole_blocked != nullptr) *interior_hole_blocked = false;
            const std::vector<cv::Point> backup = base_polys[who];
            const double orig_area = std::fabs(cv::contourArea(backup));
            dominant[0] = other;
            mark_exempt_parents(who);
            const bool p1_cut_panel = was_target[who] != 0;
            const bool diagonal_page = skip_page_snap && !rect_log.had_priority1_cut;

            // `who` is the LARGER panel of the pair (the smaller `other` cuts through it). Carving it
            // must never leave an interior hole or delete it; when `other` sits inside `who`'s
            // interior, leave `other` intact as an inset without swapping roles.
            const bool who_is_larger = orig_area > grid.areas[other];
            if (who_is_larger && carve_leaves_interior_hole(who, other)) {
                if (interior_hole_blocked != nullptr) *interior_hole_blocked = true;
                return false;
            }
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
                    const std::vector<cv::Point> *largest = largest_contour(ortho_contours);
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
                                               static_cast<float>(ob.y) /
                                               static_cast<float>(height),
                                               static_cast<float>(ob.width) /
                                               static_cast<float>(width),
                                               static_cast<float>(ob.height) /
                                               static_cast<float>(height));
                        }
                        if (ortho_ok) {
                            std::vector<char> only_other(base_polys.size(), 1);
                            only_other[other] = 0;
                            ortho_ok =
                                    neighbor_contact_px(base_polys, only_other, who, ortho_poly, 0,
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
                if (!clean_cut_polygon(base_polys[who], kCarveMinKeepRatio * orig_area, width,
                                       height,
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
                if (!clean_cut_polygon(base_polys[who], 0.0, width, height, fragment,
                                       allow_ortho)) {
                    fragment = base_polys[who];
                }
                carved_is_bogus = is_bogus_cut_fragment(fragment);
            }
            if (refine_cut(who, orig_area, kCarveMinKeepRatio, rect_log.had_priority1_cut,
                    /*allow_ngon_fallback=*/true, /*preserve_diagonal_edges=*/true,
                    /*clear_on_fail=*/false, /*apply_bogus_guards=*/!p1_cut_panel)) {
                return true;
            }
            if (carved_is_bogus && !who_is_larger && is_regular_cut_polygon(base_polys[other])) {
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
        std::sort(pairs.begin(), pairs.end(), [](const PairCand &a, const PairCand &b) {
            if (a.share != b.share) return a.share > b.share;
            if (a.p != b.p) return a.p < b.p;
            return a.q < b.q;
        });

        for (const PairCand &pc: pairs) {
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

}  // namespace panelshift::internal
