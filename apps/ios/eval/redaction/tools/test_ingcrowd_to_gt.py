"""Tests for ingcrowd_to_gt.py rotation preservation (Issue #548)."""
from __future__ import annotations

import math
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ingcrowd_to_gt as mod


def make_record(entries: list[tuple[str, str, dict, int, int]]) -> dict:
    """Builds a minimal Label Studio annotation record from (id, label, value_with_text, width, height)."""
    results = []
    for rid, label, spec, width, height in entries:
        value = {k: v for k, v in spec.items() if k != "text"}
        value["rectanglelabels"] = [label]
        results.append({
            "id": rid,
            "type": "rectanglelabels",
            "original_width": width,
            "original_height": height,
            "value": value,
        })
        if "text" in spec:
            results.append({
                "id": rid,
                "type": "textarea",
                "original_width": width,
                "original_height": height,
                "value": {"text": [spec["text"]]},
            })
    return {"annotations": [{"result": results}]}


def gt_corners_px(box: list[list[float]], rotation: float, width: int, height: int) -> list[tuple[float, float]]:
    """Reconstructs the 4 pixel-space corners (top-left origin) from GT [[bx, by], [bw, bh]] and rotation (deg CW)."""
    (bx, by), (bw, bh) = box
    x0 = bx * width
    y0 = (1.0 - (by + bh)) * height
    w = bw * width
    h = bh * height
    rad = math.radians(rotation)
    c, s = math.cos(rad), math.sin(rad)
    return [
        (x0 + u * c - v * s, y0 + u * s + v * c)
        for u in (0.0, w)
        for v in (0.0, h)
    ]


def label_studio_corners_px(value: dict, width: int, height: int, span=None, length=1) -> list[tuple[float, float]]:
    """Reference Label Studio pixel-space corners (top-left origin, CW around top-left (x, y))."""
    x = value["x"] / 100.0 * width
    y = value["y"] / 100.0 * height
    w = value["width"] / 100.0 * width
    h = value["height"] / 100.0 * height
    rot = value.get("rotation", 0) or 0
    rad = math.radians(rot - 360 if rot > 180 else rot)
    c, s = math.cos(rad), math.sin(rad)
    start, end = (0.0, 1.0) if span is None else (span[0] / length, span[1] / length)
    return [
        (x + u * c - v * s, y + u * s + v * c)
        for u in (w * start, w * end)
        for v in (0.0, h)
    ]


class TestIngcrowdToGtRotation(unittest.TestCase):
    def test_unrotated_box_omits_rotation_key(self):
        record = make_record([
            ("r1", "store_name", {"x": 10, "y": 20, "width": 40, "height": 5, "rotation": 0, "text": "テスト商店"}, 1000, 2000),
            ("r2", "barcode_qr", {"x": 20, "y": 80, "width": 60, "height": 10}, 1000, 2000),
        ])
        fields, sensitive, _ = mod.convert(record)
        self.assertEqual(len(fields), 1)
        self.assertNotIn("rotation", fields[0])
        self.assertEqual(fields[0]["box"], [[0.1, 0.75], [0.4, 0.05]])
        self.assertEqual(len(sensitive), 1)
        self.assertNotIn("rotation", sensitive[0])
        self.assertEqual(sensitive[0]["box"], [[0.2, 0.1], [0.6, 0.1]])

    def test_rotated_box_keeps_unrotated_rect_and_rotation_angle(self):
        record = make_record([
            ("r1", "store_name", {"x": 20, "y": 30, "width": 40, "height": 10, "rotation": 15, "text": "傾き商店"}, 1000, 2000),
            ("r2", "barcode_qr", {"x": 25, "y": 70, "width": 50, "height": 8, "rotation": 350}, 1000, 2000),
        ])
        fields, sensitive, _ = mod.convert(record)
        self.assertEqual(fields[0]["box"], [[0.2, 0.6], [0.4, 0.1]])
        self.assertEqual(fields[0]["rotation"], 15.0)
        self.assertEqual(sensitive[0]["box"], [[0.25, 0.22], [0.5, 0.08]])
        self.assertEqual(sensitive[0]["rotation"], -10.0)

    def test_rotated_span_cut_preserves_exact_pixel_corners_on_nonsquare_image(self):
        width, height = 1000, 3000
        item_val = {"x": 10, "y": 20, "width": 50, "height": 5, "rotation": 20, "text": "りんご 120"}
        phone_val = {"x": 15, "y": 60, "width": 60, "height": 4, "rotation": 350, "text": "TEL 03-1234-5678"}
        record = make_record([
            ("r1", "item_line", item_val, width, height),
            ("r2", "store_phone", phone_val, width, height),
        ])
        fields, sensitive, _ = mod.convert(record)
        self.assertEqual([f["kind"] for f in fields], ["item", "price"])

        # "りんご 120" -> len 7; item name "りんご" is (0, 3); AMOUNT match " 120" is (3, 7).
        item_field, price_field = fields
        self.assertEqual(item_field["rotation"], 20.0)
        self.assertEqual(price_field["rotation"], 20.0)

        for actual_entry, expected_corners in [
            (item_field, label_studio_corners_px(item_val, width, height, (0, 3), 7)),
            (price_field, label_studio_corners_px(item_val, width, height, (3, 7), 7)),
        ]:
            actual_corners = gt_corners_px(actual_entry["box"], actual_entry["rotation"], width, height)
            for (ax, ay), (ex, ey) in zip(actual_corners, expected_corners):
                self.assertAlmostEqual(ax, ex, delta=0.1)
                self.assertAlmostEqual(ay, ey, delta=0.1)

        # "TEL 03-1234-5678" -> len 16; phone match is (4, 16).
        self.assertEqual(len(sensitive), 1)
        self.assertEqual(sensitive[0]["rotation"], -10.0)
        expected_phone = label_studio_corners_px(phone_val, width, height, (4, 16), 16)
        actual_phone = gt_corners_px(sensitive[0]["box"], sensitive[0]["rotation"], width, height)
        for (ax, ay), (ex, ey) in zip(actual_phone, expected_phone):
            self.assertAlmostEqual(ax, ex, delta=0.1)
            self.assertAlmostEqual(ay, ey, delta=0.1)

    def test_rotated_box_near_edge_not_distorted_by_axis_clamping(self):
        # Tilted upward near the bottom edge: unrotated y + h = 103% > 100%, rotated box stays inside image.
        val = {"x": 5, "y": 95, "width": 40, "height": 8, "rotation": 345, "text": "合計 500"}
        record = make_record([("r1", "store_name", val, 1000, 1000)])
        fields, _, _ = mod.convert(record)
        self.assertEqual(fields[0]["rotation"], -15.0)
        self.assertEqual(fields[0]["box"], [[0.05, -0.03], [0.4, 0.08]])


if __name__ == "__main__":
    unittest.main()
