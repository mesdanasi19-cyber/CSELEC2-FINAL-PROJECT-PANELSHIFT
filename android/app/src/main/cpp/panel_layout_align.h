#pragma once

// panel_layout_align.h
// Step 2 of the panelshift_core.cpp modularization: page-wide base-panel layout
// alignment (outermost screen-parallel edges, parallel gutters, duplicate merge).
// All function bodies live, moved verbatim, in panel_layout_align.cpp.

#include "panelshift_internal.h"

namespace panelshift::internal {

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
                                 bool allow_diagonal_outer = true);

    void align_outermost_screen_sides(std::vector<std::vector<cv::Point>>& base_polys, int width,
                                      int height, bool allow_diagonal_outer = true);

    int count_page_diagonal_edges(const std::vector<std::vector<cv::Point>>& polys,
                                  int width, int height);

    inline int page_diagonal_limit(int width, int height) {
        return (width > height) ? 2 : kPageDiagonalNoSnapCount;
    }

    bool polygon_has_diagonal_edge(const std::vector<cv::Point>& poly, int width, int height);

    void parallelize_panel_gutters(std::vector<std::vector<cv::Point>>& base_polys, int width,
                                   int height, bool preserve_diagonals = false,
                                   const std::vector<char>* extruded_panels = nullptr);

// ---- 3-side-flush duplicate sub-panel merge ------------------------------------------
    // A detection that is (almost) entirely inside a larger one and shares >= 3 bounding-box sides
    // with it is a duplicate fragment of that panel: its speech bubbles move to the larger panel and
    // its polygon is cleared. Pairs with <= 2 flush sides (true nested / inset / corner panels) are
    // never touched.
    void merge_three_sided_duplicate_panels(std::vector<std::vector<cv::Point>>& polys,
                                            std::vector<int>* owner_panel, int width, int height);

}  // namespace panelshift::internal
