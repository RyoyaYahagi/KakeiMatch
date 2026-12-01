# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""First-pass ground truth for the IngCrowd set, drafted from its own annotations (CC BY-NC 4.0; the output stays outside the repository).

    uv run ingcrowd_to_gt.py ANNOTATIONS.json SPLIT.json OUT_DIR

Writes OUT_DIR/gt-A.json and gt-B.json in the evaluation CLI's format (normalized, origin bottom left) and OUT_DIR/review-A.json and
review-B.json listing every box that was cut out of a larger region by character position and therefore needs a human look.
What it cannot know is listed in the README: unannotated sensitive text, item codes and quantities, and whether a cut is right.
"""
from __future__ import annotations

import json
import math
import re
import sys
from pathlib import Path

AMOUNT = re.compile(r"[¥￥*＊]?\s?-?\d[\d,]*(?:内|外|軽|※)?\s*$")
PHONE = re.compile(r"\d[\d\-－ー()（）]{6,}\d")
REGISTRATION = re.compile(r"T\s?-?[\d\-]{13,17}")
DATE = re.compile(r"\d{2,4}\s*[年/.\-]\s*\d{1,2}\s*[月/.\-]\s*\d{1,2}")
TOTAL_AMOUNT = re.compile(r"[¥￥]?\s?\d[\d,]*\s*円?\s*\)?$")


def region_box(value: dict, width: int, height: int, span=None, length=1):
    """Axis-aligned normalized box (origin bottom left) of a Label Studio rectangle, optionally of a character span of its text."""
    x, y = value["x"] / 100 * width, value["y"] / 100 * height
    w, h = value["width"] / 100 * width, value["height"] / 100 * height
    rotation = value.get("rotation", 0) or 0
    angle = math.radians(rotation - 360 if rotation > 180 else rotation)
    start, end = (0.0, 1.0) if span is None else (span[0] / length, span[1] / length)
    corners = []
    for u in (w * start, w * end):
        for v in (0, h):
            corners.append((x + u * math.cos(angle) - v * math.sin(angle), y + u * math.sin(angle) + v * math.cos(angle)))
    xs, ys = [c[0] for c in corners], [c[1] for c in corners]
    left, right = max(min(xs), 0), min(max(xs), width)
    top, bottom = max(min(ys), 0), min(max(ys), height)
    return [[round(left / width, 5), round(1 - bottom / height, 5)], [round((right - left) / width, 5), round((bottom - top) / height, 5)]]


def convert(record: dict):
    results = record["annotations"][0]["result"]
    texts = {r["id"]: " ".join(r["value"].get("text", [])).strip() for r in results if r["type"] == "textarea"}
    fields, sensitive, review = [], [], []

    def add_field(kind, text, box, approx):
        fields.append({"kind": kind, "text": text, "box": box})
        if approx:
            review.append({"kind": kind, "why": "cut by character position"})

    for r in results:
        if r["type"] != "rectanglelabels":
            continue
        label = r["value"]["rectanglelabels"][0]
        text = texts.get(r["id"], "")
        width, height = r["original_width"], r["original_height"]
        whole = region_box(r["value"], width, height)
        if label == "store_name" and text:
            add_field("merchant", text, whole, False)
        elif label == "datetime" and DATE.search(text):
            add_field("date", text, whole, False)
        elif label == "total" and text:
            match = TOTAL_AMOUNT.search(text)
            if match and match.start() > 0:
                add_field("total", match.group(0).strip(), region_box(r["value"], width, height, match.span(), len(text)), True)
            elif text:
                add_field("total", text, whole, False)
        elif label == "item_line" and text:
            match = AMOUNT.search(text)
            if match and text[:match.start()].strip():
                name = text[:match.start()].strip()
                add_field("item", name, region_box(r["value"], width, height, (0, len(name)), len(text)), True)
                add_field("price", match.group(0).strip(), region_box(r["value"], width, height, match.span(), len(text)), True)
            else:
                add_field("item", text, whole, False)
        elif label == "registration_number":
            match = REGISTRATION.search(text)
            if match:
                add_field("registration_no", match.group(0), region_box(r["value"], width, height, match.span(), len(text)), match.span() != (0, len(text)))
        elif label == "store_phone":
            match = PHONE.search(text)
            if match:
                sensitive.append({"box": region_box(r["value"], width, height, match.span(), len(text)), "class": "phone"})
                if match.span() != (0, len(text)):
                    review.append({"kind": "phone", "why": "cut by character position"})
        elif label == "barcode_qr":
            sensitive.append({"box": whole, "class": "barcode"})
    return fields, sensitive, review


def main() -> None:
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    records = {Path(r["data"]["image"]).name: r for r in json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))}
    split = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))["entries"]
    out = Path(sys.argv[3])
    out.mkdir(parents=True, exist_ok=True)
    for part in ("A", "B"):
        samples, reviews = [], []
        for entry in split:
            if entry["split"] != part:
                continue
            fields, sensitive, review = convert(records[entry["file"]])
            samples.append({"file": entry["file"], "fields": fields, "sensitive": sensitive})
            reviews.append({"file": entry["file"], "cuts": review})
        with open(out / f"gt-{part}.json", "w", encoding="utf-8") as handle:
            handle.write("[\n" + ",\n".join(" " + json.dumps(s, ensure_ascii=False) for s in samples) + "\n]\n")
        (out / f"review-{part}.json").write_text(json.dumps(reviews, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
        kinds: dict[str, int] = {}
        classes: dict[str, int] = {}
        for s in samples:
            for f in s["fields"]:
                kinds[f["kind"]] = kinds.get(f["kind"], 0) + 1
            for t in s["sensitive"]:
                classes[t["class"]] = classes.get(t["class"], 0) + 1
        cuts = sum(len(r["cuts"]) for r in reviews)
        print(f"{part}: {len(samples)} images, fields {kinds}, sensitive {classes}, boxes needing review {cuts}")


if __name__ == "__main__":
    main()
