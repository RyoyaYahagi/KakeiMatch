# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Splits the IngCrowd detailed receipt set (100 images) into A (tuning, ~60) and B (hold-out, ~40) and records the split.

    uv run ingcrowd_split.py write  IMAGE_DIR OUT.json   # make the record
    uv run ingcrowd_split.py verify IMAGE_DIR RECORD.json  # recompute from the images and compare

The split is a pure function of the file names: within each category (the word after `receipt_`), files are ordered by the SHA-256
of the file name and the first round(0.6 * n) go to A, the rest to B. Adding or removing images elsewhere cannot move a file
between A and B. The record lists file names and hashes only, never image content.
"""
from __future__ import annotations

import hashlib
import json
import math
import re
import sys
from pathlib import Path

A_SHARE = 0.6


def sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def category(name: str) -> str:
    match = re.fullmatch(r"receipt_([a-z_]+?)_\d+\.jpg", name)
    if not match:
        raise SystemExit(f"unexpected file name: {name}")
    return match.group(1)


def build(image_dir: Path) -> dict:
    names = sorted(path.name for path in image_dir.glob("receipt_*.jpg"))
    groups: dict[str, list[str]] = {}
    for name in names:
        groups.setdefault(category(name), []).append(name)
    entries = []
    for cat in sorted(groups):
        ordered = sorted(groups[cat], key=sha256_text)
        cut = math.floor(A_SHARE * len(ordered) + 0.5)
        for index, name in enumerate(ordered):
            entries.append({
                "file": name, "category": cat, "nameSHA256": sha256_text(name),
                "imageSHA256": sha256_file(image_dir / name), "split": "A" if index < cut else "B",
            })
    return {
        "dataset": "IngCrowd Japanese Receipt Image Dataset (Detailed Annotations), 100 images",
        "license": "CC BY-NC 4.0 (IngCrowd Inc.): non-commercial research use with credit; images and annotations stay out of this repository",
        "method": "per category, order by SHA-256 of the file name; first round(0.6 * n) are A (tuning), the rest are B (hold-out)",
        "counts": {"A": sum(e["split"] == "A" for e in entries), "B": sum(e["split"] == "B" for e in entries)},
        "entries": entries,
    }


def main() -> None:
    if len(sys.argv) != 4 or sys.argv[1] not in ("write", "verify"):
        raise SystemExit(__doc__)
    mode, image_dir, target = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
    record = build(image_dir)
    if mode == "write":
        target.write_text(json.dumps(record, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
        print(record["counts"])
        return
    expected = json.loads(target.read_text(encoding="utf-8"))
    if expected["entries"] != record["entries"]:
        raise SystemExit("MISMATCH: the images or the split differ from the record")
    print("OK", record["counts"])


if __name__ == "__main__":
    main()
