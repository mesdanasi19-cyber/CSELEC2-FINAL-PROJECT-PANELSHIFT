#pragma once

// panel_bubble_fusion.h
// Step 4 of the panelshift_core.cpp modularization: speech-bubble tail ownership,
// per-panel polygon extraction, bubble-side extrusion / fusion and the post-extrusion
// corner clean-up passes. All function bodies live in panel_bubble_fusion.cpp.
//
// Bubble extrusion no longer rasterises extension quads and re-traces a contour: protruding
// walls are shifted as whole infinite lines and re-intersected with their neighbouring walls
// (extrude_bubble_sides), so no stair-step / bevelled artefacts can appear.

#include "panelshift_internal.h"

namespace panelshift::internal {

    // Page-pixel cover geometry of one owned speech bubble / text box.
    //   core   : convex hull of the 160x160 mask pixels mapped to page coordinates (box640 corners
    //            when the mask is unusable). Defines "protrudes" and "is covered".
    //   padded : core inflated by the legacy bubble pad (max(4, size/150) px per axis); the shifted
    //            walls are placed so that this hull is enclosed.
    struct BubbleCover {
        std::vector<cv::Point2d> core;
        std::vector<cv::Point2d> padded;
    };

    void rect_polygon(const cv::Rect2d& box640, Polygon& out);

    int pick_panel_by_bubble_tail(const cv::Mat& bubble_mask160, const cv::Mat& mask_a,
                                  const cv::Mat& mask_b);

    void bubble_cover_hull(const BubbleMask& bm, int width, int height, BubbleCover& out);

    // Pass 3 pre-pass (sequential-order independence): the walls of `base_poly` that an owned bubble
    // protrudes past, plus walls already slanted against their opposite wall. Compute this for EVERY
    // panel before any panel is extruded and hand it to neighbours via NeighborPanel::protruded.
    void compute_protruded_segments(const std::vector<cv::Point>& base_poly,
                                    const std::vector<const BubbleMask*>& owned_bubbles,
                                    int width, int height, std::vector<ProtrudedSegment>& out);

    // Full-wall line shifting. Returns true when at least one wall was shifted. `out_poly` always
    // receives a usable polygon (the base polygon when nothing protrudes). `out_shifted` receives the
    // walls of `out_poly` that were bubble-shifted.
    // Replace extrude_bubble_sides, fuse_panel_polygon, and square_diagonal_corners declarations with:
    bool extrude_bubble_sides(const std::vector<cv::Point>& base_poly, const cv::Rect& fallback_box,
                              const std::vector<BubbleCover>& covers,
                              const std::vector<NeighborPanel>& neighbors, int width, int height,
                              std::vector<cv::Point>& out_poly,
                              std::vector<ProtrudedSegment>* out_shifted = nullptr,
                              bool skip_page_snap = false);

    void extract_base_panel(const cv::Mat& panel_mask160, const cv::Rect2d& box640, int width,
                            int height, FusionScratch& s, std::vector<cv::Point>& base_poly);

    void fuse_panel_polygon(const std::vector<cv::Point>& base_poly,
                            const std::vector<const BubbleMask*>& owned_bubbles,
                            const cv::Rect2d& box640, int width, int height,
                            const std::vector<NeighborPanel>& neighbors, FusionScratch& s,
                            Polygon& out, std::vector<cv::Point>* out_page_poly = nullptr,
                            std::vector<ProtrudedSegment>* out_shifted = nullptr,
                            bool skip_page_snap = false);

    bool straighten_cut_residual_edges(const std::vector<std::vector<cv::Point>>& polys,
                                       const std::vector<char>& dropped, size_t p, int width,
                                       int height, double snap_deg, std::vector<cv::Point>& out);

    bool snap_corner_two_sided(std::vector<std::vector<cv::Point>>& polys,
                               const std::vector<char>& dropped, size_t p, int width, int height);

    void snap_single_diagonal_outward(std::vector<std::vector<cv::Point>>& final_polys,
                                      const std::vector<char>& dropped,
                                      const std::vector<char>& has_extrusion,
                                      int width, int height, bool skip_page_snap);

    void square_diagonal_corners(std::vector<std::vector<cv::Point>>& final_polys,
                                 const std::vector<char>& dropped,
                                 const std::vector<BubbleMask>& bubbles,
                                 const std::vector<int>& owner_panel, int width, int height,
                                 bool skip_page_snap,
                                 const std::vector<std::vector<cv::Point2d>>* protect_pts = nullptr);

    // Pass 4 protection: any panel in `polys` that covered all of its `protect_pts` (owned-bubble core
    // hull vertices) in `reference` but no longer does is reset to its `reference` polygon. Call it
    // after every post-extrusion pass (and refresh `reference = polys` afterwards).
    void restore_uncovered_bubble_walls(std::vector<std::vector<cv::Point>>& polys,
                                        const std::vector<std::vector<cv::Point>>& reference,
                                        const std::vector<std::vector<cv::Point2d>>& protect_pts,
                                        const std::vector<char>& dropped);

    // Dedicated Pass 4 fallback: when a regular page (!skip_page_snap) still has exactly ONE
    // leftover diagonal edge across all active panels, square it outward (preferring zero added
    // neighbor contact, then allowing bounded overlap so adjacent neighbors do not block it).
    void resolve_regular_page_single_diagonal(
            std::vector<std::vector<cv::Point>>& final_polys,
            const std::vector<char>& dropped,
            const std::vector<BubbleMask>& bubbles,
            const std::vector<int>& owner_panel,
            const std::vector<std::vector<cv::Point2d>>& protect_pts,
            int width, int height, bool skip_page_snap);

}  // namespace panelshift::internal
