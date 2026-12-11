import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import KakeiMatchCore

/// The footer band (Issue #548, trial T1): from the first total line with an amount, everything after it is hidden as one band,
/// and only a tax line, a registration number and a date that the lines above did not show are given back.
/// The receipts below are made up; they only share the shape of real ones.
struct KMFooterBandTests {
    private static let lineHeight: CGFloat = 0.03
    private static let charWidth: CGFloat = 0.02

    /// One OCR observation per line, from the top, ten percent of the image apart. A box is as wide as its characters, so a
    /// character offset maps to an x position.
    private static func detect(_ texts: [String], footerBand: Bool = true) -> (detection: KMRedactionDetection, ys: [CGFloat]) {
        detect(columns: texts.map { [$0] }, footerBand: footerBand)
    }

    /// Like `detect`, with the observations of a line side by side, one character apart, as Vision cuts a printed line.
    private static func detect(columns rows: [[String]], footerBand: Bool = true) -> (detection: KMRedactionDetection, ys: [CGFloat]) {
        var ys: [CGFloat] = []
        var observations: [KMOCRLineObservation] = []
        for (index, row) in rows.enumerated() {
            let y = 0.9 - CGFloat(index) * 0.1
            ys.append(y)
            var x: CGFloat = 0.02
            for text in row {
                let width = CGFloat(text.count) * charWidth
                observations.append(KMOCRLineObservation(
                    text: text,
                    confidence: 0.98,
                    boundingBox: CGRect(x: x, y: y, width: width, height: lineHeight)
                ))
                x += width + charWidth
            }
        }
        let detection = KMRedactionRules.detectRegions(in: observations, imageSize: CGSize(width: 1000, height: 1000), footerBand: footerBand)
        return (detection, ys)
    }

    /// The regions the band made on the line at `y`.
    private static func bandRegions(_ result: (detection: KMRedactionDetection, ys: [CGFloat]), line: Int) -> [CGRect] {
        let y = result.ys[line]
        return zip(result.detection.regions, result.detection.regionRules).compactMap { rect, rule in
            rule == .footerBand && rect.midY >= y && rect.midY <= y + lineHeight ? rect : nil
        }
    }

    @Test
    func hidesEveryLineAfterTheTotalAndKeepsTheTotalAndTheItems() {
        let result = Self.detect([
            "Synthetic Market",
            "牛乳 ¥198",
            "合計 ¥198",
            "お預り ¥1,000",
            "お釣 ¥802",
            "レジ 0012 担当 03",
        ])
        for line in 0...2 { #expect(Self.bandRegions(result, line: line).isEmpty, "line \(line) is above the band") }
        for line in 3...5 { #expect(!Self.bandRegions(result, line: line).isEmpty, "line \(line) is in the band") }
    }

    @Test
    func aPaymentWordBeforeTheTotalStartsTheBandThere() {
        let result = Self.detect([
            "会員様ご来店ありがとうございます",
            "牛乳 ¥198",
            "ポイント利用 100pt",
            "合計 ¥98",
            "お預り ¥500",
        ])
        #expect(Self.bandRegions(result, line: 0).isEmpty, "a header word without a digit does not start the band")
        #expect(Self.bandRegions(result, line: 1).isEmpty)
        #expect(!Self.bandRegions(result, line: 2).isEmpty, "the payment line is the start of the band")
        #expect(Self.bandRegions(result, line: 3).isEmpty, "the total stays readable")
        #expect(!Self.bandRegions(result, line: 4).isEmpty)
    }

    @Test
    func givesBackTheTaxLineTheRegistrationNumberAndTheDate() {
        let result = Self.detect([
            "Synthetic Market",
            "牛乳 ¥198",
            "合計 ¥198",
            "(内消費税等 ¥18)",
            "登録番号 T1234567890123",
            "2026/12/01 12:34",
            "レジ 0012",
        ])
        #expect(Self.bandRegions(result, line: 3).isEmpty, "the tax line is given back")
        #expect(Self.bandRegions(result, line: 4).isEmpty, "the registration number is given back")
        #expect(!Self.bandRegions(result, line: 6).isEmpty)

        // The date is given back and the time beside it is not: the band starts after the 10 characters of the date.
        let beside = Self.bandRegions(result, line: 5)
        #expect(!beside.isEmpty)
        let dateEnd = 0.02 + 10 * Self.charWidth
        #expect(beside.allSatisfy { $0.minX >= dateEnd - 0.001 }, "the band covers the date")
    }

    @Test
    func keepsHiddenATaxLineWithAnotherNumberOnIt() {
        let result = Self.detect([
            "Synthetic Market",
            "合計 ¥198",
            "消費税 ¥18 ※5123",
            "登録番号 T1234567890123 5123",
        ])
        #expect(!Self.bandRegions(result, line: 2).isEmpty)
        #expect(!Self.bandRegions(result, line: 3).isEmpty)
    }

    @Test
    func givesBackNothingTheLinesAboveAlreadyShowed() {
        let result = Self.detect([
            "登録番号 T1234567890123",
            "2026/12/01 10:00",
            "牛乳 ¥198",
            "合計 ¥198",
            "(内消費税等 ¥18)",
            "登録番号 T9876543210987",
            "2026/12/02",
        ])
        #expect(Self.bandRegions(result, line: 0).isEmpty)
        #expect(Self.bandRegions(result, line: 1).isEmpty)
        #expect(Self.bandRegions(result, line: 4).isEmpty, "no tax line above: this one is given back")
        #expect(!Self.bandRegions(result, line: 5).isEmpty, "the registration number was read at the top")
        #expect(!Self.bandRegions(result, line: 6).isEmpty, "the date was read at the top")
    }

    /// Without a total line with an amount there is no band, and the detection is the one without it.
    @Test(arguments: [
        ["牛乳 ¥198", "お預り ¥1,000", "レジ 0012"],
        ["牛乳 ¥198", "合計", "お預り ¥1,000"],
        ["牛乳 ¥198", "合計点数 3", "お預り ¥1,000"],
        ["牛乳 ¥198", "合計 3点", "お預り ¥1,000"],
        ["牛乳 ¥198", "小計 ¥198", "お預り ¥1,000"],
        ["牛乳 ¥198", "SUB TOTAL ¥198", "お預り ¥1,000"],
        ["牛乳 ¥198", "合計 4 901234 567890 12", "お預り ¥1,000"],
    ])
    func fallsBackWithoutATotalLine(_ texts: [String]) {
        let result = Self.detect(texts)
        #expect(!result.detection.regionRules.contains(.footerBand), "\(texts)")
    }

    @Test
    func recordsItsOwnRule() {
        #expect(KMRedactionRule.footerBand.rawValue == "footer_band")
    }

    /// 税抜合計 and then 税込合計: the second is the amount charged, so it is no part of the band.
    @Test
    func keepsEveryTotalLine() {
        let result = Self.detect(["牛乳 ¥198", "税抜合計 ¥180", "外税 ¥18", "税込合計 ¥198", "お預り ¥500"])
        for line in 0...3 { #expect(Self.bandRegions(result, line: line).isEmpty, "line \(line) is a total or its tax") }
        #expect(!Self.bandRegions(result, line: 4).isEmpty)
    }

    /// Vision may read the amount under its "合計" word as a line of its own.
    @Test
    func keepsATotalWhoseAmountIsOnTheLineBelow() {
        let result = Self.detect(["牛乳 ¥198", "合計", "¥198", "お預り ¥500"])
        for line in 0...2 { #expect(Self.bandRegions(result, line: line).isEmpty, "line \(line) is the total") }
        #expect(!Self.bandRegions(result, line: 3).isEmpty)
    }

    /// A company name beside the number is hidden; the number and its label are given back.
    @Test
    func givesBackTheRegistrationNumberBesideACompanyName() {
        let result = Self.detect(["Synthetic Market", "合計 ¥198", "株式会社ABC 登録番号 T1234567890123"])
        let beside = Self.bandRegions(result, line: 2)
        #expect(!beside.isEmpty)
        let nameEnd = 0.02 + 7 * Self.charWidth
        #expect(beside.allSatisfy { $0.maxX <= nameEnd + 0.001 }, "the band covers the number")
    }

    @Test
    func hidesTheWholeLineOfARegistrationNumberWithAnotherNumber() {
        let result = Self.detect(["Synthetic Market", "合計 ¥198", "株式会社ABC 登録番号 T1234567890123 5123"])
        #expect(Self.bandRegions(result, line: 2).contains { $0.maxX > 0.6 })
    }

    @Test
    func givesBackADateWrittenRightAgainstItsTime() {
        let result = Self.detect(["Synthetic Market", "合計 ¥198", "2026-12-0118:02"])
        #expect(Self.bandRegions(result, line: 2).isEmpty)
    }

    /// The pass that reads a masked image makes no band: what the band hid is not read again, and what it finds there is a leak
    /// only by the other rules.
    @Test
    func makesNoBandWhenItIsOff() {
        let result = Self.detect(["牛乳 ¥198", "合計 ¥198", "お預り ¥500", "レジ 0012"], footerBand: false)
        #expect(!result.detection.regionRules.contains(.footerBand))
    }

    /// The text a masked image still reads is short after the band, and that is not a photo too poor to read.
    @Test
    func aBandDoesNotMakeTheMaskedImageUnreadable() async throws {
        let data = try Self.whiteJPEG()
        let region = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1)
        for (rule, stops) in [(KMRedactionRule.footerBand, false), (KMRedactionRule.email, true)] {
            var calls = 0
            let outcome = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in
                calls += 1
                if calls == 1 {
                    return .init(regions: [region], lines: [region], text: ["Synthetic Market 2026/11/24"],
                                 readable: true, regionObservationLines: [region], regionRules: [rule])
                }
                return .init(regions: [], lines: [], text: ["Synthetic"], readable: false)
            }
            #expect((outcome.diagnostics.stopReason == .unreadable) == stops, "\(rule)")
            #expect((outcome.result == nil) == stops, "\(rule)")
        }
    }

    /// A pass that reads nothing at all is still unreadable, band or not.
    @Test
    func aBandDoesNotExcuseAPassThatReadsNothing() async throws {
        let data = try Self.whiteJPEG()
        let region = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1)
        var calls = 0
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in
            calls += 1
            if calls == 1 {
                return .init(regions: [region], lines: [region], text: ["Synthetic Market 2026/11/24"],
                             readable: true, regionObservationLines: [region], regionRules: [.footerBand])
            }
            return .init(regions: [], lines: [], text: [], readable: false)
        }
        #expect(outcome.diagnostics.stopReason == .unreadable)
    }

    private static func whiteJPEG() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    // MARK: - Where the band starts

    /// A payment word further up than the lines right above the total may be a header or goods: the items stay readable.
    @Test
    func aPaymentWordAwayFromTheTotalDoesNotStartTheBand() {
        let result = Self.detect(["ポイント5倍 1,000円以上", "牛乳 ¥198", "パン ¥120", "合計 ¥318", "お預り ¥500"])
        for line in 0...3 { #expect(Self.bandRegions(result, line: line).isEmpty, "line \(line) is above the total") }
        #expect(!Self.bandRegions(result, line: 4).isEmpty)
    }

    @Test
    func aSubtotalLineBetweenThePaymentLineAndTheTotalIsInTheBand() {
        let result = Self.detect(["牛乳 ¥198", "ポイント利用 100pt", "小計 ¥98", "合計 ¥98"])
        #expect(Self.bandRegions(result, line: 0).isEmpty)
        #expect(!Self.bandRegions(result, line: 1).isEmpty)
        #expect(!Self.bandRegions(result, line: 2).isEmpty)
        #expect(Self.bandRegions(result, line: 3).isEmpty)
    }

    /// A bare "カード" or "会員" opens goods and greetings as well, so a line with it and a number does not start a band.
    @Test
    func aWordThatAlsoNamesGoodsDoesNotStartTheBand() {
        let result = Self.detect(["SDカード ¥1,980", "会員 5倍 ¥100", "合計 ¥2,080", "お預り ¥3,000"])
        for line in 0...2 { #expect(Self.bandRegions(result, line: line).isEmpty, "line \(line)") }
    }

    // MARK: - What is given back

    @Test
    func givesBackARegistrationNumberJoinedToItsLabel() {
        for text in ["登録番号:T1234567890123", "登録番号 (T1234567890123)", "登録番号 I1234567890123"] {
            let result = Self.detect(["Synthetic Market", "合計 ¥198", text])
            #expect(Self.bandRegions(result, line: 2).isEmpty, "\(text)")
        }
    }

    @Test
    func givesBackARegistrationNumberCutIntoTwoObservations() {
        let result = Self.detect(columns: [["Synthetic Market"], ["合計 ¥198"], ["登録番号", "T1234567890123"]])
        #expect(Self.bandRegions(result, line: 2).isEmpty)
    }

    @Test
    func givesBackADateCutAwayFromItsTime() {
        let result = Self.detect(columns: [["Synthetic Market"], ["合計 ¥198"], ["2026/12/01", "12:34"]])
        let beside = Self.bandRegions(result, line: 2)
        #expect(!beside.isEmpty)
        #expect(beside.allSatisfy { $0.minX >= 0.02 + 10 * Self.charWidth + Self.charWidth - 0.001 }, "the band covers the date")
    }

    // MARK: - A line of a total word and one amount

    /// A total word and its amount, and nothing else on the line, is given back even when it is not the total that opened the band:
    /// a sub-total, a second total, an amount Vision read without a yen mark.
    @Test(arguments: ["小計 ¥198", "SUB TOTAL ¥198", "合計 198", "お買上合計 1980", "合 計 1,980", "税込合計 (税込) 1980円", "TOTAL: 1,980"])
    func givesBackALineOfATotalWordAndOneAmount(_ text: String) {
        let result = Self.detect(["牛乳 ¥198", "合計 ¥198", "お預り ¥500", text])
        #expect(Self.bandRegions(result, line: 3).isEmpty, "\(text)")
        #expect(!Self.bandRegions(result, line: 2).isEmpty, "the payment line stays hidden")
    }

    /// A sub-total between a payment line and the total is in the band, and is given back all the same.
    @Test
    func givesBackASubTotalInsideTheLinesOfAPayment() {
        let result = Self.detect(["牛乳 ¥198", "ポイント利用 100pt", "小計 ¥198", "合計 ¥98", "お預り ¥500"])
        #expect(!Self.bandRegions(result, line: 1).isEmpty)
        #expect(Self.bandRegions(result, line: 2).isEmpty)
        #expect(Self.bandRegions(result, line: 3).isEmpty)
        #expect(!Self.bandRegions(result, line: 4).isEmpty)
    }

    /// Any other number on the line, a count or a long digit run or a second amount, keeps the line hidden. (A line with a total
    /// word and money is a total line that opens or joins the band already, whatever else is on it; these have no money in them.)
    @Test(arguments: [
        "合計 198 5123",
        "合計 4901234567890",
        "合計 1234567890",
        "小計 ¥198 ¥200",
        "合計 12:34",
        "合計 3点 198",
        "合計点数 3",
        "合計 3 198",
        "小計 198 合計 198",
        "合計 198 カード 4321",
        "合計 1234-5678",
        "合計 198.00",
    ])
    func hidesATotalLineWithAnotherNumber(_ text: String) {
        let result = Self.detect(["牛乳 ¥198", "合計 ¥198", "お預り ¥500", text])
        #expect(!Self.bandRegions(result, line: 3).isEmpty, "\(text)")
    }

    /// An amount with no total word is not a total line.
    @Test(arguments: ["¥198", "198", "お預り ¥500", "お釣 802", "レジ 12"])
    func hidesAnAmountWithNoTotalWord(_ text: String) {
        let result = Self.detect(["牛乳 ¥198", "合計 ¥198", "お預り ¥500", text])
        #expect(!Self.bandRegions(result, line: 3).isEmpty, "\(text)")
    }

    /// The first total line of a receipt with an amount read without a yen mark still makes no band: only the money shapes open one.
    @Test
    func aBareAmountDoesNotOpenABand() {
        let result = Self.detect(["牛乳 ¥198", "合計 198", "お預り 500"])
        #expect(!result.detection.regionRules.contains(.footerBand))
    }

    // MARK: - What is not given back

    /// A tax line above shows tax already: the one in the footer is not given back.
    @Test
    func hidesATaxLineWhenTheLinesAboveHaveOne() {
        let result = Self.detect(["(内消費税等 ¥18)", "牛乳 ¥198", "合計 ¥198", "(内消費税等 ¥18)", "お預り ¥500"])
        #expect(Self.bandRegions(result, line: 0).isEmpty)
        #expect(!Self.bandRegions(result, line: 3).isEmpty)
    }

    /// A tax word and no amount is not a tax line.
    @Test
    func hidesATaxWordWithNoAmount() {
        let result = Self.detect(["牛乳 ¥198", "合計 ¥198", "対象", "対象 ****"])
        #expect(!Self.bandRegions(result, line: 2).isEmpty)
        #expect(!Self.bandRegions(result, line: 3).isEmpty)
    }

    /// Not a date: a year of three or four digits outside 19xx and 20xx, and separators that differ.
    @Test(arguments: ["1234-12-31", "123/12/31", "2026/12-01"])
    func hidesWhatOnlyLooksLikeADate(_ text: String) {
        let result = Self.detect(["Synthetic Market", "合計 ¥198", text])
        #expect(!Self.bandRegions(result, line: 2).isEmpty, "\(text)")
    }
}
