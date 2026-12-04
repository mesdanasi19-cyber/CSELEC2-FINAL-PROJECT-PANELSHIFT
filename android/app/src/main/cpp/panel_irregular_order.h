#pragma once

// panel_irregular_order.h
//
// Reading-order proxies for irregular / diagonal pages and for regular pages that
// contain L-shaped or carved panels.
//
// sort_reading_order() works on axis-aligned bounding boxes. On pages with slanted
// gutters, the boxes of neighbouring panels overlap heavily; on regular pages an
// L-shaped (or carved) panel's box stretches across its cut-out and swallows its
// neighbours. Both make the sorted order unstable.
//
// build_regularized_order_polys() produces one "order proxy" polygon per panel that
// is used ONLY to compute the boxes fed to sort_reading_order(). The real outlines
// (final_polys) are never modified; the caller reorders final_polys with the result.

#include <opencv2/core.hpp>

#include <vector>

namespace panelshift {
namespace internal {

// Builds out_order_polys, index-aligned 1-to-1 with final_polys
// (out_order_polys.size() == final_polys.size(), always).
//
//  - Empty / degenerate entries (< 3 vertices) are copied unchanged.
//  - 4-vertex axis-aligned panels are copied unchanged, so a page made only of
//    such rectangles yields out_order_polys == final_polys (no-op).
//  - Panels with a diagonal edge get an axis-aligned proxy whose walls sit at the
//    length-weighted mean position of the edges facing each side, so slanted
//    gutters no longer produce overlapping boxes.
//  - Orthogonal panels with more than 4 vertices (L-shaped / stepped / carved) get
//    their largest inscribed rectangle as proxy, when it covers at least half of
//    the polygon's area.
//  - Proxies that overlap after normalization are separated with a light 1-on-1
//    carve (true inset pairs are skipped).
//
// Any proxy step that fails, or whose result fails is_valid_panel_bounds(), reverts
// that single panel to final_polys[i].
void build_regularized_order_polys(const std::vector<std::vector<cv::Point>>& final_polys,
                                   int width, int height,
                                   std::vector<std::vector<cv::Point>>& out_order_polys);

}  // namespace internal
}  // namespace panelshift
