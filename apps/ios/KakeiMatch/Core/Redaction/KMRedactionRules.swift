import CoreGraphics
import Foundation

struct KMOCRLineObservation: Sendable {
    let text: String
    let confidence: Float
    let boundingBox: CGRect
    let boxForRange: @Sendable (Range<String.Index>) -> CGRect?

    init(
        text: String,
        confidence: Float,
        boundingBox: CGRect,
        boxForRange: @escaping @Sendable (Range<String.Index>) -> CGRect? = { _ in nil }
    ) {
        self.text = text
        self.confidence = confidence
        self.boundingBox = boundingBox
        self.boxForRange = boxForRange
    }
}

enum KMRedactionLineKind: Sendable {
    case plain
    case afterLabel
    case item
    case total
    case header
}

struct KMUnmaskedDigitCandidate: Sendable {
    let rect: CGRect
    let lineMinXLimit: CGFloat
    let observationBox: CGRect
}

struct KMRedactionDetection: Sendable {
    let regions: [CGRect]
    let regionObservationLines: [CGRect]
    let lines: [CGRect]
    let protectedRegions: [CGRect]
    let unmaskedDigitCandidates: [KMUnmaskedDigitCandidate]
    let medianCharHeight: CGFloat?
    let lineTexts: [String]
    /// The rule behind each entry of `regions`, in the same order.
    let regionRules: [KMRedactionRule]
    /// The text each entry of `regions` covers, in the same order; empty when the rule did not cover a whole piece of text.
    var regionTexts: [String] = []
}

/// The rule that made a mask. Its raw value is the stable identifier written to diagnostics, so it never carries receipt text.
public enum KMRedactionRule: String, CaseIterable, Sendable {
    case labelInline = "label_inline"
    case labelSameLine = "label_same_line"
    case labelSameLineFar = "label_same_line_far"
    case labelBelow = "label_below"
    case labelAbove = "label_above"
    case cardFormat = "card_format"
    case cardSplitTwoLines = "card_split_two_lines"
    case maskedPanTokens = "masked_pan_tokens"
    case maskedPanText = "masked_pan_text"
    case brandLast4 = "brand_last4"
    case brandInline = "brand_inline"
    case url = "url"
    case email = "email"
    case postal = "postal"
    case postalSymbol = "postal_symbol"
    case personName = "person_name"
    case observationUnnormalized = "observation_unnormalized"
    case digitsGe12 = "digits_ge12"
    case digitsLeadingZero10To11 = "digits_leading_zero_10_11"
    case digits8To11 = "digits_8_11"
    case digitGroups8To11 = "digit_groups_8_11"
    case barcode = "barcode"
    case barcodeDigits = "barcode_digits"
    case maskedPanInkPrefix = "masked_pan_ink_prefix"
    case footerBand = "footer_band"
}

enum KMRedactionRules {
    private struct Token {
        let obsIndex: Int
        let rawText: String
        let normalizedText: String
        let rawRange: Range<String.Index>
        let rect: CGRect
        var isColumnBreakBefore: Bool
    }

    private struct VisualLine {
        var tokens: [Token]
        var minY: CGFloat
        var maxY: CGFloat
        var midY: CGFloat { (minY + maxY) * 0.5 }
        var height: CGFloat { max(0.0001, maxY - minY) }
        var fullNormalizedText: String { tokens.map(\.normalizedText).joined(separator: " ") }
    }

    private struct LabelMatch {
        let labelTokenStart: Int
        let labelTokenEnd: Int
        let inlineRemainderCount: Int
        let isExpiry: Bool
        let isExplicitLabelLineTarget: Bool
        let labelRect: CGRect
    }

    // No phone labels (TEL, FAX, 電話, フリーダイヤル...): phone numbers are not masked, because a store's number is public and
    // hiding it protects next to nothing (the owner's decision, 2026-12-10).
    private static let singleTokenSensitiveLabelPattern = #"(?:会員\s*(?:番号|No\.?|№|ID)|お客様\s*(?:番号|No\.?|№|ID)|顧客\s*(?:番号|No\.?|№|ID)|承認\s*(?:番号|No\.?|№)|レシート\s*(?:番号|No\.?|№)|端末\s*(?:番号|No\.?|№|ID)|取引\s*(?:番号|No\.?|№)|伝票\s*(?:番号|No\.?|№)|口座\s*(?:番号|No\.?|№)|[カ力]ード\s*(?:番号|No\.?|№|ID)|下\s*4\s*桁|郵便\s*番号|(?<![A-Z])Member\s*(?:ID|No\.?)|(?<![A-Z])Card\s*(?:No\.?|Number|ID)|(?<![A-Z])MEM(?=[-：:#\s]*\d))"#
    private static let singleTokenExpiryLabelPattern = #"(?:有効\s*期限|(?<![A-Z])EXP\.?(?![A-Z])|(?<![A-Z])VALID\s*THRU(?![A-Z])|期限)"#
    // Bare "期限" and "EXP" appear on non-sensitive lines (e.g. expiry of goods), so whole-line promotion requires explicit wording.
    private static let explicitExpiryLabelPattern = #"(?:有効\s*期限|(?<![A-Z])VALID\s*THRU(?![A-Z]))"#
    private static let explicitLabelLineBodyPattern = "(?:" + singleTokenSensitiveLabelPattern + "|" + explicitExpiryLabelPattern + ")"
    private static let anyLabelBodyPattern = "(?:" + singleTokenSensitiveLabelPattern + "|" + singleTokenExpiryLabelPattern + ")"
    private static let labelSeparator = #"[\h:：#\-=＝】\]）)」』〕]*"#
    private static let labelLeadingDecor = #"[【\[（「『〔・■◆●○◎※*＊\-]*"#
    private static let labelOnlyPattern = "^(?:.*\\s)?" + anyLabelBodyPattern + labelSeparator + "$"

    private static let excludedHonorifics: Set<String> = [
        "お客様", "会員様", "皆様", "ご来店様", "ご利用様",
        "お買上様", "お買い上げ様", "ご本人様",
    ]

    private static let brandPattern = #"(?i)^(?:visa|mastercard|master|jcb|amex|diners|discover|unionpay|銀聯|カード)$"#
    private static let brandInlinePattern = #"(?i)(?:(?:(?<![A-Z])(?:visa|mastercard|master|jcb|amex|diners|discover|unionpay|card)|銀聯|カード)[:：#*＊Xx・/-]+|(?<![A-Z])(?:visa|mastercard|jcb|amex|diners|discover|unionpay))(\d{4})(?![0-9,%¥￥円\\])"#

    private static let urlPattern = #"(?i)(?:https?://[^\s]+|(?:www\.)?[a-z0-9\-]+(?:\.[a-z0-9\-]+)*\.(?:jp|com|net|org|co|io)(?:/[^\s]*|\?[^\s]*))"#
    private static let emailPattern = #"(?i)[a-z0-9._%+\-]+@[a-z0-9.\-]+\.[a-z]{2,}"#
    private static let postalPattern = #"(?<!\d)\d{3}[-－]\d{4}(?!\d)"#
    private static let postalSymbolPattern = #"〒\s*(\d{7})(?!\d)"#
    private static let namePattern = #"((?:[^\s:：]+[ 　])?[^\s:：]+)[ 　]*([様殿])(?=\s|$)"#
    private static let maskedPanSinglePattern = #"(?:(?<!\d)\d{4,6}[ -]*)?(?:[*＊Xx×#∗●•・·○◎◯〇■□◦°※★☆+=~_.]{4,}(?:[ -]+[*＊Xx×#∗●•・·○◎◯〇■□◦°※★☆+=~_.]+)*|[*＊Xx×#∗●•・·○◎◯〇■□◦°※★☆+=~_.]{2,}(?:[ -]+[*＊Xx×#∗●•・·○◎◯〇■□◦°※★☆+=~_.]{2,})+)[ -]*\d{4,6}(?![0-9,%¥￥円\\])"#

    /// A registration number: `T` followed by exactly 13 digits, with optional spaces or hyphens between the digits.
    private static let registrationPattern = #"(?<![A-Z0-9])T[ -]?\d(?:[ -]?\d){12}(?![ -]?\d)"#
    /// On a line with a registration label, an OCR-broken `T` (7, I, 1, l or D) or no prefix at all also counts.
    private static let labelledRegistrationPattern = #"(?<![A-Z0-9])[T7I1lD]?[ -]?\d(?:[ -]?\d){12}(?![ -]?\d)"#
    private static let registrationLabels = ["登録番号", "適格請求書"]

    /// Full dates and times, with the value ranges that make them real: a pattern's checked groups must be in range.
    /// A hyphen-joined date is not one when another digit group hangs on it by a hyphen (1234-12-31-5678): the number is one number,
    /// and taking the date out would leave a remainder too short for any digit rule to mask.
    /// `isDate` marks the patterns that read a date; `yearGroup` is the group that holds its year, when one is not fixed to 19xx or 20xx.
    private static let dateTimeSources: [(pattern: String, checks: [(group: Int, values: ClosedRange<Int>)], isDate: Bool, yearGroup: Int?)] = [
        (#"(?<!\d)(?<!\d-)(\d{2,4})\s*[/.-]\s*(\d{1,2})\s*[/.-]\s*(\d{1,2})(?!\d)(?!-\d)(?:\s*[\(（][月火水木金土日][\)）])?"#, [(2, 1...12), (3, 1...31)], isDate: true, yearGroup: 1),
        (#"(\d{2,4})年\s*(\d{1,2})月\s*(\d{1,2})日(?:\s*[\(（][月火水木金土日][\)）])?"#, [(2, 1...12), (3, 1...31)], isDate: true, yearGroup: 1),
        (#"(?<!\d)(\d{1,2})/(\d{1,2})/(\d{2,4})(?!\d)(?:\s*[\(（][月火水木金土日][\)）])?"#, [(1, 1...12), (2, 1...31)], isDate: true, yearGroup: 3),
        // Protect 4-digit-year DMY/MDY dates delimited by `.` or `-` (e.g. 08.12.2026) so digits8To11 does not mask them.
        (#"(?<!\d)(?<!\d[.-])(\d{1,2})\s*([/.-])\s*(\d{1,2})\s*\2\s*(?:19|20)\d{2}(?!\d)(?![.-]\d)(?:\s*[\(（][月火水木金土日][\)）])?"#, [(1, 1...12), (3, 1...31)], isDate: true, yearGroup: nil),
        (#"(?<!\d)(?<!\d[.-])(\d{1,2})\s*([/.-])\s*(\d{1,2})\s*\2\s*(?:19|20)\d{2}(?!\d)(?![.-]\d)(?:\s*[\(（][月火水木金土日][\)）])?"#, [(1, 1...31), (3, 1...12)], isDate: true, yearGroup: nil),
        (#"(?<!\d)(\d{1,2}):(\d{2})(?::(\d{2}))?(?!\d)"#, [(1, 0...29), (2, 0...59), (3, 0...59)], isDate: false, yearGroup: nil),
        // A date written right against its time ("2026-12-0118:02"): the date is taken out, the time has four digits left.
        (#"(?<!\d)(\d{2,4})[/.-](\d{1,2})[/.-](\d{1,2})(?=\d{1,2}:\d{2})"#, [(2, 1...12), (3, 1...31)], isDate: true, yearGroup: 1),
        (#"(?i)(?<![A-Za-z])(?:令和|平成|昭和|R|H|S)\s*(\d{1,2})\s*[./年]\s*(\d{1,2})\s*[./月]\s*(\d{1,2})日?(?:\s*[\(（][月火水木金土日][\)）])?"#, [(1, 1...99), (2, 1...12), (3, 1...31)], isDate: true, yearGroup: nil),
        (#"(?<!\d)(\d{1,2})時(\d{1,2})分"#, [(1, 0...29), (2, 0...59)], isDate: false, yearGroup: nil),
    ]
    private static let protectedPatterns = [
        #"(?i)(?<!\d)(?<!\d-)\d{2,4}\s*[/.-]\s*\d{1,2}\s*[/.-]\s*\d{1,2}(?!\d)(?!-\d)(?:\s*[\(（][月火水木金土日][\)）])?"#,
        #"(?i)(?<!\d)\d{1,2}\s*/\s*\d{1,2}\s*/\s*\d{2,4}(?!\d)(?:\s*[\(（][月火水木金土日][\)）])?"#,
        #"(?i)(?<!\d)(?<!\d[.-])(?:(?:0?[1-9]|1[0-2])\s*([/.-])\s*(?:0?[1-9]|[12]\d|3[01])\s*\1|(?:0?[1-9]|[12]\d|3[01])\s*([/.-])\s*(?:0?[1-9]|1[0-2])\s*\2)\s*(?:19|20)\d{2}(?!\d)(?![.-]\d)(?:\s*[\(（][月火水木金土日][\)）])?"#,
        #"(?:令和|平成|昭和|[RHS])\s*\d{1,2}\s*[./年]\s*\d{1,2}\s*[./月]\s*\d{1,2}日?(?:\s*[\(（][月火水木金土日][\)）])?"#,
        #"(?<!\d)\d{2,4}年\s*\d{1,2}月\s*\d{1,2}日(?:\s*[\(（][月火水木金土日][\)）])?"#,
        #"(?<!\d)\d{1,2}:\d{2}(?::\d{2})?(?!\d)"#,
        #"\d{1,2}時\d{1,2}分"#,
        #"[¥￥\\]\s*-?\d[\d,]*"#,
        #"-?\d[\d,]*\s*円"#,
        #"(?<!\d)\d{1,3}(?:,\d{3})+(?!\d)"#,
        #"@\d[\d,]*"#,
        #"▲\d[\d,]*"#,
        #"(?i)(?:(?<!×)×\s*\d+(?:\.\d+)?|(?<!\d)\d{1,3}(?:\.\d+)?\s*(?:個|点|本|枚|缶|袋|箱|巻|kg|g|ml|l|ea|qty|rolls|inch|cm|mm|m)\b|\d+(?:\.\d+)?\s+(?:個|点|本|枚|缶|袋|箱|巻|kg|g|ml|l|ea|qty|rolls|inch|cm|mm|m)\b)"#,
    ]

    private static let footerKeywordPattern = #"(?i)(?:合計|小計|お買上計|お買上合計|買上計|お買上点数|合計点数|お預り|お預かり|お釣|おつり|クレジット|外税|内税|消費税|対象計|対象額|(?<![A-Z])(?:SUB\s*TOTAL|TOTAL|CREDIT|CHANGE)(?![A-Z]))"#

    static func expectsValue(_ text: String) -> Bool {
        normalized(text).range(of: labelOnlyPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Single-line API used by unit tests and `rule-cases.json`.
    static func ranges(
        in text: String,
        confidence: Float,
        afterLabel: Bool,
        lineKind: KMRedactionLineKind = .plain
    ) -> [Range<String.Index>] {
        _ = confidence
        let norm = normalized(text)
        guard norm.utf16.count == text.utf16.count else {
            return [text.startIndex..<text.endIndex]
        }

        var found: [Range<String.Index>] = []
        let tokens = tokenizeSingleLine(text, normalizedText: norm)
        let line = VisualLine(tokens: tokens, minY: 0, maxY: 1)

        // 1. After-label from previous line
        if afterLabel, let first = tokens.first, isValidLabelValue(first.normalizedText, isExpiry: true) {
            let end = trailingDigitGroupEnd(in: tokens, after: 0)
            found.append(first.rawRange.lowerBound..<tokens[end].rawRange.upperBound)
        }

        // 2. Same-line sensitive rules (labels, masked PAN, brand+last4, card-format, email, url, postal, name)
        let labelMatches = findLabels(in: line)
        for lm in labelMatches {
            if lm.inlineRemainderCount > 0 {
                let tok = line.tokens[lm.labelTokenEnd]
                guard let inlineRange = suffixRange(of: tok.rawRange, in: text, count: lm.inlineRemainderCount) else {
                    continue
                }
                let inlineNorm = normalized(String(text[inlineRange]))
                if isValidLabelValue(inlineNorm, isExpiry: lm.isExpiry) {
                    let end = valueEnd(in: line.tokens, after: lm.labelTokenEnd, isExpiry: lm.isExpiry)
                    found.append(inlineRange.lowerBound..<line.tokens[end].rawRange.upperBound)
                    continue
                }
                // Trailing parenthetical notes or punctuation (e.g. "会員番号(代表):") leave the actual value in the next token.
                if !isLabelAnnotationOrSymbolRemainder(inlineNorm) {
                    continue
                }
            }
            if let rightIdx = firstValueTokenIndex(in: line, after: lm.labelTokenEnd, isExpiry: lm.isExpiry) {
                let end = valueEnd(in: line.tokens, after: rightIdx, isExpiry: lm.isExpiry)
                found.append(line.tokens[rightIdx].rawRange.lowerBound..<line.tokens[end].rawRange.upperBound)
            }
        }

        // 3. Priority 2: Registration number (recognized only on a line with a registration label)
        let regRanges = registrationRanges(in: norm).compactMap { Range($0, in: text) }

        // A card-format run inside a registration number is that number, not a PAN.
        found += priorityOneRanges(in: text, normalized: norm, tokens: tokens, includeTokenSpans: true).filter { match in
            match.rule != .cardFormat || !regRanges.contains(where: { overlaps($0, match.range) })
        }.map(\.range)

        // 4. Priority 3: Protected ranges (dates, times, prices, quantities)
        let protectedRanges = protectedPatterns.flatMap { matches($0, in: norm) }.compactMap { Range($0, in: text) }

        // 5. Priority 4 & Digit bands per token
        let isItem = (lineKind == .item) && !containsLabelBrandOrMask(line, labelMatches: labelMatches)
        let rightmostPriceIdx = isItem ? rightmostPriceTokenIndex(in: line) : nil

        // Not skipped on an item line: a number written in a row's margin makes its last group look like the row's price.
        let runs = spacedDigitGroupRuns(in: tokens) { idx in
            let range = tokens[idx].rawRange
            return !found.contains(where: { overlaps($0, range) })
                && !regRanges.contains(where: { overlaps($0, range) })
                && !protectedRanges.contains(where: { overlaps($0, range) })
        }
        for run in runs {
            found.append(tokens[run.lowerBound].rawRange.lowerBound..<tokens[run.upperBound - 1].rawRange.upperBound)
        }

        for (idx, token) in tokens.enumerated() {
            if found.contains(where: { overlaps($0, token.rawRange) }) { continue }
            if regRanges.contains(where: { overlaps($0, token.rawRange) }) { continue }

            for part in digitParts(in: token.normalizedText) {
                let cover = coverRange(of: part, in: token, owner: text)
                let isProtected = protectedRanges.contains(where: { overlaps($0, cover) })
                if part.digits.count >= 12 {
                    found.append(cover)
                    continue
                }

                if isProtected { continue }

                if (8...11).contains(part.digits.count) {
                    if part.digits.first == 0 && (10...11).contains(part.digits.count) {
                        found.append(cover)
                    } else if isItem && idx != rightmostPriceIdx {
                        continue
                    } else {
                        found.append(cover)
                    }
                }
            }
        }

        return found
    }

    /// Full-page Vision OCR detection using visual lines, column breaks, footer/item classification, and positional label binding.
    static func detectRegions(
        in observations: [KMOCRLineObservation],
        imageSize: CGSize,
        linearBarcodes: [CGRect] = [],
        footerBand: Bool = true
    ) -> KMRedactionDetection {
        let width = max(1, imageSize.width)
        let height = max(1, imageSize.height)
        let visualLines = assembleVisualLines(observations, imageWidth: width, imageHeight: height)
        guard !visualLines.isEmpty else {
            return KMRedactionDetection(
                regions: [],
                regionObservationLines: [],
                lines: [],
                protectedRegions: [],
                unmaskedDigitCandidates: [],
                medianCharHeight: nil,
                lineTexts: [],
                regionRules: []
            )
        }

        // Find summary footer start
        let footerStartIndex = visualLines.firstIndex { line in
            let joined = line.fullNormalizedText
            let compact = joined.filter { !$0.isWhitespace }
            return joined.range(of: footerKeywordPattern, options: .regularExpression) != nil
                || compact.range(of: footerKeywordPattern, options: .regularExpression) != nil
        }

        var regions: [CGRect] = []
        var regionObservationLines: [CGRect] = []
        var regionRules: [KMRedactionRule] = []
        var regionTexts: [String] = []
        /// The characters left beside a partial digit mask. They are protected, so the padding of the mask does not take them.
        var partialRemainders: [CGRect] = []
        var maskedLineIndices = Set<Int>()
        var maskedTokenIndices = Set<TokenID>()

        func obsUnion(for lineIdx: Int, tokenIndices: [Int]) -> CGRect {
            let line = visualLines[lineIdx]
            let box = tokenIndices.reduce(CGRect.null) { acc, idx in
                acc.union(observations[line.tokens[idx].obsIndex].boundingBox)
            }
            return box.isNull ? CGRect.zero : box
        }

        func maskToken(_ lineIdx: Int, _ tokenIdx: Int, rule: KMRedactionRule) {
            let tok = visualLines[lineIdx].tokens[tokenIdx]
            regions.append(tok.rect)
            regionObservationLines.append(observations[tok.obsIndex].boundingBox)
            regionRules.append(rule)
            regionTexts.append(tok.rawText)
            maskedLineIndices.insert(lineIdx)
            maskedTokenIndices.insert(TokenID(line: lineIdx, token: tokenIdx))
        }

        func maskRect(_ lineIdx: Int, _ rect: CGRect, observationLine: CGRect, rule: KMRedactionRule, text: String = "") {
            regions.append(rect)
            regionObservationLines.append(observationLine)
            regionRules.append(rule)
            regionTexts.append(text)
            maskedLineIndices.insert(lineIdx)
        }

        /// Masks a digit part: its own characters when the box of them is known, otherwise the whole token. The characters of
        /// the token on either side of the part stay unmasked, so their boxes are protected from the mask's padding.
        func maskDigits(_ lineIdx: Int, _ tokenIdx: Int, _ part: DigitPart, rule: KMRedactionRule) {
            let tok = visualLines[lineIdx].tokens[tokenIdx]
            if part.isWholeToken {
                maskToken(lineIdx, tokenIdx, rule: rule)
                return
            }
            let obs = observations[tok.obsIndex]
            let cover = coverRange(of: part, in: tok, owner: obs.text)
            let box = obs.boxForRange(cover) ?? tok.rect
            maskRect(lineIdx, box, observationLine: obs.boundingBox, rule: rule, text: String(obs.text[cover]))
            maskedTokenIndices.insert(TokenID(line: lineIdx, token: tokenIdx))
            let count = tok.rawText.count
            for (lower, upper) in [(0, part.lowerOffset), (part.upperOffset, count)] where lower < upper {
                let range = offsetRange(lower, upper, of: tok, owner: obs.text)
                partialRemainders.append(obs.boxForRange(range) ?? characterBox(lower, upper, of: tok))
            }
        }

        // Registration exceptions and protected ranges per observation, shared by label-line promotion and the rules below.
        var allObsRegRanges: [Int: [Range<String.Index>]] = [:]
        var allObsProtectedRanges: [Int: [Range<String.Index>]] = [:]
        for lineIdx in visualLines.indices {
            let line = visualLines[lineIdx]
            // The observations of a line in reading order, each judged with the text read before it on the line.
            // If the line immediately above carried a registration label without a number of its own, carry that label context down.
            var preceding = ""
            if lineIdx > 0 {
                let prevText = visualLines[lineIdx - 1].fullNormalizedText
                let prevCompact = prevText.filter { !$0.isWhitespace }
                if registrationLabels.contains(where: { prevText.contains($0) || prevCompact.contains($0) }),
                   matches(labelledRegistrationPattern, in: prevText).isEmpty,
                   matches(labelledRegistrationPattern, in: prevCompact).isEmpty {
                    preceding = "登録番号"
                }
            }
            var seenObservations = Set<Int>()
            for token in line.tokens where !seenObservations.contains(token.obsIndex) {
                let obsIdx = token.obsIndex
                seenObservations.insert(obsIdx)
                let obs = observations[obsIdx]
                let norm = normalized(obs.text)
                guard norm.utf16.count == obs.text.utf16.count else { continue }
                if allObsRegRanges[obsIdx] == nil {
                    allObsRegRanges[obsIdx] = registrationRanges(in: norm, preceding: preceding).compactMap { Range($0, in: obs.text) }
                    allObsProtectedRanges[obsIdx] = protectedPatterns.flatMap { matches($0, in: norm) }.compactMap { Range($0, in: obs.text) }
                }
                preceding = preceding.isEmpty ? norm : preceding + " " + norm
            }
        }

        // Whole-line masking must not swallow receipt fields that stay readable (registration numbers, dates, prices, totals, taxes).
        func lineHasProtectedContent(at lineIdx: Int) -> Bool {
            let line = visualLines[lineIdx]
            let fullText = line.fullNormalizedText
            let compactText = fullText.filter { !$0.isWhitespace }
            if registrationLabels.contains(where: { fullText.contains($0) || compactText.contains($0) }) {
                return true
            }
            // Protect clean T+13-digit registration numbers even when split across observations or sharing a line with a sensitive label.
            if !matches(registrationPattern, in: fullText).isEmpty
                || !matches(registrationPattern, in: compactText).isEmpty {
                return true
            }
            // Protect two-line registration numbers ("登録番号" on the line above, 13 digits with optional broken T below).
            if lineIdx > 0 {
                let prevText = visualLines[lineIdx - 1].fullNormalizedText
                let prevCompact = prevText.filter { !$0.isWhitespace }
                if registrationLabels.contains(where: { prevText.contains($0) || prevCompact.contains($0) }),
                   !matches(labelledRegistrationPattern, in: fullText).isEmpty
                       || !matches(labelledRegistrationPattern, in: compactText).isEmpty {
                    return true
                }
            }
            if footerTotalKeyword(fullText)
                || footerMatches(footerSubtotalRegex, fullText)
                || footerMatches(footerSubtotalRegex, compactText)
                || footerTaxLine(fullText)
                || footerMatches(labelLineProtectedTaxRegex, fullText)
                || footerMatches(labelLineProtectedTaxRegex, compactText)
                || footerMatches(labelLineProtectedTenderRegex, fullText)
                || footerMatches(labelLineProtectedTenderRegex, compactText) {
                return true
            }
            for tok in line.tokens {
                if (allObsRegRanges[tok.obsIndex] ?? []).contains(where: { overlaps($0, tok.rawRange) }) {
                    return true
                }
                if (allObsProtectedRanges[tok.obsIndex] ?? []).contains(where: { overlaps($0, tok.rawRange) }) {
                    return true
                }
                let text = tok.normalizedText
                if isDateLike(text) || text.contains("¥") || text.contains("￥") || text.contains("\\") || text.contains("円") {
                    return true
                }
            }
            return false
        }

        // Extreme horizontal gaps after a value mark a separate receipt column that must not be absorbed into the label line.
        func hasExtremeColumnGap(in tokens: [Token], from startIdx: Int) -> Bool {
            guard startIdx + 1 < tokens.count else { return false }
            for idx in (startIdx + 1)..<tokens.count {
                let gapPx = (tokens[idx].rect.minX - tokens[idx - 1].rect.maxX) * width
                let charHeightPx = max(tokens[idx - 1].rect.height, tokens[idx].rect.height) * height
                if gapPx > 6.0 * charHeightPx {
                    return true
                }
            }
            return false
        }

        func canMaskWholeAdjacentValueLine(at targetLineIdx: Int) -> Bool {
            let targetLine = visualLines[targetLineIdx]
            guard !targetLine.tokens.isEmpty, !lineHasProtectedContent(at: targetLineIdx) else { return false }
            guard targetLine.tokens.allSatisfy({ tok in
                isLabelLineValueToken(tok.normalizedText) || isLabelAnnotationOrSymbolRemainder(tok.normalizedText)
            }) else { return false }
            return !hasExtremeColumnGap(in: targetLine.tokens, from: 0)
        }

        func maskWholeLine(_ targetLineIdx: Int, rule: KMRedactionRule) {
            let targetLine = visualLines[targetLineIdx]
            let allIndices = Array(targetLine.tokens.indices)
            let lineRect = targetLine.tokens.reduce(CGRect.null) { $0.union($1.rect) }
            guard !lineRect.isNull else { return }
            let maxTokenHeight = targetLine.tokens.map(\.rect.height).max() ?? 0
            if maxTokenHeight > 0 && lineRect.height > 1.3 * maxTokenHeight {
                // Skewed wide lines would inflate a single axis-aligned bounding box vertically into adjacent lines
                // (e.g. covering a registration number above or below); mask contiguous column spans separately.
                var spanStart = 0
                for idx in 1..<targetLine.tokens.count {
                    let gapPx = (targetLine.tokens[idx].rect.minX - targetLine.tokens[idx - 1].rect.maxX) * width
                    let charH = max(targetLine.tokens[idx - 1].rect.height, targetLine.tokens[idx].rect.height) * height
                    if gapPx > 1.5 * charH {
                        let spanIndices = Array(spanStart..<idx)
                        let spanRect = spanIndices.reduce(CGRect.null) { $0.union(targetLine.tokens[$1].rect) }
                        maskRect(targetLineIdx, spanRect, observationLine: obsUnion(for: targetLineIdx, tokenIndices: spanIndices), rule: rule)
                        spanStart = idx
                    }
                }
                let tailIndices = Array(spanStart..<targetLine.tokens.count)
                let tailRect = tailIndices.reduce(CGRect.null) { $0.union(targetLine.tokens[$1].rect) }
                maskRect(targetLineIdx, tailRect, observationLine: obsUnion(for: targetLineIdx, tokenIndices: tailIndices), rule: rule)
            } else {
                let obsLine = obsUnion(for: targetLineIdx, tokenIndices: allIndices)
                maskRect(targetLineIdx, lineRect, observationLine: obsLine, rule: rule)
            }
            for idx in allIndices {
                maskedTokenIndices.insert(TokenID(line: targetLineIdx, token: idx))
            }
        }

        // Priority 1A: Positional label binding (same-line right -> below -> above fallback)
        var lineLabels: [[LabelMatch]] = Array(repeating: [], count: visualLines.count)
        for lineIdx in visualLines.indices {
            let line = visualLines[lineIdx]
            let labels = findLabels(in: line)
            lineLabels[lineIdx] = labels
            let lineProtected = lineHasProtectedContent(at: lineIdx)

            func inlineRemainderState(for lm: LabelMatch) -> (isValidValue: Bool, isAnnotationOrSymbol: Bool)? {
                guard lm.inlineRemainderCount > 0 else { return (false, false) }
                let tok = line.tokens[lm.labelTokenEnd]
                let obs = observations[tok.obsIndex]
                guard let inlineRange = suffixRange(of: tok.rawRange, in: obs.text, count: lm.inlineRemainderCount) else {
                    return nil
                }
                let inlineNorm = normalized(String(obs.text[inlineRange]))
                let isValid = isValidLabelValue(inlineNorm, isExpiry: lm.isExpiry)
                    || (lm.isExplicitLabelLineTarget && isLabelLineValueToken(inlineNorm))
                return (
                    isValid,
                    isLabelAnnotationOrSymbolRemainder(inlineNorm)
                )
            }

            var otherExplicitLabelTokensByIndex: [Int: Set<Int>] = [:]
            if labels.count > 1 {
                for (i, candidate) in labels.enumerated() where candidate.isExplicitLabelLineTarget {
                    guard let state = inlineRemainderState(for: candidate),
                          candidate.inlineRemainderCount == 0 || state.isValidValue || state.isAnnotationOrSymbol else {
                        continue
                    }
                    otherExplicitLabelTokensByIndex[i] = Set(candidate.labelTokenStart...candidate.labelTokenEnd)
                }
            }

            for (labelPos, lm) in labels.enumerated() {
                if !lineProtected && lm.isExplicitLabelLineTarget,
                   let inlineState = inlineRemainderState(for: lm),
                   lm.inlineRemainderCount == 0 || inlineState.isValidValue || inlineState.isAnnotationOrSymbol {
                    let leftAcceptable = line.tokens[0..<lm.labelTokenStart].allSatisfy { tok in
                        isLabelLineContextOrSymbolToken(tok.normalizedText)
                    }
                    if leftAcceptable {
                        var otherLabelTokenIndices = Set<Int>()
                        for (otherPos, indices) in otherExplicitLabelTokensByIndex where otherPos != labelPos {
                            otherLabelTokenIndices.formUnion(indices)
                        }
                        var firstRightValueIdx: Int?
                        var rightTokensAcceptable = true
                        for idx in (lm.labelTokenEnd + 1)..<line.tokens.count {
                            if otherLabelTokenIndices.contains(idx) { continue }
                            let text = line.tokens[idx].normalizedText
                            if isLabelLineValueToken(text) {
                                if firstRightValueIdx == nil { firstRightValueIdx = idx }
                            } else if !isLabelLineContextOrSymbolToken(text) {
                                rightTokensAcceptable = false
                                break
                            }
                        }
                        let hasInlineValue = inlineState.isValidValue
                        // Standalone label rows must fall through to below/above binding instead of masking only the label.
                        if rightTokensAcceptable,
                           let firstValueIdx = hasInlineValue ? lm.labelTokenEnd : firstRightValueIdx,
                           !hasExtremeColumnGap(in: line.tokens, from: firstValueIdx) {
                            maskWholeLine(lineIdx, rule: hasInlineValue ? .labelInline : .labelSameLine)
                            break
                        }
                    }
                }

                if lm.inlineRemainderCount > 0 {
                    let tok = line.tokens[lm.labelTokenEnd]
                    let obs = observations[tok.obsIndex]
                    guard let inlineRange = suffixRange(of: tok.rawRange, in: obs.text, count: lm.inlineRemainderCount) else {
                        continue
                    }
                    let inlineNorm = normalized(String(obs.text[inlineRange]))
                    if isValidLabelValue(inlineNorm, isExpiry: lm.isExpiry) {
                        let end = valueEnd(in: line.tokens, after: lm.labelTokenEnd, isExpiry: lm.isExpiry)
                        let rect = line.tokens[(lm.labelTokenEnd + 1)..<(end + 1)]
                            .reduce(obs.boxForRange(inlineRange) ?? tok.rect) { $0.union($1.rect) }
                        let obsLine = obsUnion(for: lineIdx, tokenIndices: Array(lm.labelTokenStart...end))
                        maskRect(lineIdx, lm.labelRect.union(rect), observationLine: obsLine, rule: .labelInline)
                        for idx in lm.labelTokenStart...end {
                            maskedTokenIndices.insert(TokenID(line: lineIdx, token: idx))
                        }
                        continue
                    }
                    // Trailing parenthetical notes or punctuation (e.g. "会員番号(代表):") leave the actual value to the right or on adjacent lines.
                    if !isLabelAnnotationOrSymbolRemainder(inlineNorm) {
                        continue
                    }
                }

                if let rightIdx = firstValueTokenIndex(in: line, after: lm.labelTokenEnd, isExpiry: lm.isExpiry) {
                    let end = valueEnd(in: line.tokens, after: rightIdx, isExpiry: lm.isExpiry)
                    let gapPx = (line.tokens[rightIdx].rect.minX - lm.labelRect.maxX) * width
                    let charHeightPx = max(lm.labelRect.height, line.tokens[rightIdx].rect.height) * height
                    if gapPx <= 2.5 * charHeightPx {
                        let valueRect = line.tokens[rightIdx...end].reduce(CGRect.null) { $0.union($1.rect) }
                        let obsLine = obsUnion(for: lineIdx, tokenIndices: Array(lm.labelTokenStart...lm.labelTokenEnd) + Array(rightIdx...end))
                        maskRect(lineIdx, lm.labelRect.union(valueRect), observationLine: obsLine, rule: .labelSameLine)
                        for idx in lm.labelTokenStart...lm.labelTokenEnd {
                            maskedTokenIndices.insert(TokenID(line: lineIdx, token: idx))
                        }
                        for idx in rightIdx...end {
                            maskedTokenIndices.insert(TokenID(line: lineIdx, token: idx))
                        }
                    } else {
                        for idx in rightIdx...end { maskToken(lineIdx, idx, rule: .labelSameLineFar) }
                    }
                    continue
                }

                // Check line immediately below
                if lineIdx + 1 < visualLines.count {
                    let below = visualLines[lineIdx + 1]
                    let verticalGap = line.minY - below.maxY
                    if verticalGap <= 1.6 * max(line.height, below.height) {
                        if let belowIdx = overlappingFirstValueTokenIndex(
                            in: below,
                            labelRect: lm.labelRect,
                            isExpiry: lm.isExpiry,
                            allowMaskOnly: lm.isExplicitLabelLineTarget
                        ) {
                            if lm.isExplicitLabelLineTarget && canMaskWholeAdjacentValueLine(at: lineIdx + 1) {
                                maskWholeLine(lineIdx + 1, rule: .labelBelow)
                            } else {
                                for idx in belowIdx...valueEnd(in: below.tokens, after: belowIdx, isExpiry: lm.isExpiry) {
                                    maskToken(lineIdx + 1, idx, rule: .labelBelow)
                                }
                            }
                            continue
                        } else if lm.isExplicitLabelLineTarget,
                                  canMaskWholeAdjacentValueLine(at: lineIdx + 1),
                                  below.tokens.contains(where: { isLabelLineValueToken($0.normalizedText) && $0.normalizedText.count >= 4 }) {
                            maskWholeLine(lineIdx + 1, rule: .labelBelow)
                            continue
                        }
                    }
                }

                // Fallback: check line immediately above if nothing was found right or below
                if lineIdx > 0 {
                    let above = visualLines[lineIdx - 1]
                    let verticalGap = above.minY - line.maxY
                    if verticalGap <= 1.6 * max(line.height, above.height),
                       let aboveIdx = overlappingFirstValueTokenIndex(
                           in: above,
                           labelRect: lm.labelRect,
                           isExpiry: lm.isExpiry,
                           allowMaskOnly: lm.isExplicitLabelLineTarget
                       ) {
                        if lm.isExplicitLabelLineTarget && canMaskWholeAdjacentValueLine(at: lineIdx - 1) {
                            maskWholeLine(lineIdx - 1, rule: .labelAbove)
                        } else {
                            for idx in aboveIdx...valueEnd(in: above.tokens, after: aboveIdx, isExpiry: lm.isExpiry) {
                                maskToken(lineIdx - 1, idx, rule: .labelAbove)
                            }
                        }
                    }
                }
            }
        }

        func maskAdjacentCardFourDigitBlock(lineIdx: Int, spanFirst: Int, spanLast: Int, spanDigits: Int) {
            guard (10...15).contains(spanDigits) else { return }
            let tokens = visualLines[lineIdx].tokens

            func maskFourDigitSlice(_ tokenIdx: Int, lowerOffset: Int, upperOffset: Int) {
                let tok = tokens[tokenIdx]
                let obs = observations[tok.obsIndex]
                let range = offsetRange(lowerOffset, upperOffset, of: tok, owner: obs.text)
                guard !(allObsRegRanges[tok.obsIndex] ?? []).contains(where: { overlaps($0, range) }),
                      !(allObsProtectedRanges[tok.obsIndex] ?? []).contains(where: { overlaps($0, range) }) else {
                    return
                }
                let rect = obs.boxForRange(range) ?? characterBox(lowerOffset, upperOffset, of: tok)
                maskRect(lineIdx, rect, observationLine: obs.boundingBox, rule: .cardFormat)
                if lowerOffset == 0 && upperOffset == tok.rawText.count {
                    maskedTokenIndices.insert(TokenID(line: lineIdx, token: tokenIdx))
                } else {
                    maskedTokenIndices.insert(TokenID(line: lineIdx, token: tokenIdx))
                    for (lo, hi) in [(0, lowerOffset), (upperOffset, tok.rawText.count)] where lo < hi {
                        let remRange = offsetRange(lo, hi, of: tok, owner: obs.text)
                        partialRemainders.append(obs.boxForRange(remRange) ?? characterBox(lo, hi, of: tok))
                    }
                }
            }

            if spanFirst > 0 {
                var prevIdx = spanFirst - 1
                if prevIdx > 0 && isCardSeparatorToken(tokens[prevIdx].normalizedText) {
                    prevIdx -= 1
                }
                if !maskedTokenIndices.contains(TokenID(line: lineIdx, token: prevIdx)) {
                    let prevTok = tokens[prevIdx]
                    let anchorTok = tokens[spanFirst]
                    let gapPx = (anchorTok.rect.minX - prevTok.rect.maxX) * width
                    let charH = max(prevTok.rect.height, anchorTok.rect.height) * height
                    if gapPx <= 2.2 * charH {
                        let norm = prevTok.normalizedText
                        if is4DigitBlock(norm) {
                            maskFourDigitSlice(prevIdx, lowerOffset: 0, upperOffset: prevTok.rawText.count)
                        } else if norm.count > 4,
                                  norm.count == prevTok.rawText.count,
                                  let suffixStart = norm.index(norm.endIndex, offsetBy: -4, limitedBy: norm.startIndex) {
                            let prefixChar = norm[norm.index(before: suffixStart)]
                            let suffix = String(norm[suffixStart...])
                            if !prefixChar.isNumber && is4DigitBlock(suffix) {
                                maskFourDigitSlice(prevIdx, lowerOffset: norm.count - 4, upperOffset: norm.count)
                            }
                        }
                    }
                }
            }

            if spanLast + 1 < tokens.count {
                var nextIdx = spanLast + 1
                if nextIdx + 1 < tokens.count && isCardSeparatorToken(tokens[nextIdx].normalizedText) {
                    nextIdx += 1
                }
                if !maskedTokenIndices.contains(TokenID(line: lineIdx, token: nextIdx)) {
                    let nextTok = tokens[nextIdx]
                    let anchorTok = tokens[spanLast]
                    let gapPx = (nextTok.rect.minX - anchorTok.rect.maxX) * width
                    let charH = max(anchorTok.rect.height, nextTok.rect.height) * height
                    if gapPx <= 2.2 * charH {
                        let norm = nextTok.normalizedText
                        if is4DigitBlock(norm) {
                            maskFourDigitSlice(nextIdx, lowerOffset: 0, upperOffset: nextTok.rawText.count)
                        } else if norm.count > 4,
                                  norm.count == nextTok.rawText.count,
                                  !norm.contains("¥"), !norm.contains("￥"), !norm.contains("円"),
                                  let prefixEnd = norm.index(norm.startIndex, offsetBy: 4, limitedBy: norm.endIndex) {
                            let nextChar = norm[prefixEnd]
                            let prefix = String(norm[..<prefixEnd])
                            if !nextChar.isNumber && is4DigitBlock(prefix) {
                                maskFourDigitSlice(nextIdx, lowerOffset: 0, upperOffset: 4)
                            }
                        }
                    }
                }
            }
        }

        // Priority 1B: Card-format PAN across tokens/columns on the same line, and 2-line split PAN
        for lineIdx in visualLines.indices {
            let tokens = visualLines[lineIdx].tokens
            for span in cardFormatSpans(in: tokens, imageWidth: width, imageHeight: height, allowWideMergedGap: true) {
                // A card-format run inside a registration number is that number, not a PAN.
                let isRegistration = span.allSatisfy { tIdx in
                    (allObsRegRanges[tokens[tIdx].obsIndex] ?? []).contains(where: { overlaps($0, tokens[tIdx].rawRange) })
                }
                if isRegistration { continue }
                // Merged 2-token spans (e.g. OCR-merged 8+8 or 12+4) must not absorb protected ranges such as dates or prices.
                let nonHyphenCount = span.filter { !isCardSeparatorToken(tokens[$0].normalizedText) }.count
                if nonHyphenCount < 3,
                   span.contains(where: { tIdx in
                       (allObsProtectedRanges[tokens[tIdx].obsIndex] ?? []).contains(where: { overlaps($0, tokens[tIdx].rawRange) })
                   }) {
                    continue
                }
                let unionRect = span.reduce(CGRect.null) { $0.union(tokens[$1].rect) }
                if !unionRect.isNull {
                    maskRect(lineIdx, unionRect, observationLine: obsUnion(for: lineIdx, tokenIndices: span), rule: .cardFormat)
                }
                for tIdx in span { maskedTokenIndices.insert(TokenID(line: lineIdx, token: tIdx)) }
                let spanDigits = span.reduce(0) { acc, tIdx in
                    let t = tokens[tIdx].normalizedText
                    return acc + (isCardSeparatorToken(t) ? 0 : t.filter { $0 != "-" }.count)
                }
                if let first = span.first, let last = span.last {
                    maskAdjacentCardFourDigitBlock(lineIdx: lineIdx, spanFirst: first, spanLast: last, spanDigits: spanDigits)
                }
            }
            if lineIdx + 1 < visualLines.count {
                let nextLine = visualLines[lineIdx + 1]
                let verticalGap = visualLines[lineIdx].minY - nextLine.maxY
                func isEligibleForSplitCard(_ token: Token) -> Bool {
                    !(allObsRegRanges[token.obsIndex] ?? []).contains(where: { overlaps($0, token.rawRange) })
                        && !(allObsProtectedRanges[token.obsIndex] ?? []).contains(where: { overlaps($0, token.rawRange) })
                }
                if verticalGap <= 2.2 * max(visualLines[lineIdx].height, nextLine.height),
                   let splitMatch = twoLineSplitCardSpan(
                       top: tokens,
                       bottom: nextLine.tokens,
                       isTopEligible: { isEligibleForSplitCard(tokens[$0]) },
                       isBottomEligible: { isEligibleForSplitCard(nextLine.tokens[$0]) }
                   ) {
                    for tIdx in splitMatch.top { maskToken(lineIdx, tIdx, rule: .cardSplitTwoLines) }
                    for tIdx in splitMatch.bottom { maskToken(lineIdx + 1, tIdx, rule: .cardSplitTwoLines) }
                }
            }
        }

        // Priority 1C: Per-observation / per-line regex rules (masked PAN, brand+last4, email, url, postal, name)
        for lineIdx in visualLines.indices {
            let line = visualLines[lineIdx]
            for span in maskedPanTokenSpans(in: line.tokens) {
                let unionRect = span.reduce(CGRect.null) { $0.union(line.tokens[$1].rect) }
                if !unionRect.isNull {
                    maskRect(lineIdx, unionRect, observationLine: obsUnion(for: lineIdx, tokenIndices: span), rule: .maskedPanTokens)
                }
                for tIdx in span { maskedTokenIndices.insert(TokenID(line: lineIdx, token: tIdx)) }
            }
            if lineIdx + 1 < visualLines.count {
                let nextLine = visualLines[lineIdx + 1]
                let verticalGap = line.minY - nextLine.maxY
                if verticalGap <= 2.2 * max(line.height, nextLine.height),
                   let splitMask = twoLineSplitMaskedPanSpan(
                       top: line.tokens,
                       bottom: nextLine.tokens,
                       isBottomEligible: { idx in
                           let tok = nextLine.tokens[idx]
                           return !(allObsRegRanges[tok.obsIndex] ?? []).contains(where: { overlaps($0, tok.rawRange) })
                               && !(allObsProtectedRanges[tok.obsIndex] ?? []).contains(where: { overlaps($0, tok.rawRange) })
                       }
                   ) {
                    let topRect = splitMask.top.reduce(CGRect.null) { $0.union(line.tokens[$1].rect) }
                    if !topRect.isNull {
                        maskRect(lineIdx, topRect, observationLine: obsUnion(for: lineIdx, tokenIndices: splitMask.top), rule: .maskedPanTokens)
                    }
                    for tIdx in splitMask.top { maskedTokenIndices.insert(TokenID(line: lineIdx, token: tIdx)) }
                    let botRect = splitMask.bottom.reduce(CGRect.null) { $0.union(nextLine.tokens[$1].rect) }
                    if !botRect.isNull {
                        maskRect(lineIdx + 1, botRect, observationLine: obsUnion(for: lineIdx + 1, tokenIndices: splitMask.bottom), rule: .maskedPanTokens)
                    }
                    for tIdx in splitMask.bottom { maskedTokenIndices.insert(TokenID(line: lineIdx + 1, token: tIdx)) }
                }
            }
            for tIdx in brandLast4TokenIndices(in: line.tokens) {
                maskToken(lineIdx, tIdx, rule: .brandLast4)
            }
            func maskObservationMatch(_ obsIdx: Int, _ match: RuleMatch) {
                let obs = observations[obsIdx]
                // A number inside a kept registration number is that number, not a postal code.
                // Priority 1B and 4 already honour this; 1C did not, so a hyphenated T-number lost its digits.
                if match.rule == .postal,
                   (allObsRegRanges[obsIdx] ?? []).contains(where: { overlaps($0, match.range) }) { return }
                let rect = obs.boxForRange(match.range) ?? obs.boundingBox
                maskRect(lineIdx, rect, observationLine: obs.boundingBox, rule: match.rule)
                for (tIdx, tok) in line.tokens.enumerated() where tok.obsIndex == obsIdx && overlaps(tok.rawRange, match.range) {
                    maskedTokenIndices.insert(TokenID(line: lineIdx, token: tIdx))
                }
            }

            let lineObsIndices = Set(line.tokens.map(\.obsIndex))
            var ownMatches: [Int: [RuleMatch]] = [:]
            for obsIdx in lineObsIndices {
                let obs = observations[obsIdx]
                let norm = normalized(obs.text)
                guard norm.utf16.count == obs.text.utf16.count else {
                    maskRect(lineIdx, obs.boundingBox, observationLine: obs.boundingBox, rule: .observationUnnormalized)
                    continue
                }
                let obsRanges = priorityOneRanges(in: obs.text, normalized: norm, tokens: [], includeTokenSpans: false)
                ownMatches[obsIdx] = obsRanges
                for match in obsRanges { maskObservationMatch(obsIdx, match) }
            }

            // Vision may cut one printed line into several observations ("山田 太郎" | "様", "〒" | "1234567", "123" | "-4567"),
            // and no single piece then holds the whole value. The line is read once more as one text, and what that finds
            // beyond what each piece already gave is masked on the pieces it falls in.
            for match in lineTextMatches(of: line, observations: observations, imageWidth: width, imageHeight: height) {
                let own = ownMatches[match.obsIndex] ?? []
                if own.contains(where: { $0.rule == match.rule && $0.range.lowerBound <= match.range.lowerBound && match.range.upperBound <= $0.range.upperBound }) { continue }
                maskObservationMatch(match.obsIndex, RuleMatch(rule: match.rule, range: match.range))
            }
        }

        // Priority 2, 3, 4: Registration exception, protection, and digit bands
        for lineIdx in visualLines.indices {
            let line = visualLines[lineIdx]
            let isAboveFooter = footerStartIndex.map { lineIdx < $0 } ?? false
            let isItem = isAboveFooter && isItemLine(line, labelMatches: lineLabels[lineIdx])
            let rightmostPriceIdx = isItem ? rightmostPriceTokenIndex(in: line) : nil

            // Not skipped on an item line, for the same reason as in `ranges`.
            let groupRuns = spacedDigitGroupRuns(in: line.tokens, imageSize: CGSize(width: width, height: height)) { tIdx in
                let token = line.tokens[tIdx]
                return !maskedTokenIndices.contains(TokenID(line: lineIdx, token: tIdx))
                    && !(allObsRegRanges[token.obsIndex] ?? []).contains(where: { overlaps($0, token.rawRange) })
                    && !(allObsProtectedRanges[token.obsIndex] ?? []).contains(where: { overlaps($0, token.rawRange) })
            }
            for run in groupRuns {
                let indices = Array(run)
                let unionRect = indices.reduce(CGRect.null) { $0.union(line.tokens[$1].rect) }
                maskRect(lineIdx, unionRect, observationLine: obsUnion(for: lineIdx, tokenIndices: indices), rule: .digitGroups8To11)
                for tIdx in indices { maskedTokenIndices.insert(TokenID(line: lineIdx, token: tIdx)) }
            }

            for (tIdx, token) in line.tokens.enumerated() {
                if maskedTokenIndices.contains(TokenID(line: lineIdx, token: tIdx)) { continue }
                if (allObsRegRanges[token.obsIndex] ?? []).contains(where: { overlaps($0, token.rawRange) }) { continue }

                let obs = observations[token.obsIndex]
                for part in digitParts(in: token.normalizedText) {
                    let cover = coverRange(of: part, in: token, owner: obs.text)
                    let isProtected = (allObsProtectedRanges[token.obsIndex] ?? []).contains(where: { overlaps($0, cover) })
                    if part.digits.count >= 12 {
                        maskDigits(lineIdx, tIdx, part, rule: .digitsGe12)
                        if (12...15).contains(part.digits.count) {
                            maskAdjacentCardFourDigitBlock(lineIdx: lineIdx, spanFirst: tIdx, spanLast: tIdx, spanDigits: part.digits.count)
                        }
                        continue
                    }

                    if isProtected { continue }

                    if (8...11).contains(part.digits.count) {
                        if part.digits.first == 0 && (10...11).contains(part.digits.count) {
                            maskDigits(lineIdx, tIdx, part, rule: .digitsLeadingZero10To11)
                        } else if isItem && tIdx != rightmostPriceIdx {
                            continue
                        } else {
                            maskDigits(lineIdx, tIdx, part, rule: .digits8To11)
                        }
                    }
                }
            }
        }

        // 1D barcode HRI tokens: cover numeric/framed HRI tokens adjacent to horizontal or vertical 1D barcodes
        // (including JAN-13 leading digits printed just outside the left guard bar).
        if !linearBarcodes.isEmpty {
            for lineIdx in visualLines.indices {
                let line = visualLines[lineIdx]
                for (tIdx, token) in line.tokens.enumerated() {
                    if maskedTokenIndices.contains(TokenID(line: lineIdx, token: tIdx)) { continue }
                    if (allObsRegRanges[token.obsIndex] ?? []).contains(where: { overlaps($0, token.rawRange) }) { continue }
                    if (allObsProtectedRanges[token.obsIndex] ?? []).contains(where: { overlaps($0, token.rawRange) }) { continue }
                    guard isBarcodeHRIToken(token.normalizedText) else { continue }
                    let lineHeight = max(line.height, token.rect.height)
                    let nearBarcode = linearBarcodes.contains { barcode in
                        if barcode.width * width >= barcode.height * height {
                            let horizMargin = 0.08 * barcode.width
                            let horizOverlap = min(barcode.maxX + horizMargin, token.rect.maxX) - max(barcode.minX - horizMargin, token.rect.minX)
                            guard horizOverlap > 0 else { return false }
                            let verticalGap = max(0, max(barcode.minY - token.rect.maxY, token.rect.minY - barcode.maxY))
                            return verticalGap <= 1.5 * lineHeight
                        } else {
                            let vertMargin = 0.08 * barcode.height
                            let vertOverlap = min(barcode.maxY + vertMargin, token.rect.maxY) - max(barcode.minY - vertMargin, token.rect.minY)
                            guard vertOverlap > 0 else { return false }
                            let horizGapPx = max(0, max(barcode.minX - token.rect.maxX, token.rect.minX - barcode.maxX)) * width
                            let charSizePx = max(token.rect.width * width, lineHeight * height)
                            return horizGapPx <= 1.5 * charSizePx
                        }
                    }
                    if nearBarcode {
                        maskToken(lineIdx, tIdx, rule: .barcodeDigits)
                    }
                }
            }
        }

        // Footer band: from the first total line with an amount, everything after it is hidden, except what the receipt needs
        // and what a rule can tell from a number worth hiding. A receipt with no such total line keeps the detection above as it is.
        let keptLines = footerBand ? footerKeptLines(in: visualLines) : []
        if let total = keptLines.min() {
            let paymentStart = footerPaymentStart(before: total, in: visualLines)
            let above = 0..<(paymentStart ?? total)
            var dateSpansByObservation: [Int: (norm: String, spans: [NSRange])] = [:]
            func isDateToken(_ token: Token) -> Bool {
                let text = observations[token.obsIndex].text
                let entry: (norm: String, spans: [NSRange])
                if let cached = dateSpansByObservation[token.obsIndex] {
                    entry = cached
                } else {
                    let norm = normalized(text)
                    entry = (norm, norm.utf16.count == text.utf16.count ? footerDateSpans(in: norm) : [])
                    dateSpansByObservation[token.obsIndex] = entry
                }
                return footerTokenIsDate(token, in: text, norm: entry.norm, spans: entry.spans)
            }
            // Only what the lines above did not show is given back: a registration number or a date read at the top is the one.
            let restoresTax = !above.contains { footerTaxLine(visualLines[$0].fullNormalizedText) }
            var restoresRegistration = !above.contains { idx in
                visualLines[idx].tokens.contains { token in
                    (allObsRegRanges[token.obsIndex] ?? []).contains { overlaps($0, token.rawRange) }
                }
            }
            var restoresDate = !above.contains { idx in visualLines[idx].tokens.contains { isDateToken($0) } }
            for lineIdx in (paymentStart ?? (total + 1))..<visualLines.count where !keptLines.contains(lineIdx) {
                let line = visualLines[lineIdx]
                if footerTotalOnlyLine(line.fullNormalizedText) { continue }
                if restoresTax && footerTaxLine(line.fullNormalizedText) { continue }
                let registrationTokens = restoresRegistration ? footerRegistrationTokens(in: line, keptRanges: allObsRegRanges) : []
                if !registrationTokens.isEmpty { restoresRegistration = false }
                var run: [Int] = []
                func maskRun() {
                    defer { run = [] }
                    let rect = run.reduce(CGRect.null) { $0.union(line.tokens[$1].rect) }
                    guard !rect.isNull else { return }
                    maskRect(lineIdx, rect, observationLine: obsUnion(for: lineIdx, tokenIndices: run), rule: .footerBand)
                    for tIdx in run { maskedTokenIndices.insert(TokenID(line: lineIdx, token: tIdx)) }
                }
                var lineHasDate = false
                for (tIdx, token) in line.tokens.enumerated() {
                    let isDate = restoresDate && isDateToken(token)
                    if isDate { lineHasDate = true }
                    if isDate || registrationTokens.contains(tIdx) {
                        maskRun()
                        continue
                    }
                    run.append(tIdx)
                }
                maskRun()
                if lineHasDate { restoresDate = false }
            }
        }

        // Collect protected regions (unmasked tokens) and 4-6 digit candidates for unrecognized masked-PAN prefix check
        var protectedRegions: [CGRect] = []
        var unmaskedDigitCandidates: [KMUnmaskedDigitCandidate] = []
        var tokenHeights: [CGFloat] = []
        for lineIdx in visualLines.indices {
            let line = visualLines[lineIdx]
            for (tIdx, token) in line.tokens.enumerated() {
                tokenHeights.append(token.rect.height)
                if maskedTokenIndices.contains(TokenID(line: lineIdx, token: tIdx)) { continue }
                protectedRegions.append(token.rect)

                let isReg = (allObsRegRanges[token.obsIndex] ?? []).contains(where: { overlaps($0, token.rawRange) })
                let isProtected = (allObsProtectedRanges[token.obsIndex] ?? []).contains(where: { overlaps($0, token.rawRange) })
                if !isReg && !isProtected,
                   token.normalizedText.range(of: #"^[*＊Xx●•・·○◎■□◦°※+=~_.'"^\-]{0,3}\d{4,6}$"#, options: .regularExpression) != nil {
                    let leftLimit = line.tokens
                        .filter {
                            $0.rect.maxX <= token.rect.minX + 0.005
                                && $0.normalizedText.contains(where: { $0.isLetter || $0.isNumber })
                        }
                        .map(\.rect.maxX)
                        .max() ?? 0
                    unmaskedDigitCandidates.append(KMUnmaskedDigitCandidate(
                        rect: token.rect,
                        lineMinXLimit: leftLimit,
                        observationBox: observations[token.obsIndex].boundingBox
                    ))
                }
            }
        }

        let sortedHeights = tokenHeights.sorted()
        let medianCharHeight = sortedHeights.isEmpty ? nil : sortedHeights[sortedHeights.count / 2]

        let lines = maskedLineIndices.sorted().map { idx -> CGRect in
            visualLines[idx].tokens.reduce(CGRect.null) { $0.union($1.rect) }
        }
        let lineTexts = visualLines.map(\.fullNormalizedText)
        return KMRedactionDetection(
            regions: regions,
            regionObservationLines: regionObservationLines,
            lines: lines,
            protectedRegions: protectedRegions + partialRemainders,
            unmaskedDigitCandidates: unmaskedDigitCandidates,
            medianCharHeight: medianCharHeight,
            lineTexts: lineTexts,
            regionRules: regionRules,
            regionTexts: regionTexts
        )
    }

    // MARK: - Footer band

    private static func footerRegex(_ pattern: String) -> NSRegularExpression {
        // Only constants below are compiled here, so a bad pattern fails the unit tests and never a receipt.
        try! NSRegularExpression(pattern: pattern)
    }

    private static func footerMatches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func footerRemoving(_ regex: NSRegularExpression, from text: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
    }

    /// A total line's keyword. Sub-totals and counts ("合計点数") are not the total.
    private static let footerTotalRegex = footerRegex(#"(?i)(?<![A-Z])(?<!SUB )(?<!SUB)TOTAL(?![A-Z])|合計(?!点|数|個)|買上計"#)
    private static let footerSubtotalRegex = footerRegex(#"(?i)小計|SUB\s*TOTAL"#)
    /// Tender and change keywords that must stay readable even when a sensitive label sits on the same line.
    private static let labelLineProtectedTenderRegex = footerRegex(#"(?i)お預り|お預かり|預り金|お釣|おつり|(?<![A-Z])CHANGE(?![A-Z])"#)
    /// Tax breakdown keywords that must stay readable even when a sensitive label shares the same visual line.
    private static let labelLineProtectedTaxRegex = footerRegex(#"(?i)外税|内税|消費税|対象計|対象額|軽減税率|(?:\d{1,2}%対象)"#)
    /// Money in the shapes the protected patterns know. A bare digit run is not money here: a barcode's digits beside "合計" would pass.
    private static let footerMoneySource = #"[¥￥\\]\s*-?\d[\d,]*|-?\d[\d,]*\s*円|\d{1,3}(?:,\d{3})+"#
    private static let footerMoneyRegex = footerRegex(footerMoneySource)
    private static let footerMoneyOnlyRegex = footerRegex("^(?:" + footerMoneySource + ")$")
    private static let footerDigitRegex = footerRegex(#"\d"#)
    /// A payment, point or member word that opens a line. Words that also name goods (a bare "カード", "会員") are left out.
    private static let footerPaymentRegex = footerRegex(
        #"(?i)^[^\p{L}\p{N}]*(?:お預り|お預かり|預り金|クレジット|ポイント|会員(?:番号|No|ID)|カード(?:番号|No|利用|ご利用)|お客様番号|お支払|支払|電子マネー|(?:CREDIT|CARD|POINT)(?![A-Z]))"#
    )

    private static let footerTaxKeywordRegex = footerRegex("税|対象")
    /// A tax line's amount: money or a rate, with at most one mark (※, *) right after it.
    private static let footerTaxAmountRegex = footerRegex("(?:" + footerMoneySource + #"|\d{1,2}(?:\.\d+)?\s*%)[※＊*]?"#)
    private static let footerTaxWordRegex = footerRegex(#"消費税等?|税率|税込|税抜|非課税|課税|免税|外税|内税|税額|対象計|対象額|対象|標準|軽減"#)
    private static let footerTaxFillerRegex = footerRegex(#"[\s()（）:：・内外計額率軽標税]"#)

    /// The words that label a registration number, from the labels the registration rule uses, and the marks around the number.
    private static let footerRegistrationLabelRegex = footerRegex(
        "(?:" + registrationLabels.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|") + ")(?:発行事業者)?|[()（）:：#]"
    )
    private static let footerRegistrationNumberRegex = footerRegex(#"^[A-Za-z]?[\d-]+$"#)

    private static let footerSeparatorRegex = footerRegex(#"[/.-]"#)
    private static let footerTrailingTimeRegex = footerRegex(#"^\d{1,2}:\d{2}(?::\d{2})?$"#)
    /// The date patterns of `dateTimeSources`, compiled once.
    private static let footerDateSources: [(expression: NSRegularExpression, checks: [(group: Int, values: ClosedRange<Int>)], yearGroup: Int?)] =
        dateTimeSources.compactMap { source -> (expression: NSRegularExpression, checks: [(group: Int, values: ClosedRange<Int>)], yearGroup: Int?)? in
            guard source.isDate, let expression = try? NSRegularExpression(pattern: source.pattern) else { return nil }
            return (expression, source.checks, source.yearGroup)
        }

    private static func footerTotalKeyword(_ text: String) -> Bool {
        let compact = text.filter { !$0.isWhitespace }
        return footerMatches(footerTotalRegex, text) || footerMatches(footerTotalRegex, compact)
    }

    private static func footerTotalLine(_ text: String) -> Bool {
        footerTotalKeyword(text) && footerMatches(footerMoneyRegex, text)
    }

    /// An amount alone on a line: some receipts print it under its "合計" word, and Vision then reads two lines.
    private static func footerMoneyOnlyLine(_ text: String) -> Bool {
        footerMatches(footerMoneyOnlyRegex, text.trimmingCharacters(in: .whitespaces))
    }

    /// The lines that stay readable: every total line (a receipt may print 税抜合計 and then 税込合計, and the second is the one it
    /// charged), and the amount of a total word that has it alone on the line below.
    private static func footerKeptLines(in lines: [VisualLine]) -> Set<Int> {
        var kept = Set<Int>()
        for idx in lines.indices {
            let text = lines[idx].fullNormalizedText
            if footerTotalLine(text) {
                kept.insert(idx)
            } else if footerTotalKeyword(text), idx + 1 < lines.count, footerMoneyOnlyLine(lines[idx + 1].fullNormalizedText) {
                kept.insert(idx)
                kept.insert(idx + 1)
            }
        }
        return kept
    }

    /// A total word, with the words that qualify it ("税込合計", "お買上合計"). A count ("合計点数") leaves its own word
    /// behind and so is not a total line. A sub-total is not one: it stays in the band, as the band's start counts it.
    private static let footerTotalWordRegex = footerRegex(
        #"(?i)(?:(?:お?買上げ?|お買い上げ|総|税込|税抜|税別|外税|内税)\s*)?合\s*計|お?買上計|(?:GRAND\s*)?(?<![A-Z])(?<!SUB )(?<!SUB)TOTAL(?![A-Z])"#
    )
    /// What may stand beside a total word and its amount: the qualifier in brackets, a colon, a mark after the amount.
    private static let footerTotalFillerRegex = footerRegex(#"税込|税抜|税別|[\s()（）:：・※＊*]"#)
    /// An amount of a total line: money, or a bare number of up to seven digits that no digit, comma or dot runs on from. A longer
    /// run is a barcode or a card number and is not an amount.
    private static let footerTotalAmountRegex = footerRegex(footerMoneySource + #"|(?<![\d,.\-])\d{1,7}(?![\d,.])"#)

    /// A line whose whole content is a total word and one amount, and nothing else. Unlike the line that opens the band, a bare
    /// number is an amount here, since the word beside it says what it is. A line with a second number of any kind is not one.
    private static func footerTotalOnlyLine(_ text: String) -> Bool {
        guard footerMatches(footerTotalWordRegex, text) else { return false }
        let range = NSRange(text.startIndex..., in: text)
        guard footerTotalAmountRegex.numberOfMatches(in: text, range: range) == 1 else { return false }
        let rest = footerRemoving(footerTotalFillerRegex, from: footerRemoving(footerTotalWordRegex, from: footerRemoving(footerTotalAmountRegex, from: text)))
        return rest.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// A payment, point or member line needs a digit: a header's "ポイントカードをお持ちの方" is not one.
    private static func footerPaymentLine(_ text: String) -> Bool {
        let compact = text.filter { !$0.isWhitespace }
        return footerMatches(footerDigitRegex, text)
            && (footerMatches(footerPaymentRegex, text) || footerMatches(footerPaymentRegex, compact))
    }

    /// Where the band starts above the total: the payment, point or member lines that sit right above it, a sub-total line allowed
    /// between them. A payment word further up may be in goods or a header, and a band from there would hide the items.
    private static func footerPaymentStart(before total: Int, in lines: [VisualLine]) -> Int? {
        var start: Int?
        var idx = total - 1
        while idx >= 0 {
            let text = lines[idx].fullNormalizedText
            if footerPaymentLine(text) {
                start = idx
            } else if !(footerMatches(footerSubtotalRegex, text) || footerMatches(footerSubtotalRegex, text.filter { !$0.isWhitespace })) {
                break
            }
            idx -= 1
        }
        return start
    }

    /// A tax breakdown line whose whole content is tax words, rates and amounts. A line with any other number, or with no amount
    /// at all, is not one.
    private static func footerTaxLine(_ text: String) -> Bool {
        guard footerMatches(footerTaxKeywordRegex, text), footerMatches(footerTaxAmountRegex, text) else { return false }
        let rest = footerRemoving(footerTaxFillerRegex, from: footerRemoving(footerTaxWordRegex, from: footerRemoving(footerTaxAmountRegex, from: text)))
        return rest.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The tokens of a line to give back as its registration number: the number (the one the registration rule keeps, a misread `T`
    /// included) and its label, when no other number is on the line. A company name beside them is not given back.
    private static func footerRegistrationTokens(in line: VisualLine, keptRanges: [Int: [Range<String.Index>]]) -> Set<Int> {
        var number = Set<Int>()
        var label = Set<Int>()
        for (idx, token) in line.tokens.enumerated() {
            let core = footerRemoving(footerRegistrationLabelRegex, from: token.normalizedText).trimmingCharacters(in: .whitespaces)
            if (keptRanges[token.obsIndex] ?? []).contains(where: { overlaps($0, token.rawRange) }) {
                guard footerMatches(footerRegistrationNumberRegex, core) else { return [] }
                number.insert(idx)
            } else if core.isEmpty {
                label.insert(idx)
            } else if core.contains(where: \.isNumber) {
                return []
            }
        }
        return number.isEmpty ? [] : number.union(label)
    }

    /// A year is two digits, or four digits of 19xx or 20xx; the separators of one date are all the same character.
    private static func footerDateSpans(in text: String) -> [NSRange] {
        let whole = NSRange(text.startIndex..., in: text)
        let owner = text as NSString
        var spans: [NSRange] = []
        for source in footerDateSources {
            for match in source.expression.matches(in: text, range: whole) where groupsInRange(match, source.checks, in: text) {
                if let yearGroup = source.yearGroup {
                    let year = match.range(at: yearGroup)
                    guard year.location != NSNotFound else { continue }
                    let digits = owner.substring(with: year)
                    guard digits.count == 2 || (digits.count == 4 && (digits.hasPrefix("19") || digits.hasPrefix("20"))) else { continue }
                }
                let matched = owner.substring(with: match.range) as NSString
                let separators = footerSeparatorRegex.matches(in: matched as String, range: NSRange(location: 0, length: matched.length))
                    .map { matched.substring(with: $0.range) }
                guard Set(separators).count <= 1 else { continue }
                spans.append(match.range)
            }
        }
        return spans
    }

    /// Whether `token`, a word of `text`, is a date (`norm` is the text normalized and `spans` the dates in it) or a date with a time
    /// written right against it ("2026-12-0118:02"), which is no more sensitive than the date.
    private static func footerTokenIsDate(_ token: Token, in text: String, norm: String, spans: [NSRange]) -> Bool {
        let range = NSRange(token.rawRange, in: text)
        let tokenEnd = range.location + range.length
        return spans.contains { span in
            let spanEnd = span.location + span.length
            guard span.location <= range.location, range.location < spanEnd else { return false }
            if tokenEnd <= spanEnd { return true }
            let rest = (norm as NSString).substring(with: NSRange(location: spanEnd, length: tokenEnd - spanEnd))
            return footerMatches(footerTrailingTimeRegex, rest)
        }
    }

    // MARK: - Helpers

    private struct TokenID: Hashable {
        let line: Int
        let token: Int
    }

    private static func suffixRange(of tokenRange: Range<String.Index>, in text: String, count: Int) -> Range<String.Index>? {
        guard count > 0,
              let start = text.index(tokenRange.upperBound, offsetBy: -count, limitedBy: tokenRange.lowerBound) else {
            return nil
        }
        return start..<tokenRange.upperBound
    }

    private static func assembleVisualLines(
        _ observations: [KMOCRLineObservation],
        imageWidth: CGFloat,
        imageHeight: CGFloat
    ) -> [VisualLine] {
        let indexed = observations.enumerated().sorted { $0.element.boundingBox.midY > $1.element.boundingBox.midY }
        var groups: [[(offset: Int, element: KMOCRLineObservation)]] = []
        for item in indexed {
            let box = item.element.boundingBox
            if var last = groups.last {
                let lineMinY = last.map { $0.element.boundingBox.minY }.min() ?? box.minY
                let lineMaxY = last.map { $0.element.boundingBox.maxY }.max() ?? box.maxY
                let lineHeight = max(0.0001, lineMaxY - lineMinY)
                let lineMidY = (lineMinY + lineMaxY) * 0.5
                let overlap = min(lineMaxY, box.maxY) - max(lineMinY, box.minY)
                if overlap >= 0.35 * min(lineHeight, box.height) || abs(box.midY - lineMidY) <= 0.45 * max(lineHeight, box.height) {
                    last.append(item)
                    groups[groups.count - 1] = last
                    continue
                }
            }
            groups.append([item])
        }

        return groups.compactMap { group in
            let sorted = group.sorted { $0.element.boundingBox.minX < $1.element.boundingBox.minX }
            var tokens: [Token] = []
            for (obsIdx, obs) in sorted {
                let obsBox = obs.boundingBox
                let obsNorm = normalized(obs.text)
                let canSliceNorm = obsNorm.utf16.count == obs.text.utf16.count
                let totalLen = max(1, obs.text.count)
                var cursor = obs.text.startIndex
                while cursor < obs.text.endIndex {
                    while cursor < obs.text.endIndex && obs.text[cursor].isWhitespace {
                        cursor = obs.text.index(after: cursor)
                    }
                    guard cursor < obs.text.endIndex else { break }
                    var end = cursor
                    while end < obs.text.endIndex && !obs.text[end].isWhitespace {
                        end = obs.text.index(after: end)
                    }
                    let range = cursor..<end
                    let raw = String(obs.text[range])
                    let rect = obs.boxForRange(range) ?? {
                        let startFrac = CGFloat(obs.text.distance(from: obs.text.startIndex, to: cursor)) / CGFloat(totalLen)
                        let endFrac = CGFloat(obs.text.distance(from: obs.text.startIndex, to: end)) / CGFloat(totalLen)
                        return CGRect(
                            x: obsBox.minX + obsBox.width * startFrac,
                            y: obsBox.minY,
                            width: max(0.001, obsBox.width * (endFrac - startFrac)),
                            height: obsBox.height
                        )
                    }()
                    // Slice from the whole-observation normalized string so spaced Unicode hyphens (e.g. "4111 − 1111") see their flanking digits.
                    let tokenNorm: String
                    if canSliceNorm {
                        let startOff = range.lowerBound.utf16Offset(in: obs.text)
                        let endOff = range.upperBound.utf16Offset(in: obs.text)
                        let ns = String.Index(utf16Offset: startOff, in: obsNorm)
                        let ne = String.Index(utf16Offset: endOff, in: obsNorm)
                        tokenNorm = String(obsNorm[ns..<ne])
                    } else {
                        tokenNorm = normalized(raw)
                    }
                    tokens.append(Token(
                        obsIndex: obsIdx,
                        rawText: raw,
                        normalizedText: tokenNorm,
                        rawRange: range,
                        rect: rect,
                        isColumnBreakBefore: false
                    ))
                    cursor = end
                }
            }
            guard !tokens.isEmpty else { return nil }
            for i in 1..<tokens.count {
                let gapPx = (tokens[i].rect.minX - tokens[i - 1].rect.maxX) * imageWidth
                let charHeightPx = max(tokens[i - 1].rect.height, tokens[i].rect.height) * imageHeight
                tokens[i].isColumnBreakBefore = gapPx > 1.35 * charHeightPx
            }
            let minY = tokens.map(\.rect.minY).min() ?? 0
            let maxY = tokens.map(\.rect.maxY).max() ?? 0
            return VisualLine(tokens: tokens, minY: minY, maxY: maxY)
        }
    }

    private static func tokenizeSingleLine(_ raw: String, normalizedText: String) -> [Token] {
        var tokens: [Token] = []
        var cursor = raw.startIndex
        var prevSpaces = 0
        let total = max(1, raw.count)
        while cursor < raw.endIndex {
            prevSpaces = 0
            while cursor < raw.endIndex && raw[cursor].isWhitespace {
                prevSpaces += (raw[cursor] == "\t" ? 2 : 1)
                cursor = raw.index(after: cursor)
            }
            guard cursor < raw.endIndex else { break }
            var end = cursor
            while end < raw.endIndex && !raw[end].isWhitespace {
                end = raw.index(after: end)
            }
            let range = cursor..<end
            let slice = String(raw[range])
            let normSlice: String
            if normalizedText.utf16.count == raw.utf16.count {
                let startOff = range.lowerBound.utf16Offset(in: raw)
                let endOff = range.upperBound.utf16Offset(in: raw)
                normSlice = String(normalizedText[String.Index(utf16Offset: startOff, in: normalizedText)..<String.Index(utf16Offset: endOff, in: normalizedText)])
            } else {
                normSlice = normalized(slice)
            }
            let startFrac = CGFloat(raw.distance(from: raw.startIndex, to: cursor)) / CGFloat(total)
            let endFrac = CGFloat(raw.distance(from: raw.startIndex, to: end)) / CGFloat(total)
            let rect = CGRect(x: startFrac, y: 0, width: max(0.001, endFrac - startFrac), height: 1)
            tokens.append(Token(
                obsIndex: 0,
                rawText: slice,
                normalizedText: normSlice,
                rawRange: range,
                rect: rect,
                isColumnBreakBefore: !tokens.isEmpty && prevSpaces >= 2
            ))
            cursor = end
        }
        return tokens
    }

    private static func findLabels(in line: VisualLine) -> [LabelMatch] {
        var result: [LabelMatch] = []
        let tokens = line.tokens
        var i = 0
        while i < tokens.count {
            // A label that is already complete in one word ("会員番号:1234") must not be joined with the next word: the join
            // would make the value look like a longer remainder and the whole label would be skipped. Only a label that
            // itself spans two words ("Member ID", "Card No.", or OCR-split "カード 番号") is matched on the pair.
            if i + 1 < tokens.count && matchLabelPrefix(tokens[i].normalizedText) == nil {
                let pair = tokens[i].normalizedText + " " + tokens[i + 1].normalizedText
                if !tokens[i + 1].isColumnBreakBefore || pair.range(of: "^" + labelLeadingDecor + anyLabelBodyPattern + labelSeparator, options: [.regularExpression, .caseInsensitive]) != nil,
                   let match = matchLabelPrefix(pair) {
                    result.append(LabelMatch(
                        labelTokenStart: i,
                        labelTokenEnd: i + 1,
                        inlineRemainderCount: match.remainderCount,
                        isExpiry: match.isExpiry,
                        isExplicitLabelLineTarget: match.isExplicitLabelLineTarget,
                        labelRect: tokens[i].rect.union(tokens[i + 1].rect)
                    ))
                    i += 2
                    continue
                }
            }
            if let match = matchLabelPrefix(tokens[i].normalizedText) {
                result.append(LabelMatch(
                    labelTokenStart: i,
                    labelTokenEnd: i,
                    inlineRemainderCount: match.remainderCount,
                    isExpiry: match.isExpiry,
                    isExplicitLabelLineTarget: match.isExplicitLabelLineTarget,
                    labelRect: tokens[i].rect
                ))
            }
            i += 1
        }
        return result
    }

    private static func matchLabelPrefix(_ text: String) -> (isExpiry: Bool, isExplicitLabelLineTarget: Bool, remainderCount: Int)? {
        let pattern = "^" + labelLeadingDecor + anyLabelBodyPattern + labelSeparator
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else {
            return nil
        }
        let matchedPrefix = String(text[range])
        let isExpiry = matchedPrefix.range(of: singleTokenExpiryLabelPattern, options: [.regularExpression, .caseInsensitive]) != nil
        let isExplicitLabelLineTarget = matchedPrefix.range(
            of: "^" + labelLeadingDecor + explicitLabelLineBodyPattern,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
        let remainderCount = text.distance(from: range.upperBound, to: text.endIndex)
        return (isExpiry, isExplicitLabelLineTarget, remainderCount)
    }

    private static let digitGroupPattern = #"^\(?\d+(?:-\d+)*(?:\)(?:-\d+)*)?$"#

    /// Index of the last digit-only word that continues a value without a column break ("会員番号:1234 5678").
    private static func trailingDigitGroupEnd(in tokens: [Token], after valueIdx: Int) -> Int {
        var end = valueIdx
        while end + 1 < tokens.count, !tokens[end + 1].isColumnBreakBefore {
            let nextText = tokens[end + 1].normalizedText
            if isHyphenToken(nextText),
               end + 2 < tokens.count,
               !tokens[end + 2].isColumnBreakBefore,
               applyLookalikesIfNumericHeavy(tokens[end + 2].normalizedText).range(of: digitGroupPattern, options: .regularExpression) != nil {
                end += 2
                continue
            }
            if applyLookalikesIfNumericHeavy(nextText).range(of: digitGroupPattern, options: .regularExpression) != nil {
                end += 1
                continue
            }
            break
        }
        return end
    }

    private static func digitGroupLength(of token: Token) -> Int? {
        let trimmed = token.normalizedText.trimmingCharacters(in: CharacterSet(charactersIn: ":：#()[]【】「」・.,"))
        let text = applyLookalikesIfNumericHeavy(trimmed)
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return text.count
    }

    /// Narrow on purpose: this is the shape membership numbers are printed in. Dates (4-2-2), amounts (3-3-3) and 5-4 groupings
    /// would mask fields the receipt must keep, and 12 digits or more are the card-format rule's to judge.
    private static func isSpacedDigitNumber(_ lengths: [Int]) -> Bool {
        guard (2...3).contains(lengths.count), lengths[0] == 4, lengths[1] == 4 else { return false }
        return lengths.count == 2 || (1...3).contains(lengths[2])
    }

    /// Only a whole run counts: a part of a longer run of groups belongs to some other number, and masking it would cut that number.
    private static func spacedDigitGroupRuns(
        in tokens: [Token],
        imageSize: CGSize? = nil,
        isEligible: (Int) -> Bool
    ) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var start = 0
        while start < tokens.count {
            guard isEligible(start), let first = digitGroupLength(of: tokens[start]) else {
                start += 1
                continue
            }
            var lengths = [first]
            var end = start + 1
            while end < tokens.count,
                  isEligible(end),
                  let length = digitGroupLength(of: tokens[end]) {
                if let size = imageSize {
                    let gapPx = (tokens[end].rect.minX - tokens[end - 1].rect.maxX) * size.width
                    let charH = max(tokens[end - 1].rect.height, tokens[end].rect.height) * size.height
                    if gapPx > 2.5 * charH { break }
                } else if tokens[end].isColumnBreakBefore {
                    break
                }
                lengths.append(length)
                end += 1
            }
            if isSpacedDigitNumber(lengths) { runs.append(start..<end) }
            start = end
        }
        return runs
    }

    /// A label value ends where the digit groups stop; an expiry stays a single word.
    private static func valueEnd(in tokens: [Token], after valueIdx: Int, isExpiry: Bool) -> Int {
        isExpiry ? valueIdx : trailingDigitGroupEnd(in: tokens, after: valueIdx)
    }

    private static func firstValueTokenIndex(in line: VisualLine, after labelEnd: Int, isExpiry: Bool) -> Int? {
        var idx = labelEnd + 1
        while idx < line.tokens.count {
            let tok = line.tokens[idx].normalizedText
            if tok.allSatisfy({ $0 == ":" || $0 == "#" || $0 == "-" }) {
                idx += 1
                continue
            }
            return isValidLabelValue(tok, isExpiry: isExpiry) ? idx : nil
        }
        return nil
    }

    private static func overlappingFirstValueTokenIndex(
        in line: VisualLine,
        labelRect: CGRect,
        isExpiry: Bool,
        allowMaskOnly: Bool = false
    ) -> Int? {
        for (idx, tok) in line.tokens.enumerated() {
            let overlap = min(labelRect.maxX, tok.rect.maxX) - max(labelRect.minX, tok.rect.minX)
            if overlap > 0 || abs(tok.rect.minX - labelRect.minX) <= max(labelRect.width, 0.05) {
                let text = tok.normalizedText
                if text.allSatisfy({ $0 == ":" || $0 == "#" || $0 == "-" || $0 == "・" }) {
                    continue
                }
                if isValidLabelValue(text, isExpiry: isExpiry) || (allowMaskOnly && isLabelLineValueToken(text)) {
                    return idx
                }
                return nil
            }
        }
        return nil
    }

    private static func isValidLabelValue(_ text: String, isExpiry: Bool) -> Bool {
        if text.isEmpty { return false }
        if text.contains("¥") || text.contains("￥") || text.contains("\\") || text.hasSuffix("円") {
            return false
        }
        if !isExpiry && isDateLike(text) {
            return false
        }
        return text.contains(where: { $0.isNumber || $0 == "*" || $0 == "●" || $0 == "•" })
    }

    // Separate from isValidLabelValue so X/x-only PAN mask blocks qualify for whole-line masking without absorbing brand words like "VISA" or "AMEX".
    private static func isLabelLineValueToken(_ text: String) -> Bool {
        if text.isEmpty { return false }
        if text.contains("¥") || text.contains("￥") || text.contains("\\") || text.hasSuffix("円") {
            return false
        }
        if text.contains(where: { $0.isNumber || $0 == "*" || $0 == "＊" || $0 == "●" || $0 == "•" || $0 == "×" || $0 == "∗" || $0 == "※" || $0 == "○" || $0 == "◎" || $0 == "■" || $0 == "□" }) {
            return true
        }
        return text.contains(where: { $0 == "X" || $0 == "x" })
            && text.allSatisfy { $0 == "X" || $0 == "x" || $0 == "*" || $0 == "＊" || $0 == "●" || $0 == "•" || $0 == "×" || $0 == "∗" || $0 == "-" || $0 == "#" }
    }

    private static let labelLineContextWordPattern = #"(?i)^(?:visa|mastercard|master|jcb|amex|diners|discover|unionpay|銀聯|クレジット|ic|一括|分割|リボ)$"#

    private static func isLabelLineContextOrSymbolToken(_ text: String) -> Bool {
        if isLabelAnnotationOrSymbolRemainder(text) { return true }
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "()[]【】「」『』〔〕:：・-"))
        return !trimmed.isEmpty && trimmed.range(of: labelLineContextWordPattern, options: .regularExpression) != nil
    }

    private static func isLabelAnnotationOrSymbolRemainder(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let closingBracket: [Character: Character] = [
            "(": ")", "[": "]", "【": "】", "「": "」", "『": "』", "〔": "〕",
        ]
        var expectedClose: Character?
        for ch in text {
            if let close = expectedClose {
                if ch == close { expectedClose = nil }
                continue
            }
            if let close = closingBracket[ch] {
                expectedClose = close
                continue
            }
            if ch.isLetter || ch.isNumber {
                return false
            }
        }
        return expectedClose == nil
    }

    private static func isDateLike(_ text: String) -> Bool {
        let spans = dateTimeSpans(in: text)
        return spans.contains { span in
            span.lowerBound == text.startIndex && span.upperBound == text.endIndex
        }
    }

    /// A match from `priorityOneRanges`, with the rule that found it.
    private struct RuleMatch {
        let rule: KMRedactionRule
        let range: Range<String.Index>
    }

    private static func priorityOneRanges(
        in raw: String,
        normalized norm: String,
        tokens: [Token],
        includeTokenSpans: Bool
    ) -> [RuleMatch] {
        var result: [RuleMatch] = []

        let textPatterns: [(KMRedactionRule, String)] = [
            (.url, urlPattern),
            (.email, emailPattern),
            (.postal, postalPattern),
            (.maskedPanText, maskedPanSinglePattern),
        ]
        for (rule, pattern) in textPatterns {
            for r in matches(pattern, in: norm) {
                let widened = rule == .postal ? digitLikeRun(r, in: norm) : r
                if let sr = Range(widened, in: raw) { result.append(RuleMatch(rule: rule, range: sr)) }
            }
        }

        if let regex = try? NSRegularExpression(pattern: postalSymbolPattern) {
            for m in regex.matches(in: norm, range: NSRange(norm.startIndex..., in: norm)) {
                if let sr = Range(m.range(at: 1), in: raw) { result.append(RuleMatch(rule: .postalSymbol, range: sr)) }
            }
        }

        if let regex = try? NSRegularExpression(pattern: brandInlinePattern, options: [.caseInsensitive]) {
            for m in regex.matches(in: norm, range: NSRange(norm.startIndex..., in: norm)) {
                if let sr = Range(m.range(at: 1), in: raw) { result.append(RuleMatch(rule: .brandInline, range: sr)) }
            }
        }

        if let regex = try? NSRegularExpression(pattern: namePattern) {
            for m in regex.matches(in: norm, range: NSRange(norm.startIndex..., in: norm)) {
                guard let nameRangeNorm = Range(m.range(at: 1), in: norm),
                      let honorificRangeNorm = Range(m.range(at: 2), in: norm),
                      let nameRangeRaw = Range(m.range(at: 1), in: raw) else { continue }
                let nameText = String(norm[nameRangeNorm])
                let lastWord = nameText.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? nameText
                let combined = lastWord + String(norm[honorificRangeNorm])
                if excludedHonorifics.contains(combined) { continue }
                result.append(RuleMatch(rule: .personName, range: nameRangeRaw))
            }
        }

        if includeTokenSpans {
            for span in maskedPanTokenSpans(in: tokens) {
                if let first = span.first, let last = span.last {
                    result.append(RuleMatch(rule: .maskedPanTokens, range: tokens[first].rawRange.lowerBound..<tokens[last].rawRange.upperBound))
                }
            }
            for tIdx in brandLast4TokenIndices(in: tokens) {
                result.append(RuleMatch(rule: .brandLast4, range: tokens[tIdx].rawRange))
            }
            for span in cardFormatSpans(in: tokens, imageWidth: 1000, imageHeight: 40) {
                if let first = span.first, let last = span.last {
                    result.append(RuleMatch(rule: .cardFormat, range: tokens[first].rawRange.lowerBound..<tokens[last].rawRange.upperBound))
                }
            }
        }

        return result
    }

    /// A `priorityOneRanges` match that falls inside one observation of a line, found by reading the whole line as one text.
    private struct LineTextMatch {
        let obsIndex: Int
        let rule: KMRedactionRule
        let range: Range<String.Index>
    }

    /// The rules that read a value Vision may have cut in two, and only the number rules: a card number and a brand with its
    /// last four digits are read across the line by the token rules already, and joined text made them take the dots and bullets
    /// of a decoration for a card number (a date lost its box). A name, an email and a URL stay per observation, because a
    /// joined name masked words that are not one on a transport receipt (Issue #548).
    private static let lineJoinedRules: Set<KMRedactionRule> = [.postal, .postalSymbol]

    /// The pieces of a line join with nothing between them when they touch, a space across a word gap and a line break across
    /// a column gap, so a value can run from one piece into the next but never across columns.
    private static func lineTextMatches(
        of line: VisualLine,
        observations: [KMOCRLineObservation],
        imageWidth: CGFloat,
        imageHeight: CGFloat
    ) -> [LineTextMatch] {
        var order: [Int] = []
        for token in line.tokens where !order.contains(token.obsIndex) { order.append(token.obsIndex) }
        guard order.count > 1 else { return [] }

        var joined = ""
        var segments: [(obsIndex: Int, lower: Int, upper: Int)] = []
        // The pieces are joined as read and normalized together, so a hyphen at the edge of one piece sees the digit in the next.
        var previousBox: CGRect?
        var previousText: String?
        for obsIdx in order {
            let obs = observations[obsIdx]
            if let previousBox {
                let gapPx = (obs.boundingBox.minX - previousBox.maxX) * imageWidth
                let charHeightPx = max(previousBox.height, obs.boundingBox.height) * imageHeight
                let maxJoinRatio: CGFloat = 1.35
                let alreadySpaced = (previousText?.last?.isWhitespace == true) || (obs.text.first?.isWhitespace == true)
                if gapPx <= 0.5 * charHeightPx || alreadySpaced {
                    joined += gapPx <= maxJoinRatio * charHeightPx ? "" : "\n"
                } else {
                    joined += gapPx <= maxJoinRatio * charHeightPx ? " " : "\n"
                }
            }
            previousBox = obs.boundingBox
            previousText = obs.text
            // A piece whose normalization changes its length cannot be mapped back; it is masked whole by its own pass.
            guard normalized(obs.text).utf16.count == obs.text.utf16.count else { joined += "\n"; continue }
            let lower = joined.utf16.count
            joined += obs.text
            segments.append((obsIdx, lower, joined.utf16.count))
        }
        guard segments.count > 1 else { return [] }

        var result: [LineTextMatch] = []
        for match in priorityOneRanges(in: joined, normalized: normalized(joined), tokens: [], includeTokenSpans: false)
        where lineJoinedRules.contains(match.rule) {
            let span = NSRange(match.range, in: joined)
            for segment in segments {
                let lower = max(span.location, segment.lower)
                let upper = min(span.location + span.length, segment.upper)
                guard lower < upper else { continue }
                let obs = observations[segment.obsIndex]
                let start = String.Index(utf16Offset: lower - segment.lower, in: obs.text)
                let end = String.Index(utf16Offset: upper - segment.lower, in: obs.text)
                result.append(LineTextMatch(obsIndex: segment.obsIndex, rule: match.rule, range: start..<end))
            }
        }
        return result
    }

    private static func maskedPanTokenSpans(in tokens: [Token]) -> [[Int]] {
        var spans: [[Int]] = []
        var i = 0
        while i < tokens.count {
            if isMaskGroupToken(tokens[i].normalizedText) {
                var j = i
                var maskChars = countMaskChars(tokens[i].normalizedText)
                var groupCount = 1
                while j + 1 < tokens.count && !tokens[j + 1].isColumnBreakBefore && isMaskGroupToken(tokens[j + 1].normalizedText) {
                    j += 1
                    maskChars += countMaskChars(tokens[j].normalizedText)
                    groupCount += 1
                }
                if j + 1 < tokens.count && !tokens[j + 1].isColumnBreakBefore {
                    let next = applyLookalikesIfNumericHeavy(tokens[j + 1].normalizedText)
                    if (maskChars >= 4 || groupCount >= 2),
                       next.range(of: #"^-?\d{4,6}$"#, options: .regularExpression) != nil {
                        var startIdx = i
                        // Include a leading BIN prefix (e.g. "4111" in "4111 **** **** 1234") when directly adjacent.
                        if startIdx > 0,
                           !tokens[startIdx].isColumnBreakBefore,
                           tokens[startIdx - 1].normalizedText.range(of: #"^\d{4,6}-?$"#, options: .regularExpression) != nil {
                            startIdx -= 1
                        }
                        spans.append(Array(startIdx...(j + 1)))
                        i = j + 2
                        continue
                    }
                }
            }
            i += 1
        }
        return spans
    }

    private static func twoLineSplitMaskedPanSpan(
        top: [Token],
        bottom: [Token],
        isBottomEligible: (Int) -> Bool
    ) -> (top: [Int], bottom: [Int])? {
        var topStart: Int?
        var topEnd = -1
        var maskChars = 0
        var groupCount = 0
        for idx in top.indices where isMaskGroupToken(top[idx].normalizedText) {
            if topStart == nil {
                topStart = idx
                topEnd = idx
                maskChars = countMaskChars(top[idx].normalizedText)
                groupCount = 1
            } else if idx == topEnd + 1 && !top[idx].isColumnBreakBefore {
                topEnd = idx
                maskChars += countMaskChars(top[idx].normalizedText)
                groupCount += 1
            }
        }
        guard var start = topStart, (maskChars >= 4 || groupCount >= 2) else { return nil }
        if start > 0,
           !top[start].isColumnBreakBefore,
           top[start - 1].normalizedText.range(of: #"^\d{4,6}-?$"#, options: .regularExpression) != nil {
            start -= 1
        }
        let topIndices = Array(start...topEnd)
        let topRect = topIndices.reduce(CGRect.null) { $0.union(top[$1].rect) }

        for idx in bottom.indices where isBottomEligible(idx) {
            let sub = applyLookalikesIfNumericHeavy(bottom[idx].normalizedText)
            guard sub.range(of: #"^\d{4,6}$"#, options: .regularExpression) != nil else { continue }
            var botIndices = [idx]
            var k = idx - 1
            while k >= 0 && !bottom[k + 1].isColumnBreakBefore && isMaskGroupToken(bottom[k].normalizedText) {
                botIndices.insert(k, at: 0)
                k -= 1
            }
            let botRect = botIndices.reduce(CGRect.null) { $0.union(bottom[$1].rect) }
            let overlap = min(topRect.maxX, botRect.maxX) - max(topRect.minX, botRect.minX)
            if overlap > 0 {
                return (topIndices, botIndices)
            }
        }
        return nil
    }

    private static func isMaskGroupToken(_ text: String) -> Bool {
        text.range(of: #"^[*＊Xx×#∗●•・·○◎◯〇■□◦°※★☆+=~_.]{2,}(?:-[*＊Xx×#∗●•・·○◎◯〇■□◦°※★☆+=~_.]{2,})*-?$"#, options: .regularExpression) != nil
    }

    private static func countMaskChars(_ text: String) -> Int {
        text.filter { "*＊Xx×#∗●•・·○◎◯〇■□◦°※★☆+=~_.".contains($0) }.count
    }

    private static func brandLast4TokenIndices(in tokens: [Token]) -> [Int] {
        var indices: [Int] = []
        for i in tokens.indices {
            let tok = tokens[i].normalizedText.trimmingCharacters(in: CharacterSet(charactersIn: ":："))
            guard tok.range(of: brandPattern, options: .regularExpression) != nil else { continue }
            var j = i + 1
            var sawExplicitMarker = false
            while j < tokens.count {
                let next = tokens[j].normalizedText
                if next == "#" || next == "下4桁" || next == ":" {
                    sawExplicitMarker = true
                    j += 1
                    continue
                }
                if tokens[j].isColumnBreakBefore && !sawExplicitMarker { break }
                if next.contains("¥") || next.contains("￥") || next.contains("\\") || next.contains("円") || next.contains(",") {
                    break
                }
                if next.range(of: #"^#?\d{4}$"#, options: .regularExpression) != nil {
                    indices.append(j)
                }
                break
            }
        }
        return indices
    }

    private static func isHyphenToken(_ text: String) -> Bool {
        if text == "-" { return true }
        return text.unicodeScalars.count == 1 && hyphenLookalikes.contains(text.unicodeScalars.first!.value)
    }

    private static func isCardSeparatorToken(_ text: String) -> Bool {
        if isHyphenToken(text) { return true }
        return text.count == 1 && "・·./_:：".contains(text)
    }

    private static func isMergedCardBlockCandidate(_ text: String) -> Bool {
        let core = text.filter { $0 != "-" }
        return (2...12).contains(core.count) && core.allSatisfy { $0.isASCII && ($0.isNumber || lookalikeMap[$0] != nil) }
    }

    private static func cardFormatSpans(
        in tokens: [Token],
        imageWidth: CGFloat,
        imageHeight: CGFloat,
        allowWideMergedGap: Bool = false
    ) -> [[Int]] {
        var spans: [[Int]] = []
        var i = 0
        while i < tokens.count {
            var groupIndices: [Int] = []
            var j = i
            while j < tokens.count {
                let t = tokens[j].normalizedText
                if isCardSeparatorToken(t) {
                    j += 1
                    continue
                }
                if isCardBlockCandidate(t) {
                    groupIndices.append(j)
                    j += 1
                    if groupIndices.count == 5 { break }
                } else {
                    break
                }
            }
            if groupIndices.count >= 3 {
                var matched = false
                for len in stride(from: min(5, groupIndices.count), through: 3, by: -1) {
                    let sub = Array(groupIndices.prefix(len))
                    let lengths = sub.map { tokens[$0].normalizedText.filter { $0 != "-" }.count }
                    let isKnownPattern = (lengths == [4, 4, 4, 4] || lengths == [4, 6, 5] || lengths == [4, 6, 4] || lengths == [4, 4, 4, 4, 3])
                    let gapsConsistent: Bool = {
                        guard sub.count >= 3 else { return true }
                        let gaps = (1..<sub.count).map { (tokens[sub[$0]].rect.minX - tokens[sub[$0 - 1]].rect.maxX) * imageWidth }
                        let minGap = max(0, gaps.min() ?? 0)
                        let maxGap = gaps.max() ?? 0
                        let charH = (tokens[sub[0]].rect.height) * imageHeight
                        return maxGap <= max(minGap * 2.2 + charH, charH * 6)
                    }()
                    guard isKnownPattern || gapsConsistent else { continue }
                    let combined = sub.map { tokens[$0].normalizedText.filter { $0 != "-" } }.joined()
                    let substituted = applyLookalikesIfNumericHeavy(combined)
                    let digits = substituted.compactMap(\.wholeNumberValue)
                    if (12...19).contains(digits.count) && digits.count == combined.count {
                        // Include intervening standalone separator tokens so they do not enter protectedRegions and clamp padding.
                        let fullSpan = Array(sub.first!...sub.last!)
                        spans.append(fullSpan)
                        i = (sub.last ?? i) + 1
                        matched = true
                        break
                    }
                }
                if matched { continue }
            }
            // Fallback for OCR-merged card groups on the same column (e.g. "41111111 1111 1111" or "4111-1111 1111-1111").
            var mergedIndices: [Int] = []
            var k = i
            while k < tokens.count {
                if !mergedIndices.isEmpty {
                    if allowWideMergedGap {
                        let prevTok = tokens[mergedIndices.last!]
                        let gapPx = (tokens[k].rect.minX - prevTok.rect.maxX) * imageWidth
                        let charH = max(prevTok.rect.height, tokens[k].rect.height) * imageHeight
                        if gapPx > 2.2 * charH { break }
                    } else if tokens[k].isColumnBreakBefore {
                        break
                    }
                }
                let t = tokens[k].normalizedText
                if isCardSeparatorToken(t) {
                    k += 1
                    continue
                }
                if isMergedCardBlockCandidate(t) {
                    mergedIndices.append(k)
                    k += 1
                    if mergedIndices.count == 5 { break }
                } else {
                    break
                }
            }
            if mergedIndices.count >= 2 {
                var matched = false
                for len in stride(from: min(5, mergedIndices.count), through: 2, by: -1) {
                    let sub = Array(mergedIndices.prefix(len))
                    let combined = sub.map { tokens[$0].normalizedText.filter { $0 != "-" } }.joined()
                    let substituted = applyLookalikesIfNumericHeavy(combined)
                    let digits = substituted.compactMap(\.wholeNumberValue)
                    if (13...19).contains(digits.count) && digits.count == combined.count {
                        spans.append(Array(sub.first!...sub.last!))
                        i = (sub.last ?? i) + 1
                        matched = true
                        break
                    }
                }
                if matched { continue }
            }
            i += 1
        }
        return spans
    }

    private static func splitCardRun(
        in tokens: [Token],
        isEligible: (Int) -> Bool
    ) -> (indices: [Int], digits: String)? {
        var best: (indices: [Int], digits: String)?
        var i = 0
        while i < tokens.count {
            guard isEligible(i), isMergedCardBlockCandidate(tokens[i].normalizedText) else {
                i += 1
                continue
            }
            var run = [i]
            var j = i + 1
            while j < tokens.count {
                if tokens[j].isColumnBreakBefore { break }
                if isHyphenToken(tokens[j].normalizedText) {
                    if j + 1 < tokens.count && !tokens[j + 1].isColumnBreakBefore && isEligible(j + 1) && isMergedCardBlockCandidate(tokens[j + 1].normalizedText) {
                        run.append(j)
                        run.append(j + 1)
                        j += 2
                        continue
                    }
                    break
                }
                if isEligible(j) && isMergedCardBlockCandidate(tokens[j].normalizedText) {
                    run.append(j)
                    j += 1
                } else {
                    break
                }
            }
            let nonHyphen = run.filter { !isHyphenToken(tokens[$0].normalizedText) }
            let coreDigits = nonHyphen.map { tokens[$0].normalizedText.filter { $0 != "-" } }.joined()
            if (4...12).contains(coreDigits.count) {
                if best == nil || coreDigits.count > best!.digits.count {
                    best = (run, coreDigits)
                }
            }
            i = j
        }
        return best
    }

    private static func twoLineSplitCardSpan(
        top: [Token],
        bottom: [Token],
        isTopEligible: (Int) -> Bool = { _ in true },
        isBottomEligible: (Int) -> Bool = { _ in true }
    ) -> (top: [Int], bottom: [Int])? {
        guard let topRun = splitCardRun(in: top, isEligible: isTopEligible),
              let botRun = splitCardRun(in: bottom, isEligible: isBottomEligible) else {
            return nil
        }
        let combined = topRun.digits + botRun.digits
        guard (14...19).contains(combined.count) else { return nil }
        // Apply lookalike substitution across the combined 14-19 digits so concentrated OCR errors in one 4-digit block still resolve.
        let substituted = applyLookalikesIfNumericHeavy(combined)
        guard substituted.count == combined.count, substituted.allSatisfy(\.isNumber) else { return nil }
        let topRect = topRun.indices.reduce(CGRect.null) { $0.union(top[$1].rect) }
        let botRect = botRun.indices.reduce(CGRect.null) { $0.union(bottom[$1].rect) }
        let overlap = min(topRect.maxX, botRect.maxX) - max(topRect.minX, botRect.minX)
        guard overlap > 0 else { return nil }
        return (topRun.indices, botRun.indices)
    }

    private static func isCardBlockCandidate(_ text: String) -> Bool {
        let core = text.filter { $0 != "-" }
        return (3...6).contains(core.count) && core.allSatisfy { $0.isASCII && ($0.isNumber || lookalikeMap[$0] != nil) }
    }

    private static func is4DigitBlock(_ text: String) -> Bool {
        guard text.count == 4 else { return false }
        let sub = applyLookalikesIfNumericHeavy(text)
        return sub.count == 4 && sub.allSatisfy(\.isNumber)
    }

    /// Accepts pure ASCII digits (including 1-digit JAN prefixes) or framed/hyphenated HRI tokens (Code 39, NW-7, GS1).
    private static func isBarcodeHRIToken(_ text: String) -> Bool {
        guard !text.isEmpty, text.allSatisfy(\.isASCII) else { return false }
        let substituted = applyLookalikesIfNumericHeavy(text)
        if substituted.allSatisfy(\.isNumber) { return true }
        let allowedFraming = "*()-ABCDabcd"
        guard substituted.allSatisfy({ $0.isNumber || allowedFraming.contains($0) }) else { return false }
        return substituted.filter(\.isNumber).count >= 4
    }

    private static func containsLabelBrandOrMask(_ line: VisualLine, labelMatches: [LabelMatch]) -> Bool {
        if !labelMatches.isEmpty { return true }
        return line.tokens.contains { tok in
            let t = tok.normalizedText
            return t.range(of: brandPattern, options: .regularExpression) != nil
                || isMaskGroupToken(t)
                || t.range(of: maskedPanSinglePattern, options: .regularExpression) != nil
        }
    }

    private static func isItemLine(_ line: VisualLine, labelMatches: [LabelMatch]) -> Bool {
        guard !containsLabelBrandOrMask(line, labelMatches: labelMatches),
              let priceIdx = rightmostPriceTokenIndex(in: line),
              priceIdx > 0 else {
            return false
        }
        let leftText = line.tokens[0..<priceIdx].map(\.normalizedText).joined(separator: " ")
        let nameChars = leftText.filter { $0.isLetter }
        return nameChars.count >= 2
    }

    private static func rightmostPriceTokenIndex(in line: VisualLine) -> Int? {
        guard !line.tokens.isEmpty else { return nil }
        var idx = line.tokens.count - 1
        let last = line.tokens[idx].normalizedText
        if ["軽", "外", "内", "*", "※", "軽減"].contains(last), idx > 0 {
            idx -= 1
        }
        let candidate = line.tokens[idx].normalizedText
        let pricePattern = #"^(?:[¥￥\\]-?|-|▲)?\d{1,3}(?:,\d{3})*(?:円|[軽外内*※])?$|^(?:[¥￥\\]-?|-|▲)\d+(?:円|[軽外内*※])?$|^\d{1,7}(?:円|[軽外内*※])?$"#
        return candidate.range(of: pricePattern, options: .regularExpression) != nil ? idx : nil
    }

    private static let lookalikeMap: [Character: Character] = [
        "O": "0", "o": "0", "Q": "0", "D": "0",
        "I": "1", "i": "1", "l": "1", "L": "1", "|": "1", "!": "1",
        "Z": "2", "z": "2",
        "S": "5", "s": "5",
        "G": "6", "b": "6",
        "B": "8",
    ]

    static func applyLookalikesIfNumericHeavy(_ token: String) -> String {
        let core = token.filter { $0 != "-" && $0 != " " }
        guard (4...24).contains(core.count) else { return token }
        let digitCount = core.filter(\.isNumber).count
        guard digitCount * 10 >= core.count * 6 else { return token }
        return String(token.map { lookalikeMap[$0] ?? $0 })
    }

    /// Vision reads the hyphen of a thermal-printed number as any of these, and none of the digit rules look for them.
    /// The first group also stands for a minus sign or a dash in prose, so each counts as a hyphen only between
    /// a digit or closing parenthesis on the left and a digit or opening parenthesis on the right (allowing one space);
    /// a discount ("−100") and a long-vowel mark in a word ("コーヒー") stay as printed.
    private static let hyphenLookalikes: Set<UInt32> = [0x2010, 0x2011, 0x2012, 0x2013, 0x2014, 0x2015, 0x2212, 0xfe63, 0x30fc, 0xff70]

    /// Length-preserving (one scalar to one scalar, all in the BMP): callers map ranges between the raw and the normalized text.
    private static func normalized(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        func isDigit(_ value: UInt32) -> Bool {
            (0x30...0x39).contains(value) || (0xff10...0xff19).contains(value)
        }
        func isSpace(_ index: Int) -> Bool {
            guard scalars.indices.contains(index) else { return false }
            let value = scalars[index].value
            return value == 0x20 || value == 0x3000
        }
        func isHyphenLeft(_ index: Int) -> Bool {
            let target = isSpace(index) ? index - 1 : index
            guard scalars.indices.contains(target) else { return false }
            let value = scalars[target].value
            return isDigit(value) || value == 0x29 || value == 0xff09 || value == 0x54 || value == 0x74
        }
        func isHyphenRight(_ index: Int) -> Bool {
            let target = isSpace(index) ? index + 1 : index
            guard scalars.indices.contains(target) else { return false }
            let value = scalars[target].value
            return isDigit(value) || value == 0x28 || value == 0xff08
        }
        return String(String.UnicodeScalarView(scalars.enumerated().map { index, scalar in
            if scalar.value == 0x3000 { return Unicode.Scalar(0x20)! }
            if hyphenLookalikes.contains(scalar.value), isHyphenLeft(index - 1), isHyphenRight(index + 1) { return "-" }
            return (0xff01...0xff5e).contains(scalar.value) ? Unicode.Scalar(scalar.value - 0xfee0)! : scalar
        }))
    }

    private static func matches(_ pattern: String, in text: String) -> [NSRange] {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
    }

    private static func overlaps(_ a: Range<String.Index>, _ b: Range<String.Index>) -> Bool {
        a.lowerBound < b.upperBound && b.lowerBound < a.upperBound
    }

    /// The part of a token that the digit rules judge: a run of characters left after its valid dates and times are taken out.
    /// Offsets are characters into the token's text (after `applyLookalikesIfNumericHeavy`).
    private struct DigitPart {
        let lowerOffset: Int
        let upperOffset: Int
        let digits: [Int]
        /// True when the part is the whole token (digits, hyphens and separators only, no date taken out): its mask is the token's box.
        let isWholeToken: Bool
    }

    private static let digitSeparators: Set<Character> = ["-", "/", ".", ":", ","]

    private static func isDigitOrSeparator(_ char: Character) -> Bool {
        char.wholeNumberValue != nil || digitSeparators.contains(char)
    }

    private static func digitParts(in token: String) -> [DigitPart] {
        let text = applyLookalikesIfNumericHeavy(token)
        let chars = Array(text)
        let letters = Array(token)  // the letters as read, before lookalike substitution
        var removed = Array(repeating: false, count: chars.count)
        for span in dateTimeSpans(in: text) {
            let lower = text.distance(from: text.startIndex, to: span.lowerBound)
            let upper = text.distance(from: text.startIndex, to: span.upperBound)
            for offset in lower..<upper { removed[offset] = true }
        }
        let isWhole = !removed.contains(true) && chars.allSatisfy(isDigitOrSeparator)
        var parts: [DigitPart] = []
        var start = 0
        while start < chars.count {
            if removed[start] || !isDigitOrSeparator(chars[start]) {
                start += 1
                continue
            }
            var end = start
            while end < chars.count && !removed[end] && isDigitOrSeparator(chars[end]) { end += 1 }
            let digitOffsets = (start..<end).filter { chars[$0].wholeNumberValue != nil }
            if let first = digitOffsets.first, let last = digitOffsets.last {
                var lower = isWhole ? 0 : first
                var upper = isWhole ? chars.count : last + 1
                // A 12-digit-or-longer run takes one letter stuck to either end (the T of a registration number), when
                // that letter has no other letter beside it. A word such as a product name is left as it is.
                if !isWhole && digitOffsets.count >= 12 {
                    if loneLetter(lower - 1, neighbour: lower - 2, in: letters, removed: removed) { lower -= 1 }
                    if loneLetter(upper, neighbour: upper + 1, in: letters, removed: removed) { upper += 1 }
                }
                parts.append(DigitPart(
                    lowerOffset: lower,
                    upperOffset: upper,
                    digits: digitOffsets.compactMap { chars[$0].wholeNumberValue },
                    isWholeToken: isWhole
                ))
            }
            start = end
        }
        return parts
    }

    /// Whether `index` holds a letter that is not taken out as a date, and whose neighbour at `neighbour` is not a letter.
    private static func loneLetter(_ index: Int, neighbour: Int, in letters: [Character], removed: [Bool]) -> Bool {
        guard letters.indices.contains(index), !removed[index], letters[index].isLetter else { return false }
        return !(letters.indices.contains(neighbour) && letters[neighbour].isLetter)
    }

    /// The characters from `lower` to `upper` of a token (offsets into its text) in its owner text.
    private static func offsetRange(_ lower: Int, _ upper: Int, of token: Token, owner: String) -> Range<String.Index> {
        let start = owner.index(token.rawRange.lowerBound, offsetBy: lower, limitedBy: token.rawRange.upperBound)
            ?? token.rawRange.lowerBound
        let end = owner.index(token.rawRange.lowerBound, offsetBy: upper, limitedBy: token.rawRange.upperBound)
            ?? token.rawRange.upperBound
        return start..<end
    }

    /// The box of characters from `lower` to `upper` of a token, as a share of the token's box (used when Vision gives no box).
    private static func characterBox(_ lower: Int, _ upper: Int, of token: Token) -> CGRect {
        let total = CGFloat(max(1, token.rawText.count))
        let rect = token.rect
        return CGRect(
            x: rect.minX + rect.width * CGFloat(lower) / total,
            y: rect.minY,
            width: rect.width * CGFloat(upper - lower) / total,
            height: rect.height
        )
    }

    /// The characters a part covers in its owner text, which is the text the token's range indexes into.
    private static func coverRange(of part: DigitPart, in token: Token, owner: String) -> Range<String.Index> {
        if part.isWholeToken { return token.rawRange }
        let lower = owner.index(token.rawRange.lowerBound, offsetBy: part.lowerOffset, limitedBy: token.rawRange.upperBound)
            ?? token.rawRange.lowerBound
        let upper = owner.index(token.rawRange.lowerBound, offsetBy: part.upperOffset, limitedBy: token.rawRange.upperBound)
            ?? token.rawRange.upperBound
        return lower..<upper
    }

    /// Anchored forms of a complete date or date and time that is the whole of a text, with the values checked.
    /// There is no form without separators: a bare run such as 20261201 reads the same as a transaction number, and a residual
    /// that is let through here stays readable in the output.
    private static let completeDateTimeSources: [(pattern: String, checks: [(group: Int, values: ClosedRange<Int>)])] = [
        (#"^(\d{2,4})[/.-](\d{1,2})[/.-](\d{1,2})(?:[\(（][月火水木金土日][\)）])?(?:(\d{1,2}):(\d{2})(?::(\d{2}))?)?$"#,
         [(2, 1...12), (3, 1...31), (4, 0...29), (5, 0...59), (6, 0...59)]),
        (#"^(\d{2,4})年(\d{1,2})月(\d{1,2})日(?:[\(（][月火水木金土日][\)）])?(?:(\d{1,2})時(\d{1,2})分)?$"#,
         [(2, 1...12), (3, 1...31), (4, 0...29), (5, 0...59)]),
    ]

    /// Whether `text` is one complete date, or a date and a time, whose values are in range (month 1–12, day 1–31, hour 0–29,
    /// minute and second 0–59). Used for a residual region of a re-read image, which may read a date and its time without a space.
    static func isCompleteDateTime(_ text: String) -> Bool {
        let compact = normalized(text).filter { !$0.isWhitespace }
        let whole = NSRange(compact.startIndex..., in: compact)
        return completeDateTimeSources.contains { source in
            guard let expression = try? NSRegularExpression(pattern: source.pattern),
                  let match = expression.firstMatch(in: compact, range: whole) else { return false }
            return groupsInRange(match, source.checks, in: compact)
        }
    }

    /// The ranges in `text` of the full dates and times whose values are in range. Overlaps keep the earlier one.
    private static func dateTimeSpans(in text: String) -> [Range<String.Index>] {
        var spans: [Range<String.Index>] = []
        let whole = NSRange(text.startIndex..., in: text)
        for source in dateTimeSources {
            guard let expression = try? NSRegularExpression(pattern: source.pattern) else { continue }
            for match in expression.matches(in: text, range: whole) {
                if let range = Range(match.range, in: text), groupsInRange(match, source.checks, in: text) {
                    spans.append(range)
                }
            }
        }
        spans.sort { $0.lowerBound < $1.lowerBound }
        var result: [Range<String.Index>] = []
        for span in spans where result.last.map({ $0.upperBound <= span.lowerBound }) ?? true {
            result.append(span)
        }
        return result
    }

    private static func groupsInRange(
        _ match: NSTextCheckingResult,
        _ checks: [(group: Int, values: ClosedRange<Int>)],
        in text: String
    ) -> Bool {
        checks.allSatisfy { check in
            let groupRange = match.range(at: check.group)
            guard groupRange.location != NSNotFound else { return true }
            guard let range = Range(groupRange, in: text), let value = Int(text[range]) else { return false }
            return check.values.contains(value)
        }
    }

    /// `match` widened over the digits, hyphens and lookalike characters on each side, so a number that runs past a match is covered too.
    private static func digitLikeRun(_ match: NSRange, in text: String) -> NSRange {
        guard let range = Range(match, in: text) else { return match }
        var lower = range.lowerBound
        while lower > text.startIndex, isDigitLike(text[text.index(before: lower)]) {
            lower = text.index(before: lower)
        }
        var upper = range.upperBound
        while upper < text.endIndex, isDigitLike(text[upper]) {
            upper = text.index(after: upper)
        }
        return NSRange(lower..<upper, in: text)
    }

    private static func isDigitLike(_ char: Character) -> Bool {
        char.wholeNumberValue != nil || char == "-" || lookalikeMap[char] != nil
    }

    /// The ends of the registration labels in `text` (UTF-16 offsets).
    private static func registrationLabelEnds(in text: String) -> [Int] {
        registrationLabels.flatMap { label in
            matches(NSRegularExpression.escapedPattern(for: label), in: text).map { $0.location + $0.length }
        }
    }

    /// The registration-number matches in `norm` that are kept. The label that governs a number is the nearest label before it
    /// on the line: a registration label keeps it (a broken prefix included), any other sensitive label (会員番号 and the like)
    /// hides it. With no label before it, only a clean T-number is kept, and only on a line with no sensitive label at all.
    /// `preceding` is the text read earlier on the same line; its labels count too.
    private static func registrationRanges(in norm: String, preceding: String = "") -> [NSRange] {
        let prefix = preceding.isEmpty ? "" : preceding + " "
        let full = prefix + norm
        let offset = prefix.utf16.count
        let sensitiveMatches = matches(anyLabelBodyPattern, in: full)
        let sensitiveEnds = sensitiveMatches.map { $0.location + $0.length }
        let registrationEnds = registrationLabelEnds(in: full)
        return matches(labelledRegistrationPattern, in: full).compactMap { match -> NSRange? in
            guard match.location >= offset else { return nil }
            let start = match.location
            let nearestRegistration = registrationEnds.filter { $0 <= start }.max()
            let nearestSensitive = sensitiveEnds.filter { $0 <= start }.max()
            let number = Range(match, in: full).map { String(full[$0]) } ?? ""
            let firstChar = number.trimmingCharacters(in: CharacterSet(charactersIn: " -")).first
            let isClean = firstChar == "T" || firstChar == "t"
            let keep: Bool
            if let sensitive = nearestSensitive, sensitive > (nearestRegistration ?? -1) {
                if isClean,
                   let betweenRange = Range(NSRange(location: sensitive, length: start - sensitive), in: full) {
                    // Only suppress a clean T+13-digit registration number when the sensitive label directly governs it
                    // (nothing but label separators/whitespace in between, e.g. "会員番号: T1234567890123").
                    let between = String(full[betweenRange])
                    let directlyGoverned = between.range(of: "^" + labelSeparator + "$", options: .regularExpression) != nil
                    keep = !directlyGoverned
                } else {
                    keep = false
                }
            } else if nearestRegistration != nil {
                keep = true
            } else {
                keep = isClean
            }
            return keep ? NSRange(location: start - offset, length: match.length) : nil
        }
    }

    private static func covers(_ outer: Range<String.Index>, _ inner: Range<String.Index>) -> Bool {
        outer.lowerBound <= inner.lowerBound && inner.upperBound <= outer.upperBound
    }
}
