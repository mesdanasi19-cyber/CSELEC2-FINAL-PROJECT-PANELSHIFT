#pragma once

// panel_bubble_crop.h
//
// Phase 1 of high-resolution per-panel bubble detection and reading-order sorting.
//
// The legacy pipeline runs yolov8n_panels_bubbles_seg.onnx once on the whole page squeezed into
// 640x640, so on wide pages / splash pages a speech bubble shrinks to a few pixels. This module
// is a SECOND stage that runs AFTER every panel has been detected, carved, extruded, trimmed and
// reading-ordered. It never reads or writes the panel outlines (they are const inputs):
//
//   1. every finalized panel's bounding box (+ small padding) is cropped from the full-resolution
//      CV_8UC4 frame; a crop that is much wider (or taller) than square is split into overlapping
//      tiles; a crop that would be sampled no finer than the full-page pass is skipped,
//   2. each crop / tile is resized to 640x640 and run through the same cv::dnn::Net,
//   3. the bubble boxes are mapped back to full-page pixels,
//   4. seam fragments are re-joined and duplicates (across tiles, neighbouring panels' padded
//      crops and the legacy full-page pass) are removed by a priority NMS,
//   5. every bubble is linked to the sorted panel (P0, P1, ...) that owns it,
//   6. the bubbles are put into reading order: grouped by the owner's reading-order index, and
//      inside a group ordered with panelshift::sort_reading_order (same row / column tolerances
//      as the panels). Unowned bubbles come last, ordered by page position.
//
// Thread-safety: the module has no globals. The caller (process_comic_panels) holds g_mutex for
// the whole call and passes the net plus a Scratch whose buffers are reused between calls.

#include <opencv2/core.hpp>
#include <opencv2/dnn.hpp>

#include <cstddef>
#include <vector>

#include "panel_postprocess.h"
#include "panelshift_internal.h"

namespace panelshift::bubblecrop {

// One bubble in FULL-PAGE PIXEL coordinates.
struct PageBubble {
    cv::Rect2d box;        // x, y, width, height in page pixels
    float score = 0.0f;    // detector confidence
    int owner = -1;        // sorted panel index (P0, P1, ...), -1 = unowned
    bool from_crop = false;  // true: found by the high-resolution crop pass
};

// Reusable working buffers. The caller may point tile_rgba / blob at its own preallocated 640x640
// CV_8UC4 / 1x3x640x640 CV_32F Mats (cv::Mat assignment shares the data) so no extra memory is
// allocated; the module only ever create()s them with exactly those sizes.
struct Scratch {
    cv::Mat tile_rgba;
    cv::Mat blob;
    cv::Mat det_copy;
    cv::Mat owner_mask;
    std::vector<cv::Mat> outs;
    std::vector<cv::Rect2d> boxes;
    std::vector<float> scores;
    std::vector<int> keep;
};

struct StageStats {
    int panels_cropped = 0;     // panels that went through the crop pass
    int panels_skipped = 0;     // valid panels that were skipped (no resolution gain, too small, budget)
    int inferences = 0;         // extra forward passes executed
    int crop_detections = 0;    // bubble boxes found by the crop pass before dedup
    int full_page_dropped = 0;  // legacy bubbles dropped as unconfirmed by their cropped panel
    int final_count = 0;        // bubbles returned
};

struct Tile {
    cv::Rect rect;          // page pixels
    bool seam_lo = false;   // an interior seam lies on the low edge (left / top)
    bool seam_hi = false;   // an interior seam lies on the high edge (right / bottom)
};

// Splits `region` into overlapping tiles along its longer side when its long/short ratio exceeds
// kTileAspectTrigger, otherwise returns the region as ONE tile. `axis` is 0 (single tile), 1 (tiles
// side by side, split along x) or 2 (tiles stacked, split along y). Returns false on an empty region.
bool plan_panel_tiles(const cv::Rect& region, std::vector<Tile>& tiles, int& axis);

// How many times finer a tile is sampled by the crop pass than by the full-page 640x640 pass:
// max(page_w / tile_w, page_h / tile_h). ~1.0 means the crop would be redundant.
double tile_resolution_gain(const cv::Rect& tile, int page_w, int page_h);

// Puts bubbles into reading order: ascending owner index, each group ordered by
// panelshift::sort_reading_order; unowned bubbles (owner < 0) last, ordered the same way.
void order_bubbles_reading_order(std::vector<PageBubble>& bubbles, int page_w, int page_h);

// Runs the whole second stage.
//   frame               full-resolution page, CV_8UC4 (not modified)
//   sorted_panel_polys  final panel outlines in page pixels, INDEXED BY SORTED PANEL INDEX
//                       (an empty outline = no such panel; never modified)
//   bubbles             IN : bubbles of the legacy full-page pass (from_crop = false, owner = the
//                           legacy sorted owner or -1)
//                       OUT: the final, deduplicated, owned and reading-ordered bubbles
// Never throws for per-panel failures: a panel whose crop inference fails keeps its legacy bubbles.
StageStats run_panel_bubble_stage(cv::dnn::Net& net,
                                  const std::vector<cv::String>& out_names,
                                  const cv::Mat& frame,
                                  const std::vector<std::vector<cv::Point>>& sorted_panel_polys,
                                  std::vector<PageBubble>& bubbles,
                                  Scratch& scratch);

}  // namespace panelshift::bubblecrop
