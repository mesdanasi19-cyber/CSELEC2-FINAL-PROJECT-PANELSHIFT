from pathlib import Path
import cv2
import numpy as np

MODEL_PATH = Path(r"C:\panelshift\assets\yolov8n_panels_seg.onnx")
# Point this to any comic page (e.g., one from dataset_seg/valid/images)
TEST_IMAGE = next(Path(r"C:\panelshift\dataset_seg\valid\images").glob("*.*"))
OUT_PREVIEW = Path(r"C:\panelshift\seg_onnx_test_result.jpg")

INPUT_SIZE = 640
CONF_THRESHOLD = 0.45
NMS_THRESHOLD = 0.45
POLY_EPSILON_FACTOR = 0.008  # Controls vertex count (4-12 points per panel)


def decode_segmentation_polygons(
    img_bgr: np.ndarray,
    net: cv2.dnn.Net,
) -> list[np.ndarray]:
    orig_h, orig_w = img_bgr.shape[:2]

    # 1. Preprocess to [1, 3, 640, 640] RGB float32 blob
    blob = cv2.dnn.blobFromImage(
        img_bgr,
        scalefactor=1.0 / 255.0,
        size=(INPUT_SIZE, INPUT_SIZE),
        swapRB=True,
        crop=False,
    )
    net.setInput(blob)

    # 2. Forward pass returning both output tensors
    out_names = net.getUnconnectedOutLayersNames()
    outputs = net.forward(out_names)

    # Identify det tensor [1, 37, 8400] vs prototype mask tensor [1, 32, 160, 160]
    det_out = None
    proto_out = None
    for out in outputs:
        if out.ndim == 3:
            det_out = out
        elif out.ndim == 4:
            proto_out = out

    assert det_out is not None and proto_out is not None, (
        f"Unexpected ONNX output shapes: {[o.shape for o in outputs]}"
    )
    print(f"ONNX tensors verified -> det: {det_out.shape}, proto: {proto_out.shape}")

    # Transpose [1, 37, 8400] -> [8400, 37]
    predictions = det_out[0].T
    protos = proto_out[0]  # [32, 160, 160]
    proto_h, proto_w = protos.shape[1], protos.shape[2]
    protos_flat = protos.reshape(32, -1)  # [32, 25600]

    boxes_xywh = []
    confidences = []
    mask_coeffs_list = []

    for row in predictions:
        conf = float(row[4])
        if conf < CONF_THRESHOLD:
            continue

        cx, cy, w, h = row[0:4]
        x1 = float(cx - w / 2.0)
        y1 = float(cy - h / 2.0)

        boxes_xywh.append([x1, y1, float(w), float(h)])
        confidences.append(conf)
        mask_coeffs_list.append(row[5:37])

    if not boxes_xywh:
        return []

    # 3. Non-Maximum Suppression
    indices = cv2.dnn.NMSBoxes(boxes_xywh, confidences, CONF_THRESHOLD, NMS_THRESHOLD)
    if len(indices) == 0:
        return []

    polygons = []
    scale_x = proto_w / float(INPUT_SIZE)
    scale_y = proto_h / float(INPUT_SIZE)

    for idx in np.array(indices).flatten():
        bx, by, bw, bh = boxes_xywh[idx]
        coeffs = mask_coeffs_list[idx]  # [32]

        # 4. Multiply 1x32 coefficients by 32x25600 prototypes -> 160x160 mask
        raw_mask = np.matmul(coeffs, protos_flat).reshape(proto_h, proto_w)
        mask_prob = 1.0 / (1.0 + np.exp(-np.clip(raw_mask, -50.0, 50.0)))

        # 5. Crop strictly to NMS bounding box in 160x160 space to prevent panel bleed
        mx1 = max(0, int(np.floor(bx * scale_x)))
        my1 = max(0, int(np.floor(by * scale_y)))
        mx2 = min(proto_w, int(np.ceil((bx + bw) * scale_x)))
        my2 = min(proto_h, int(np.ceil((by + bh) * scale_y)))

        if mx2 <= mx1 or my2 <= my1:
            continue

        cropped_mask = np.zeros_like(mask_prob)
        cropped_mask[my1:my2, mx1:mx2] = mask_prob[my1:my2, mx1:mx2]

        # 6. Upscale mask to original page size and threshold
        full_mask = cv2.resize(cropped_mask, (orig_w, orig_h), interpolation=cv2.INTER_LINEAR)
        binary_mask = (full_mask > 0.5).astype(np.uint8) * 255

        # 7. Extract outer contour and simplify to clean polygon vertices
        contours, _ = cv2.findContours(binary_mask, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
        if not contours:
            continue

        largest = max(contours, key=cv2.contourArea)
        peri = cv2.arcLength(largest, closed=True)
        approx = cv2.approxPolyDP(largest, POLY_EPSILON_FACTOR * peri, closed=True)

        if len(approx) >= 3:
            polygons.append(approx.reshape(-1, 2))

    return polygons


def main():
    assert MODEL_PATH.exists(), f"Model not found at {MODEL_PATH}"
    net = cv2.dnn.readNetFromONNX(str(MODEL_PATH))

    img = cv2.imread(str(TEST_IMAGE))
    assert img is not None, f"Failed to load {TEST_IMAGE}"

    polygons = decode_segmentation_polygons(img, net)
    print(f"Image: {TEST_IMAGE.name} -> Detected {len(polygons)} panel polygons")

    vis = img.copy()
    for i, poly in enumerate(polygons):
        print(f"  Panel {i + 1}: {len(poly)} vertices")
        cv2.polylines(vis, [poly.astype(np.int32)], isClosed=True, color=(0, 255, 0), thickness=4)

    cv2.imwrite(str(OUT_PREVIEW), vis)
    print(f"Saved visual output to: {OUT_PREVIEW}")


if __name__ == "__main__":
    main()