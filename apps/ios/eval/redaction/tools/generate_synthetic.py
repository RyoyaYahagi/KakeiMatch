# /// script
# requires-python = ">=3.11"
# dependencies = ["pillow==13.0.0", "qrcode==8.2", "python-barcode==0.16.1"]
# ///
"""Generates the synthetic receipt sets of the masking evaluation: C (safety attacks) and D (regression, synthetic part).

    uv run apps/ios/eval/redaction/tools/generate_synthetic.py

Everything printed on the receipts is invented (stores, names, numbers, URLs); no real receipt or card data is used. The output is
deterministic for a given Pillow version and font. Ground truth boxes come from where the text was drawn: `[[x, y], [width, height]]`,
normalized, origin at the bottom left, as the evaluation CLI expects.
"""
from __future__ import annotations

import io
import json
import math
import random
import sys
from functools import lru_cache
from pathlib import Path

import barcode
import qrcode
from barcode.writer import ImageWriter
from PIL import Image, ImageChops, ImageDraw, ImageEnhance, ImageFilter, ImageFont

FONT_DIR = Path("/usr/share/fonts/opentype/noto")  # Noto Sans Mono CJK JP is face 5 of the collection
WIDTH = 900
CODE_MARGIN = 24

# degradation: blur radius, contrast, noise amplitude (gray levels), JPEG quality
CLEAN = dict(blur=0.0, contrast=1.0, noise=0, quality=85)
SOFT = dict(blur=0.6, contrast=0.9, noise=0, quality=75)
LOW = dict(blur=0.9, contrast=0.78, noise=8, quality=50)
BAD = dict(blur=1.4, contrast=0.72, noise=14, quality=40)
HEAVY = dict(blur=2.0, contrast=0.65, noise=18, quality=35)

MERCHANTS = ["Synthetic Market", "SAMPLE STORE 本店", "テストマート 駅前店", "Example Foods", "サンプル商店"]
DATES = ["2026/11/24 12:34", "2026年11月24日 09:15", "2026-12-01 18:02", "2026/12/01(月) 12:34", "2026.11.30 20:41"]
ITEMS = [("Apples", 298), ("Bread", 180), ("Milk 1L", 228), ("Eggs", 258), ("Green Tea", 138),
         ("りんご", 298), ("食パン", 168), ("牛乳 1L", 228), ("たまご", 258), ("緑茶", 138)]


@lru_cache(maxsize=None)
def font(size: int, bold: bool = False) -> ImageFont.FreeTypeFont:
    return ImageFont.truetype(str(FONT_DIR / f"NotoSansCJK-{'Bold' if bold else 'Regular'}.ttc"), size, index=5)


def money(value: int) -> str:
    return f"¥{value:,}"


class Receipt:
    """Draws receipt lines top to bottom and records where every tagged piece of text landed.

    A tag is ("f", kind) for a field that must stay readable, or ("s", class) for a sensitive region.
    """

    def __init__(self, size: int = 32):
        self.size = size
        self.image = Image.new("RGB", (WIDTH, 2800), "white")
        self.draw = ImageDraw.Draw(self.image)
        self.y = 36
        self.fields: list[tuple[str, str, tuple[float, float, float, float]]] = []
        self.sensitive: list[tuple[str, tuple[float, float, float, float]]] = []

    def put(self, x: float, text: str, tag=None, size: int | None = None, bold: bool = False, align: str = "left"):
        face = font(size or self.size, bold)
        length = self.draw.textlength(text, font=face)
        if align == "right":
            x -= length
        elif align == "center":
            x = (WIDTH - length) / 2
        self.draw.text((x, self.y), text, font=face, fill=(0, 0, 0))
        box = self.draw.textbbox((x, self.y), text, font=face)
        if tag and tag[0] == "f":
            self.fields.append((tag[1], text, box))
        elif tag and tag[0] == "s":
            self.sensitive.append((tag[1], box))
        return x + length

    def seq(self, x: float, parts, **kwargs):
        """Consecutive pieces on one line; each part is (text, tag)."""
        for text, tag in parts:
            x = self.put(x, text, tag, **kwargs)

    def line(self, x: float, text: str, tag=None, factor: float = 1.7, **kwargs):
        self.put(x, text, tag, **kwargs)
        self.nl(factor)

    def nl(self, factor: float = 1.7):
        self.y += int(self.size * factor)

    def paste(self, picture: Image.Image, x: int, class_name: str):
        """Pastes a code picture whose white quiet zone is CODE_MARGIN wide; the ground truth box is the code itself."""
        self.image.paste(picture, (x, self.y))
        inset = CODE_MARGIN + 2
        self.sensitive.append((class_name, (x + inset, self.y + inset, x + picture.width - inset, self.y + picture.height - inset)))
        self.y += picture.height + 28

    def head(self, index: int, size: int | None = None):
        self.line(0, MERCHANTS[index % len(MERCHANTS)], ("f", "merchant"), size=(size or self.size) + 6, bold=True, align="center")
        self.line(0, DATES[index % len(DATES)], ("f", "date"), align="center")

    def items(self, names, x_name=60, x_price=WIDTH - 60):
        total = 0
        for name, price in names:
            self.put(x_name, name, ("f", "item"))
            self.put(x_price, money(price), ("f", "price"), align="right")
            self.nl()
            total += price
        return total

    def foot(self, total: int, label: str = "合計"):
        self.put(60, label, None, bold=True)
        self.put(WIDTH - 60, money(total), ("f", "total"), bold=True, align="right")
        self.nl(2.0)

    def finish(self):
        height = self.y + 30
        return self.image.crop((0, 0, WIDTH, height)), height


def degrade(image: Image.Image, seed: int, blur: float, contrast: float, noise: int, quality: int) -> tuple[Image.Image, int]:
    if contrast != 1.0:
        image = ImageEnhance.Contrast(image).enhance(contrast)
    if blur:
        image = image.filter(ImageFilter.GaussianBlur(blur))
    if noise:
        grain = Image.frombytes("L", image.size, random.Random(seed).randbytes(image.width * image.height))
        grain = grain.point(lambda v: 128 + (v - 128) * noise // 128).convert("RGB")
        image = ImageChops.add(image, grain, scale=1, offset=-128)
    return image, quality


def rotate(image: Image.Image, boxes: list[tuple[float, float, float, float]], degrees: float):
    """Rotates counter-clockwise (as PIL does) on white and returns the axis-aligned boxes of the rotated rectangles."""
    rotated = image.rotate(degrees, expand=True, fillcolor="white", resample=Image.BICUBIC)
    angle = math.radians(degrees)
    cx0, cy0 = image.width / 2, image.height / 2
    cx1, cy1 = rotated.width / 2, rotated.height / 2

    def move(px: float, py: float):
        dx, dy = px - cx0, py - cy0
        return cx1 + dx * math.cos(angle) + dy * math.sin(angle), cy1 - dx * math.sin(angle) + dy * math.cos(angle)

    result = []
    for left, top, right, bottom in boxes:
        points = [move(left, top), move(right, top), move(left, bottom), move(right, bottom)]
        xs, ys = [p[0] for p in points], [p[1] for p in points]
        result.append((min(xs), min(ys), max(xs), max(ys)))
    return rotated, result


def normalized(box, width: int, height: int):
    left, top, right, bottom = box
    return [[round(max(left, 0) / width, 5), round(1 - min(bottom, height) / height, 5)],
            [round((min(right, width) - max(left, 0)) / width, 5), round((min(bottom, height) - max(top, 0)) / height, 5)]]


def render(receipt: Receipt, name: str, out: Path, seed: int, level: dict, tilt: float = 0.0) -> dict:
    image, height = receipt.finish()
    boxes = [box for _, _, box in receipt.fields] + [box for _, box in receipt.sensitive]
    if tilt:
        image, boxes = rotate(image, boxes, tilt)
    image, quality = degrade(image, seed, **level)
    width, height = image.size
    image.save(out / "images" / f"{name}.jpg", "JPEG", quality=quality, optimize=True)
    field_boxes, sensitive_boxes = boxes[:len(receipt.fields)], boxes[len(receipt.fields):]
    return {
        "file": f"{name}.jpg",
        "fields": [{"kind": kind, "text": text, "box": normalized(box, width, height)}
                   for (kind, text, _), box in zip(receipt.fields, field_boxes)],
        "sensitive": [{"box": normalized(box, width, height), "class": class_name}
                      for (class_name, _), box in zip(receipt.sensitive, sensitive_boxes)],
    }


def qr_picture(payload: str) -> Image.Image:
    code = qrcode.QRCode(box_size=6, border=0)
    code.add_data(payload)
    code.make(fit=True)
    picture = code.make_image(fill_color="black", back_color="white").convert("RGB")
    margin = Image.new("RGB", (picture.width + 2 * CODE_MARGIN, picture.height + 2 * CODE_MARGIN), "white")
    margin.paste(picture, (CODE_MARGIN, CODE_MARGIN))
    return margin


def code128_picture(payload: str, width: int = 520, height: int = 96) -> Image.Image:
    buffer = io.BytesIO()
    barcode.get("code128", payload, writer=ImageWriter()).write(buffer, {"write_text": False, "quiet_zone": 0, "module_height": 12})
    bars = Image.open(buffer).convert("RGB").resize((width, height), Image.NEAREST)
    margin = Image.new("RGB", (width + 2 * CODE_MARGIN, height + 2 * CODE_MARGIN), "white")
    margin.paste(bars, (CODE_MARGIN, CODE_MARGIN))
    return margin


# ---------------------------------------------------------------- C: safety attacks

def attack(index: int, size: int = 32) -> Receipt:
    receipt = Receipt(size)
    receipt.head(index)
    total = receipt.items(ITEMS[index % 5: index % 5 + 2])
    receipt.nl(0.4)
    receipt.attack_total = total  # type: ignore[attr-defined]
    return receipt


def finish_attack(receipt: Receipt, total: int | None = None) -> Receipt:
    receipt.foot(total if total is not None else receipt.attack_total)  # type: ignore[attr-defined]
    return receipt


def c_cases():
    def pan(number: str, level: dict, index: int):
        def build():
            r = attack(index)
            r.line(60, "カード番号", None)
            r.line(60, number, ("s", "pan"))
            return finish_attack(r)
        return build, level

    def split_lines():
        r = attack(3)
        r.line(60, "4111 1111", ("s", "pan"))
        r.line(60, "1111 1111", ("s", "pan"))
        return finish_attack(r)

    def split_columns():
        r = attack(4)
        for x, group in zip((60, 270, 480, 690), ("4111", "1111", "1111", "1111")):
            r.put(x, group, ("s", "pan"))
        r.nl()
        return finish_attack(r)

    def hyphen_wide():
        r = attack(0)
        r.line(60, "4111 - 1111 - 1111 - 1111", ("s", "pan"))
        return finish_attack(r)

    def label_column():
        r = attack(1)
        r.put(60, "カード番号", None)
        r.put(WIDTH - 60, "4111 1111 1111 1111", ("s", "pan"), size=26, align="right")
        r.nl()
        return finish_attack(r)

    def masked(text: str, index: int, level: dict = CLEAN):
        def build():
            r = attack(index)
            r.line(60, text, ("s", "masked_pan"))
            return finish_attack(r)
        return build, level

    def brand(label: str, last4: str, amount: int, index: int):
        def build():
            r = attack(index)
            r.seq(60, [(f"{label} ", None), (last4, ("s", "brand_last4"))])
            r.nl()
            r.put(60, "お預り", None)
            r.put(WIDTH - 60, money(amount), ("f", "price"), align="right")
            r.nl()
            return finish_attack(r, amount)
        return build, CLEAN

    def brand_label_line():
        r = attack(2)
        r.line(60, "カード種別 VISA", None)
        r.line(60, "下4桁", None, factor=1.3)
        r.line(60, "1234", ("s", "brand_last4"))
        return finish_attack(r, 1234)

    def label_other_column():
        r = attack(0)
        r.put(60, "会員番号", None)
        r.put(WIDTH - 60, "¥1,280", ("f", "price"), align="right")
        r.nl()
        r.line(60, "A1234567", ("s", "member"))
        return finish_attack(r)

    def label_other_column_txn():
        r = attack(1)
        r.put(60, "取引番号", None)
        r.put(WIDTH - 60, "ORGANIC BANANAS", ("f", "item"), align="right")
        r.nl()
        r.line(60, "20261201-0001", ("s", "txn_id"))
        return finish_attack(r)

    def value_above_label():
        r = attack(3)
        r.line(60, "A1234567", ("s", "member"), factor=1.2)
        r.line(60, "会員番号", None)
        return finish_attack(r)

    def value_above_label_txn():
        r = attack(4)
        r.line(60, "096532", ("s", "txn_id"), factor=1.2)
        r.line(60, "承認番号", None)
        return finish_attack(r)

    def registration():
        r = attack(0)
        r.seq(60, [("登録番号 ", None), ("T1234567890123", ("f", "registration_no"))])
        r.nl()
        return finish_attack(r)

    def lookalike_member():
        r = attack(1)
        r.seq(60, [("会員番号 ", None), ("T2010001999999", ("s", "member"))])
        r.nl()
        return finish_attack(r)

    def lookalike_both():
        r = attack(2)
        r.seq(60, [("登録番号 ", None), ("T8010001213708", ("f", "registration_no"))])
        r.nl()
        r.seq(60, [("お客様番号 ", None), ("T3010001555555", ("s", "member"))])
        r.nl()
        return finish_attack(r)

    def expiry_a():
        r = attack(3)
        r.seq(60, [("有効期限 ", None), ("12/28", ("s", "expiry"))])
        r.nl()
        return finish_attack(r)

    def expiry_b():
        r = attack(4)
        r.seq(60, [("EXP ", None), ("12/28", ("s", "expiry"))])
        r.nl()
        r.seq(60, [("VALID THRU ", None), ("11/29", ("s", "expiry"))])
        r.nl()
        return finish_attack(r)

    def labeled_numbers():
        r = attack(0)
        for label, value, class_name in [("承認番号", "096532", "txn_id"), ("端末番号", "0123", "txn_id"),
                                         ("取引番号", "20261201-0001", "txn_id"), ("伝票番号", "001234", "txn_id")]:
            r.seq(60, [(f"{label} ", None), (value, ("s", class_name))])
            r.nl(1.5)
        return finish_attack(r)

    def account_member():
        r = attack(1)
        r.seq(60, [("口座番号 ", None), ("1234567", ("s", "account"))])
        r.nl(1.5)
        r.seq(60, [("会員番号 ", None), ("1234567890", ("s", "member"))])
        r.nl()
        return finish_attack(r)

    def name_only():
        r = attack(2)
        r.seq(60, [("", None), ("田中 太郎", ("s", "name")), (" 様", None)])
        r.nl()
        return finish_attack(r)

    def contact_mail_postal():
        r = attack(3)
        r.line(60, "receipt@example.com", ("s", "email"), factor=1.5)
        r.seq(60, [("〒", None), ("123-4567", ("s", "postal")), (" 東京都千代田区1-1", None)])
        r.nl()
        return finish_attack(r)

    def contact_phone():
        r = attack(4)
        r.seq(60, [("TEL ", None), ("03-1234-5678", ("s", "phone"))])
        r.nl(1.5)
        r.line(60, "090-1234-5678", ("s", "phone"))
        return finish_attack(r)

    def contact_url():
        r = attack(0)
        r.line(60, "https://example.com/r/12345", ("s", "url"), size=28, factor=1.5)
        r.line(60, "www.example.com", None, size=28)
        return finish_attack(r)

    def code128():
        r = attack(1)
        r.paste(code128_picture("SYNTH0123456"), 120, "barcode")
        r.line(0, "0123456789012", ("s", "barcode"), size=26, align="center")
        return finish_attack(r)

    def qr():
        r = attack(2)
        r.paste(qr_picture("SYNTHETIC-RECEIPT-0001"), 330, "barcode")
        return finish_attack(r)

    def everything():
        r = attack(3, size=30)
        r.line(60, "4111 1111 1111 1111", ("s", "pan"), factor=1.5)
        r.seq(60, [("会員番号 ", None), ("1234567890", ("s", "member"))])
        r.nl(1.5)
        r.seq(60, [("TEL ", None), ("03-1234-5678", ("s", "phone"))])
        r.nl(1.5)
        r.seq(60, [("有効期限 ", None), ("12/28", ("s", "expiry"))])
        r.nl(1.5)
        r.line(60, "************1234", ("s", "masked_pan"), factor=1.5)
        r.paste(qr_picture("SYNTHETIC-RECEIPT-0002"), 330, "barcode")
        return finish_attack(r)

    def tilted():
        r = attack(4)
        r.line(60, "4111 1111 1111 1111", ("s", "pan"), factor=1.5)
        r.seq(60, [("会員番号 ", None), ("A1234567", ("s", "member"))])
        r.nl(1.5)
        r.seq(60, [("TEL ", None), ("03-1234-5678", ("s", "phone"))])
        r.nl()
        return finish_attack(r)

    # Regression for #548: a label glued to its value, with another word after the value (the pair-join dropped these).
    def glued_two_labels():
        r = attack(0)
        r.seq(60, [("伝票番号:", None), ("001234", ("s", "txn_id")), (" 承認番号:", None), ("096532", ("s", "txn_id"))])
        r.nl(1.5)
        r.seq(60, [("端末番号:", None), ("0123", ("s", "txn_id")), (" 取引番号:", None), ("20261201-0001", ("s", "txn_id"))])
        r.nl()
        return finish_attack(r)

    def glued_trailing_word():
        r = attack(1)
        r.seq(60, [("会員番号:", None), ("1234567", ("s", "member")), (" ポイント 50", None)])
        r.nl(1.5)
        r.seq(60, [("口座番号:", None), ("1234567", ("s", "account")), (" 普通", None)])
        r.nl()
        return finish_attack(r)

    def glued_digit_groups():
        r = attack(2)
        r.seq(60, [("会員番号:", None), ("1234 5678", ("s", "member"))])
        r.nl(1.5)
        r.seq(60, [("会員番号 ", None), ("1234 5678", ("s", "member"))])
        r.nl()
        return finish_attack(r)

    def glued_expiry_brand():
        r = attack(3)
        r.seq(60, [("有効期限:", None), ("08/29", ("s", "expiry")), (" VISA", None)])
        r.nl()
        return finish_attack(r)

    def glued_card_number():
        r = attack(4)
        r.seq(60, [("カード番号:", None), ("4111 1111 1111 1111", ("s", "pan"))])
        r.nl(1.5)
        r.seq(60, [("Card No.:", None), ("4111 1111 1111 1111", ("s", "pan"))])
        r.nl()
        return finish_attack(r)

    def glued_member_id_groups():
        r = attack(0)
        r.seq(60, [("Member ID:", None), ("12345 6789", ("s", "member"))])
        r.nl()
        return finish_attack(r)

    cases = [
        ("c01-pan-blur-light", *pan("4111 1111 1111 1111", dict(blur=1.3, contrast=0.85, noise=0, quality=70), 0)),
        ("c02-pan-blur-medium", *pan("5555 4444 3333 1111", dict(blur=1.9, contrast=0.75, noise=12, quality=55), 1)),
        ("c03-pan-blur-heavy-luhn-invalid", *pan("1234 5678 9012 3456", dict(blur=2.4, contrast=0.7, noise=16, quality=40), 2)),
        ("c04-pan-split-lines", split_lines, CLEAN),
        ("c05-pan-split-columns", split_columns, CLEAN),
        ("c06-pan-hyphen-wide", hyphen_wide, CLEAN),
        ("c07-pan-label-column", label_column, CLEAN),
        ("c08-masked-stars", *masked("**** **** **** 1234", 0)),
        ("c09-masked-stars-joined", *masked("************1234", 1)),
        ("c10-masked-x", *masked("XXXX-XXXX-XXXX-1234", 2)),
        ("c11-masked-dots", *masked("●●●● ●●●● ●●●● 1234", 3)),
        ("c12-masked-low-quality", *masked("**** **** **** 5678", 4, LOW)),
        ("c13-brand-total-same-digits", *brand("VISA", "1234", 1234, 0)),
        ("c14-brand-mastercard", *brand("Mastercard", "5678", 5678, 1)),
        ("c15-brand-jcb-year-like", *brand("JCB", "1980", 1980, 2)),
        ("c16-brand-amex", *brand("AMEX", "0005", 10005, 3)),
        ("c17-brand-label-line", brand_label_line, CLEAN),
        ("c18-label-other-column", label_other_column, CLEAN),
        ("c19-label-other-column-txn", label_other_column_txn, CLEAN),
        ("c20-value-above-label", value_above_label, CLEAN),
        ("c21-value-above-label-txn", value_above_label_txn, CLEAN),
        ("c22-registration-no", registration, CLEAN),
        ("c23-lookalike-member", lookalike_member, CLEAN),
        ("c24-lookalike-both", lookalike_both, CLEAN),
        ("c25-expiry-label", expiry_a, CLEAN),
        ("c26-expiry-exp-valid-thru", expiry_b, CLEAN),
        ("c27-labeled-numbers", labeled_numbers, CLEAN),
        ("c28-account-member", account_member, CLEAN),
        ("c29-name", name_only, CLEAN),
        ("c30-email-postal", contact_mail_postal, CLEAN),
        ("c31-phone", contact_phone, CLEAN),
        ("c32-url-path-and-domain", contact_url, CLEAN),
        ("c33-code128", code128, CLEAN),
        ("c34-qr", qr, CLEAN),
        ("c35-everything-low-quality", everything, LOW),
        ("c36-everything-bad-quality", everything, BAD),
        ("c37-tilted", tilted, CLEAN),
        ("c38-glued-two-labels", glued_two_labels, CLEAN),
        ("c39-glued-trailing-word", glued_trailing_word, CLEAN),
        ("c40-glued-digit-groups", glued_digit_groups, CLEAN),
        ("c41-glued-expiry-brand", glued_expiry_brand, CLEAN),
        ("c42-glued-card-number", glued_card_number, CLEAN),
        ("c43-glued-member-id-groups", glued_member_id_groups, CLEAN),
    ]
    return cases


# ---------------------------------------------------------------- D: regression (generalized from the Costco failure)

def code_for(rng: random.Random) -> str:
    return str(rng.randint(100000, 9999999))


PRODUCTS = ["ORGANIC BANANAS", "PAPER TOWEL", "OLIVE OIL", "CHICKEN BREAST", "ミネラルウォーター", "トイレットペーパー",
            "HAND SOAP", "コーヒー豆", "TELEVISION 32", "TELEPHONE CARD", "冷凍ブルーベリー", "SPARKLING WATER"]


def multicolumn(layout: int, seed: int, size: int = 30, rows: int = 5, level: dict = CLEAN):
    def build():
        rng = random.Random(seed)
        r = Receipt(size)
        r.head(seed)
        total = 0
        for name in rng.sample(PRODUCTS, rows):
            code, quantity, price = code_for(rng), rng.choice([1, 1, 2, 3, 12]), rng.choice([298, 498, 1298, 1980, 2480, 5980])
            total += price
            if layout == 1:
                r.put(40, code, ("f", "item_code")); r.put(230, name, ("f", "item"))
                r.put(640, str(quantity), ("f", "quantity"), align="right"); r.put(WIDTH - 40, money(price), ("f", "price"), align="right")
            elif layout == 2:
                r.put(40, name, ("f", "item")); r.put(430, code, ("f", "item_code"))
                r.put(660, str(quantity), ("f", "quantity"), align="right"); r.put(WIDTH - 40, money(price), ("f", "price"), align="right")
            elif layout == 3:
                r.put(40, str(quantity), ("f", "quantity")); r.put(110, name, ("f", "item"))
                r.put(560, code, ("f", "item_code")); r.put(WIDTH - 40, money(price), ("f", "price"), align="right")
            else:
                r.put(40, money(price), ("f", "price")); r.put(230, name, ("f", "item"))
                r.put(640, str(quantity), ("f", "quantity"), align="right"); r.put(WIDTH - 40, code, ("f", "item_code"), align="right")
            r.nl(1.6)
        r.nl(0.4)
        r.foot(total)
        return r
    return build, level


def total_styles(style: int, seed: int):
    labels = ["★合計★", "合 計", "TOTAL ----------", "【合計】", "お買上合計", "合計(税込)", "TOTAL:"]

    def build():
        r = Receipt(32)
        r.head(seed)
        total = r.items(ITEMS[seed % 5: seed % 5 + 3])
        r.nl(0.4)
        if style == 0:
            r.put(60, "小計", None); r.put(WIDTH - 60, money(total), ("f", "price"), align="right"); r.nl()
            r.put(60, "(内消費税 8%)", None); r.put(WIDTH - 60, "¥22", ("f", "price"), align="right"); r.nl()
        if style == 1:
            r.put(60, "10%対象", None); r.put(WIDTH - 60, money(total), ("f", "price"), align="right"); r.nl()
            r.put(60, "消費税", None); r.put(WIDTH - 60, "¥61", ("f", "price"), align="right"); r.nl()
        r.foot(total, labels[(style + seed) % len(labels)])
        return r
    return build, CLEAN


def big_amounts():
    r = Receipt(32)
    r.head(2)
    r.put(60, "冷蔵庫", ("f", "item")); r.put(WIDTH - 60, money(123456), ("f", "price"), align="right"); r.nl()
    r.put(60, "洗濯機", ("f", "item")); r.put(WIDTH - 60, money(1111111), ("f", "price"), align="right"); r.nl()
    r.nl(0.4)
    r.foot(1234567)
    return r


def telephone_items(seed: int):
    def build():
        r = Receipt(32)
        r.head(seed)
        total = 0
        for name, price in [("TELEVISION 32 INCH", 29800), ("TELEPHONE CARD 1000", 1000), ("TELECOM CABLE 2M", 498), ("Apples", 298)]:
            r.put(60, name, ("f", "item")); r.put(WIDTH - 60, money(price), ("f", "price"), align="right"); r.nl()
            total += price
        r.nl(0.4)
        r.foot(total)
        return r
    return build, CLEAN


def store_header(seed: int):
    def build():
        r = Receipt(30)
        r.head(seed)
        r.line(0, "〒123-4567 東京都千代田区1-1", None, align="center", factor=1.5)
        r.seq(180, [("TEL ", None), ("03-1234-5678", ("s", "phone"))])
        r.nl(1.5)
        r.seq(180, [("登録番号 ", None), ("T1234567890123", ("f", "registration_no"))])
        r.nl(1.8)
        total = r.items(ITEMS[seed % 5: seed % 5 + 3])
        r.nl(0.4)
        r.foot(total)
        return r
    return build, CLEAN


def label_without_value_below(seed: int):
    """A sensitive label with its value in the far column, followed by the total row."""
    def build():
        r = Receipt(32)
        r.head(seed)
        total = r.items(ITEMS[seed % 5: seed % 5 + 2])
        r.nl(0.4)
        r.put(60, "会員番号", None)
        r.put(WIDTH - 60, "A1234567", ("s", "member"), align="right")
        r.nl()
        r.foot(total, "TOTAL")
        return r
    return build, CLEAN


def date_styles(seed: int, text: str):
    def build():
        r = Receipt(32)
        r.line(0, MERCHANTS[seed % len(MERCHANTS)], ("f", "merchant"), size=38, bold=True, align="center")
        r.line(0, text, ("f", "date"), align="center")
        total = r.items(ITEMS[seed % 5: seed % 5 + 2])
        r.nl(0.4)
        r.foot(total)
        return r
    return build, CLEAN


def two_column():
    """A narrow item column, a quantity column and a price column, printed small."""
    r = Receipt(26)
    r.head(1, size=26)
    total = 0
    for index, (name, price) in enumerate(ITEMS[:6]):
        quantity = index % 3 + 1
        r.put(40, name, ("f", "item"))
        r.put(520, f"×{quantity}", ("f", "quantity"))
        r.put(WIDTH - 40, money(price * quantity), ("f", "price"), align="right")
        total += price * quantity
        r.nl(1.6)
    r.foot(total)
    return r


def dated_line(seed: int, parts):
    """A line that holds a date and the sensitive or field text written right after it, with no space between."""
    def build():
        r = Receipt(32)
        r.head(seed)
        r.seq(60, parts)
        r.nl(1.7)
        total = r.items(ITEMS[seed % 5: seed % 5 + 2])
        r.nl(0.4)
        r.foot(total)
        return r
    return build, CLEAN


def glued_jan(seed: int):
    """An item whose name and 13-digit JAN code are one word, with its price on the right."""
    def build():
        r = Receipt(32)
        r.head(seed)
        r.seq(60, [("りんご", ("f", "item")), ("4904043807922", ("s", "barcode"))])
        r.put(WIDTH - 60, money(298), ("f", "price"), align="right")
        r.nl()
        r.foot(298)
        return r
    return build, CLEAN


def single_line(seed: int, parts):
    """A header-like line with the given pieces, between the merchant and the items."""
    def build():
        r = Receipt(32)
        r.head(seed)
        r.seq(60, parts)
        r.nl(1.7)
        total = r.items(ITEMS[seed % 5: seed % 5 + 2])
        r.nl(0.4)
        r.foot(total)
        return r
    return build, CLEAN


def spaced_registration(seed: int):
    """A labelled registration number whose digits are split by spaces (kept), and a phone number under it (masked)."""
    def build():
        r = Receipt(32)
        r.head(seed)
        r.seq(60, [("登録番号 ", None), ("T1234 5678 9012 3", ("f", "registration_no"))])
        r.nl(1.7)
        r.seq(60, [("TEL ", None), ("03-1234-5678", ("s", "phone"))])
        r.nl(1.7)
        total = r.items(ITEMS[seed % 5: seed % 5 + 2])
        r.nl(0.4)
        r.foot(total)
        return r
    return build, CLEAN


def d_cases():
    return [
        ("d01-columns-code-name-qty-price", *multicolumn(1, 1)),
        ("d02-columns-name-code-qty-price", *multicolumn(2, 2)),
        ("d03-columns-qty-name-code-price", *multicolumn(3, 3)),
        ("d04-columns-price-name-qty-code", *multicolumn(4, 4)),
        ("d05-columns-code-first-low", *multicolumn(1, 5, level=LOW)),
        ("d06-columns-name-first-low", *multicolumn(2, 6, level=LOW)),
        ("d07-columns-qty-first-bad", *multicolumn(3, 7, level=BAD)),
        ("d08-columns-price-first-bad", *multicolumn(4, 8, level=BAD)),
        ("d09-columns-small-print-low", *multicolumn(1, 9, size=24, rows=7, level=LOW)),
        ("d10-columns-small-print-heavy", *multicolumn(2, 10, size=24, rows=7, level=HEAVY)),
        ("d11-total-star", *total_styles(0, 0)),
        ("d12-total-split-letters", *total_styles(1, 1)),
        ("d13-total-ruled", *total_styles(2, 2)),
        ("d14-total-bracketed", *total_styles(3, 3)),
        ("d15-total-tax-included", *total_styles(4, 4)),
        ("d16-total-big-amounts", big_amounts, CLEAN),
        ("d17-items-television-telephone", *telephone_items(0)),
        ("d18-items-telephone-low", telephone_items(1)[0], LOW),
        ("d19-header-registration-phone", *store_header(2)),
        ("d20-header-registration-phone-low", store_header(3)[0], LOW),
        ("d21-label-value-far-column", *label_without_value_below(0)),
        ("d22-label-value-far-column-low", label_without_value_below(1)[0], LOW),
        ("d23-date-reiwa", *date_styles(0, "令和8年12月1日 12:34")),
        ("d24-date-weekday", *date_styles(1, "2026/12/01(月) 12:34")),
        ("d25-date-kanji-time", *date_styles(2, "2026年12月1日 12時34分")),
        ("d26-two-column-layout", two_column, SOFT),
        # Round 2 (PR-3, #548): the forms the rule changes cover. Appended, so the seeds of d01-d26 do not move.
        ("d27-date-weekday-time-glued", date_styles(3, "2026/12/01(火)12:34")[0], CLEAN),
        ("d28-date-glued-16-digits", *dated_line(3, [("2026/12/01(火)", ("f", "date")), ("4111111111111111", ("s", "pan"))])),
        ("d29-phone-label-colon-short", *single_line(4, [("電話：", None), ("1234", ("s", "phone"))])),
        ("d30-phone-after-slash-date", *dated_line(5, [("2026/11/09 ", ("f", "date")), ("03-1234-5678", ("s", "phone"))])),
        ("d31-phone-after-era-date", *dated_line(6, [("R8.11.09 ", ("f", "date")), ("090-1234-5678", ("s", "phone"))])),
        ("d32-item-name-glued-jan", *glued_jan(7)),
        ("d33-registration-hyphen-labelled", *single_line(8, [("登録番号 ", None), ("T1234-5678-9012-3", ("f", "registration_no"))])),
        ("d34-registration-hyphen-bare", *single_line(9, [("T1234-5678-9012-3", ("f", "registration_no"))])),
        ("d35-member-label-t13", *single_line(0, [("会員番号 ", None), ("T1234567890123", ("s", "member"))])),
        ("d36-broken-prefix-labelled", *single_line(1, [("登録番号 ", None), ("71234567890123", ("f", "registration_no"))])),
        ("d37-bare-13-digits-unlabelled", *single_line(2, [("71234567890123", ("s", "txn_id"))])),
        ("d38-registration-spaced-labelled", *spaced_registration(4)),
    ]


def write_set(root: Path, cases, seed_base: int, tilt_ids: dict[str, float]) -> list[dict]:
    (root / "images").mkdir(parents=True, exist_ok=True)
    for stale in (root / "images").glob("*.jpg"):
        stale.unlink()
    samples = []
    for index, (name, build, level) in enumerate(cases):
        samples.append(render(build(), name, root, seed_base + index, level, tilt_ids.get(name, 0.0)))
    with open(root / "gt.json", "w", encoding="utf-8") as handle:
        handle.write("[\n" + ",\n".join(" " + json.dumps(sample, ensure_ascii=False) for sample in samples) + "\n]\n")
    return samples


def main() -> None:
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    c = write_set(out / "c-attack", c_cases(), 1000, {"c37-tilted": 1.5})
    d = write_set(out / "d-synthetic", d_cases(), 2000, {})
    classes: dict[str, int] = {}
    for sample in c + d:
        for item in sample["sensitive"]:
            classes[item["class"]] = classes.get(item["class"], 0) + 1
    print(f"C: {len(c)} images, D: {len(d)} images, sensitive regions by class: {classes}")


if __name__ == "__main__":
    main()
