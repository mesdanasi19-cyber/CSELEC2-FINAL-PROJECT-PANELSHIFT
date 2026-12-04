#include "panel_layout_align.h"

namespace panelshift::internal {

    void collect_outermost_edges(const std::vector<std::vector<cv::Point>>& polys, int width,
                                 int height, std::vector<OuterEdge>& out,
                                 bool allow_diagonal_outer) {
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
                                      int height, bool allow_diagonal_outer) {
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
namespace {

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

}  // namespace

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

namespace {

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

}  // namespace

    void parallelize_panel_gutters(std::vector<std::vector<cv::Point>>& base_polys, int width,
                                   int height, bool preserve_diagonals,
                                   const std::vector<char>* extruded_panels) {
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

}  // namespace panelshift::internal
