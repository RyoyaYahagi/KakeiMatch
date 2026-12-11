import CoreGraphics
import Testing
@testable import KakeiMatchCore

struct KMRedactionLabelLineTests {
    private static let imageSize = CGSize(width: 1000, height: 1000)
    private static let lineHeight: CGFloat = 0.03
    private static let defaultY: CGFloat = 0.50

    private static let labelRules: Set<KMRedactionRule> = [
        .labelInline,
        .labelSameLine,
        .labelSameLineFar,
        .labelBelow,
        .labelAbove,
    ]

    private static func obs(
        _ text: String,
        x: CGFloat,
        width: CGFloat,
        y: CGFloat = defaultY,
        height: CGFloat = lineHeight
    ) -> KMOCRLineObservation {
        KMOCRLineObservation(
            text: text,
            confidence: 0.98,
            boundingBox: CGRect(x: x, y: y, width: width, height: height)
        )
    }

    // footerBand を無効化して Priority 1A 単体の行全体塗り挙動を直接検証する。
    private static func detect(_ observations: [KMOCRLineObservation]) -> KMRedactionDetection {
        KMRedactionRules.detectRegions(in: observations, imageSize: imageSize, footerBand: false)
    }

    private static func covers(_ region: CGRect, _ box: CGRect) -> Bool {
        region.minX <= box.minX + 0.001
            && region.maxX >= box.maxX - 0.001
            && region.minY <= box.minY + 0.001
            && region.maxY >= box.maxY - 0.001
    }

    private static func anyCovers(_ regions: [CGRect], _ box: CGRect) -> Bool {
        regions.contains { covers($0, box) }
    }

    private static func hasProtectedIntersecting(_ detection: KMRedactionDetection, _ box: CGRect) -> Bool {
        detection.protectedRegions.contains { $0.intersects(box) }
    }

    @Test
    func masksWholeLineForWideGapFourDigitBlocks() {
        // ブロック間隔 0.06 は column-break 閾値 (1.35 * 0.03 = 0.0405) を超えるため、従来の連結では後続ブロックが露出する。
        let label = Self.obs("会員No.", x: 0.05, width: 0.14)
        let b1 = Self.obs("1234", x: 0.25, width: 0.08)
        let b2 = Self.obs("5678", x: 0.39, width: 0.08)
        let b3 = Self.obs("90", x: 0.53, width: 0.05)

        let detection = Self.detect([label, b1, b2, b3])
        let lineBox = label.boundingBox.union(b3.boundingBox)

        #expect(Self.anyCovers(detection.regions, lineBox))
        for item in [label, b1, b2, b3] {
            #expect(!Self.hasProtectedIntersecting(detection, item.boundingBox))
        }
    }

    @Test
    func masksWholeLineForMaskedPanWithExtraBlock() {
        let line = Self.obs("カード番号 **** **** 1234 5678", x: 0.05, width: 0.80)
        let detection = Self.detect([line])

        #expect(Self.anyCovers(detection.regions, line.boundingBox))
        #expect(detection.protectedRegions.isEmpty)
    }

    @Test
    func masksWholeLineForWideGapAsteriskMaskedPan() {
        let label = Self.obs("カード番号", x: 0.05, width: 0.14)
        let m1 = Self.obs("****", x: 0.25, width: 0.08)
        let m2 = Self.obs("****", x: 0.39, width: 0.08)
        let last4 = Self.obs("1234", x: 0.53, width: 0.08)

        let detection = Self.detect([label, m1, m2, last4])
        let lineBox = label.boundingBox.union(last4.boundingBox)

        #expect(Self.anyCovers(detection.regions, lineBox))
        #expect(detection.protectedRegions.isEmpty)
    }

    @Test
    func masksWholeLineForWideGapXMaskedPan() {
        let label = Self.obs("カード番号", x: 0.05, width: 0.14)
        let m1 = Self.obs("XXXX", x: 0.25, width: 0.08)
        let m2 = Self.obs("XXXX", x: 0.39, width: 0.08)
        let last4 = Self.obs("1234", x: 0.53, width: 0.08)

        let detection = Self.detect([label, m1, m2, last4])
        let lineBox = label.boundingBox.union(last4.boundingBox)

        #expect(Self.anyCovers(detection.regions, lineBox))
        #expect(detection.protectedRegions.isEmpty)
    }

    @Test
    func masksWholeLineWhenOCRNoiseAppearsInDigitBlock() {
        let line = Self.obs("カード番号 1234 5678 9A12 3456", x: 0.05, width: 0.80)
        let detection = Self.detect([line])

        #expect(Self.anyCovers(detection.regions, line.boundingBox))
        #expect(detection.protectedRegions.isEmpty)
    }

    @Test(arguments: [
        "端末番号 12345 / 67890",
        "伝票番号 0012 / 3456",
    ])
    func masksWholeLineForSlashSeparatedValues(_ text: String) {
        let line = Self.obs(text, x: 0.05, width: 0.70)
        let detection = Self.detect([line])

        #expect(Self.anyCovers(detection.regions, line.boundingBox))
        #expect(detection.protectedRegions.isEmpty)
    }

    @Test
    func masksWholeLineForRightAlignedValueIncludingLabel() {
        let label = Self.obs("承認番号", x: 0.05, width: 0.13)
        let value = Self.obs("123456", x: 0.72, width: 0.12)

        let detection = Self.detect([label, value])
        let lineBox = label.boundingBox.union(value.boundingBox)

        #expect(Self.anyCovers(detection.regions, lineBox))
        #expect(!Self.hasProtectedIntersecting(detection, label.boundingBox))
        #expect(!Self.hasProtectedIntersecting(detection, value.boundingBox))
    }

    @Test
    func masksWholeLineForInlineValueWithWideGapTrailingBlocks() {
        let head = Self.obs("会員番号:1234", x: 0.05, width: 0.20)
        let mid = Self.obs("5678", x: 0.32, width: 0.08)
        let tail = Self.obs("9012", x: 0.47, width: 0.08)

        let detection = Self.detect([head, mid, tail])
        let lineBox = head.boundingBox.union(tail.boundingBox)

        #expect(Self.anyCovers(detection.regions, lineBox))
        #expect(detection.protectedRegions.isEmpty)
    }

    @Test
    func masksWholeNextLineForLabelBelowWideGapBlocks() {
        let label = Self.obs("会員番号", x: 0.05, width: 0.14, y: 0.60)
        let b1 = Self.obs("1234", x: 0.05, width: 0.08, y: 0.55)
        let b2 = Self.obs("5678", x: 0.19, width: 0.08, y: 0.55)
        let b3 = Self.obs("90", x: 0.33, width: 0.05, y: 0.55)

        let detection = Self.detect([label, b1, b2, b3])
        let row2Box = b1.boundingBox.union(b3.boundingBox)

        #expect(Self.anyCovers(detection.regions, row2Box))
        #expect(detection.regionRules == [.labelBelow])
        for item in [b1, b2, b3] {
            #expect(!Self.hasProtectedIntersecting(detection, item.boundingBox))
        }
    }

    @Test(arguments: [
        "取引番号",
        "レシート番号",
        "口座番号",
        "お客様番号",
    ])
    func masksWholeLineForMajorSensitiveLabelsWithWideGapBlocks(_ labelText: String) {
        let label = Self.obs(labelText, x: 0.05, width: 0.16)
        let b1 = Self.obs("1234", x: 0.27, width: 0.08)
        let b2 = Self.obs("5678", x: 0.41, width: 0.08)
        let b3 = Self.obs("90", x: 0.55, width: 0.05)

        let detection = Self.detect([label, b1, b2, b3])
        let lineBox = label.boundingBox.union(b3.boundingBox)

        #expect(Self.anyCovers(detection.regions, lineBox))
        #expect(detection.protectedRegions.isEmpty)
    }

    @Test(arguments: [
        "合計 ¥1,500",
        "2026/12/11 14:30",
        "登録番号 T1234567890123",
        "内消費税(10%) ¥136",
    ])
    func keepsStandaloneProtectedLinesUnmasked(_ text: String) {
        let line = Self.obs(text, x: 0.05, width: 0.70)
        let detection = Self.detect([line])

        #expect(detection.regions.isEmpty)
    }

    @Test
    func protectsDateTimeOnMixedReceiptNumberLine() {
        let dateTime = Self.obs("2026/12/11 14:30", x: 0.05, width: 0.25)
        let label = Self.obs("レシートNo.", x: 0.50, width: 0.18)
        let value = Self.obs("0045", x: 0.70, width: 0.08)

        let detection = Self.detect([dateTime, label, value])

        #expect(Self.anyCovers(detection.regions, value.boundingBox))
        #expect(detection.regions.allSatisfy { !$0.intersects(dateTime.boundingBox) })
    }

    @Test
    func protectsRegistrationNumberOnMixedTransactionNumberLine() {
        let registration = Self.obs("登録番号 T1234567890123", x: 0.05, width: 0.40)
        let label = Self.obs("取引番号", x: 0.55, width: 0.14)
        let value = Self.obs("12345", x: 0.71, width: 0.10)

        let detection = Self.detect([registration, label, value])

        #expect(Self.anyCovers(detection.regions, value.boundingBox))
        #expect(detection.regions.allSatisfy { !$0.intersects(registration.boundingBox) })
    }

    @Test(arguments: [
        "ポイントカード 500円",
        "注文番号 108",
        "賞味期限 2026/12/20",
        "会員番号をお忘れなく",
        "期限切れ 1200",
    ])
    func doesNotMaskNonTargetOrAmbiguousLines(_ text: String) {
        let line = Self.obs(text, x: 0.05, width: 0.70)
        let detection = Self.detect([line])

        #expect(detection.regions.isEmpty)
    }

    @Test
    func doesNotTriggerLabelLineRuleOnStorePhoneNumber() {
        // 電話番号の数字自体は郵便番号・先頭0桁数ルールに当たり得るため、TEL ラベルによる行全体塗りが発火しないことを直接検証する。
        let label = Self.obs("TEL", x: 0.05, width: 0.08)
        let phone = Self.obs("027-212-3456", x: 0.15, width: 0.28)
        let detection = Self.detect([label, phone])

        #expect(detection.regionRules.allSatisfy { !Self.labelRules.contains($0) })
        #expect(detection.regions.allSatisfy { !$0.intersects(label.boundingBox) })
    }

    @Test
    func masksWholeLineForSensitiveLabelAboveTotalLine() {
        // 合計行より上に印字されたラベル行の末尾数字が商品明細価格と誤認されないことを担保する。
        let label = Self.obs("会員No.", x: 0.05, width: 0.12, y: 0.70)
        let b1 = Self.obs("1234", x: 0.20, width: 0.08, y: 0.70)
        let b2 = Self.obs("5678", x: 0.34, width: 0.08, y: 0.70)
        let b3 = Self.obs("90", x: 0.48, width: 0.04, y: 0.70)
        let total = Self.obs("合計 ¥1,500", x: 0.05, width: 0.45, y: 0.30)

        let detection = Self.detect([label, b1, b2, b3, total])
        let fullLabelLine = label.boundingBox
            .union(b1.boundingBox)
            .union(b2.boundingBox)
            .union(b3.boundingBox)

        #expect(Self.anyCovers(detection.regions, fullLabelLine))
        #expect(detection.regions.allSatisfy { !$0.intersects(total.boundingBox) })
    }

    @Test(arguments: [
        ("カード", "番号", "****", "3435"),
        ("会員", "番号", "0099", "1174"),
    ])
    func masksWholeLineForOCRSplitJapaneseLabels(
        _ labelPart1: String,
        _ labelPart2: String,
        _ val1: String,
        _ val2: String
    ) {
        let l1 = Self.obs(labelPart1, x: 0.05, width: 0.08)
        let l2 = Self.obs(labelPart2, x: 0.14, width: 0.08)
        let b1 = Self.obs(val1, x: 0.30, width: 0.10)
        let b2 = Self.obs(val2, x: 0.46, width: 0.10)

        let detection = Self.detect([l1, l2, b1, b2])
        let lineBox = l1.boundingBox.union(b2.boundingBox)

        #expect(Self.anyCovers(detection.regions, lineBox))
        #expect(detection.protectedRegions.isEmpty)
    }

    @Test
    func masksWholeLineForXMaskedInlineAndMultiplicationMaskedPan() {
        let inlineX = Self.obs("カード番号:XXXX 1234", x: 0.05, width: 0.55)
        let mulMask = Self.obs("カード番号 ×××× 1234", x: 0.05, width: 0.55, y: 0.40)

        let detection = Self.detect([inlineX, mulMask])

        #expect(Self.anyCovers(detection.regions, inlineX.boundingBox))
        #expect(Self.anyCovers(detection.regions, mulMask.boundingBox))
        #expect(detection.protectedRegions.isEmpty)
    }

    @Test
    func masksWholeLineWithCardBrandContextAndMemPrefix() {
        let branded = Self.obs("VISA カード番号 **** **** 1234 一括", x: 0.05, width: 0.75)
        let memCode = Self.obs("MEM-0146-75", x: 0.05, width: 0.30, y: 0.40)

        let detection = Self.detect([branded, memCode])

        #expect(Self.anyCovers(detection.regions, branded.boundingBox))
        #expect(Self.anyCovers(detection.regions, memCode.boundingBox))
        #expect(detection.protectedRegions.isEmpty)
    }

    @Test
    func keepsUnicodeHyphenRegistrationNumberProtected() {
        let reg = Self.obs("T\u{2010}1234567890123", x: 0.05, width: 0.35)
        let detection = Self.detect([reg])

        #expect(detection.regions.isEmpty)
    }

    @Test
    func protectsLabelledRegistrationNumberAfterSensitiveLabelOnSameLine() {
        let label = Self.obs("取引番号", x: 0.05, width: 0.14)
        let value = Self.obs("12345", x: 0.21, width: 0.10)
        let reg = Self.obs("登録番号 T1234567890123", x: 0.45, width: 0.45)

        let detection = Self.detect([label, value, reg])

        #expect(Self.anyCovers(detection.regions, value.boundingBox))
        #expect(detection.regions.allSatisfy { !$0.intersects(reg.boundingBox) })
    }

    @Test
    func protectsTwoLineRegistrationNumberFromLabelBelowWholeLineMask() {
        let regLabel = Self.obs("登録番号", x: 0.05, width: 0.14, y: 0.60)
        let sensitiveLabel = Self.obs("承認番号", x: 0.40, width: 0.14, y: 0.60)
        let regDigits = Self.obs("71234567890123", x: 0.05, width: 0.35, y: 0.55)

        let detection = Self.detect([regLabel, sensitiveLabel, regDigits])

        #expect(detection.regions.allSatisfy { !$0.intersects(regDigits.boundingBox) })
    }

    @Test
    func masksAdjacentFourDigitBlocksWithPrefixSuffixOrWideGapOnCardPan() {
        let head = Self.obs("No.4111", x: 0.05, width: 0.14, y: 0.70)
        let tail12 = Self.obs("2222 3333 4444", x: 0.21, width: 0.36, y: 0.70)

        let merged12 = Self.obs("411122223333", x: 0.05, width: 0.30, y: 0.50)
        let wideTail4 = Self.obs("4444", x: 0.41, width: 0.10, y: 0.50) // gap 0.06 = 2.0 * lineHeight

        let head12 = Self.obs("4111 2222 3333", x: 0.05, width: 0.36, y: 0.30)
        let suffixedTail4 = Self.obs("4444)", x: 0.44, width: 0.11, y: 0.30)

        let detection = Self.detect([head, tail12, merged12, wideTail4, head12, suffixedTail4])

        #expect(Self.anyCovers(detection.regions, tail12.boundingBox))
        #expect(detection.regions.contains { $0.intersects(head.boundingBox) })
        #expect(Self.anyCovers(detection.regions, merged12.boundingBox.union(wideTail4.boundingBox)))
        #expect(Self.anyCovers(detection.regions, head12.boundingBox))
        #expect(detection.regions.contains { $0.intersects(suffixedTail4.boundingBox) })
    }
}
