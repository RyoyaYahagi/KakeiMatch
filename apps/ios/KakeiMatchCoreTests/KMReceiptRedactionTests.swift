import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO
import Testing
@testable import KakeiMatchCore

struct KMReceiptRedactionTests {
    @Test(arguments: [false, true])
    func syntheticCoverage(degraded: Bool) async throws {
        let fixture = try Self.receipt(degraded: degraded)
        let result = try await KMVisionRedactor.redact(fixture.data)
        let source = try #require(CGImageSourceCreateWithData(result.data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        for region in fixture.sensitive {
            let coverage = try Self.darkFraction(image, region: region)
            #expect(coverage >= 0.95)
        }
        for (field, region) in zip(["merchant", "date", "item", "total"], fixture.retained) {
            let normalized = CGRect(x: region.minX / 900, y: region.minY / 990,
                                    width: region.width / 900, height: region.height / 990)
            #expect(result.masks.allSatisfy { $0.intersection(normalized).isEmpty }, "Expected zero mask coverage for \(field)")
            #expect(try Self.darkFraction(image, region: region) < 0.75)
        }
    }

    @Test
    func rulesCoverSensitiveValuesAndPreserveFields() {
        for text in ["4111 1111 1111 1111", "03-1234-5678", "receipt@example.com", "会員番号：１２３４",
                     "承認番号 096532", "田中 太郎 様", "123-4567", "https://example.com", "******1234",
                     "VISA 1234", "12345678"] {
            #expect(!KMRedactionRules.ranges(in: text, confidence: 1, afterLabel: false).isEmpty)
        }
        for text in ["2026/11/24", "2026 / 11 / 24", "2026年11月24日", "12:34:59",
                     "¥10000000", "12,345,678円", "2個", "りんご(2個)", "TOTAL 1200", "合計：1200"] {
            #expect(KMRedactionRules.ranges(in: text, confidence: 0.5, afterLabel: false).isEmpty)
        }
        #expect(KMRedactionRules.expectsValue("会員番号："))
        #expect(!KMRedactionRules.expectsValue("HOTEL:"))
        #expect(!KMRedactionRules.ranges(in: "A041", confidence: 1, afterLabel: true).isEmpty)
        #expect(KMRedactionRules.ranges(in: "4321", confidence: 0.5, afterLabel: false).isEmpty)
        #expect(!KMRedactionRules.ranges(in: "411l 11OO 111I 111B", confidence: 0.4, afterLabel: false).isEmpty)
        #expect(!KMRedactionRules.ranges(in: "TOTAL 12345678", confidence: 0.5, afterLabel: false).isEmpty)
        #expect(KMRedactionRules.ranges(in: "12345678 ORGANIC BANANAS ¥498", confidence: 0.98, afterLabel: false, lineKind: .item).isEmpty)
        let branded = "VISA 1234"
        let brandMasks = KMRedactionRules.ranges(in: branded, confidence: 1, afterLabel: false)
        #expect(brandMasks.map { String(branded[$0]) } == ["1234"])
    }

    /// Phone numbers are not masked (the owner's decision on 2026-12-10: a store's number is public). What still covers part of
    /// one is a digit-count rule that protects the other classes; the area code before it stays readable.
    @Test(arguments: ["03(1234)5678", "０３（１２３４）５６７８", "03 (1234)-5678", "(03)1234-5678",
                      "+81 3(1234)5678", "090(1234)5678"])
    func leavesTheAreaCodeOfAParenthesizedPhoneNumberReadable(_ text: String) {
        let line = "お問い合わせ " + text
        let start = Self.offsets(of: text, in: line).lowerBound
        let masked = Self.maskedOffsets(KMRedactionRules.ranges(in: line, confidence: 0.99, afterLabel: false), in: line)
        #expect(!masked.contains(start) && !masked.contains(start + 1), "\(text) lost its first characters")
        #expect(Self.offsets(of: "お問い合わせ", in: line).allSatisfy { !masked.contains($0) })
    }

    /// Lines whose phone number no digit-count rule reaches: nothing on them is masked any more.
    @Test(arguments: [
        "お問い合わせ 03 1234 5678",
        "お問い合わせ 0120 123 456",
        "お問い合わせ 03(1234)5678",
        "TEL 03 1234 5678",
        "☎ 0120 123 456",
        "電話:1234",
        "電話：5678",
        "電話番号 1234",
        "TEL 1234",
        "FAX:1234",
        "℡ 1234",
        "フリーダイヤル 1234",
        "ナビダイヤル 1234",
    ])
    func phoneNumbersAreNotMasked(_ line: String) {
        let ranges = KMRedactionRules.ranges(in: line, confidence: 0.99, afterLabel: false)
        #expect(ranges.isEmpty, "\(line) was masked as \(ranges.map { String(line[$0]) })")
        #expect(Self.detectedOffsets(in: line).isEmpty, "\(line) was masked by detectRegions")
    }

    /// A phone label is no longer a sensitive label: it binds no value on its own line or on the next.
    @Test(arguments: ["電話番号", "電話", "TEL", "tel", "FAX", "℡", "☎", "☏", "フリーダイヤル", "ナビダイヤル"])
    func phoneLabelsBindNoValue(_ label: String) {
        let labelLine = label + "："
        let value = "1234"
        #expect(!KMRedactionRules.expectsValue(labelLine))
        #expect(KMRedactionRules.ranges(in: value, confidence: 0.99, afterLabel: KMRedactionRules.expectsValue(labelLine)).isEmpty)
        #expect(KMRedactionRules.ranges(in: labelLine + value, confidence: 0.99, afterLabel: false).isEmpty)
    }

    @Test(arguments: ["会員番号", "承認No.", "レシート番号", "端末ID", "取引番号", "伝票No",
                      "カード番号", "下４桁", "郵便番号", "Member ID"])
    func masksHighConfidenceValueAfterSensitiveLabel(_ label: String) {
        let labelLine = label + "："
        let value = "1234"
        let expectsValue = KMRedactionRules.expectsValue(labelLine)
        #expect(expectsValue)
        #expect(KMRedactionRules.ranges(in: value, confidence: 0.99, afterLabel: false).isEmpty)
        let masks = KMRedactionRules.ranges(in: value, confidence: 0.99, afterLabel: expectsValue)
        #expect(masks.contains { String(value[$0]) == value })
        #expect(!KMRedactionRules.ranges(in: labelLine + value, confidence: 0.99, afterLabel: false).isEmpty)
    }

    @Test(arguments: ["\t:", ":\t", "\t:\t", "　\t：\t　"])
    func recognizesSensitiveLabelWithTabSeparators(_ separator: String) {
        let labelLine = "会員番号" + separator
        let value = "1234"
        let sameLine = labelLine + value
        let sameLineMasks = KMRedactionRules.ranges(in: sameLine, confidence: 0.99, afterLabel: false)
        #expect(sameLineMasks.contains { String(sameLine[$0]).hasSuffix(value) })

        let expectsValue = KMRedactionRules.expectsValue(labelLine)
        #expect(expectsValue)
        let nextLineMasks = KMRedactionRules.ranges(in: value, confidence: 0.99, afterLabel: expectsValue)
        #expect(nextLineMasks.contains { String(value[$0]) == value })
    }

    /// Issue #548 (S2 regression): a label glued to its value must still be matched when another word follows it,
    /// and the value runs on over the digit groups that follow it without a column break.
    @Test
    func masksLabelValueFollowedByAnotherWord() {
        let cases: [(text: String, hidden: [String], kept: [String])] = [
            ("伝票番号:001234 承認番号:096532", ["001234", "096532"], []),
            ("会員番号:1234567 ポイント 50", ["1234567"], ["ポイント 50"]),
            ("会員番号:1234 5678", ["1234 5678"], []),
            ("口座番号:1234567 普通", ["1234567"], ["普通"]),
            ("カード番号:4111 1111 1111 1111", ["4111 1111 1111 1111"], []),
            ("会員番号 1234 5678", ["1234 5678"], []),
            ("Member ID:12345 6789", ["12345 6789"], []),
            ("会員番号:12345 2026/12/01 10:30", ["12345"], ["2026/12/01 10:30"]),
            ("承認番号:096532 ¥1,200", ["096532"], ["¥1,200"]),
        ]
        for entry in cases {
            let ranges = KMRedactionRules.ranges(in: entry.text, confidence: 0.98, afterLabel: false)
            let masked = Self.maskedOffsets(ranges, in: entry.text)
            let detected = Self.detectedOffsets(in: entry.text)
            for (name, offsets) in [("ranges", masked), ("detectRegions", detected)] {
                for part in entry.hidden {
                    #expect(Self.offsets(of: part, in: entry.text).allSatisfy(offsets.contains), "\(name) leaks \(part) in \(entry.text)")
                }
                for part in entry.kept {
                    #expect(Self.offsets(of: part, in: entry.text).allSatisfy { !offsets.contains($0) }, "\(name) masks \(part) in \(entry.text)")
                }
            }
        }

        let expiryWithBrand = "有効期限:08/29 VISA"
        let expiryRanges = KMRedactionRules.ranges(in: expiryWithBrand, confidence: 0.98, afterLabel: false)
        let expiryMasked = Self.maskedOffsets(expiryRanges, in: expiryWithBrand)
        #expect(Self.offsets(of: "08/29", in: expiryWithBrand).allSatisfy(expiryMasked.contains), "ranges leaks 08/29 in \(expiryWithBrand)")
        #expect(Self.offsets(of: "VISA", in: expiryWithBrand).allSatisfy { !expiryMasked.contains($0) }, "ranges masks VISA in \(expiryWithBrand)")

        // T2 行全体マスク（isLabelLineContextOrSymbolToken）により、カードブランド語 VISA を含む行全体が黒塗りされる。
        let expiryDetected = Self.detectedOffsets(in: expiryWithBrand)
        #expect(Self.offsets(of: expiryWithBrand, in: expiryWithBrand).allSatisfy(expiryDetected.contains), "detectRegions leaks full line in \(expiryWithBrand)")
        #expect(Self.offsets(of: "08/29", in: expiryWithBrand).allSatisfy(expiryDetected.contains), "detectRegions leaks 08/29 in \(expiryWithBrand)")
        #expect(Self.offsets(of: "VISA", in: expiryWithBrand).allSatisfy(expiryDetected.contains), "detectRegions leaks VISA in \(expiryWithBrand)")
    }

    /// A column break ends the value: the digits in the next column are not part of it.
    @Test
    func labelValueStopsAtColumnBreak() {
        let observations = [
            KMOCRLineObservation(text: "会員番号:1234", confidence: 0.98, boundingBox: CGRect(x: 0.02, y: 0.5, width: 0.14, height: 0.04)),
            KMOCRLineObservation(text: "5678", confidence: 0.98, boundingBox: CGRect(x: 0.7, y: 0.5, width: 0.08, height: 0.04)),
        ]
        let detection = KMRedactionRules.detectRegions(in: observations, imageSize: CGSize(width: 1000, height: 1000))
        #expect(detection.regions.contains { $0.minX < 0.16 })
        #expect(detection.regions.allSatisfy { $0.maxX < 0.7 })
    }

    @Test(arguments: [
        "03(1234)−5678",
        "03 (1234) − 5678",
        "03−(1234)−5678",
        "03 − (1234) − 5678",
        "(03)−1234−5678",
        "（０３）ー１２３４ー５６７８",
        "(03) − 1234 − 5678",
        "03 − 1234 − 5678",
        "+81 3 − 1234 − 5678",
    ])
    func leavesUnicodeHyphenPhoneNumbersToTheRulesOfOtherClasses(_ text: String) {
        let line = "お問い合わせ " + text
        let masked = Self.maskedOffsets(KMRedactionRules.ranges(in: line, confidence: 0.99, afterLabel: false), in: line)
        #expect(Self.offsets(of: "お問い合わせ", in: line).allSatisfy { !masked.contains($0) })
        let rules = Self.detectedRules(in: line)
        #expect(rules.isSubset(of: Self.otherClassRules), "\(text): \(rules)")
    }

    @Test
    func keepsUnicodeMinusDiscountsAndLongVowelWordsUnmasked() {
        for text in ["値引 −100", "コーヒー 250円"] {
            #expect(KMRedactionRules.ranges(in: text, confidence: 0.99, afterLabel: false).isEmpty)
        }
    }

    @Test
    func masksLabelValueAfterTrailingAnnotationOrSymbol() {
        let cases: [(text: String, hidden: [String], kept: [String])] = [
            ("会員番号(ポイント): 1234", ["1234"], []),
            ("会員番号（仮）: 1234", ["1234"], []),
            ("有効期限(月/年): 08/29", ["08/29"], []),
            ("承認番号※: 096532", ["096532"], []),
            ("Member ID(Temp): 1234", ["1234"], []),
            ("期限切れ 1200", [], ["1200"]),
            ("会員番号なし 1200", [], ["1200"]),
        ]
        for entry in cases {
            let ranges = KMRedactionRules.ranges(in: entry.text, confidence: 0.98, afterLabel: false)
            let masked = Self.maskedOffsets(ranges, in: entry.text)
            let detected = Self.detectedOffsets(in: entry.text)
            for (name, offsets) in [("ranges", masked), ("detectRegions", detected)] {
                for part in entry.hidden {
                    #expect(Self.offsets(of: part, in: entry.text).allSatisfy(offsets.contains), "\(name) leaks \(part) in \(entry.text)")
                }
                for part in entry.kept {
                    #expect(Self.offsets(of: part, in: entry.text).allSatisfy { !offsets.contains($0) }, "\(name) masks \(part) in \(entry.text)")
                }
            }
        }

        let multiLine = [
            KMOCRLineObservation(text: "会員番号(代表):", confidence: 0.98, boundingBox: CGRect(x: 0.05, y: 0.56, width: 0.28, height: 0.04)),
            KMOCRLineObservation(text: "1234", confidence: 0.98, boundingBox: CGRect(x: 0.05, y: 0.50, width: 0.10, height: 0.04)),
        ]
        let detection = KMRedactionRules.detectRegions(in: multiLine, imageSize: CGSize(width: 1000, height: 1000))
        #expect(detection.regionRules == [.labelBelow])
        #expect(detection.regions.contains { $0.minY <= 0.501 && $0.maxY >= 0.539 })
    }

    @Test
    func twoLineSplitCardSpanRespectsColumnBreaksRegistrationAndProtectedRanges() {
        let imageSize = CGSize(width: 1000, height: 1000)

        let genuineSplit = [
            KMOCRLineObservation(text: "4111 1111", confidence: 0.98, boundingBox: CGRect(x: 0.10, y: 0.56, width: 0.18, height: 0.04)),
            KMOCRLineObservation(text: "1111 1111", confidence: 0.98, boundingBox: CGRect(x: 0.10, y: 0.50, width: 0.18, height: 0.04)),
        ]
        let genuineDetection = KMRedactionRules.detectRegions(in: genuineSplit, imageSize: imageSize)
        #expect(genuineDetection.regionRules == [.cardSplitTwoLines, .cardSplitTwoLines, .cardSplitTwoLines, .cardSplitTwoLines])

        let columnSeparated = [
            KMOCRLineObservation(text: "1001", confidence: 0.98, boundingBox: CGRect(x: 0.05, y: 0.56, width: 0.08, height: 0.04)),
            KMOCRLineObservation(text: "1200", confidence: 0.98, boundingBox: CGRect(x: 0.70, y: 0.56, width: 0.08, height: 0.04)),
            KMOCRLineObservation(text: "1002", confidence: 0.98, boundingBox: CGRect(x: 0.05, y: 0.50, width: 0.08, height: 0.04)),
            KMOCRLineObservation(text: "1500", confidence: 0.98, boundingBox: CGRect(x: 0.70, y: 0.50, width: 0.08, height: 0.04)),
        ]
        #expect(KMRedactionRules.detectRegions(in: columnSeparated, imageSize: imageSize).regions.isEmpty)

        let withRegistration = [
            KMOCRLineObservation(text: "登録番号 T 1234 5678 90123", confidence: 0.98, boundingBox: CGRect(x: 0.05, y: 0.56, width: 0.48, height: 0.04)),
            KMOCRLineObservation(text: "1001 1200", confidence: 0.98, boundingBox: CGRect(x: 0.15, y: 0.50, width: 0.18, height: 0.04)),
        ]
        let regDetection = KMRedactionRules.detectRegions(in: withRegistration, imageSize: imageSize)
        #expect(!regDetection.regionRules.contains(.cardSplitTwoLines))
        #expect(regDetection.regions.allSatisfy { $0.maxY < 0.55 })

        let withProtectedPrice = [
            KMOCRLineObservation(text: "1001 1200 円", confidence: 0.98, boundingBox: CGRect(x: 0.05, y: 0.56, width: 0.22, height: 0.04)),
            KMOCRLineObservation(text: "1002 1500 円", confidence: 0.98, boundingBox: CGRect(x: 0.05, y: 0.50, width: 0.22, height: 0.04)),
        ]
        #expect(KMRedactionRules.detectRegions(in: withProtectedPrice, imageSize: imageSize).regions.isEmpty)
    }

    @Test
    func detectionFailureCannotReturnSendableResult() async throws {
        let data = try Self.receipt(degraded: false).data
        let detectorFailure: (CGImage) async throws -> KMVisionRedactor.Detection = { _ in
            throw CocoaError(.fileReadCorruptFile)
        }
        await #expect(throws: KMVisionRedactor.Failure.self) {
            _ = try await KMVisionRedactor.redact(data, detect: detectorFailure)
        }
        await #expect(throws: KMVisionRedactor.Failure.self) {
            _ = try await KMVisionRedactor.redact(Data())
        }
    }

    @Test
    func residualSensitiveRegionsStopAfterOneRetry() async throws {
        let data = try Self.receipt(degraded: false).data
        let region = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1)
        var calls = 0
        do {
            _ = try await KMVisionRedactor.redact(data) { _ in
                calls += 1
                return .init(regions: [region], lines: [region], text: [], readable: true)
            }
            Issue.record("Verification returned uploadable data with a residual region")
        } catch let failure as KMVisionRedactor.Failure {
            #expect(failure.preview != nil)
        }
        #expect(calls == 4)
    }

    @Test
    func tooLittleTextStopsWithPreview() async throws {
        let data = try Self.receipt(degraded: false).data
        do {
            _ = try await KMVisionRedactor.redact(data) { _ in
                .init(regions: [], lines: [], text: [], readable: false)
            }
            Issue.record("Verification accepted unreadable text")
        } catch let failure as KMVisionRedactor.Failure {
            #expect(failure.preview != nil)
        }
    }

    @Test
    func noInitialRegionsReturnsPreparedJPEGWithoutReOCR() async throws {
        let data = try Self.receipt(degraded: false).data
        var calls = 0
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in
            calls += 1
            return .init(regions: [], lines: [], text: ["Synthetic Market 2026/11/24"], readable: true)
        }
        #expect(calls == 1)
        #expect(outcome.diagnostics == .init(acceptedPass: 0, ocrPasses: 1, stopReason: nil))
        let result = try #require(outcome.result)
        #expect(result.data == data)
        #expect(result.masks.isEmpty)
    }

    @Test
    func paddingScalesWithCharHeightAndShrinksTowardProtectedNeighbor() throws {
        let data = try Self.receipt(degraded: false).data
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        // 900x990 image: target box at x=[200, 300], y=[400, 440] (h=40 -> dx=10, dy=6)
        let target = CGRect(x: 200.0 / 900.0, y: 400.0 / 990.0, width: 100.0 / 900.0, height: 40.0 / 990.0)
        // Protected neighbor immediately to the right at x=[302, 420], y=[400, 440] (gap=2px < 10px)
        let protectedRight = CGRect(x: 302.0 / 900.0, y: 400.0 / 990.0, width: 118.0 / 900.0, height: 40.0 / 990.0)
        let padded = try KMVisionRedactor.padded(target, for: image, protected: [protectedRight])
        let paddedMinX = padded.minX * 900.0
        let paddedMaxX = padded.maxX * 900.0
        let paddedMinY = padded.minY * 990.0
        let paddedMaxY = padded.maxY * 990.0
        // Target box itself is never shrunk
        #expect(paddedMinX <= 200.0)
        #expect(paddedMaxX >= 300.0)
        #expect(paddedMinY <= 400.0)
        #expect(paddedMaxY >= 440.0)
        // Left/top/bottom keep proportional padding, right shrinks to avoid overlapping protected neighbor at 302
        #expect(paddedMinX <= 190.5)
        #expect(paddedMaxX <= 302.0)
        #expect(paddedMinY <= 394.5)
        #expect(paddedMaxY >= 445.5)
    }

    @Test
    func pass2ExpandsLocallyAndPass3MasksOnlyResidualObservationLine() async throws {
        let data = try Self.receipt(degraded: false).data
        let initialRegion = CGRect(x: 0.1, y: 0.6, width: 0.2, height: 0.04)
        let initialLine = CGRect(x: 0.05, y: 0.6, width: 0.9, height: 0.04)
        let residualNearby = CGRect(x: 0.305, y: 0.6, width: 0.05, height: 0.04)
        let residualFar = CGRect(x: 0.1, y: 0.3, width: 0.15, height: 0.04)
        let residualFarObsLine = CGRect(x: 0.08, y: 0.3, width: 0.3, height: 0.04)

        var calls = 0
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in
            calls += 1
            switch calls {
            case 1:
                return .init(regions: [initialRegion], lines: [initialLine], text: ["Synthetic Market 2026/11/24"], readable: true, regionObservationLines: [initialLine], regionRules: [.labelSameLine])
            case 2:
                return .init(regions: [residualNearby, residualFar], lines: [initialLine, residualFarObsLine], text: ["Synthetic Market 2026/11/24"], readable: true, regionObservationLines: [initialLine, residualFarObsLine], regionRules: [.digitsGe12, .email])
            case 3:
                return .init(regions: [residualFar], lines: [residualFarObsLine], text: ["Synthetic Market 2026/11/24"], readable: true, regionObservationLines: [residualFarObsLine], regionRules: [.email])
            default:
                return .init(regions: [], lines: [], text: ["Synthetic Market 2026/11/24"], readable: true)
            }
        }
        #expect(calls == 4)
        // Each residual region is its own mask and is not unioned into a nearby one (PR #560): the nearby residual is a mask of its
        // own, and the far one becomes a mask and then its observation line does.
        #expect(outcome.diagnostics.acceptedPass == 3)
        #expect(outcome.diagnostics.ocrPasses == 4)
        #expect(outcome.diagnostics.stopReason == nil)
        #expect(outcome.diagnostics.maskRules == [[.labelSameLine], [.digitsGe12], [.email], [.email]])
        let result = try #require(outcome.result)
        // The rendered rectangles are the accepted masks, one per rule set.
        #expect(outcome.diagnostics.renderedMasks == result.masks)
        // Right side of initialLine (x >= 0.6) was never masked because Pass 3 only masked Pass 2's residual observation line.
        let untouchedRight = CGRect(x: 0.6, y: 0.6, width: 0.3, height: 0.04)
        #expect(result.masks.allSatisfy { $0.intersection(untouchedRight).isEmpty })
    }

    @Test
    func pixelGateDetectsUnmaskedWhitePixels() throws {
        let data = try Self.receipt(degraded: false).data
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        // White margin on original unmasked receipt fails pixel gate (< 95% dark)
        let whiteMargin = CGRect(x: 0.01, y: 0.01, width: 0.05, height: 0.05)
        #expect(!KMVisionRedactor.verifyPixelGate(image, masks: [whiteMargin]))
    }

    @Test
    func diagnosticsClassifyStopReasons() async throws {
        let data = try Self.receipt(degraded: false).data
        let invalid = try await KMVisionRedactor.redactWithDiagnostics(Data())
        #expect(invalid.diagnostics == .init(acceptedPass: nil, ocrPasses: 0, stopReason: .inputRejected))

        let unreadable = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in
            .init(regions: [], lines: [], text: [], readable: false)
        }
        #expect(unreadable.diagnostics == .init(acceptedPass: nil, ocrPasses: 1, stopReason: .unreadable))
        #expect(unreadable.preview != nil)

        let region = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1)
        let residual = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in
            .init(regions: [region], lines: [region], text: [], readable: true, regionRules: [.email])
        }
        #expect(residual.diagnostics.acceptedPass == nil)
        #expect(residual.diagnostics.ocrPasses == 4)
        #expect(residual.diagnostics.stopReason == .residualSensitive)
        #expect(residual.diagnostics.maskRules == [[.email], [.email]])
        #expect(residual.diagnostics.renderedMasks.count == residual.diagnostics.maskRules.count)
        #expect(residual.preview != nil)
    }

    @Test
    func diagnosticsPreservePass0OCRConfidencesAcrossPasses() async throws {
        let data = try Self.receipt(degraded: false).data
        let region = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1)
        var calls = 0
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in
            calls += 1
            if calls == 1 {
                return .init(regions: [region], lines: [region], text: ["Synthetic Market 2026/11/24"],
                             readable: true, regionObservationLines: [region], regionRules: [.email],
                             ocrConfidences: [0.95, 0.72])
            }
            return .init(regions: [], lines: [], text: ["Synthetic Market 2026/11/24"],
                         readable: true, ocrConfidences: [0.11])
        }
        #expect(outcome.diagnostics.acceptedPass == 1)
        #expect(outcome.diagnostics.initialOCRConfidences == [0.95, 0.72])
    }

    /// A detection error keeps the error it threw, so a report can say why the sample stopped; the stop itself is unchanged.
    @Test
    func detectionErrorKeepsTheThrownError() async throws {
        let data = try Self.receipt(degraded: false).data
        let error = KMSyntheticDetectionFailure.textRequest
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in throw error }
        #expect(outcome.diagnostics.stopReason == .detectionError)
        #expect(outcome.diagnostics.ocrPasses == 1)
        let failure = try #require(outcome.diagnostics.detectionFailure)
        #expect(failure.typeName.hasSuffix("KMSyntheticDetectionFailure"))
        #expect(failure.domain == (error as NSError).domain)
        #expect(failure.code == (error as NSError).code)
        #expect(failure.localizedDescription == (error as NSError).localizedDescription)
    }

    /// The identifiers are written into reports, so they must not change when a rule is renamed.
    @Test
    func ruleIdentifiersAreStable() {
        #expect(KMRedactionRule.labelInline.rawValue == "label_inline")
        #expect(KMRedactionRule.digitsGe12.rawValue == "digits_ge12")
        #expect(KMRedactionRule.digits8To11.rawValue == "digits_8_11")
        #expect(Set(KMRedactionRule.allCases.map(\.rawValue)).count == KMRedactionRule.allCases.count)
    }

    /// Each region records the rule that made it. Each case is one OCR line with a single rule that fires on it.
    @Test
    func detectedRegionsCarryTheRuleThatMadeThem() {
        let cases: [(text: String, rules: [KMRedactionRule])] = [
            ("会員番号:1234", [.labelInline]),
            ("receipt@example.com", [.email]),
            ("12345678901234", [.digitsGe12]),
            ("0123456789", [.digitsLeadingZero10To11]),
            ("49012345", [.digits8To11]),
        ]
        for entry in cases {
            let observation = KMOCRLineObservation(
                text: entry.text,
                confidence: 0.98,
                boundingBox: CGRect(x: 0.02, y: 0.5, width: CGFloat(entry.text.count) * 0.02, height: 0.04)
            )
            let detection = KMRedactionRules.detectRegions(in: [observation], imageSize: CGSize(width: 1000, height: 1000))
            #expect(detection.regionRules == entry.rules, "\(entry.text)")
            #expect(detection.regions.count == detection.regionRules.count, "\(entry.text)")
        }
    }

    /// The rule record is bookkeeping: the same regions with and without rules give the same masks and the same output.
    @Test
    func ruleRecordDoesNotChangeMasksOrOutput() async throws {
        let data = try Self.receipt(degraded: false).data
        let region = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1)
        func redact(_ rules: [KMRedactionRule]) async throws -> KMVisionRedactor.Result {
            var calls = 0
            return try await KMVisionRedactor.redact(data) { _ in
                calls += 1
                if calls == 1 {
                    return .init(regions: [region], lines: [region], text: ["Synthetic Market 2026/11/24"], readable: true, regionRules: rules)
                }
                return .init(regions: [], lines: [], text: ["Synthetic Market 2026/11/24"], readable: true)
            }
        }
        let withRules = try await redact([.email])
        let withoutRules = try await redact([])
        #expect(withRules.masks == withoutRules.masks)
        #expect(withRules.finalText == withoutRules.finalText)
        #expect(withRules.data == withoutRules.data)
    }

    @Test
    func barcodePaddingKeepsFullMarginWhenProtectedNeighborsSitOutside() async throws {
        let width = 600
        let height = 400
        let barcodePx = CGRect(x: 200, y: 150, width: 200, height: 80)
        let data = try Self.makeSyntheticJPEG(width: width, height: height) { context in
            context.setFillColor(gray: 0, alpha: 1)
            for x in stride(from: Int(barcodePx.minX), to: Int(barcodePx.maxX), by: 8) {
                context.fill(CGRect(x: x, y: Int(barcodePx.minY), width: 4, height: Int(barcodePx.height)))
            }
        }
        let norm: (CGRect) -> CGRect = { r in
            CGRect(x: r.minX / CGFloat(width), y: r.minY / CGFloat(height),
                   width: r.width / CGFloat(width), height: r.height / CGFloat(height))
        }
        let barcode = norm(barcodePx)
        let protectedNeighbors = [
            norm(CGRect(x: 130, y: 150, width: 60, height: 80)), // left, 10px gap (> 8px pad)
            norm(CGRect(x: 410, y: 150, width: 60, height: 80)), // right, 10px gap (> 8px pad)
            norm(CGRect(x: 200, y: 100, width: 200, height: 40)), // bottom, 10px gap (> 4.8px pad)
            norm(CGRect(x: 200, y: 240, width: 200, height: 40)), // top, 10px gap (> 4.8px pad)
        ]
        let charHeightPx: CGFloat = 32
        var calls = 0
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in
            calls += 1
            if calls == 1 {
                return .init(
                    regions: [barcode],
                    lines: [barcode],
                    text: ["Synthetic Market 2026/12/05"],
                    readable: true,
                    protectedRegions: protectedNeighbors,
                    regionObservationLines: [barcode],
                    medianCharHeight: charHeightPx / CGFloat(height),
                    regionRules: [.barcode],
                    regionKinds: [.barcode1D]
                )
            }
            return .init(regions: [], lines: [], text: ["Synthetic Market 2026/12/05"], readable: true)
        }
        let result = try #require(outcome.result)
        let mask = try #require(result.masks.first)
        let minHorizPad = max(2.0, 0.25 * charHeightPx)
        let minVertPad = max(2.0, 0.15 * charHeightPx)
        #expect(barcodePx.minX - mask.minX * CGFloat(width) >= minHorizPad - 0.01)
        #expect(mask.maxX * CGFloat(width) - barcodePx.maxX >= minHorizPad - 0.01)
        #expect(barcodePx.minY - mask.minY * CGFloat(height) >= minVertPad - 0.01)
        #expect(mask.maxY * CGFloat(height) - barcodePx.maxY >= minVertPad - 0.01)
    }

    @Test
    func tallBarcodeExpandsToInkLeavingNoBarPixelsOutsideMask() async throws {
        let width = 600
        let height = 400
        let actualBars = CGRect(x: 150, y: 100, width: 300, height: 160)
        // Detection box only covers the middle half (height 80), with 40px of bars protruding top and bottom.
        let detectedBox = CGRect(x: 150, y: 140, width: 300, height: 80)
        let data = try Self.makeSyntheticJPEG(width: width, height: height) { context in
            context.setFillColor(gray: 0, alpha: 1)
            for x in stride(from: Int(actualBars.minX), to: Int(actualBars.maxX), by: 8) {
                context.fill(CGRect(x: x, y: Int(actualBars.minY), width: 4, height: Int(actualBars.height)))
            }
        }
        let normalizedBox = CGRect(
            x: detectedBox.minX / CGFloat(width),
            y: detectedBox.minY / CGFloat(height),
            width: detectedBox.width / CGFloat(width),
            height: detectedBox.height / CGFloat(height)
        )
        var calls = 0
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in
            calls += 1
            if calls == 1 {
                return .init(
                    regions: [normalizedBox],
                    lines: [normalizedBox],
                    text: ["Synthetic Market 2026/12/05"],
                    readable: true,
                    regionObservationLines: [normalizedBox],
                    regionRules: [.barcode],
                    regionKinds: [.barcode1D]
                )
            }
            return .init(regions: [], lines: [], text: ["Synthetic Market 2026/12/05"], readable: true)
        }
        let result = try #require(outcome.result)
        let mask = try #require(result.masks.first)
        #expect(mask.minY * CGFloat(height) <= actualBars.minY)
        #expect(mask.maxY * CGFloat(height) >= actualBars.maxY)
        let source = try #require(CGImageSourceCreateWithData(result.data as CFData, nil))
        let rendered = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let topProtrusion = CGRect(x: actualBars.minX, y: detectedBox.maxY, width: actualBars.width, height: actualBars.maxY - detectedBox.maxY)
        let bottomProtrusion = CGRect(x: actualBars.minX, y: actualBars.minY, width: actualBars.width, height: detectedBox.minY - actualBars.minY)
        #expect(try Self.darkFraction(rendered, region: topProtrusion) >= 0.95)
        #expect(try Self.darkFraction(rendered, region: bottomProtrusion) >= 0.95)
    }

    @Test
    func linearBarcodeCoversPrintedDigitsBelowSymbol() async throws {
        let width = 600
        let height = 400
        let norm: (CGRect) -> CGRect = { r in
            CGRect(x: r.minX / CGFloat(width), y: r.minY / CGFloat(height),
                   width: r.width / CGFloat(width), height: r.height / CGFloat(height))
        }
        let barcodePx = CGRect(x: 150, y: 200, width: 300, height: 80)
        let digit1Px = CGRect(x: 210, y: 165, width: 24, height: 24)
        let digit2Px = CGRect(x: 250, y: 165, width: 80, height: 24)
        let digit3Px = CGRect(x: 350, y: 165, width: 80, height: 24)
        let farDigitPx = CGRect(x: 240, y: 60, width: 80, height: 24)
        let sideDigitPx = CGRect(x: 500, y: 165, width: 60, height: 24)
        let nonDigitPx = CGRect(x: 150, y: 165, width: 30, height: 24)

        let data = try Self.makeSyntheticJPEG(width: width, height: height) { context in
            context.setFillColor(gray: 0, alpha: 1)
            for rect in [barcodePx, digit1Px, digit2Px, digit3Px, farDigitPx, sideDigitPx, nonDigitPx] {
                context.fill(rect)
            }
        }
        let barcode = norm(barcodePx)
        let observations = [
            KMOCRLineObservation(text: "合計", confidence: 0.99, boundingBox: norm(nonDigitPx)),
            KMOCRLineObservation(text: "4", confidence: 0.99, boundingBox: norm(digit1Px)),
            KMOCRLineObservation(text: "901234", confidence: 0.99, boundingBox: norm(digit2Px)),
            KMOCRLineObservation(text: "567890", confidence: 0.99, boundingBox: norm(digit3Px)),
            KMOCRLineObservation(text: "12", confidence: 0.99, boundingBox: norm(sideDigitPx)),
            KMOCRLineObservation(text: "1200", confidence: 0.99, boundingBox: norm(farDigitPx)),
        ]

        var calls = 0
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(data) { image in
            calls += 1
            if calls == 1 {
                let detected = KMRedactionRules.detectRegions(
                    in: observations,
                    imageSize: CGSize(width: image.width, height: image.height),
                    linearBarcodes: [barcode]
                )
                return .init(
                    regions: [barcode] + detected.regions,
                    lines: [barcode] + detected.lines,
                    text: ["Synthetic Market 2026/12/05"] + detected.lineTexts,
                    readable: true,
                    protectedRegions: detected.protectedRegions,
                    regionObservationLines: [barcode] + detected.regionObservationLines,
                    medianCharHeight: detected.medianCharHeight,
                    regionRules: [.barcode] + detected.regionRules,
                    regionTexts: [""] + detected.regionTexts,
                    regionKinds: [.barcode1D] + Array(repeating: .text, count: detected.regions.count)
                )
            }
            return .init(regions: [], lines: [], text: ["Synthetic Market 2026/12/05"], readable: true)
        }
        let result = try #require(outcome.result)
        #expect(outcome.diagnostics.maskRules.contains { $0.contains(.barcodeDigits) })
        for covered in [digit1Px, digit2Px, digit3Px].map(norm) {
            #expect(result.masks.contains { $0.contains(covered) })
        }
        for kept in [farDigitPx, sideDigitPx, nonDigitPx].map(norm) {
            #expect(result.masks.allSatisfy { $0.intersection(kept).isEmpty })
        }
    }

    @Test
    func textInkExpansionCoversTopAndBottomGlyphFragments() async throws {
        let width = 600
        let height = 400
        // Ink spans y=[170, 230], while the detection box only covers y=[184, 216] (h=32, 14px fragments top/bottom).
        let fullInk = CGRect(x: 180, y: 170, width: 180, height: 60)
        let detectedBox = CGRect(x: 180, y: 184, width: 180, height: 32)
        // Neighboring word separated by 20px (> 0.3 * 32 = 9.6px) must not be absorbed.
        let neighborWord = CGRect(x: 380, y: 184, width: 70, height: 32)
        let data = try Self.makeSyntheticJPEG(width: width, height: height) { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(fullInk)
            context.fill(neighborWord)
        }
        let norm: (CGRect) -> CGRect = { r in
            CGRect(x: r.minX / CGFloat(width), y: r.minY / CGFloat(height),
                   width: r.width / CGFloat(width), height: r.height / CGFloat(height))
        }
        let target = norm(detectedBox)
        var calls = 0
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in
            calls += 1
            if calls == 1 {
                return .init(
                    regions: [target],
                    lines: [target],
                    text: ["Synthetic Market 2026/12/05"],
                    readable: true,
                    regionObservationLines: [target],
                    regionRules: [.postal],
                    regionKinds: [.text]
                )
            }
            return .init(regions: [], lines: [], text: ["Synthetic Market 2026/12/05"], readable: true)
        }
        let result = try #require(outcome.result)
        let mask = try #require(result.masks.first)
        #expect(mask.minY * CGFloat(height) <= fullInk.minY)
        #expect(mask.maxY * CGFloat(height) >= fullInk.maxY)
        #expect(mask.intersection(norm(neighborWord)).isEmpty)
        let source = try #require(CGImageSourceCreateWithData(result.data as CFData, nil))
        let rendered = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let topFragment = CGRect(x: fullInk.minX, y: detectedBox.maxY, width: fullInk.width, height: fullInk.maxY - detectedBox.maxY)
        let bottomFragment = CGRect(x: fullInk.minX, y: fullInk.minY, width: fullInk.width, height: detectedBox.minY - fullInk.minY)
        #expect(try Self.darkFraction(rendered, region: topFragment) >= 0.95)
        #expect(try Self.darkFraction(rendered, region: bottomFragment) >= 0.95)
    }

    @Test
    func textHorizontalInkExpansionStopsAtProtectedTokenOnVerticallyExpandedRow() async throws {
        let width = 600
        let height = 400
        let detectedBox = CGRect(x: 200, y: 184, width: 100, height: 32)
        // Ink extends upward into y=[216, 234], where ink also continues right into x=[300, 350].
        let verticalInk = CGRect(x: 200, y: 184, width: 100, height: 50)
        let upperRowInk = CGRect(x: 300, y: 220, width: 50, height: 14)
        // Protected token sits only on the newly reached upper row (does not overlap detectedBox's y=[184, 216]).
        let protectedOnExpandedRow = CGRect(x: 310, y: 220, width: 70, height: 20)

        let data = try Self.makeSyntheticJPEG(width: width, height: height) { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(verticalInk)
            context.fill(upperRowInk)
        }
        let norm: (CGRect) -> CGRect = { r in
            CGRect(x: r.minX / CGFloat(width), y: r.minY / CGFloat(height),
                   width: r.width / CGFloat(width), height: r.height / CGFloat(height))
        }
        let target = norm(detectedBox)
        let protectedNorm = norm(protectedOnExpandedRow)
        var calls = 0
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in
            calls += 1
            if calls == 1 {
                return .init(
                    regions: [target],
                    lines: [target],
                    text: ["Synthetic Market 2026/12/05"],
                    readable: true,
                    protectedRegions: [protectedNorm],
                    regionObservationLines: [target],
                    regionRules: [.postal],
                    regionKinds: [.text]
                )
            }
            return .init(regions: [], lines: [], text: ["Synthetic Market 2026/12/05"], readable: true)
        }
        let result = try #require(outcome.result)
        let mask = try #require(result.masks.first)
        #expect(mask.maxY * CGFloat(height) >= verticalInk.maxY)
        #expect(mask.maxX * CGFloat(width) <= protectedOnExpandedRow.minX + 0.01)
        #expect(mask.intersection(protectedNorm).isEmpty)
    }

    @Test
    func barcodeInkExpansionStopsAtAdjacentProtectedToken() throws {
        let width = 600
        let height = 400
        let barcodePx = CGRect(x: 200, y: 150, width: 200, height: 60)
        // Bars protrude 40px above (into protectedAbove) and 30px below (unobstructed).
        let fullBars = CGRect(x: 200, y: 120, width: 200, height: 130)
        let protectedAbove = CGRect(x: 200, y: 210, width: 200, height: 30)

        let data = try Self.makeSyntheticJPEG(width: width, height: height) { context in
            context.setFillColor(gray: 0, alpha: 1)
            for x in stride(from: Int(fullBars.minX), to: Int(fullBars.maxX), by: 8) {
                context.fill(CGRect(x: x, y: Int(fullBars.minY), width: 4, height: Int(fullBars.height)))
            }
        }
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let norm: (CGRect) -> CGRect = { r in
            CGRect(x: r.minX / CGFloat(width), y: r.minY / CGFloat(height),
                   width: r.width / CGFloat(width), height: r.height / CGFloat(height))
        }
        let expanded = KMVisionRedactor.expandToInk(
            norm(barcodePx),
            for: image,
            protected: [norm(protectedAbove)],
            kind: .barcode1D
        )
        #expect(expanded.maxY * CGFloat(height) <= protectedAbove.minY + 0.01)
        #expect(expanded.intersection(norm(protectedAbove)).isEmpty)
        #expect(expanded.minY * CGFloat(height) <= fullBars.minY + 0.01)
    }

    @Test
    func shapeMaskUnionDoesNotCoverProtectedTokenInCorner() async throws {
        let width = 600
        let height = 400
        let detectedBox = CGRect(x: 200, y: 184, width: 100, height: 32)
        // Ink extends upward into y=[184, 234] and slightly right to x=304 without touching the protected token at x=305.
        let verticalInk = CGRect(x: 200, y: 184, width: 100, height: 50)
        let upperRowInk = CGRect(x: 300, y: 220, width: 4, height: 14)
        let protectedCorner = CGRect(x: 305, y: 220, width: 75, height: 20)

        let data = try Self.makeSyntheticJPEG(width: width, height: height) { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(verticalInk)
            context.fill(upperRowInk)
        }
        let norm: (CGRect) -> CGRect = { r in
            CGRect(x: r.minX / CGFloat(width), y: r.minY / CGFloat(height),
                   width: r.width / CGFloat(width), height: r.height / CGFloat(height))
        }
        let target = norm(detectedBox)
        let protectedNorm = norm(protectedCorner)
        var calls = 0
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in
            calls += 1
            if calls == 1 {
                return .init(
                    regions: [target],
                    lines: [target],
                    text: ["Synthetic Market 2026/12/05"],
                    readable: true,
                    protectedRegions: [protectedNorm],
                    regionObservationLines: [target],
                    regionRules: [.postal],
                    regionKinds: [.text]
                )
            }
            return .init(regions: [], lines: [], text: ["Synthetic Market 2026/12/05"], readable: true)
        }
        let result = try #require(outcome.result)
        #expect(result.masks.allSatisfy { $0.intersection(protectedNorm).isEmpty })
        let source = try #require(CGImageSourceCreateWithData(result.data as CFData, nil))
        let rendered = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        // Both the padded base region (including its right margin up to x=308) and the vertically expanded ink remain covered.
        let baseRightMargin = CGRect(x: 300, y: 184, width: 7, height: 32)
        #expect(try Self.darkFraction(rendered, region: baseRightMargin) >= 0.95)
        #expect(try Self.darkFraction(rendered, region: verticalInk) >= 0.95)
    }

    @Test
    func barcodePaddingStopsAtAdjacentProtectedTokenAndKeepsOtherEdges() async throws {
        let width = 600
        let height = 400
        let barcodePx = CGRect(x: 200, y: 150, width: 200, height: 60)
        // Adjacent protected token on the right edge (0px gap), plus a far protected token above (20px gap > 9px pad).
        let protectedRight = CGRect(x: 400, y: 150, width: 50, height: 60)
        let protectedFarAbove = CGRect(x: 200, y: 230, width: 200, height: 30)

        let data = try Self.makeSyntheticJPEG(width: width, height: height) { context in
            context.setFillColor(gray: 0, alpha: 1)
            for x in stride(from: Int(barcodePx.minX), to: Int(barcodePx.maxX), by: 8) {
                context.fill(CGRect(x: x, y: Int(barcodePx.minY), width: 4, height: Int(barcodePx.height)))
            }
        }
        let norm: (CGRect) -> CGRect = { r in
            CGRect(x: r.minX / CGFloat(width), y: r.minY / CGFloat(height),
                   width: r.width / CGFloat(width), height: r.height / CGFloat(height))
        }
        let barcode = norm(barcodePx)
        let protectedRightNorm = norm(protectedRight)
        let protectedFarAboveNorm = norm(protectedFarAbove)
        var calls = 0
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in
            calls += 1
            if calls == 1 {
                return .init(
                    regions: [barcode],
                    lines: [barcode],
                    text: ["Synthetic Market 2026/12/05"],
                    readable: true,
                    protectedRegions: [protectedRightNorm, protectedFarAboveNorm],
                    regionObservationLines: [barcode],
                    regionRules: [.barcode],
                    regionKinds: [.barcode1D]
                )
            }
            return .init(regions: [], lines: [], text: ["Synthetic Market 2026/12/05"], readable: true)
        }
        let result = try #require(outcome.result)
        let mask = try #require(result.masks.first)
        #expect(result.masks.allSatisfy { $0.intersection(protectedRightNorm).isEmpty })
        #expect(mask.maxX * CGFloat(width) <= protectedRight.minX + 0.01)
        // Left (15px), bottom (9px), and top (9px) padding remain intact.
        #expect(barcodePx.minX - mask.minX * CGFloat(width) >= 15.0 - 0.01)
        #expect(barcodePx.minY - mask.minY * CGFloat(height) >= 9.0 - 0.01)
        #expect(mask.maxY * CGFloat(height) - barcodePx.maxY >= 9.0 - 0.01)
    }

    @Test
    func barcodePaddingStopsWhenProtectedTokenFallsBetweenRawAndCeiledMargin() async throws {
        let width = 600
        let height = 400
        // height=90 > 2.5 * 33 (82.5) so effectiveCharHeightPx uses charHeightPx=33.
        let barcodePx = CGRect(x: 200, y: 150, width: 200, height: 90)
        // charH=33 -> rawHoriz=8.25 (ceil=9.0), rawVert=4.95 (ceil=5.0).
        // Gap on right is 8.25 (equal to rawHoriz, < ceil=9.0): rounded padding must stop before the protected token.
        let charHeightPx: CGFloat = 33
        let protectedRight = CGRect(x: 408.25, y: 150, width: 50, height: 90)

        let data = try Self.makeSyntheticJPEG(width: width, height: height) { context in
            context.setFillColor(gray: 0, alpha: 1)
            for x in stride(from: Int(barcodePx.minX), to: Int(barcodePx.maxX), by: 8) {
                context.fill(CGRect(x: x, y: Int(barcodePx.minY), width: 4, height: Int(barcodePx.height)))
            }
        }
        let norm: (CGRect) -> CGRect = { r in
            CGRect(x: r.minX / CGFloat(width), y: r.minY / CGFloat(height),
                   width: r.width / CGFloat(width), height: r.height / CGFloat(height))
        }
        let barcode = norm(barcodePx)
        let protectedRightNorm = norm(protectedRight)
        var calls = 0
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(data) { _ in
            calls += 1
            if calls == 1 {
                return .init(
                    regions: [barcode],
                    lines: [barcode],
                    text: ["Synthetic Market 2026/12/05"],
                    readable: true,
                    protectedRegions: [protectedRightNorm],
                    regionObservationLines: [barcode],
                    medianCharHeight: charHeightPx / CGFloat(height),
                    regionRules: [.barcode],
                    regionKinds: [.barcode1D]
                )
            }
            return .init(regions: [], lines: [], text: ["Synthetic Market 2026/12/05"], readable: true)
        }
        let result = try #require(outcome.result)
        let mask = try #require(result.masks.first)
        #expect(result.masks.allSatisfy { $0.intersection(protectedRightNorm).isEmpty })
        #expect(mask.maxX * CGFloat(width) <= protectedRight.minX + 0.01)
        // Other three edges keep their full barcode padding (left >= 8.25, bottom/top >= 4.95).
        #expect(barcodePx.minX - mask.minX * CGFloat(width) >= 0.25 * charHeightPx - 0.01)
        #expect(barcodePx.minY - mask.minY * CGFloat(height) >= 0.15 * charHeightPx - 0.01)
        #expect(mask.maxY * CGFloat(height) - barcodePx.maxY >= 0.15 * charHeightPx - 0.01)
    }

    @Test
    func inkExpansionUsesDelta36Threshold() throws {
        #expect(KMVisionRedactor.inkDelta == 36)

        let width = 100
        let height = 100
        let detectedBox = CGRect(x: 30, y: 40, width: 40, height: 20)
        let normBox = CGRect(
            x: detectedBox.minX / CGFloat(width),
            y: detectedBox.minY / CGFloat(height),
            width: detectedBox.width / CGFloat(width),
            height: detectedBox.height / CGFloat(height)
        )

        func makeGrayImage(protrudingLuma: UInt8) throws -> CGImage {
            var pixels = [UInt8](repeating: 230, count: width * height)
            // Core ink inside detectedBox (paper=230, inkFloor=100, contrast=130 -> depth uncapped at 36).
            for y in 45..<55 {
                let row = height - 1 - y
                for x in 35..<65 {
                    pixels[row * width + x] = 100
                }
            }
            // Faint ink band protruding 5px above detectedBox.
            for y in 60..<65 {
                let row = height - 1 - y
                for x in 40..<60 {
                    pixels[row * width + x] = protrudingLuma
                }
            }
            let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
            return try #require(CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            ))
        }

        // At Δ=36, threshold is 230 - 36 = 194: luma 194 expands upward to y=65, while luma 195 stays at y=60.
        let atThreshold = try makeGrayImage(protrudingLuma: 194)
        let expanded = KMVisionRedactor.expandToInk(normBox, for: atThreshold)
        #expect(expanded.maxY * CGFloat(height) >= 65.0 - 0.01)

        let aboveThreshold = try makeGrayImage(protrudingLuma: 195)
        let unexpanded = KMVisionRedactor.expandToInk(normBox, for: aboveThreshold)
        #expect(unexpanded.maxY * CGFloat(height) <= 60.0 + 0.01)
    }

    @Test(arguments: [
        ("お問い合わせ 06-  1234-5678", "06-  1234-5678"),
        ("お問い合わせ 06- 12345678", "06- 12345678"),
        ("お問い合わせ 0120-123-456", "0120-123-456"),
        ("お問い合わせ 0120 123 456", "0120 123 456"),
        ("お問い合わせ 0120(123)456", "0120(123)456"),
        ("お問い合わせ (0120)123-456", "(0120)123-456"),
        ("お問い合わせ 0570-000-123", "0570-000-123"),
        ("お問い合わせ +81 45-123-4567", "+81 45-123-4567"),
        ("お問い合わせ +81 90 1234 5678", "+81 90 1234 5678"),
        ("お問い合わせ +81(0)3-1234-5678", "+81(0)3-1234-5678"),
        ("お問い合わせ +81-120-123-456", "+81-120-123-456"),
        ("お問い合わせ 03~1234~5678", "03~1234~5678"),
        ("お問い合わせ 03〜1234〜5678", "03〜1234〜5678"),
        ("お問い合わせ 03.1234.5678", "03.1234.5678"),
        ("お問い合わせ 03・1234・5678", "03・1234・5678"),
        ("お問い合わせ 03_1234_5678", "03_1234_5678"),
        ("お問い合わせ 06:1234-5678", "06:1234-5678"),
    ])
    func phoneFormatsAreLeftToTheRulesOfOtherClasses(_ line: String, _ target: String) {
        let ranges = KMRedactionRules.ranges(in: line, confidence: 0.99, afterLabel: false)
        let masked = Self.maskedOffsets(ranges, in: line)
        #expect(Self.offsets(of: "お問い合わせ", in: line).allSatisfy { !masked.contains($0) })
        let rules = Self.detectedRules(in: line)
        #expect(rules.isSubset(of: Self.otherClassRules), "\(target): \(rules)")
    }

    /// The digit-count and postal rules protect the other classes, so they may still cover a phone number or part of one.
    private static let otherClassRules: Set<KMRedactionRule> = [.digitsGe12, .digitsLeadingZero10To11, .digits8To11, .digitGroups8To11, .postal]

    private static func detectedRules(in line: String) -> Set<KMRedactionRule> {
        let observation = KMOCRLineObservation(text: line, confidence: 0.99, boundingBox: CGRect(x: 0.02, y: 0.5, width: 0.9, height: 0.04))
        return Set(KMRedactionRules.detectRegions(in: [observation], imageSize: CGSize(width: 1000, height: 1000)).regionRules)
    }

    @Test(arguments: [
        "2026.12.09",
        "08.12.2026",
        "08-12-2026",
        "10:00〜18:00",
        "100〜2000円",
        "値引 −100",
        "0.1234",
        "01-23-456",
        "電話注文 1234",
        "HOTEL: 1234",
    ])
    func expandedPhonePatternsPreserveNonPhoneDatesPricesAndWords(_ line: String) {
        #expect(KMRedactionRules.ranges(in: line, confidence: 0.99, afterLabel: false).isEmpty)
    }

    @Test
    func nineDigitHyphenatedCodeIsRejectedByPhoneRuleAndHandledByDigitBand() {
        // Standalone 9-digit codes on plain lines are intentionally masked by `.digits8To11`.
        let obs = KMOCRLineObservation(
            text: "012-345-678",
            confidence: 0.99,
            boundingBox: CGRect(x: 0.05, y: 0.50, width: 0.25, height: 0.04)
        )
        let detection = KMRedactionRules.detectRegions(in: [obs], imageSize: CGSize(width: 1000, height: 1000))
        #expect(detection.regionRules == [.digits8To11])
        #expect(KMRedactionRules.ranges(in: "りんご 012-345-678 ¥100", confidence: 0.99, afterLabel: false, lineKind: .item).isEmpty)
    }

    /// The area code of a phone number cut from its tail is not masked: only a tail that a digit-count or postal rule reaches is.
    @Test
    func splitPhoneAreaCodePrefixIsLeftReadable() {
        let imageSize = CGSize(width: 1000, height: 1000)
        func untouched(_ detection: KMRedactionDetection, _ box: CGRect) -> Bool {
            detection.regions.allSatisfy { $0.intersection(box).isEmpty }
        }

        // Gap > 1.35 * charHeightPx (60px > 54px) between "06-" and "1234-5678".
        let head1 = KMOCRLineObservation(text: "06-", confidence: 0.98, boundingBox: CGRect(x: 0.05, y: 0.50, width: 0.06, height: 0.04))
        let tail1 = KMOCRLineObservation(text: "1234-5678", confidence: 0.98, boundingBox: CGRect(x: 0.17, y: 0.50, width: 0.18, height: 0.04))
        let d1 = KMRedactionRules.detectRegions(in: [head1, tail1], imageSize: imageSize)
        #expect(untouched(d1, head1.boundingBox))
        #expect(d1.regions.contains { $0.contains(tail1.boundingBox) })

        // Postal-shaped 7-digit tail "123-4567" preceded by "072-".
        let head2 = KMOCRLineObservation(text: "072-", confidence: 0.98, boundingBox: CGRect(x: 0.05, y: 0.50, width: 0.08, height: 0.04))
        let tail2 = KMOCRLineObservation(text: "123-4567", confidence: 0.98, boundingBox: CGRect(x: 0.19, y: 0.50, width: 0.16, height: 0.04))
        let d2 = KMRedactionRules.detectRegions(in: [head2, tail2], imageSize: imageSize)
        #expect(untouched(d2, head2.boundingBox))
        #expect(d2.regions.contains { $0.contains(tail2.boundingBox) })

        // OCR lookalike "O6-" before "1234-5678".
        let head3 = KMOCRLineObservation(text: "O6-", confidence: 0.98, boundingBox: CGRect(x: 0.05, y: 0.50, width: 0.06, height: 0.04))
        let tail3 = KMOCRLineObservation(text: "1234-5678", confidence: 0.98, boundingBox: CGRect(x: 0.13, y: 0.50, width: 0.18, height: 0.04))
        let d3 = KMRedactionRules.detectRegions(in: [head3, tail3], imageSize: imageSize)
        #expect(untouched(d3, head3.boundingBox))
        #expect(d3.regions.contains { $0.contains(tail3.boundingBox) })

        // Split 4-3-3 toll-free number "0120-" + "123-456": no rule of another class reaches either piece.
        let head4 = KMOCRLineObservation(text: "0120-", confidence: 0.98, boundingBox: CGRect(x: 0.05, y: 0.50, width: 0.10, height: 0.04))
        let tail4 = KMOCRLineObservation(text: "123-456", confidence: 0.98, boundingBox: CGRect(x: 0.16, y: 0.50, width: 0.14, height: 0.04))
        let d4 = KMRedactionRules.detectRegions(in: [head4, tail4], imageSize: imageSize)
        #expect(d4.regions.isEmpty)
    }

    /// Phone labels (電話, FAX, ☎, フリーダイヤル) bind no value: a number after them is judged by the digit-count rules alone.
    @Test
    func phoneLabelsOnALineBindNothing() {
        let imageSize = CGSize(width: 1000, height: 1000)
        let labelRules: Set<KMRedactionRule> = [.labelInline, .labelSameLine, .labelSameLineFar, .labelBelow, .labelAbove]
        for sample in [
            "スーパーマーケット 大阪駅前店 電話 06-1234-5678",
            "〇〇スーパー FAX 06-1234-5679",
            "☎ 0120 123 456",
            "フリーダイヤル 0120-123-456",
        ] {
            let lineObs = KMOCRLineObservation(text: sample, confidence: 0.98, boundingBox: CGRect(x: 0.05, y: 0.50, width: 0.80, height: 0.04))
            let result = KMRedactionRules.detectRegions(in: [lineObs], imageSize: imageSize)
            #expect(Set(result.regionRules).isDisjoint(with: labelRules), "\(sample): \(result.regionRules)")
            #expect(Set(result.regionRules).isSubset(of: [.digitsLeadingZero10To11]), "\(sample): \(result.regionRules)")
        }
    }

    @Test
    func mergeBarcodeBoxesUnionsPartialAndFullOverlappingDetections() {
        let partial = CGRect(x: 0.30, y: 0.40, width: 0.20, height: 0.10)
        let full = CGRect(x: 0.20, y: 0.40, width: 0.40, height: 0.10)
        let separate = CGRect(x: 0.20, y: 0.10, width: 0.30, height: 0.08)

        let merged = KMVisionRedactor.mergeBarcodeBoxes(
            [(rect: partial, tag: "full")],
            with: [(rect: full, tag: "half"), (rect: separate, tag: "half")]
        )
        #expect(merged.count == 2)
        #expect(merged[0].rect.minX <= full.minX + 0.001)
        #expect(merged[0].rect.maxX >= full.maxX - 0.001)
        #expect(merged[1].rect == separate)
    }

    @Test
    func barcodePaddingUsesVerticalAxesAnd2DSymbolMargin() throws {
        let width = 600
        let height = 600
        let data = try Self.makeSyntheticJPEG(width: width, height: height) { _ in }
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))

        // Vertical 1D barcode (60x200px): horizontal pad follows bar height (0.35 * 60 = 21px), vertical follows bar array (0.25 * 200 = 50px).
        let vertical1D = CGRect(x: 270.0 / 600.0, y: 200.0 / 600.0, width: 60.0 / 600.0, height: 200.0 / 600.0)
        let paddedVertical = try KMVisionRedactor.padded(vertical1D, for: image, defaultCharHeightPx: 20, kind: .barcode1D)
        #expect(270.0 - paddedVertical.minX * 600.0 >= 21.0 - 0.01)
        #expect(200.0 - paddedVertical.minY * 600.0 >= 50.0 - 0.01)

        // 2D barcode (200x200px): keeps symbol-relative margin (0.08 * 200 = 16px) even when text height is 20px.
        let qr = CGRect(x: 200.0 / 600.0, y: 200.0 / 600.0, width: 200.0 / 600.0, height: 200.0 / 600.0)
        let paddedQR = try KMVisionRedactor.padded(qr, for: image, defaultCharHeightPx: 20, kind: .barcode2D)
        #expect(200.0 - paddedQR.minX * 600.0 >= 16.0 - 0.01)
        #expect(200.0 - paddedQR.minY * 600.0 >= 16.0 - 0.01)
    }

    @Test
    func barcode1DInkExpansionBridgesInterBarSpacesToCoverOuterBars() throws {
        let width = 600
        let height = 200
        let data = try Self.makeSyntheticJPEG(width: width, height: height) { context in
            context.setFillColor(gray: 0, alpha: 1)
            // Striped 1D bars from x=160..440 with 4px black bars and 4px white spaces.
            for x in stride(from: 160, to: 440, by: 8) {
                context.fill(CGRect(x: x, y: 60, width: 4, height: 80))
            }
            // Distant text outside the quiet zone must remain untouched.
            context.fill(CGRect(x: 500, y: 80, width: 40, height: 24))
        }
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))

        // Partial inner detection (x=200..400) misses the outer bars on both sides.
        let innerBox = CGRect(x: 200.0 / 600.0, y: 60.0 / 200.0, width: 200.0 / 600.0, height: 80.0 / 200.0)
        let expanded = KMVisionRedactor.expandToInk(innerBox, for: image, kind: .barcode1D)
        #expect(expanded.minX * 600.0 <= 160.0 + 1.0)
        #expect(expanded.maxX * 600.0 >= 436.0 - 1.0)
        #expect(expanded.maxX * 600.0 < 490.0)
    }

    @Test
    func linearBarcodeHRICoversLeadingPrefixFramedTokensAndVerticalOrientation() {
        let imageSize = CGSize(width: 600, height: 400)
        let norm: (CGRect) -> CGRect = { r in
            CGRect(x: r.minX / imageSize.width, y: r.minY / imageSize.height,
                   width: r.width / imageSize.width, height: r.height / imageSize.height)
        }
        // Horizontal barcode: JAN-13 leading digit sits just left of the left guard bar, plus Code 39 / NW-7 HRI tokens.
        let hBarcode = norm(CGRect(x: 150, y: 220, width: 300, height: 80))
        let leadingDigit = norm(CGRect(x: 132, y: 188, width: 14, height: 22))
        let code39 = norm(CGRect(x: 170, y: 188, width: 110, height: 22))
        let nw7 = norm(CGRect(x: 295, y: 188, width: 120, height: 22))
        let price = norm(CGRect(x: 420, y: 188, width: 60, height: 22))
        let hDetection = KMRedactionRules.detectRegions(
            in: [
                KMOCRLineObservation(text: "4", confidence: 0.99, boundingBox: leadingDigit),
                KMOCRLineObservation(text: "*123456*", confidence: 0.99, boundingBox: code39),
                KMOCRLineObservation(text: "a123456a", confidence: 0.99, boundingBox: nw7),
                KMOCRLineObservation(text: "¥1,200", confidence: 0.99, boundingBox: price),
            ],
            imageSize: imageSize,
            linearBarcodes: [hBarcode]
        )
        for expected in [leadingDigit, code39, nw7] {
            #expect(hDetection.regions.contains { $0.contains(expected) })
        }
        #expect(hDetection.regions.allSatisfy { $0.intersection(price).isEmpty })

        // Vertical barcode (60x200px) with HRI digits printed to its right.
        let vBarcode = norm(CGRect(x: 420, y: 100, width: 60, height: 200))
        let vHRI = norm(CGRect(x: 490, y: 140, width: 24, height: 120))
        let vDetection = KMRedactionRules.detectRegions(
            in: [KMOCRLineObservation(text: "490123", confidence: 0.99, boundingBox: vHRI)],
            imageSize: imageSize,
            linearBarcodes: [vBarcode]
        )
        #expect(vDetection.regionRules == [.barcodeDigits])
        #expect(vDetection.regions.contains { $0.contains(vHRI) })
    }

    @Test
    func splitPanCoversAsymmetricAmexDinersHyphenatedAndConcentratedLookalikes() {
        let imageSize = CGSize(width: 1000, height: 1000)

        // 12+4 split (bottom 4 digits previously leaked).
        let split12and4 = [
            KMOCRLineObservation(text: "4111 1111 1111", confidence: 0.98, boundingBox: CGRect(x: 0.10, y: 0.56, width: 0.28, height: 0.04)),
            KMOCRLineObservation(text: "1111", confidence: 0.98, boundingBox: CGRect(x: 0.10, y: 0.50, width: 0.08, height: 0.04)),
        ]
        let d1 = KMRedactionRules.detectRegions(in: split12and4, imageSize: imageSize)
        #expect(d1.regions.contains { $0.minY <= 0.501 && $0.maxY >= 0.539 })

        // 4+12 split (top 4 digits previously leaked).
        let split4and12 = [
            KMOCRLineObservation(text: "4111", confidence: 0.98, boundingBox: CGRect(x: 0.10, y: 0.56, width: 0.08, height: 0.04)),
            KMOCRLineObservation(text: "1111 1111 1111", confidence: 0.98, boundingBox: CGRect(x: 0.10, y: 0.50, width: 0.28, height: 0.04)),
        ]
        let d2 = KMRedactionRules.detectRegions(in: split4and12, imageSize: imageSize)
        #expect(d2.regions.contains { $0.minY <= 0.561 && $0.maxY >= 0.599 })

        // Amex 15-digit 4+6 / 5 split.
        let amex = [
            KMOCRLineObservation(text: "3782 822463", confidence: 0.98, boundingBox: CGRect(x: 0.10, y: 0.56, width: 0.22, height: 0.04)),
            KMOCRLineObservation(text: "10005", confidence: 0.98, boundingBox: CGRect(x: 0.10, y: 0.50, width: 0.10, height: 0.04)),
        ]
        let d3 = KMRedactionRules.detectRegions(in: amex, imageSize: imageSize)
        #expect(d3.regions.contains { $0.minY <= 0.561 && $0.maxY >= 0.599 })
        #expect(d3.regions.contains { $0.minY <= 0.501 && $0.maxY >= 0.539 })

        // Diners 14-digit 4+6 / 4 split.
        let diners = [
            KMOCRLineObservation(text: "3600 123456", confidence: 0.98, boundingBox: CGRect(x: 0.10, y: 0.56, width: 0.22, height: 0.04)),
            KMOCRLineObservation(text: "7890", confidence: 0.98, boundingBox: CGRect(x: 0.10, y: 0.50, width: 0.08, height: 0.04)),
        ]
        let d4 = KMRedactionRules.detectRegions(in: diners, imageSize: imageSize)
        #expect(d4.regions.contains { $0.minY <= 0.561 && $0.maxY >= 0.599 })
        #expect(d4.regions.contains { $0.minY <= 0.501 && $0.maxY >= 0.539 })

        // Hyphenated 2-line split and concentrated lookalike block ("I1l1").
        let hyphenated = [
            KMOCRLineObservation(text: "4111 - 1111", confidence: 0.98, boundingBox: CGRect(x: 0.10, y: 0.56, width: 0.22, height: 0.04)),
            KMOCRLineObservation(text: "1111 - 1111", confidence: 0.98, boundingBox: CGRect(x: 0.10, y: 0.50, width: 0.22, height: 0.04)),
        ]
        let d5 = KMRedactionRules.detectRegions(in: hyphenated, imageSize: imageSize)
        #expect(d5.regions.contains { $0.minY <= 0.561 && $0.maxY >= 0.599 })
        #expect(d5.regions.contains { $0.minY <= 0.501 && $0.maxY >= 0.539 })

        let lookalike = [
            KMOCRLineObservation(text: "4111 I1l1", confidence: 0.45, boundingBox: CGRect(x: 0.10, y: 0.56, width: 0.18, height: 0.04)),
            KMOCRLineObservation(text: "1111 1111", confidence: 0.45, boundingBox: CGRect(x: 0.10, y: 0.50, width: 0.18, height: 0.04)),
        ]
        let d6 = KMRedactionRules.detectRegions(in: lookalike, imageSize: imageSize)
        #expect(d6.regions.contains { $0.minY <= 0.561 && $0.maxY >= 0.599 })
    }

    @Test
    func unicodeWideHyphenAndMergedCardGroupsAreMasked() {
        let imageSize = CGSize(width: 1000, height: 1000)

        // Spaced Unicode minus U+2212 between card groups must normalize across the observation and not leave hyphens in protectedRegions.
        let unicodeHyphen = KMOCRLineObservation(
            text: "4111 − 1111 − 1111 − 1111",
            confidence: 0.98,
            boundingBox: CGRect(x: 0.10, y: 0.50, width: 0.60, height: 0.04)
        )
        let d1 = KMRedactionRules.detectRegions(in: [unicodeHyphen], imageSize: imageSize)
        #expect(d1.regionRules == [.cardFormat])
        #expect(d1.protectedRegions.isEmpty)

        // OCR-merged card groups (8+4+4) stay masked even when sharing an item-like line.
        let mergedOnItemLine = KMOCRLineObservation(
            text: "りんご 41111111 1111 1111 ¥198",
            confidence: 0.98,
            boundingBox: CGRect(x: 0.05, y: 0.60, width: 0.85, height: 0.04)
        )
        let footer = KMOCRLineObservation(
            text: "合計 ¥198",
            confidence: 0.98,
            boundingBox: CGRect(x: 0.05, y: 0.30, width: 0.30, height: 0.04)
        )
        let d2 = KMRedactionRules.detectRegions(in: [mergedOnItemLine, footer], imageSize: imageSize)
        #expect(d2.regionRules.contains(.cardFormat))
    }

    @Test
    func maskedPanBinPrefixTwoLineSplitAndGluedBrandLast4AreMasked() {
        let imageSize = CGSize(width: 1000, height: 1000)

        // Leading BIN prefix with masked middle groups.
        for sample in ["4111 **** **** 1234", "411111******1234", "#### #### #### 1234"] {
            let masked = Self.detectedOffsets(in: sample)
            #expect(Self.offsets(of: "1234", in: sample).allSatisfy(masked.contains))
            if sample.hasPrefix("4111") {
                #expect(Self.offsets(of: "4111", in: sample).allSatisfy(masked.contains))
            }
        }

        // 2-line split masked PAN: mask symbols on top, trailing 4 digits on bottom.
        let twoLineMasked = [
            KMOCRLineObservation(text: "**** **** ****", confidence: 0.98, boundingBox: CGRect(x: 0.10, y: 0.56, width: 0.28, height: 0.04)),
            KMOCRLineObservation(text: "1234", confidence: 0.98, boundingBox: CGRect(x: 0.10, y: 0.50, width: 0.08, height: 0.04)),
        ]
        let d1 = KMRedactionRules.detectRegions(in: twoLineMasked, imageSize: imageSize)
        #expect(d1.regionRules.contains(.maskedPanTokens))
        #expect(d1.regions.contains { $0.minY <= 0.501 && $0.maxY >= 0.539 })

        // Glued brand/card prefixes without breaking brand retention or non-PAN prices.
        for (sample, digits) in [("CARD:4111", "4111"), ("VISA1234", "1234"), ("JCB1980", "1980")] {
            let masked = Self.detectedOffsets(in: sample)
            #expect(Self.offsets(of: digits, in: sample).allSatisfy(masked.contains))
        }
        #expect(KMRedactionRules.ranges(in: "VISA ¥1,234", confidence: 0.98, afterLabel: false).isEmpty)
    }

    private static func makeSyntheticJPEG(width: Int, height: Int, draw: (CGContext) -> Void) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw(context)
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()),
                                   [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private static func offsets(of part: String, in text: String) -> Range<Int> {
        guard let range = text.range(of: part) else { return 0..<0 }
        let start = text.distance(from: text.startIndex, to: range.lowerBound)
        return start..<start + part.count
    }

    private static func maskedOffsets(_ ranges: [Range<String.Index>], in text: String) -> Set<Int> {
        ranges.reduce(into: Set<Int>()) { acc, range in
            let start = text.distance(from: text.startIndex, to: range.lowerBound)
            acc.formUnion(start..<start + text.distance(from: range.lowerBound, to: range.upperBound))
        }
    }

    /// One OCR observation per line, with a box as wide as its characters, so the character offsets map to x positions.
    private static func detectedOffsets(in text: String) -> Set<Int> {
        let width = CGFloat(text.count) * 0.02
        let observation = KMOCRLineObservation(text: text, confidence: 0.98, boundingBox: CGRect(x: 0.02, y: 0.5, width: width, height: 0.04))
        let detection = KMRedactionRules.detectRegions(in: [observation], imageSize: CGSize(width: 1000, height: 1000))
        return Set(text.indices.compactMap { index in
            let offset = text.distance(from: text.startIndex, to: index)
            let x = 0.02 + width * (CGFloat(offset) + 0.5) / CGFloat(text.count)
            return detection.regions.contains { $0.minX <= x && x <= $0.maxX } ? offset : nil
        })
    }

    private static func receipt(degraded: Bool) throws -> (data: Data, sensitive: [CGRect], retained: [CGRect]) {
        let bounds = CGRect(x: 0, y: 0, width: 900, height: 990)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(data: nil, width: 900, height: 990, bitsPerComponent: 8,
            bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: degraded ? 0.85 : 1, alpha: 1)
        context.fill(bounds)
        let foreground = CGColor(gray: degraded ? 0.22 : 0, alpha: 1)
        let font = CTFontCreateWithName("Helvetica" as CFString, 46, nil)
        var sensitive: [CGRect] = []
        var retained: [CGRect] = []
        let rows = ["Synthetic Market", "2026/11/24", "Apples 2", "TOTAL 1200", "4111 1111 1111 1111",
                    "03-1234-5678", "receipt@example.com", "Member ID: A12345"]
        for (index, text) in rows.enumerated() {
            let position = CGPoint(x: 50, y: CGFloat(900 - index * 78))
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): foreground,
            ]))
            context.textPosition = .zero
            let box = CTLineGetImageBounds(line, context).offsetBy(dx: position.x, dy: position.y).integral
            context.textPosition = position
            CTLineDraw(line, context)
            if index < 4 { retained.append(box) }
            else { sensitive.append(box) }
        }

        let ci = CIContext(options: [.useSoftwareRenderer: true])
        for (index, generator) in ["CIQRCodeGenerator", "CICode128BarcodeGenerator"].enumerated() {
            let filter = try #require(CIFilter(name: generator))
            filter.setValue(Data("SYNTHETIC-012345".utf8), forKey: "inputMessage")
            if index == 1 { filter.setValue(0, forKey: "inputQuietSpace") }
            let barcode = try #require(filter.outputImage)
            let pixels = try #require(ci.createCGImage(barcode, from: barcode.extent))
            let rect = index == 0 ? CGRect(x: 50, y: 55, width: 175, height: 175)
                : CGRect(x: 310, y: 80, width: 480, height: 100)
            context.interpolationQuality = .none
            context.draw(pixels, in: rect)
            if index == 0 {
                // Core Image includes a one-module quiet zone in the QR raster.
                sensitive.append(rect.insetBy(dx: ceil(rect.width / CGFloat(pixels.width)),
                                             dy: ceil(rect.height / CGFloat(pixels.height))))
            } else {
                sensitive.append(rect.insetBy(dx: 5, dy: 5))
            }
        }
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()),
            [kCGImageDestinationLossyCompressionQuality: degraded ? 0.4 : 0.95] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return (data as Data, sensitive, retained)
    }

    private static func darkFraction(_ image: CGImage, region: CGRect) throws -> Double {
        let slice = try #require(image.cropping(to: CGRect(x: region.minX, y: CGFloat(image.height) - region.maxY,
                                                         width: region.width, height: region.height)))
        let count = slice.width * slice.height
        var pixels = [UInt8](repeating: 0, count: count)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(data: buffer.baseAddress, width: slice.width, height: slice.height,
                bitsPerComponent: 8, bytesPerRow: slice.width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(slice, in: CGRect(x: 0, y: 0, width: slice.width, height: slice.height))
        }
        return Double(pixels.filter { $0 < 24 }.count) / Double(count)
    }
}
