import random
from pathlib import Path
import cv2
import numpy as np

DATASET_ROOT = Path(r"C:\panelshift\dataset_seg")
PREVIEW_DIR = DATASET_ROOT / "_preview"
SPLITS = ["train", "valid", "test"]
IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".webp"}


def main():
    PREVIEW_DIR.mkdir(parents=True, exist_ok=True)
    errors = []
    grand_total_imgs = 0
    grand_total_polys = 0

    for split in SPLITS:
        img_dir = DATASET_ROOT / split / "images"
        lbl_dir = DATASET_ROOT / split / "labels"
        if not img_dir.exists():
            continue

        images = [p for p in img_dir.iterdir() if p.suffix.lower() in IMAGE_EXTS]
        split_polys = 0

        for img_path in images:
            lbl_path = lbl_dir / f"{img_path.stem}.txt"
            if not lbl_path.exists():
                errors.append(f"[{split}] Missing label file for {img_path.name}")
                continue

            for line_num, raw in enumerate(lbl_path.read_text(encoding="utf-8").splitlines(), start=1):
                parts = raw.strip().split()
                if not parts:
                    continue

                if parts[0] != "0":
                    errors.append(f"[{split}] {lbl_path.name}:{line_num} invalid class '{parts[0]}'")

                if len(parts) < 7 or len(parts) % 2 == 0:
                    errors.append(f"[{split}] {lbl_path.name}:{line_num} invalid token count {len(parts)}")
                    continue

                coords = [float(x) for x in parts[1:]]
                if any(c < 0.0 or c > 1.0 for c in coords):
                    errors.append(f"[{split}] {lbl_path.name}:{line_num} out-of-bounds coordinate")

                split_polys += 1

        grand_total_imgs += len(images)
        grand_total_polys += split_polys
        print(f"[{split}] Verified {len(images)} images | {split_polys} total panel polygons.")

        # Draw yellow outlines on 8 random samples (prioritizing newly imported seg_import_ pages)
        imported = [p for p in images if p.name.startswith("seg_import_")]
        sample_pool = imported if len(imported) >= 8 else images
        for sample_img in random.sample(sample_pool, min(8, len(sample_pool))):
            frame = cv2.imread(str(sample_img))
            if frame is None:
                continue
            h, w = frame.shape[:2]
            lbl_path = lbl_dir / f"{sample_img.stem}.txt"
            if lbl_path.exists():
                for raw in lbl_path.read_text(encoding="utf-8").splitlines():
                    parts = raw.strip().split()
                    if len(parts) >= 7 and len(parts) % 2 == 1:
                        pts = np.array(
                            [[float(parts[i]) * w, float(parts[i + 1]) * h] for i in range(1, len(parts), 2)],
                            dtype=np.int32,
                        )
                        cv2.polylines(frame, [pts], isClosed=True, color=(0, 255, 255), thickness=3)

            cv2.imwrite(str(PREVIEW_DIR / f"{split}_{sample_img.name}"), frame)

    print(f"\nDataset Totals: {grand_total_imgs} images | {grand_total_polys} panel polygons.")
    if errors:
        print(f"\nFOUND {len(errors)} ERRORS:")
        for err in errors[:25]:
            print(" -", err)
    else:
        print(f"\nALL LABELS VALID! Visual previews saved to: {PREVIEW_DIR}")


if __name__ == "__main__":
    main()