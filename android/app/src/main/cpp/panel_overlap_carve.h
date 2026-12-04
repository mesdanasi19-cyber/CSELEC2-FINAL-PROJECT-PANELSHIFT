#pragma once

// panel_overlap_carve.h
// Step 3 of the panelshift_core.cpp modularization: page-wide base-panel overlap
// cutting (Priority 1 / Priority 2) and the cut-panel clean-up helpers. All function
// bodies live, moved verbatim, in panel_overlap_carve.cpp.

#include "panelshift_internal.h"

namespace panelshift::internal {

    double shape_irregularity(const std::vector<cv::Point>& poly);

    void trim_thin_cut_excess(cv::Mat& carved, double ref_area, double min_keep_ratio, int width,
                              int height);

    bool carve_panel_against(std::vector<std::vector<cv::Point>>& polys, size_t target,
                             const std::vector<size_t>& cutters, int gap_pad,
                             const cv::Mat& gap_kernel, int width, int height,
                             double min_keep_ratio);

    void merge_collinear_vertices(std::vector<cv::Point>& poly, double min_edge_px);

    bool orthogonalize_regular_cut(std::vector<cv::Point>& poly, int width, int height);

    bool clean_cut_polygon(const std::vector<cv::Point>& poly, double min_area, int width,
                           int height, std::vector<cv::Point>& out,
                           bool allow_orthogonalize = false);

    double cut_polygon_solidity(const std::vector<cv::Point>& poly);

    bool is_regular_cut_polygon(const std::vector<cv::Point>& poly);

    bool is_bogus_cut_fragment(const std::vector<cv::Point>& poly);

    bool largest_inscribed_rect(const cv::Mat& mask, cv::Rect& best);

    bool carve_neighbors_without_encapsulation(
            const std::vector<std::vector<cv::Point>>& polys,
            const std::vector<std::vector<cv::Point>>& raw_polys, size_t target, double orig_area,
            double min_keep_ratio, const std::vector<char>& exempt, int gap_pad, int width,
            int height, std::vector<cv::Point>& out, bool skip_page_snap = false,
            bool apply_regular_gate = true);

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
                                               bool apply_bogus_guards = true);

    void carve_base_panel_overlaps(std::vector<std::vector<cv::Point>>& base_polys,
                                   const std::vector<float>& scores, int width, int height,
                                   CutRectLog& rect_log, bool skip_page_snap = false,
                                   const std::vector<const cv::Mat*>* panel_masks160 = nullptr);

}  // namespace panelshift::internal
