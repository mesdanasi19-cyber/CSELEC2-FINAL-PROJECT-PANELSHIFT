#include <opencv2/core.hpp>
#include <opencv2/imgproc.hpp>
#include <opencv2/dnn.hpp>
#include <jni.h>
#include <android/log.h>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <limits>
#include <memory>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

// panel_postprocess.h: only sort_reading_order() (and the Box / Params types it
// needs) is still used. It orders the segmented panels by their bounding boxes, so
// the order the reader receives is the same as before the segmentation upgrade.
// Preferred layout: keep the header NEXT TO THIS FILE, it is then picked up
// automatically. The old Windows temp-folder path is kept only as a fallback so
// existing builds keep working; it breaks on any other machine / clean checkout,
// so once the header has been moved the #else branch can be deleted.
#include "panel_postprocess.h"

#include "panelshift_internal.h"
#include "panel_layout_align.h"
#include "panel_overlap_carve.h"
#include "panel_bubble_fusion.h"
#include "panel_irregular_order.h"
#include "panel_border_trim.h"
#include "panel_bubble_crop.h"

#define LOG_TAG "PanelShiftYolo"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

// Build with -DPANELSHIFT_PROFILE to log per-stage timings (ms) and how many
// detections survive each stage, for every page.
#ifdef PANELSHIFT_PROFILE
#define PS_TICK(name) const int64 name = cv::getTickCount()
#define PS_MS(a, b) (static_cast<double>((b) - (a)) * 1000.0 / cv::getTickFrequency())
#define PS_COUNT(name, expr) const size_t name = (expr)
#else
#define PS_TICK(name) ((void)0)
#define PS_MS(a, b) (0.0)
#define PS_COUNT(name, expr) ((void)0)
#endif


using namespace panelshift::internal;

namespace {

// Constants, shared structs and low-level geometry helpers now live in
// panelshift_internal.h (namespace panelshift::internal).

// ---- Shared state & thread-safety audit ---------------------------------------
    std::mutex g_mutex;
    std::unique_ptr<cv::dnn::Net> g_net;
    std::vector<cv::String> g_out_names;

    cv::Mat g_blob;
    cv::Mat g_small_rgba;

    // Working buffers of the second-stage per-panel bubble pass (panel_bubble_crop.h). Guarded by
    // g_mutex like everything above; tile_rgba / blob are pointed at g_small_rgba / g_blob for the
    // stage, so it allocates no extra 640x640 buffers.
    panelshift::bubblecrop::Scratch g_bubble_scratch;

    int write_panels(float* out_buffer, int max_floats, int max_panels,
                     const std::vector<Polygon>& polygons, size_t* out_pos = nullptr) {
        if (out_buffer == nullptr || max_floats < 1) {
            if (out_pos != nullptr) *out_pos = 0;
            return 0;
        }
        out_buffer[0] = 0.0f;

        const size_t capacity = static_cast<size_t>(max_floats);
        size_t pos = 1;
        int count = 0;
        for (const Polygon& poly : polygons) {
            if (count >= max_panels) break;
            if (poly.size() < 3) continue;
            const size_t needed = 1 + 2 * poly.size();
            if (needed > capacity - pos) continue;

            out_buffer[pos++] = static_cast<float>(poly.size());
            for (const cv::Point2f& p : poly) {
                out_buffer[pos++] = p.x;
                out_buffer[pos++] = p.y;
            }
            ++count;
        }
        out_buffer[0] = static_cast<float>(count);
        if (out_pos != nullptr) *out_pos = pos;
        return count;
    }

    void write_bubbles(float* out_buffer, int max_floats, size_t start_pos,
                       const std::vector<BubbleMask>& bubbles,
                       const std::vector<int>& sorted_owner_panel) {
        if (out_buffer == nullptr || max_floats < 1) return;
        const size_t capacity = static_cast<size_t>(max_floats);
        if (start_pos >= capacity) return;

        const size_t count_pos = start_pos;
        size_t pos = start_pos + 1;
        out_buffer[count_pos] = 0.0f;

        constexpr float kInv = 1.0f / static_cast<float>(kInputSize);
        int count = 0;
        for (size_t b = 0; b < bubbles.size(); ++b) {
            if (capacity - pos < 5) break;
            const cv::Rect2d& box = bubbles[b].box640;
            const float x0 = clamp01(static_cast<float>(box.x) * kInv);
            const float y0 = clamp01(static_cast<float>(box.y) * kInv);
            const float x1 = clamp01(static_cast<float>(box.x + box.width) * kInv);
            const float y1 = clamp01(static_cast<float>(box.y + box.height) * kInv);
            const float w = x1 - x0;
            const float h = y1 - y0;
            if (!(w > 0.0f) || !(h > 0.0f)) continue;

            const int owner = (b < sorted_owner_panel.size()) ? sorted_owner_panel[b] : -1;
            out_buffer[pos++] = x0;
            out_buffer[pos++] = y0;
            out_buffer[pos++] = w;
            out_buffer[pos++] = h;
            out_buffer[pos++] = static_cast<float>(owner);
            ++count;
        }
        out_buffer[count_pos] = static_cast<float>(count);
    }

    // Same output contract as write_bubbles ([count, x, y, w, h, owner, ...], normalised 0..1), but
    // for bubbles that are already in FULL-PAGE PIXELS and already in reading order (B0, B1, ...).
    void write_page_bubbles(float* out_buffer, int max_floats, size_t start_pos,
                            const std::vector<panelshift::bubblecrop::PageBubble>& bubbles,
                            int page_width, int page_height) {
        if (out_buffer == nullptr || max_floats < 1 || page_width <= 0 || page_height <= 0) return;
        const size_t capacity = static_cast<size_t>(max_floats);
        if (start_pos >= capacity) return;

        const size_t count_pos = start_pos;
        size_t pos = start_pos + 1;
        out_buffer[count_pos] = 0.0f;

        const float inv_w = 1.0f / static_cast<float>(page_width);
        const float inv_h = 1.0f / static_cast<float>(page_height);
        int count = 0;
        for (const panelshift::bubblecrop::PageBubble& pb : bubbles) {
            if (capacity - pos < 5) break;
            const float x0 = clamp01(static_cast<float>(pb.box.x) * inv_w);
            const float y0 = clamp01(static_cast<float>(pb.box.y) * inv_h);
            const float x1 = clamp01(static_cast<float>(pb.box.x + pb.box.width) * inv_w);
            const float y1 = clamp01(static_cast<float>(pb.box.y + pb.box.height) * inv_h);
            const float w = x1 - x0;
            const float h = y1 - y0;
            if (!(w > 0.0f) || !(h > 0.0f)) continue;

            out_buffer[pos++] = x0;
            out_buffer[pos++] = y0;
            out_buffer[pos++] = w;
            out_buffer[pos++] = h;
            out_buffer[pos++] = static_cast<float>(pb.owner);
            ++count;
        }
        out_buffer[count_pos] = static_cast<float>(count);
    }

    int write_full_page(float* out_buffer, int max_floats) {
        size_t pos = 0;
        const std::vector<Polygon> page{
                Polygon{{0.0f, 0.0f}, {1.0f, 0.0f}, {1.0f, 1.0f}, {0.0f, 1.0f}}};
        const int count = write_panels(out_buffer, max_floats, 1, page, &pos);
        if (out_buffer != nullptr && pos < static_cast<size_t>(max_floats)) {
            out_buffer[pos] = 0.0f;
        }
        return count;
    }

    inline void pack_row(const uint8_t* __restrict src, float* __restrict c0,
                         float* __restrict c1, float* __restrict c2, int n) {
        constexpr float kScale = static_cast<float>(1.0 / 255.0);
        constexpr int kSrc0 = kSwapRB ? 2 : 0;
        constexpr int kSrc2 = kSwapRB ? 0 : 2;
        for (int x = 0; x < n; ++x) {
            const uint8_t* p = src + 4 * x;
            c0[x] = static_cast<float>(p[kSrc0]) * kScale;
            c1[x] = static_cast<float>(p[1]) * kScale;
            c2[x] = static_cast<float>(p[kSrc2]) * kScale;
        }
    }

    void pack_input_blob(const cv::Mat& rgba, cv::Mat& blob) {
        constexpr int kPlane = kInputSize * kInputSize;
        const int sizes[4] = {1, 3, kInputSize, kInputSize};
        blob.create(4, sizes, CV_32F);
        float* const plane0 = reinterpret_cast<float*>(blob.data);
        for (int y = 0; y < kInputSize; ++y) {
            const size_t row = static_cast<size_t>(y) * kInputSize;
            pack_row(rgba.ptr<uint8_t>(y), plane0 + row, plane0 + kPlane + row,
                     plane0 + 2 * kPlane + row, kInputSize);
        }
    }

    bool pick_outputs(const std::vector<cv::Mat>& outs, const cv::Mat*& det, const cv::Mat*& proto) {
        det = nullptr;
        proto = nullptr;
        for (const cv::Mat& m : outs) {
            if (m.empty() || m.depth() != CV_32F) continue;
            if (m.dims == 3 && det == nullptr) {
                det = &m;
            } else if (m.dims == 4 && proto == nullptr) {
                proto = &m;
            }
        }
        if (det == nullptr || proto == nullptr) {
            LOGE("Model outputs are not a segmentation pair (outputs=%zu, det=%d, proto=%d). "
                 "Is this really yolov8n_panels_seg.onnx?",
                 outs.size(), det != nullptr, proto != nullptr);
            return false;
        }

        const int d1 = det->size[1];
        const int d2 = det->size[2];
        const bool transposed = d1 > d2;
        const int rows = transposed ? d2 : d1;
        const int cols = transposed ? d1 : d2;
        if (det->size[0] != 1 || rows != kDetRows || cols <= 0 || cols > kMaxAnchors) {
            LOGE("Unexpected detection tensor [%d,%d,%d]; expected [1,%d,N].", det->size[0], d1, d2,
                 kDetRows);
            return false;
        }
        if (proto->size[0] != 1 || proto->size[1] != kMaskCoeffs || proto->size[2] != kProtoSize ||
            proto->size[3] != kProtoSize) {
            LOGE("Unexpected prototype tensor [%d,%d,%d,%d]; expected [1,%d,%d,%d].", proto->size[0],
                 proto->size[1], proto->size[2], proto->size[3], kMaskCoeffs, kProtoSize, kProtoSize);
            return false;
        }
        return true;
    }

    void decode_proto_mask(const cv::Mat& logits, const cv::Rect2d& box640, cv::Mat& mask160) {
        constexpr float kToProto = static_cast<float>(kProtoSize) / static_cast<float>(kInputSize);
        const int mx1 = clampi(static_cast<int>(std::floor(box640.x * kToProto)), 0, kProtoSize);
        const int my1 = clampi(static_cast<int>(std::floor(box640.y * kToProto)), 0, kProtoSize);
        const int mx2 = clampi(static_cast<int>(std::ceil((box640.x + box640.width) * kToProto)), 0, kProtoSize);
        const int my2 = clampi(static_cast<int>(std::ceil((box640.y + box640.height) * kToProto)), 0, kProtoSize);

        mask160.create(kProtoSize, kProtoSize, CV_8U);
        mask160.setTo(cv::Scalar(0));
        const float* lg = logits.ptr<float>(0);
        for (int y = my1; y < my2; ++y) {
            uint8_t* mrow = mask160.ptr<uint8_t>(y);
            const float* lrow = lg + static_cast<size_t>(y) * kProtoSize;
            for (int x = mx1; x < mx2; ++x) {
                const float prob = 1.0f / (1.0f + std::exp(-lrow[x]));
                if (prob > kMaskThreshold) mrow[x] = 255;
            }
        }
    }

    bool is_valid_panel_box(const cv::Rect2d& box640) {
        constexpr float kInv = 1.0f / static_cast<float>(kInputSize);
        const float x0 = clamp01(static_cast<float>(box640.x) * kInv);
        const float y0 = clamp01(static_cast<float>(box640.y) * kInv);
        const float x1 = clamp01(static_cast<float>(box640.x + box640.width) * kInv);
        const float y1 = clamp01(static_cast<float>(box640.y + box640.height) * kInv);
        return is_valid_panel_bounds(x0, y0, x1 - x0, y1 - y0);
    }

}  // namespace

extern "C" {

__attribute__((visibility("default"))) __attribute__((used))
int initYoloModel(const char* model_path_cstr) {
    if (model_path_cstr == nullptr) {
        LOGE("Model path C-string is null.");
        return 0;
    }

    std::lock_guard<std::mutex> lock(g_mutex);
    if (g_net && !g_net->empty()) return 1;

    const std::string model_path(model_path_cstr);
    LOGI("Loading YOLO segmentation model from: %s", model_path.c_str());

    try {
        if (kDnnThreads > 0) cv::setNumThreads(kDnnThreads);

        cv::dnn::Net net = cv::dnn::readNetFromONNX(model_path);
        if (net.empty()) {
            LOGE("OpenCV readNetFromONNX returned an empty network.");
            return 0;
        }
        net.setPreferableBackend(cv::dnn::DNN_BACKEND_OPENCV);
        net.setPreferableTarget(cv::dnn::DNN_TARGET_CPU);

        const std::vector<cv::String> out_names = net.getUnconnectedOutLayersNames();

        g_small_rgba.create(kInputSize, kInputSize, CV_8UC4);
        g_small_rgba.setTo(cv::Scalar(255, 255, 255, 255));
        pack_input_blob(g_small_rgba, g_blob);
        net.setInput(g_blob);

        std::vector<cv::Mat> outs;
        net.forward(outs, out_names);
        const cv::Mat* det = nullptr;
        const cv::Mat* proto = nullptr;
        if (!pick_outputs(outs, det, proto)) {
            g_net.reset();
            return 0;
        }

        g_out_names = out_names;
        g_net.reset(new cv::dnn::Net(net));
        LOGI("YOLO segmentation model loaded and warmed up (threads=%d).", cv::getNumThreads());
        return 1;
    } catch (const cv::Exception& e) {
        LOGE("OpenCV exception during model load: %s", e.what());
    } catch (const std::exception& e) {
        LOGE("Standard exception during model load: %s", e.what());
    } catch (...) {
        LOGE("Unknown exception during model load.");
    }
    g_net.reset();
    return 0;
}

JNIEXPORT jint JNICALL
Java_com_panelshift_engine_PanelShiftNativeBridge_detectDocumentCorners(
        JNIEnv* env, jobject thiz, jlong native_handle) {
    return 1;
}

__attribute__((visibility("default"))) __attribute__((used))
int process_comic_panels(
        uint8_t* pixel_data,
        int width,
        int height,
        float* out_buffer,
        int max_panels,
        int max_floats,
        int regular_shapes
) {
    if (pixel_data == nullptr || out_buffer == nullptr || width <= 0 || height <= 0 ||
        max_panels <= 0 || width > kMaxImageEdge || height > kMaxImageEdge || max_floats < 1) {
        LOGE("Invalid arguments passed to native core (w=%d h=%d max=%d floats=%d).", width, height,
             max_panels, max_floats);
        if (out_buffer != nullptr && max_floats >= 1) out_buffer[0] = 0.0f;
        return 0;
    }
    max_panels = std::min(max_panels, kMaxPanels);

    std::lock_guard<std::mutex> lock(g_mutex);

    if (!g_net || g_net->empty()) {
        LOGE("YOLO model not loaded. Falling back to full-page panel.");
        return write_full_page(out_buffer, max_floats);
    }

    try {
        PS_TICK(t0);

        const cv::Mat frame(height, width, CV_8UC4, pixel_data);
        const int interpolation =
                (width >= kInputSize && height >= kInputSize) ? cv::INTER_AREA : cv::INTER_LINEAR;
        cv::resize(frame, g_small_rgba, cv::Size(kInputSize, kInputSize), 0, 0, interpolation);
        pack_input_blob(g_small_rgba, g_blob);
        PS_TICK(t1);

        g_net->setInput(g_blob);
        std::vector<cv::Mat> outs;
        g_net->forward(outs, g_out_names);
        PS_TICK(t2);

        const cv::Mat* det_out = nullptr;
        const cv::Mat* proto_out = nullptr;
        if (!pick_outputs(outs, det_out, proto_out)) {
            return write_full_page(out_buffer, max_floats);
        }

        const cv::Mat det = det_out->isContinuous() ? *det_out : det_out->clone();
        const cv::Mat proto = proto_out->isContinuous() ? *proto_out : proto_out->clone();
        if (!det.isContinuous() || !proto.isContinuous()) {
            LOGE("Model output is not contiguous. Falling back to full page.");
            return write_full_page(out_buffer, max_floats);
        }

        const int d1 = det.size[1];
        const int d2 = det.size[2];
        const bool transposed = d1 > d2;
        const int cols = transposed ? d1 : d2;
        const float* data = reinterpret_cast<const float*>(det.data);
        const size_t stride_r = transposed ? 1 : static_cast<size_t>(cols);
        const size_t stride_c = transposed ? static_cast<size_t>(kDetRows) : 1;
        auto at = [&](int r, int c) -> float {
            return data[static_cast<size_t>(r) * stride_r + static_cast<size_t>(c) * stride_c];
        };

        std::vector<cv::Rect2d> panel_boxes, bubble_boxes;
        std::vector<float> panel_scores, bubble_scores;
        std::vector<int> panel_anchors, bubble_anchors;
        panel_boxes.reserve(128);
        panel_scores.reserve(128);
        panel_anchors.reserve(128);
        bubble_boxes.reserve(128);
        bubble_scores.reserve(128);
        bubble_anchors.reserve(128);

        for (int i = 0; i < cols; ++i) {
            const float p_conf = at(4, i);
            const float b_conf = at(5, i);
            const bool is_panel = (p_conf > kConfThreshold) && (p_conf >= b_conf);
            const bool is_bubble = (b_conf > kBubbleConfThreshold) && (b_conf > p_conf);
            if (!is_panel && !is_bubble) continue;

            const float cx = at(0, i);
            const float cy = at(1, i);
            const float w = at(2, i);
            const float h = at(3, i);
            if (!std::isfinite(cx) || !std::isfinite(cy) || !std::isfinite(w) || !std::isfinite(h)) continue;
            if (!(w > 0.0f) || !(h > 0.0f)) continue;

            const cv::Rect2d box(static_cast<double>(cx - 0.5f * w),
                                 static_cast<double>(cy - 0.5f * h),
                                 static_cast<double>(w), static_cast<double>(h));
            if (is_panel) {
                if (!is_valid_panel_box(box)) continue;
                panel_boxes.push_back(box);
                panel_scores.push_back(p_conf);
                panel_anchors.push_back(i);
            } else {
                bubble_boxes.push_back(box);
                bubble_scores.push_back(b_conf);
                bubble_anchors.push_back(i);
            }
        }
        PS_COUNT(n_raw, panel_boxes.size());

        std::vector<int> keep_panels, keep_bubbles;
        cv::dnn::NMSBoxes(panel_boxes, panel_scores, kConfThreshold, kNmsThreshold, keep_panels);
        std::stable_sort(keep_panels.begin(), keep_panels.end(), [&panel_scores](int a, int b) {
            return panel_scores[static_cast<size_t>(a)] > panel_scores[static_cast<size_t>(b)];
        });
        if (keep_panels.size() > static_cast<size_t>(max_panels)) {
            keep_panels.resize(static_cast<size_t>(max_panels));
        }
        PS_COUNT(n_nms, keep_panels.size());

        if (!bubble_boxes.empty()) {
            cv::dnn::NMSBoxes(bubble_boxes, bubble_scores, kBubbleConfThreshold, kBubbleNmsThreshold, keep_bubbles);
            std::stable_sort(keep_bubbles.begin(), keep_bubbles.end(), [&bubble_scores](int a, int b) {
                return bubble_scores[static_cast<size_t>(a)] > bubble_scores[static_cast<size_t>(b)];
            });
            if (keep_bubbles.size() > static_cast<size_t>(kMaxBubbles)) {
                keep_bubbles.resize(static_cast<size_t>(kMaxBubbles));
            }
        }

        const cv::Mat proto_mat(kMaskCoeffs, kProtoSize * kProtoSize, CV_32F, proto.data);
        cv::Mat coeffs(1, kMaskCoeffs, CV_32F);
        cv::Mat logits;

        std::vector<BubbleMask> bubbles;
        std::vector<float> bubble_kept_scores;  // confidence of bubbles[i] (used by the second-stage pass)
        bubbles.reserve(keep_bubbles.size());
        bubble_kept_scores.reserve(keep_bubbles.size());
        for (const int bk : keep_bubbles) {
            const int anchor = bubble_anchors[static_cast<size_t>(bk)];
            float* c = coeffs.ptr<float>(0);
            for (int j = 0; j < kMaskCoeffs; ++j) c[j] = at(kCoeffRow0 + j, anchor);
            logits = coeffs * proto_mat;

            BubbleMask bm;
            decode_proto_mask(logits, bubble_boxes[static_cast<size_t>(bk)], bm.mask160);
            bm.box640 = bubble_boxes[static_cast<size_t>(bk)];
            bm.pixels = cv::countNonZero(bm.mask160);
            if (bm.pixels > 0) {
                bubbles.push_back(std::move(bm));
                bubble_kept_scores.push_back(bubble_scores[static_cast<size_t>(bk)]);
            }
        }

        struct PanelMask {
            cv::Mat mask160;
            int pixels;
            cv::Rect2d box640;
        };
        std::vector<PanelMask> panels;
        panels.reserve(keep_panels.size());
        for (const int pk : keep_panels) {
            const int anchor = panel_anchors[static_cast<size_t>(pk)];
            float* c = coeffs.ptr<float>(0);
            for (int j = 0; j < kMaskCoeffs; ++j) c[j] = at(kCoeffRow0 + j, anchor);
            logits = coeffs * proto_mat;

            PanelMask pm;
            pm.box640 = panel_boxes[static_cast<size_t>(pk)];
            decode_proto_mask(logits, pm.box640, pm.mask160);
            pm.pixels = cv::countNonZero(pm.mask160);
            panels.push_back(std::move(pm));
        }

        std::vector<int> owner_panel(bubbles.size(), -1);
        cv::Mat overlap_mat;

        for (size_t b = 0; b < bubbles.size(); ++b) {
            int best_p = -1;
            int second_best_p = -1;
            int best_pixels = 0;
            int second_best_pixels = 0;
            for (size_t p = 0; p < panels.size(); ++p) {
                cv::bitwise_and(panels[p].mask160, bubbles[b].mask160, overlap_mat);
                const int overlap_pixels = cv::countNonZero(overlap_mat);
                if (overlap_pixels > best_pixels) {
                    second_best_pixels = best_pixels;
                    second_best_p = best_p;
                    best_pixels = overlap_pixels;
                    best_p = static_cast<int>(p);
                } else if (overlap_pixels > second_best_pixels) {
                    second_best_pixels = overlap_pixels;
                    second_best_p = static_cast<int>(p);
                }
            }
            if (best_p < 0) continue;

            const PanelMask& owner = panels[static_cast<size_t>(best_p)];
            const bool size_ok =
                    bubbles[b].pixels < static_cast<int>(owner.pixels * kBubbleOwnerMaxPanelRatio);
            const bool inside_ok = static_cast<float>(best_pixels) /
                                   static_cast<float>(bubbles[b].pixels) >=
                                   kBubbleOwnerMinInside;
            const bool unique_ok = best_pixels >= second_best_pixels * kBubbleOwnerDominance;
            if (size_ok && inside_ok && unique_ok) owner_panel[b] = best_p;

            if (owner_panel[b] == -1 && best_p >= 0 && second_best_p >= 0 &&
                best_pixels >= kTailMinOverlapPixels && second_best_pixels >= kTailMinOverlapPixels &&
                best_pixels < second_best_pixels * kBubbleOwnerDominance &&
                static_cast<float>(best_pixels + second_best_pixels) >=
                kTailMinCombinedOverlap * static_cast<float>(bubbles[b].pixels)) {
                const int tail_pick = pick_panel_by_bubble_tail(
                        bubbles[b].mask160, panels[static_cast<size_t>(best_p)].mask160,
                        panels[static_cast<size_t>(second_best_p)].mask160);
                if (tail_pick >= 0) {
                    const int winner = (tail_pick == 0) ? best_p : second_best_p;
                    if (static_cast<float>(bubbles[b].pixels) <
                        static_cast<float>(panels[static_cast<size_t>(winner)].pixels) *
                        kBubbleOwnerMaxPanelRatio) {
                        owner_panel[b] = winner;
                    }
                }
            }
        }

        // Blocks a panel from reaching across a thin horizontal gutter to swallow a bubble whose
        // vertical center already lies on the neighboring panel's side of the gutter.
        const auto blocked_by_horizontal_gutter = [&](size_t b, size_t p) -> bool {
            const cv::Rect2d& bb = bubbles[b].box640;
            const cv::Rect2d& bp = panels[p].box640;
            const double b_x0 = bb.x, b_x1 = bb.x + bb.width;
            if (std::max(b_x0, bp.x) >= std::min(b_x1, bp.x + bp.width)) return false;

            const double bcy = bb.y + 0.5 * bb.height;
            const double p_top = bp.y;
            const double p_bot = bp.y + bp.height;

            for (size_t q = 0; q < panels.size(); ++q) {
                if (q == p) continue;
                const cv::Rect2d& bq = panels[q].box640;
                if (std::max(b_x0, bq.x) >= std::min(b_x1, bq.x + bq.width)) continue;

                const double q_top = bq.y;
                const double q_bot = bq.y + bq.height;

                // Case 1: p is ABOVE q across a thin horizontal gutter (up to 24px in 640-space).
                if (p_bot <= q_top + 12.0 && (q_top - p_bot) <= 24.0) {
                    const double gutter_mid_y = 0.5 * (p_bot + q_top);
                    if (bcy > gutter_mid_y) return true;  // Bubble is on q's (lower) side.
                }

                // Case 2: p is BELOW q across a thin horizontal gutter.
                if (q_bot <= p_top + 12.0 && (p_top - q_bot) <= 24.0) {
                    const double gutter_mid_y = 0.5 * (q_bot + p_top);
                    if (bcy < gutter_mid_y) return true;  // Bubble is on q's (upper) side.
                }
            }
            return false;
        };

        std::vector<cv::Mat> panel_reach;
        // A panel holding at least this share of a bubble's own (non-dilated) mask has the bubble
        // "deep inside" it.
        constexpr float kBubbleDeepInsideRatio = 0.65f;
        for (size_t b = 0; b < bubbles.size(); ++b) {
            if (owner_panel[b] != -1 || panels.empty()) continue;

            if (panel_reach.empty()) {
                const cv::Mat kernel = cv::getStructuringElement(
                        cv::MORPH_ELLIPSE, cv::Size(kBubbleGutterKernel, kBubbleGutterKernel));
                panel_reach.resize(panels.size());
                for (size_t p = 0; p < panels.size(); ++p) {
                    cv::dilate(panels[p].mask160, panel_reach[p], kernel);
                }
            }

            const cv::Rect2d& bb = bubbles[b].box640;
            const double bubble_cy = bb.y + 0.5 * bb.height;

            int best_p = -1;
            float best_weighted = 0.0f;
            float second_best_weighted = 0.0f;
            for (size_t p = 0; p < panels.size(); ++p) {
                cv::bitwise_and(panel_reach[p], bubbles[b].mask160, overlap_mat);
                const int contact = cv::countNonZero(overlap_mat);
                if (contact <= 0) continue;

                if (blocked_by_horizontal_gutter(b, p)) continue;

                float weighted = static_cast<float>(contact);
                const cv::Rect2d& pb = panels[p].box640;
                const double panel_cy = pb.y + 0.5 * pb.height;
                const bool x_overlap =
                        std::max(bb.x, pb.x) < std::min(bb.x + bb.width, pb.x + pb.width);
                if (bubble_cy < panel_cy && x_overlap) weighted *= kBubbleAboveBonus;

                if (weighted > best_weighted) {
                    second_best_weighted = best_weighted;
                    best_weighted = weighted;
                    best_p = static_cast<int>(p);
                } else if (weighted > second_best_weighted) {
                    second_best_weighted = weighted;
                }
            }
            if (best_p < 0) continue;

            const PanelMask& owner = panels[static_cast<size_t>(best_p)];
            const bool size_ok =
                    bubbles[b].pixels < static_cast<int>(owner.pixels * kBubbleOwnerMaxPanelRatio);
            const bool contact_ok = best_weighted >= kBubbleGutterMinContact;
            const bool unique_ok = best_weighted >= second_best_weighted * kBubbleGutterDominance;
            if (!(size_ok && contact_ok && unique_ok)) continue;

            // False-claim depth guard. best_p won on DILATED contact (possibly boosted by
            // kBubbleAboveBonus). Before accepting it, look at the raw masks: if another panel q
            // already holds most of the bubble, best_p must not take it. q gets it instead when the
            // bubble is not too large for q. If several panels qualify, the one holding most wins.
            const float deep_pixels =
                    kBubbleDeepInsideRatio * static_cast<float>(bubbles[b].pixels);
            bool deep_elsewhere = false;
            int deep_owner = -1;
            int deep_owner_pixels = 0;
            for (size_t q = 0; q < panels.size(); ++q) {
                if (static_cast<int>(q) == best_p) continue;
                cv::bitwise_and(panels[q].mask160, bubbles[b].mask160, overlap_mat);
                const int inside = cv::countNonZero(overlap_mat);
                if (static_cast<float>(inside) < deep_pixels) continue;
                deep_elsewhere = true;
                const bool q_size_ok =
                        bubbles[b].pixels <
                        static_cast<int>(panels[q].pixels * kBubbleOwnerMaxPanelRatio);
                if (q_size_ok && inside > deep_owner_pixels) {
                    deep_owner = static_cast<int>(q);
                    deep_owner_pixels = inside;
                }
            }
            if (!deep_elsewhere) {
                owner_panel[b] = best_p;
            } else if (deep_owner >= 0) {
                owner_panel[b] = deep_owner;
            }
        }

        // Shared ownership for gutter ties. A bubble that is still unowned only gets shared
        // between two panels if it genuinely sits in the gutter between them—not when it is
        // mostly inside one panel or sitting off to an outer margin.
        std::vector<int> secondary_owner_panel(bubbles.size(), -1);
        constexpr float kSharedSoloInsideRatio = 0.25f;   // 35%+ inside one panel = solo owner.
        constexpr float kSharedSecondMinRatio = 0.12f;    // Second panel needs 15%+ if first has 35%+.
        constexpr float kSharedBalanceRatio = 0.70f;      // 2nd panel contact must be >= 50% of 1st.
        for (size_t b = 0; b < bubbles.size(); ++b) {
            if (owner_panel[b] != -1 || panel_reach.empty()) continue;

            // Respect the depth guard's refusal if a panel too small to own it holds 65%+.
            const float deep_pixels =
                    kBubbleDeepInsideRatio * static_cast<float>(bubbles[b].pixels);
            bool deep_inside_a_panel = false;
            for (size_t p = 0; p < panels.size() && !deep_inside_a_panel; ++p) {
                cv::bitwise_and(panels[p].mask160, bubbles[b].mask160, overlap_mat);
                deep_inside_a_panel =
                        static_cast<float>(cv::countNonZero(overlap_mat)) >= deep_pixels;
            }
            if (deep_inside_a_panel) continue;

            // Step 1: Check raw (non-dilated) overlap. If one panel already holds 35%+ of the
            // bubble and no second panel holds at least 15%, assign it to that single panel alone.
            int best_raw_p = -1;
            int best_raw_px = 0;
            int second_raw_px = 0;
            for (size_t p = 0; p < panels.size(); ++p) {
                cv::bitwise_and(panels[p].mask160, bubbles[b].mask160, overlap_mat);
                const int raw_px = cv::countNonZero(overlap_mat);
                if (raw_px > best_raw_px) {
                    second_raw_px = best_raw_px;
                    best_raw_px = raw_px;
                    best_raw_p = static_cast<int>(p);
                } else if (raw_px > second_raw_px) {
                    second_raw_px = raw_px;
                }
            }
            const float b_pix = static_cast<float>(bubbles[b].pixels);
            if (best_raw_p >= 0 &&
                static_cast<float>(best_raw_px) >= kSharedSoloInsideRatio * b_pix &&
                static_cast<float>(second_raw_px) < kSharedSecondMinRatio * b_pix) {
                const bool solo_size_ok =
                        bubbles[b].pixels <
                        static_cast<int>(panels[static_cast<size_t>(best_raw_p)].pixels *
                                         kBubbleOwnerMaxPanelRatio);
                if (solo_size_ok) {
                    owner_panel[b] = best_raw_p;
                    continue;
                }
            }

            // Step 2: Find the two panels with the strongest full gutter contact (no 0.5x discount).
            int p1 = -1;
            int p2 = -1;
            int p1_contact = 0;
            int p2_contact = 0;
            for (size_t p = 0; p < panels.size(); ++p) {
                cv::bitwise_and(panel_reach[p], bubbles[b].mask160, overlap_mat);
                const int contact = cv::countNonZero(overlap_mat);
                if (contact < kBubbleGutterMinContact) continue;
                if (blocked_by_horizontal_gutter(b, p)) continue;

                const bool size_ok =
                        bubbles[b].pixels <
                        static_cast<int>(panels[p].pixels * kBubbleOwnerMaxPanelRatio);
                if (!size_ok) continue;

                if (contact > p1_contact) {
                    p2 = p1;
                    p2_contact = p1_contact;
                    p1 = static_cast<int>(p);
                    p1_contact = contact;
                } else if (contact > p2_contact) {
                    p2 = static_cast<int>(p);
                    p2_contact = contact;
                }
            }
            if (p2 < 0) continue;

            // Block corner grazes: the second panel must touch the bubble at least half as much
            // as the first panel does.
            if (static_cast<float>(p2_contact) <
                kSharedBalanceRatio * static_cast<float>(p1_contact)) {
                continue;
            }

            // Step 3: Geometry check — the bubble's center must sit BETWEEN p1 and p2 (either
            // horizontally or vertically), not off on an outer margin.
            const cv::Rect2d& bb = bubbles[b].box640;
            const cv::Rect2d& b1 = panels[static_cast<size_t>(p1)].box640;
            const cv::Rect2d& b2 = panels[static_cast<size_t>(p2)].box640;
            const double bcx = bb.x + 0.5 * bb.width;
            const double bcy = bb.y + 0.5 * bb.height;
            const double c1x = b1.x + 0.5 * b1.width;
            const double c1y = b1.y + 0.5 * b1.height;
            const double c2x = b2.x + 0.5 * b2.width;
            const double c2y = b2.y + 0.5 * b2.height;

            const bool between_x = (bcx >= std::min(c1x, c2x)) && (bcx <= std::max(c1x, c2x));
            const bool between_y = (bcy >= std::min(c1y, c2y)) && (bcy <= std::max(c1y, c2y));
            if (!between_x && !between_y) continue;

            owner_panel[b] = p1;
            secondary_owner_panel[b] = p2;
        }

        FusionScratch scratch;

        // Pass 1 (base panel extraction + outermost screen-parallel alignment)
        std::vector<std::vector<cv::Point>> base_polys(panels.size());
        for (size_t p = 0; p < panels.size(); ++p) {
            extract_base_panel(panels[p].mask160, panels[p].box640, width, height, scratch,
                               base_polys[p]);
        }

        // regular_shapes != 0 (Regular mode): never classify the page as a "diagonal page", so
        // Passes 1-4 always align edges, orthogonalize cuts and square diagonal corners.
        // regular_shapes == 0 keeps the original classification untouched.
        const bool force_regular = regular_shapes != 0;
        const int diag_no_snap_limit = page_diagonal_limit(width, height);
        bool skip_page_snap =
                !force_regular &&
                count_page_diagonal_edges(base_polys, width, height) >= diag_no_snap_limit;

        // Merge 3-side-flush duplicate sub-panels (bubbles move to the larger panel). A merged panel
        // is flagged so it stays dropped even though had_base below is computed after the merge.
        std::vector<char> merged_dup(panels.size(), 0);
        const auto merge_duplicates = [&]() {
            std::vector<char> was_active(base_polys.size(), 0);
            for (size_t p = 0; p < base_polys.size(); ++p) was_active[p] = base_polys[p].size() >= 3 ? 1 : 0;
            // Secondary owners must follow the same "merged panel m -> host h" moves as primary
            // owners. The merge does not report h, so run it a second time on a throw-away copy of
            // the same outlines, handing it the secondary list. The real call is unchanged.
            std::vector<std::vector<cv::Point>> polys_before_merge = base_polys;
            merge_three_sided_duplicate_panels(base_polys, &owner_panel, width, height);
            merge_three_sided_duplicate_panels(polys_before_merge, &secondary_owner_panel, width,
                                               height);
            for (size_t p = 0; p < base_polys.size(); ++p) {
                if (was_active[p] && base_polys[p].size() < 3) merged_dup[p] = 1;
            }
            // A panel must not own the same bubble twice.
            for (size_t b = 0; b < secondary_owner_panel.size(); ++b) {
                if (secondary_owner_panel[b] == owner_panel[b]) secondary_owner_panel[b] = -1;
            }
        };

        if (!skip_page_snap) {
            align_outermost_screen_sides(base_polys, width, height);
            merge_duplicates();

            // Pass 2A (parallel gutters)
            parallelize_panel_gutters(base_polys, width, height);
            align_outermost_screen_sides(base_polys, width, height);
        } else {
            align_outermost_screen_sides(base_polys, width, height, false);
            merge_duplicates();
            parallelize_panel_gutters(base_polys, width, height, true);
            align_outermost_screen_sides(base_polys, width, height, false);
        }

        // Pass 2B (two-priority overlap cut)
        std::vector<float> keep_scores;
        keep_scores.reserve(keep_panels.size());
        for (const int pk : keep_panels) keep_scores.push_back(panel_scores[static_cast<size_t>(pk)]);
        std::vector<char> had_base(panels.size(), 0);
        for (size_t p = 0; p < panels.size(); ++p) had_base[p] = base_polys[p].size() >= 3 ? 1 : 0;
        CutRectLog cut_log;
        std::vector<const cv::Mat*> panel_mask_ptrs(panels.size(), nullptr);
        for (size_t p = 0; p < panels.size(); ++p) panel_mask_ptrs[p] = &panels[p].mask160;
        carve_base_panel_overlaps(base_polys, keep_scores, width, height, cut_log, skip_page_snap,
                                  &panel_mask_ptrs);

        // Priority 1 carved a multi-panel overlap: revoke diagonal-page exemptions (unchanged).
        // Otherwise the pre-cut classification is stale (it was counted on raw mask-fit quads, before
        // any alignment or cut): recount on the CURRENT outlines.
        if (cut_log.had_priority1_cut) {
            skip_page_snap = false;
        } else if (skip_page_snap &&
                   count_page_diagonal_edges(base_polys, width, height) <
                   page_diagonal_limit(width, height)) {
            skip_page_snap = false;
        }
        // Regular mode: stays false for the rest of the pipeline (Pass 2C, 3, 4, final cleanup).
        if (force_regular) skip_page_snap = false;

        const auto panel_from_poly_bounds = [&](const std::vector<cv::Point>& rect_poly, PanelMask& pm) {
            int min_x = std::numeric_limits<int>::max(), min_y = std::numeric_limits<int>::max();
            int max_x = std::numeric_limits<int>::min(), max_y = std::numeric_limits<int>::min();
            for (const cv::Point& v : rect_poly) {
                min_x = std::min(min_x, v.x);
                max_x = std::max(max_x, v.x);
                min_y = std::min(min_y, v.y);
                max_y = std::max(max_y, v.y);
            }
            const double to_model_x = static_cast<double>(kInputSize) / static_cast<double>(width);
            const double to_model_y = static_cast<double>(kInputSize) / static_cast<double>(height);
            pm.box640 = cv::Rect2d(min_x * to_model_x, min_y * to_model_y,
                                   (max_x - min_x) * to_model_x, (max_y - min_y) * to_model_y);

            const double to_proto_x = static_cast<double>(kProtoSize) / static_cast<double>(width);
            const double to_proto_y = static_cast<double>(kProtoSize) / static_cast<double>(height);
            const int gx0 = clampi(static_cast<int>(std::floor(min_x * to_proto_x)), 0, kProtoSize);
            const int gy0 = clampi(static_cast<int>(std::floor(min_y * to_proto_y)), 0, kProtoSize);
            const int gx1 = clampi(static_cast<int>(std::ceil(max_x * to_proto_x)), 0, kProtoSize);
            const int gy1 = clampi(static_cast<int>(std::ceil(max_y * to_proto_y)), 0, kProtoSize);
            pm.mask160.create(kProtoSize, kProtoSize, CV_8U);
            pm.mask160.setTo(cv::Scalar(0));
            if (gx1 > gx0 && gy1 > gy0) {
                pm.mask160(cv::Rect(gx0, gy0, gx1 - gx0, gy1 - gy0)).setTo(cv::Scalar(255));
            }
            pm.pixels = cv::countNonZero(pm.mask160);
        };

        const auto panel_from_ngon = [&](const std::vector<cv::Point>& ngon, PanelMask& pm) {
            int min_x = std::numeric_limits<int>::max(), min_y = std::numeric_limits<int>::max();
            int max_x = std::numeric_limits<int>::min(), max_y = std::numeric_limits<int>::min();
            for (const cv::Point& v : ngon) {
                min_x = std::min(min_x, v.x);
                max_x = std::max(max_x, v.x);
                min_y = std::min(min_y, v.y);
                max_y = std::max(max_y, v.y);
            }
            const double to_model_x = static_cast<double>(kInputSize) / static_cast<double>(width);
            const double to_model_y = static_cast<double>(kInputSize) / static_cast<double>(height);
            pm.box640 = cv::Rect2d(min_x * to_model_x, min_y * to_model_y,
                                   (max_x - min_x) * to_model_x, (max_y - min_y) * to_model_y);

            constexpr int kShift = 4;
            const double to_proto_x = static_cast<double>(kProtoSize) / static_cast<double>(width);
            const double to_proto_y = static_cast<double>(kProtoSize) / static_cast<double>(height);
            std::vector<cv::Point> proto_poly;
            proto_poly.reserve(ngon.size());
            for (const cv::Point& v : ngon) {
                proto_poly.emplace_back(
                        clampi(cvRound(static_cast<double>(v.x) * to_proto_x * (1 << kShift)), 0,
                               kProtoSize << kShift),
                        clampi(cvRound(static_cast<double>(v.y) * to_proto_y * (1 << kShift)), 0,
                               kProtoSize << kShift));
            }
            pm.mask160.create(kProtoSize, kProtoSize, CV_8U);
            pm.mask160.setTo(cv::Scalar(0));
            const cv::Point* pts = proto_poly.data();
            const int npts = static_cast<int>(proto_poly.size());
            cv::fillPoly(pm.mask160, &pts, &npts, 1, cv::Scalar(255), cv::LINE_8, kShift);
            pm.pixels = cv::countNonZero(pm.mask160);
        };

        for (const size_t idx : cut_log.ngon_fallback) {
            if (idx < panels.size() && base_polys[idx].size() >= 3) {
                panel_from_ngon(base_polys[idx], panels[idx]);
            }
        }
        for (const size_t idx : cut_log.replaced) {
            if (idx < panels.size() && base_polys[idx].size() >= 3) {
                panel_from_poly_bounds(base_polys[idx], panels[idx]);
            }
        }

        std::vector<char> dropped(panels.size(), 0);
        for (size_t p = 0; p < panels.size(); ++p) {
            dropped[p] = ((had_base[p] && base_polys[p].size() < 3) || merged_dup[p]) ? 1 : 0;
        }

        if (!skip_page_snap) {
            // Straighten residual tilted edges of every panel a cut changed.
            for (const size_t idx : cut_log.cut_panels) {
                if (idx >= panels.size() || dropped[idx] || base_polys[idx].size() < 3) continue;
                std::vector<cv::Point> straightened;
                if (straighten_cut_residual_edges(base_polys, dropped, idx, width, height,
                                                  kPostCutResidualSnapDeg, straightened)) {
                    base_polys[idx] = std::move(straightened);
                }
            }
            align_outermost_screen_sides(base_polys, width, height);

            // Pass 2C (post-carve parallel gutters + outermost screen alignment)
            parallelize_panel_gutters(base_polys, width, height);
            align_outermost_screen_sides(base_polys, width, height);

            // Second sweep: rotating cut edges changes the gaps their neighbours measured in the first.
            if (!cut_log.cut_panels.empty()) {
                parallelize_panel_gutters(base_polys, width, height);
                align_outermost_screen_sides(base_polys, width, height);
            }
        } else {
            align_outermost_screen_sides(base_polys, width, height, false);
            parallelize_panel_gutters(base_polys, width, height, true);
            align_outermost_screen_sides(base_polys, width, height, false);
        }

        // Second duplicate merge (after Pass 2C): the cut / aligned outlines may now be flush.
        merge_duplicates();
        for (size_t p = 0; p < panels.size(); ++p) {
            if (merged_dup[p]) dropped[p] = 1;
        }

        for (const size_t idx : cut_log.ngon_fallback) {
            if (idx < panels.size() && !dropped[idx] && base_polys[idx].size() >= 3) {
                panel_from_ngon(base_polys[idx], panels[idx]);
            }
        }
        for (const size_t idx : cut_log.replaced) {
            if (idx < panels.size() && !dropped[idx] && base_polys[idx].size() >= 3) {
                panel_from_poly_bounds(base_polys[idx], panels[idx]);
            }
        }

        // Pass 3 (owned speech bubbles / text boxes, with mutual-bubble awareness)
        //
        // From here on base_polys is READ-ONLY: it is the pre-bubble base-border snapshot (after
        // Pass 2C and the second duplicate merge). Pass 3 and Pass 4 change final_polys only, so
        // extrusion and edge alignment can compare against base_polys.
        std::vector<std::vector<cv::Point>> final_polys = base_polys;
        std::vector<cv::Mat> final_masks160(panels.size());
        std::vector<int> final_pixels(panels.size(), 0);
        for (size_t p = 0; p < panels.size(); ++p) {
            final_masks160[p] = panels[p].mask160;
            final_pixels[p] = panels[p].pixels;
        }

        std::vector<const BubbleMask*> matched_bubbles;
        std::vector<NeighborPanel> neighbors;
        std::vector<Polygon> polygons;
        polygons.reserve(panels.size());
        Polygon poly;
        std::vector<cv::Point> final_page_poly;
        std::vector<char> has_extrusion(panels.size(), 0);
        bool any_extrusion = false;

        // A panel works with the bubbles it owns outright and the ones it shares.
        const auto panel_owns_bubble = [&](size_t b, size_t p) {
            return owner_panel[b] == static_cast<int>(p) ||
                   secondary_owner_panel[b] == static_cast<int>(p);
        };

        // Pass 3 pre-pass (sequential-order independence): flag the bubble-distorted walls of EVERY panel
        // before any panel is extruded, so a panel processed early already knows which walls of a
        // later panel are slanted / bubble-protruded. Also collect each panel's owned-bubble cover
        // points for the Pass 4 coverage guard.
        std::vector<std::vector<ProtrudedSegment>> protruded(panels.size());
        std::vector<std::vector<cv::Point2d>> protect_pts(panels.size());
        std::vector<ProtrudedSegment> shifted_walls;
        for (size_t p = 0; p < panels.size(); ++p) {
            if (dropped[p]) continue;
            matched_bubbles.clear();
            for (size_t b = 0; b < bubbles.size(); ++b) {
                if (panel_owns_bubble(b, p)) matched_bubbles.push_back(&bubbles[b]);
            }
            if (matched_bubbles.empty()) continue;
            compute_protruded_segments(base_polys[p], matched_bubbles, width, height, protruded[p]);
            for (const BubbleMask* bm : matched_bubbles) {
                BubbleCover cover;
                bubble_cover_hull(*bm, width, height, cover);
                protect_pts[p].insert(protect_pts[p].end(), cover.core.begin(), cover.core.end());
            }
        }

        for (size_t p = 0; p < panels.size(); ++p) {
            if (dropped[p]) {
                final_polys[p].clear();
                continue;
            }
            matched_bubbles.clear();
            for (size_t b = 0; b < bubbles.size(); ++b) {
                if (panel_owns_bubble(b, p)) matched_bubbles.push_back(&bubbles[b]);
            }

            neighbors.clear();
            if (!matched_bubbles.empty()) {
                for (size_t q = 0; q < panels.size(); ++q) {
                    if (q == p || dropped[q]) continue;
                    neighbors.push_back(NeighborPanel{&final_masks160[q], final_pixels[q],
                                                      panels[q].box640, &final_polys[q],
                                                      &protruded[q]});
                }
            }

            // In Pass 3:
            shifted_walls.clear();
            fuse_panel_polygon(base_polys[p], matched_bubbles, panels[p].box640,
                               width, height, neighbors, scratch, poly, &final_page_poly,
                               &shifted_walls, skip_page_snap);
            bool extruded = !shifted_walls.empty();

            float bx = 0.0f, by = 0.0f, bw = 0.0f, bh = 0.0f;
            bool valid = poly.size() >= 3 && polygon_bounds(poly, bx, by, bw, bh) &&
                         is_valid_panel_bounds(bx, by, bw, bh);

            if (!valid && extruded && base_polys[p].size() >= 3) {
                extruded = false;
                final_page_poly = base_polys[p];
                normalize_polygon(final_page_poly, width, height, poly);
                valid = poly.size() >= 3 && polygon_bounds(poly, bx, by, bw, bh) &&
                        is_valid_panel_bounds(bx, by, bw, bh);
            }

            if (!valid) {
                dropped[p] = 1;
                final_polys[p].clear();
                continue;
            }

            if (final_page_poly.size() >= 3) {
                final_polys[p] = std::move(final_page_poly);
            }

            if (extruded && final_polys[p].size() >= 3) {
                has_extrusion[p] = 1;
                any_extrusion = true;
                protruded[p].insert(protruded[p].end(), shifted_walls.begin(), shifted_walls.end());
                final_masks160[p].create(kProtoSize, kProtoSize, CV_8U);
                final_masks160[p].setTo(cv::Scalar(0));
                const double sx = static_cast<double>(kProtoSize) / static_cast<double>(width);
                const double sy = static_cast<double>(kProtoSize) / static_cast<double>(height);
                std::vector<cv::Point> pts160;
                pts160.reserve(final_polys[p].size());
                for (const cv::Point& pt : final_polys[p]) {
                    pts160.push_back(cv::Point(clampi(cvRound(pt.x * sx), 0, kProtoSize),
                                               clampi(cvRound(pt.y * sy), 0, kProtoSize)));
                }
                const cv::Point* data160 = pts160.data();
                const int npts160 = static_cast<int>(pts160.size());
                cv::fillPoly(final_masks160[p], &data160, &npts160, 1, cv::Scalar(255));
                final_pixels[p] = cv::countNonZero(final_masks160[p]);
            }
        }

        // Pass 4 protection: none of the post-extrusion clean-ups may shrink or clip a wall that Pass 3
        // expanded to enclose an owned bubble. After every step, a panel that lost coverage of its
        // bubbles is reset to its last covering polygon.
        std::vector<std::vector<cv::Point>> pass4_reference = final_polys;
        const auto protect_bubble_walls = [&]() {
            restore_uncovered_bubble_walls(final_polys, pass4_reference, protect_pts, dropped);
            pass4_reference = final_polys;
        };

        if (any_extrusion) {
            parallelize_panel_gutters(final_polys, width, height, skip_page_snap, &has_extrusion);
            protect_bubble_walls();
        }

        snap_single_diagonal_outward(final_polys, dropped, has_extrusion, width, height, skip_page_snap);
        protect_bubble_walls();

        // Pass 4 diagonal cleanup bubble view: the diagonal-squaring functions only know ONE owner
        // per bubble. Every shared bubble (secondary_owner_panel) is therefore appended once more,
        // owned by its secondary panel, so BOTH owners protect it (owned-rect overlap guard and
        // diagonal-slices-bubble detection). owner_panel / secondary_owner_panel themselves (Brick 1)
        // are left untouched; the first bubbles.size() entries are the unchanged primary view.
        std::vector<BubbleMask> pass4_bubbles = bubbles;
        std::vector<int> pass4_owner = owner_panel;
        for (size_t b = 0; b < bubbles.size() && b < secondary_owner_panel.size(); ++b) {
            const int second = secondary_owner_panel[b];
            if (second < 0 || second == owner_panel[b]) continue;
            pass4_bubbles.push_back(bubbles[b]);
            pass4_owner.push_back(second);
        }

        resolve_regular_page_single_diagonal(final_polys, dropped, pass4_bubbles, pass4_owner,
                                             protect_pts, width, height, skip_page_snap);
        protect_bubble_walls();
        // Final orthogonal corner cleanup: square leftover diagonal edges (speech-bubble panels included).
        // In Pass 4:
        square_diagonal_corners(final_polys, dropped, pass4_bubbles, pass4_owner, width, height,
                                skip_page_snap, &protect_pts);
        protect_bubble_walls();



        // Pass 4 border cleaning: runs on the final outlines, so corners squared off by Pass 3 / 4 are
        // trimmed too. Phase 1 crops white gutter strips / thin black frame lines inward (an edge next
        // to an owned speech bubble is only clamped to the bubble's clearance); Phase 2 retraces
        // clipped borders outward. The guard below restores any panel that lost bubble coverage.
        trim_panel_border_outlines(frame, final_polys, dropped, bubbles, owner_panel, width, height);
        protect_bubble_walls();

        // Step 11 (normalization & reading order)
        //
        // Reading order is computed on regularized "order proxies" (diagonal panels snapped to
        // axis-aligned walls, L-shaped / carved panels reduced to their main body), index-aligned
        // 1-to-1 with final_polys. The proxies only feed sort_reading_order(); the panels written
        // out are always the real final_polys outlines. On a page made only of 4-vertex
        // axis-aligned rectangles the proxies equal final_polys, so nothing changes there.
        //
        // order_polys (built from final_polys) is only used below to replace a panel that still has
        // a slanted wall. The SORT KEYS come from sort_polys instead: for a panel whose walls were
        // stretched by a bubble extrusion, the clean pre-bubble base_polys outline (read-only
        // snapshot) is regularized, so an extrusion that overlaps a neighbor in the middle of the
        // page cannot shift the reading order. final_polys (the visible bubble coverage) is never
        // changed by this.
        std::vector<std::vector<cv::Point>> order_polys;
        build_regularized_order_polys(final_polys, width, height, order_polys);
        if (order_polys.size() != final_polys.size()) order_polys = final_polys;  // Defensive.

        // Regular mode: a panel that still has a slanted wall after Passes 1-4 is replaced by its
        // regularized proxy (axis-aligned walls / corners), so no diagonal edge reaches the output.
        // Panels without a diagonal edge (including ones with owned bubble extrusions) are kept as
        // they are. A proxy that is unusable (or still diagonal) leaves the panel unchanged.
        if (force_regular) {
            const auto has_diagonal = [width, height](const std::vector<cv::Point>& poly) {
                return polygon_has_diagonal_edge(poly, width, height);
            };
            const size_t n_regular = std::min(final_polys.size(), order_polys.size());
            for (size_t p = 0; p < n_regular; ++p) {
                if (p >= dropped.size() || dropped[p] || final_polys[p].size() < 3) continue;
                if (!has_diagonal(final_polys[p])) continue;

                const std::vector<cv::Point>& proxy = order_polys[p];
                if (proxy.size() < 3 || has_diagonal(proxy)) continue;

                int min_x = std::numeric_limits<int>::max(), min_y = std::numeric_limits<int>::max();
                int max_x = std::numeric_limits<int>::min(), max_y = std::numeric_limits<int>::min();
                for (const cv::Point& v : proxy) {
                    min_x = std::min(min_x, v.x);
                    max_x = std::max(max_x, v.x);
                    min_y = std::min(min_y, v.y);
                    max_y = std::max(max_y, v.y);
                }
                const float rx0 = clamp01(static_cast<float>(min_x) / static_cast<float>(width));
                const float ry0 = clamp01(static_cast<float>(min_y) / static_cast<float>(height));
                const float rx1 = clamp01(static_cast<float>(max_x) / static_cast<float>(width));
                const float ry1 = clamp01(static_cast<float>(max_y) / static_cast<float>(height));
                if (!is_valid_panel_bounds(rx0, ry0, rx1 - rx0, ry1 - ry0)) continue;

                final_polys[p] = proxy;
            }
        }

        std::vector<std::vector<cv::Point>> sort_input = final_polys;
        for (size_t p = 0; p < sort_input.size(); ++p) {
            if (p >= has_extrusion.size() || !has_extrusion[p]) continue;
            if (p >= dropped.size() || dropped[p] || final_polys[p].size() < 3) continue;
            if (p < base_polys.size() && base_polys[p].size() >= 3) sort_input[p] = base_polys[p];
        }
        std::vector<std::vector<cv::Point>> sort_polys;
        build_regularized_order_polys(sort_input, width, height, sort_polys);
        if (sort_polys.size() != sort_input.size()) sort_polys = sort_input;  // Defensive.

        std::vector<panelshift::Box> order;
        std::vector<size_t> poly_raw_panel_idx;
        order.reserve(panels.size());
        poly_raw_panel_idx.reserve(panels.size());
        for (size_t p = 0; p < panels.size(); ++p) {
            if (dropped[p] || final_polys[p].size() < 3) continue;
            normalize_polygon(final_polys[p], width, height, poly);
            if (poly.size() < 3) rect_polygon(panels[p].box640, poly);
            float bx = 0.0f, by = 0.0f, bw = 0.0f, bh = 0.0f;
            if (!(poly.size() >= 3 && polygon_bounds(poly, bx, by, bw, bh) &&
                  is_valid_panel_bounds(bx, by, bw, bh))) {
                continue;
            }

            // Sort key: the proxy's normalized bounds; the panel's own bounds if the proxy is
            // unusable.
            const std::vector<cv::Point>& proxy = sort_polys[p];
            if (proxy.size() >= 3) {
                int min_x = std::numeric_limits<int>::max(), min_y = std::numeric_limits<int>::max();
                int max_x = std::numeric_limits<int>::min(), max_y = std::numeric_limits<int>::min();
                for (const cv::Point& v : proxy) {
                    min_x = std::min(min_x, v.x);
                    max_x = std::max(max_x, v.x);
                    min_y = std::min(min_y, v.y);
                    max_y = std::max(max_y, v.y);
                }
                const float ox0 = clamp01(static_cast<float>(min_x) / static_cast<float>(width));
                const float oy0 = clamp01(static_cast<float>(min_y) / static_cast<float>(height));
                const float ox1 = clamp01(static_cast<float>(max_x) / static_cast<float>(width));
                const float oy1 = clamp01(static_cast<float>(max_y) / static_cast<float>(height));
                if (is_valid_panel_bounds(ox0, oy0, ox1 - ox0, oy1 - oy0)) {
                    bx = ox0;
                    by = oy0;
                    bw = ox1 - ox0;
                    bh = oy1 - oy0;
                }
            }

            // Box::score carries the index into `polygons` (the normalized final_polys outlines).
            order.push_back(panelshift::Box{bx, by, bw, bh,
                                            static_cast<float>(polygons.size()), {}});
            polygons.push_back(poly);
            poly_raw_panel_idx.push_back(p);
        }

        // Map raw panel index -> final reading-order panel index for bubble ownership reporting.
        std::vector<int> raw_to_sorted_panel(panels.size(), -1);

        // Reading order
        {

            panelshift::Params params;
            params.page_aspect = static_cast<float>(width) / static_cast<float>(height);
            params.use_cuts = kCutReadingOrder;
            panelshift::sort_reading_order(order, params);

            std::vector<Polygon> sorted;
            sorted.reserve(polygons.size());
            for (size_t s = 0; s < order.size(); ++s) {
                const size_t pre_idx = static_cast<size_t>(order[s].score + 0.5f);
                if (pre_idx < poly_raw_panel_idx.size() && static_cast<int>(s) < max_panels) {
                    raw_to_sorted_panel[poly_raw_panel_idx[pre_idx]] = static_cast<int>(s);
                }
                sorted.push_back(std::move(polygons[pre_idx]));
            }
            polygons.swap(sorted);
        }

        std::vector<int> sorted_bubble_owner(bubbles.size(), -1);
        for (size_t b = 0; b < bubbles.size(); ++b) {
            const int raw_owner = owner_panel[b];
            if (raw_owner >= 0 && static_cast<size_t>(raw_owner) < raw_to_sorted_panel.size()) {
                sorted_bubble_owner[b] = raw_to_sorted_panel[static_cast<size_t>(raw_owner)];
            }
        }

        // ---- Phase 1: second-stage high-resolution per-panel bubble detection + reading order ----
        // Runs strictly AFTER panel detection, carving, extrusion, trimming and panel ordering: it only
        // READS final_polys / order. Any failure falls back to the legacy bubble output below.
        std::vector<panelshift::bubblecrop::PageBubble> stage_bubbles;
        bool use_stage_bubbles = false;
        if (kEnablePanelBubbleStage && !polygons.empty()) {
            try {
                // Final outlines in page pixels, indexed by SORTED panel index (P0, P1, ...). Only
                // panels that write_panels() will emit (index < max_panels) are listed.
                const size_t emitted_panels = std::min(order.size(), static_cast<size_t>(max_panels));
                std::vector<std::vector<cv::Point>> sorted_panel_px(emitted_panels);
                for (size_t s = 0; s < emitted_panels; ++s) {
                    const size_t pre_idx = static_cast<size_t>(order[s].score + 0.5f);
                    if (pre_idx < poly_raw_panel_idx.size()) {
                        sorted_panel_px[s] = final_polys[poly_raw_panel_idx[pre_idx]];
                    }
                }

                // Legacy full-page bubbles, converted from 640-space to page pixels.
                const double to_page_x = static_cast<double>(width) / static_cast<double>(kInputSize);
                const double to_page_y = static_cast<double>(height) / static_cast<double>(kInputSize);
                stage_bubbles.reserve(bubbles.size() + static_cast<size_t>(kMaxBubbles));
                for (size_t b = 0; b < bubbles.size(); ++b) {
                    panelshift::bubblecrop::PageBubble pb;
                    const cv::Rect2d& bx = bubbles[b].box640;
                    pb.box = cv::Rect2d(bx.x * to_page_x, bx.y * to_page_y, bx.width * to_page_x,
                                        bx.height * to_page_y);
                    pb.score = (b < bubble_kept_scores.size()) ? bubble_kept_scores[b] : 0.0f;
                    pb.owner = sorted_bubble_owner[b];
                    pb.from_crop = false;
                    stage_bubbles.push_back(pb);
                }

                g_bubble_scratch.tile_rgba = g_small_rgba;  // share the preallocated buffers
                g_bubble_scratch.blob = g_blob;
                const panelshift::bubblecrop::StageStats stage = panelshift::bubblecrop::run_panel_bubble_stage(
                        *g_net, g_out_names, frame, sorted_panel_px, stage_bubbles, g_bubble_scratch);
                use_stage_bubbles = true;
                LOGI("Bubble stage: cropped=%d skipped=%d inferences=%d crop_dets=%d fullpage_dropped=%d final=%d",
                     stage.panels_cropped, stage.panels_skipped, stage.inferences, stage.crop_detections,
                     stage.full_page_dropped, stage.final_count);
            } catch (const std::exception& e) {
                LOGE("Bubble stage failed (%s); using full-page bubbles.", e.what());
            } catch (...) {
                LOGE("Bubble stage failed; using full-page bubbles.");
            }
            if (!use_stage_bubbles) stage_bubbles.clear();
        }

        size_t out_pos = 0;
        int panel_count = write_panels(out_buffer, max_floats, max_panels, polygons, &out_pos);
        if (panel_count == 0) {
            panel_count = write_full_page(out_buffer, max_floats);
        } else {
            if (use_stage_bubbles) {
                write_page_bubbles(out_buffer, max_floats, out_pos, stage_bubbles, width, height);
            } else {
                write_bubbles(out_buffer, max_floats, out_pos, bubbles, sorted_bubble_owner);
            }
        }

#ifdef PANELSHIFT_PROFILE
            PS_TICK(t3);
        LOGI("panels=%d  input=%dx%d  pre=%.1fms  forward=%.1fms  post=%.1fms", panel_count, width,
             height, PS_MS(t0, t1), PS_MS(t1, t2), PS_MS(t2, t3));
        LOGI("stages raw=%zu nms=%zu polygons=%zu final=%d", n_raw, n_nms, polygons.size(),
             panel_count);
        for (size_t i = 0; i < polygons.size(); ++i) {
            LOGI("  panel %zu: vertices=%zu", i, polygons[i].size());
        }
#else
        LOGI("YOLO-Seg extracted %d comic panels.", panel_count);
#endif
        return panel_count;
    } catch (const cv::Exception& e) {
        LOGE("OpenCV exception during inference: %s", e.what());
    } catch (const std::exception& e) {
        LOGE("Standard exception during inference: %s", e.what());
    } catch (...) {
        LOGE("Unknown exception during inference.");
    }
    return write_full_page(out_buffer, max_floats);
}

}  // extern "C"