import shutil
from pathlib import Path

IMPORT_ROOT = Path(r"C:\panelshift\roboflow_seg_import")
DST_ROOT = Path(r"C:\panelshift\dataset_seg")
PREFIX = "seg_import_"
SPLITS = ["train", "valid", "test"]
IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".webp"}


def find_dataset_base(root: Path) -> Path:
    """Finds the folder containing train/valid/test even if Windows nested the ZIP."""
    if (root / "train").exists():
        return root
    for child in root.iterdir():
        if child.is_dir() and (child / "train").exists():
            return child
    return root


def clamp(val: float) -> float:
    return max(0.0, min(1.0, val))


def main():
    if not IMPORT_ROOT.exists():
        print(f"ERROR: Folder not found: {IMPORT_ROOT}")
        return

    base_dir = find_dataset_base(IMPORT_ROOT)
    print(f"Reading extracted dataset from: {base_dir}")

    yaml_file = base_dir / "data.yaml"
    if yaml_file.exists():
        print("\n--- Imported data.yaml ---")
        print(yaml_file.read_text(encoding="utf-8").strip())
        print("--------------------------\n")

    copied_images = 0
    total_polygons = 0
    converted_boxes = 0
    skipped_empty = 0

    for split in SPLITS:
        src_img_dir = base_dir / split / "images"
        src_lbl_dir = base_dir / split / "labels"
        dst_img_dir = DST_ROOT / split / "images"
        dst_lbl_dir = DST_ROOT / split / "labels"

        if not src_img_dir.exists():
            print(f"[SKIP] Split not found: {src_img_dir}")
            continue

        dst_img_dir.mkdir(parents=True, exist_ok=True)
        dst_lbl_dir.mkdir(parents=True, exist_ok=True)

        split_imgs = 0
        for img_path in src_img_dir.iterdir():
            if img_path.suffix.lower() not in IMAGE_EXTS:
                continue

            new_stem = f"{PREFIX}{img_path.stem}"
            dst_img_path = dst_img_dir / f"{new_stem}{img_path.suffix.lower()}"
            shutil.copy2(img_path, dst_img_path)
            copied_images += 1
            split_imgs += 1

            src_txt = src_lbl_dir / f"{img_path.stem}.txt"
            dst_txt = dst_lbl_dir / f"{new_stem}.txt"
            out_lines = []

            if src_txt.exists():
                for raw in src_txt.read_text(encoding="utf-8").splitlines():
                    parts = raw.strip().split()
                    if not parts:
                        continue

                    # Force all panel/cover instances to class 0 ('comic_panel')
                    if len(parts) >= 7 and len(parts) % 2 == 1:
                        coords = " ".join(f"{clamp(float(v)):.6f}" for v in parts[1:])
                        out_lines.append(f"0 {coords}")
                        total_polygons += 1
                    elif len(parts) == 5:
                        cx, cy, w, h = map(float, parts[1:5])
                        x1, y1 = clamp(cx - w / 2.0), clamp(cy - h / 2.0)
                        x2, y2 = clamp(cx + w / 2.0), clamp(cy + h / 2.0)
                        poly = [x1, y1, x2, y1, x2, y2, x1, y2]
                        out_lines.append("0 " + " ".join(f"{v:.6f}" for v in poly))
                        converted_boxes += 1

            if not out_lines:
                skipped_empty += 1

            dst_txt.write_text("\n".join(out_lines) + ("\n" if out_lines else ""), encoding="utf-8")

        print(f"[{split}] Merged {split_imgs} images into {dst_img_dir}")

    print(
        f"\nMerge Complete!"
        f"\n - New images added: {copied_images}"
        f"\n - True polygon annotations added: {total_polygons}"
        f"\n - Stray boxes converted to polygons: {converted_boxes}"
        f"\n - Background/empty label files: {skipped_empty}"
    )


if __name__ == "__main__":
    main()