#pragma once

// panel_border_trim.h
// Pass 4 border cleaning for the final panel outlines, using grayscale scanlines of the page bitmap.
//
//   Phase 1 (inward):  crops leftover white gutter strips and thin black panel-frame lines off the
//                      axis-aligned edges. An owned speech bubble no longer cancels the whole edge:
//                      the trim depth is clamped to the clearance between the edge and the bubble.
//   Phase 2 (outward): where an edge is clipped across an angled / stepped border, the border line
//                      (thin black frame with a uniform white gutter on its outer side) is fitted and
//                      retraced until it meets the adjacent edges, so the panel follows the true border.

#include <opencv2/core.hpp>

#include <vector>

#include "panelshift_internal.h"

namespace panelshift::internal {

// Cleans, in place, the axis-aligned edges of every active polygon in `polys`.
//
//  rgba_frame   page bitmap (CV_8UC4, width x height); converted to grayscale once per call.
//  polys        page-pixel panel outlines (final_polys), index-aligned with `dropped` / `owner_panel`.
//               A panel whose trimmed / expanded polygon fails validation keeps its previous polygon.
//  dropped      dropped[p] != 0 -> panel p is skipped (and ignored as a neighbor).
//  bubbles      speech bubbles / text boxes.
//  owner_panel  owner_panel[b] == p -> bubble b belongs to panel p. Inward trimming of an edge is
//               clamped to the distance between that edge and p's bubbles (0 when a bubble sits on or
//               outside the edge); expansion never loses coverage of a point a bubble box had.
//
// Outward expansion of a panel is rejected as a whole when a vertex moves farther than
// kBorderExpandMaxShiftNorm * min(width, height) or leaves the page, the area grows beyond
// kBorderExpandMaxAreaGrowth, the winding flips, the outline self-intersects, bubble coverage is
// lost, or neighbor_contact_px(...) against the other active polygons increases.
//
// Diagonal / slanted edges, reading order and bubble extrusion are not touched.
void trim_panel_border_outlines(const cv::Mat& rgba_frame,
                                std::vector<std::vector<cv::Point>>& polys,
                                const std::vector<char>& dropped,
                                const std::vector<BubbleMask>& bubbles,
                                const std::vector<int>& owner_panel,
                                int width, int height);

}  // namespace panelshift::internal
