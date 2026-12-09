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

struct KMBarcodeQuad: Equatable, Sendable {
    let topLeft: CGPoint
    let topRight: CGPoint
    let bottomRight: CGPoint
    let bottomLeft: CGPoint

    var points: [CGPoint] { [topLeft, topRight, bottomRight, bottomLeft] }

    var boundingBox: CGRect {
        let minX = min(min(topLeft.x, topRight.x), min(bottomRight.x, bottomLeft.x))
        let maxX = max(max(topLeft.x, topRight.x), max(bottomRight.x, bottomLeft.x))
        let minY = min(min(topLeft.y, topRight.y), min(bottomRight.y, bottomLeft.y))
        let maxY = max(max(topLeft.y, topRight.y), max(bottomRight.y, bottomLeft.y))
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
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
    case phone = "phone"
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
        let labelRect: CGRect
    }

    private static let singleTokenSensitiveLabelPattern = #"(?:会員(?:番号|No\.?|ID)|お客様(?:番号|No\.?|ID)|顧客(?:番号|No\.?|ID)|承認(?:番号|No\.?)|レシート(?:番号|No\.?)|端末(?:番号|No\.?|ID)|取引(?:番号|No\.?)|伝票(?:番号|No\.?)|口座(?:番号|No\.?)|カード番号|下4桁|電話番号|電話(?=$|[:：#\-\s(（])|[℡☎☏]|フリーダイヤル|ナビダイヤル|郵便番号|(?<![A-Z])Member\s*(?:ID|No\.?)|(?<![A-Z])Card\s*(?:No\.?|Number|ID)|(?<![A-Z])(?:TEL|FAX)(?![A-Z]))"#
    private static let singleTokenExpiryLabelPattern = #"(?:有効期限|(?<![A-Z])EXP\.?(?![A-Z])|(?<![A-Z])VALID\s*THRU(?![A-Z])|期限)"#
    private static let anyLabelBodyPattern = "(?:" + singleTokenSensitiveLabelPattern + "|" + singleTokenExpiryLabelPattern + ")"
    private static let labelSeparator = #"[\h:：#-]*"#
    private static let labelOnlyPattern = "^(?:.*\\s)?" + anyLabelBodyPattern + labelSeparator + "$"

    private static let excludedHonorifics: Set<String> = [
        "お客様", "会員様", "皆様", "ご来店様", "ご利用様",
        "お買上様", "お買い上げ様", "ご本人様",
    ]

    private static let brandPattern = #"(?i)^(?:visa|mastercard|master|jcb|amex|diners|discover|unionpay|銀聯|カード)$"#
    private static let brandInlinePattern = #"(?i)(?:(?:(?<![A-Z])(?:visa|mastercard|master|jcb|amex|diners|discover|unionpay|card)|銀聯|カード)[:：#*＊Xx・/-]+|(?<![A-Z])(?:visa|mastercard|jcb|amex|diners|discover|unionpay))(\d{4})(?![0-9,%¥￥円\\])"#

    private static let urlPattern = #"(?i)(?:https?://[^\s]+|(?:www\.)?[a-z0-9\-]+(?:\.[a-z0-9\-]+)*\.(?:jp|com|net|org|co|io)(?:/[^\s]*|\?[^\s]*))"#
    private static let emailPattern = #"(?i)[a-z0-9._%+\-]+@[a-z0-9.\-]+\.[a-z]{2,}"#
    private static let phoneSep = #"(?: {0,2}[-._~〜・･·] {0,2}| {1,2})"#
    private static let phoneOptSep = #"(?: {0,2}[-._~〜・･·] {0,2}| {0,2})"#
    private static let phonePattern =
        #"(?<!\d)(?:"#
        + #"\+81"# + phoneOptSep + #"(?:\(\s*0\s*\)"# + phoneOptSep + #"|0)?\d{1,4}(?:"# + phoneOptSep + #"\(\s*\d{1,4}\s*\)"# + phoneOptSep + #"|"# + phoneSep + #"\d{1,4}"# + phoneSep + #")\d{3,4}"#
        + #"|0[1-9]\d{0,3}(?:"# + phoneOptSep + #"\(\s*\d{1,4}\s*\)"# + phoneOptSep + #"|"# + phoneSep + #"\d{1,4}"# + phoneSep + #")\d{3,4}"#
        + #"|\(\s*0[1-9]\d{0,3}\s*\)"# + phoneOptSep + #"\d{1,4}"# + phoneOptSep + #"\d{3,4}"#
        + #"|0[1-9]\d{0,3}"# + phoneSep + #"\d{6,8}"#
        + #")(?!\d)"#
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
    private static let dateTimeSources: [(pattern: String, checks: [(group: Int, values: ClosedRange<Int>)])] = [
        (#"(?<!\d)(?<!\d-)(\d{2,4})\s*[/.-]\s*(\d{1,2})\s*[/.-]\s*(\d{1,2})(?!\d)(?!-\d)(?:\s*[\(（][月火水木金土日][\)）])?"#, [(2, 1...12), (3, 1...31)]),
        (#"(\d{2,4})年\s*(\d{1,2})月\s*(\d{1,2})日(?:\s*[\(（][月火水木金土日][\)）])?"#, [(2, 1...12), (3, 1...31)]),
        (#"(?<!\d)(\d{1,2})/(\d{1,2})/(\d{2,4})(?!\d)(?:\s*[\(（][月火水木金土日][\)）])?"#, [(1, 1...12), (2, 1...31)]),
        // Protect 4-digit-year DMY/MDY dates delimited by `.` or `-` (e.g. 08.12.2026) so digits8To11 does not mask them.
        (#"(?<!\d)(?<!\d[.-])(\d{1,2})\s*([/.-])\s*(\d{1,2})\s*\2\s*(?:19|20)\d{2}(?!\d)(?![.-]\d)(?:\s*[\(（][月火水木金土日][\)）])?"#, [(1, 1...12), (3, 1...31)]),
        (#"(?<!\d)(?<!\d[.-])(\d{1,2})\s*([/.-])\s*(\d{1,2})\s*\2\s*(?:19|20)\d{2}(?!\d)(?![.-]\d)(?:\s*[\(（][月火水木金土日][\)）])?"#, [(1, 1...31), (3, 1...12)]),
        (#"(?<!\d)(\d{1,2}):(\d{2})(?::(\d{2}))?(?!\d)"#, [(1, 0...29), (2, 0...59), (3, 0...59)]),
        // A date written right against its time ("2026-12-0118:02"): the date is taken out, the time has four digits left.
        (#"(?<!\d)(\d{2,4})[/.-](\d{1,2})[/.-](\d{1,2})(?=\d{1,2}:\d{2})"#, [(2, 1...12), (3, 1...31)]),
        (#"(?i)(?<![A-Za-z])(?:令和|平成|昭和|R|H|S)\s*(\d{1,2})\s*[./年]\s*(\d{1,2})\s*[./月]\s*(\d{1,2})日?(?:\s*[\(（][月火水木金土日][\)）])?"#, [(1, 1...99), (2, 1...12), (3, 1...31)]),
        (#"(?<!\d)(\d{1,2})時(\d{1,2})分"#, [(1, 0...29), (2, 0...59)]),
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
        #"\d{1,3}(?:,\d{3})+"#,
        #"@\d[\d,]*"#,
        #"▲\d[\d,]*"#,
        #"(?i)(?:×\s*\d+(?:\.\d+)?|\d+(?:\.\d+)?\s*(?:個|点|本|枚|缶|袋|箱|巻|kg|g|ml|l|ea|qty|rolls|inch|cm|mm|m)\b)"#,
    ]

    private static let footerKeywordPattern = #"(?i)(?:合計|小計|お買上計|お買上合計|買上計|お買上点数|合計点数|お預り|お預かり|お釣|おつり|クレジット|外税|内税|消費税|対象計|対象額|(?<![A-Z])(?:SUB\s*TOTAL|TOTAL|CREDIT|CHANGE)(?![A-Z]))"#

    private static let phoneAnchorLabelPattern = #"(?i)(?:(?<![A-Z])(?:TEL|FAX)(?![A-Z])|電話番号|電話(?=$|[:：#\-\s(（])|[℡☎☏]|フリーダイヤル|ナビダイヤル)"#
    private static let phoneAnchorPrefixPattern = #"(?<!\d)(?:\+81[\s\-－(（]|\(\s*0[1-9]\d{0,3}\s*\)|0[1-9]\d{0,3}[\-－(（])"#
    private static let phonePrefixTokenPattern = #"^(?:\+81[-._~〜・･·]?)?\(?0[1-9]\d{0,3}\)?[-._~〜・･·]\d{1,4}$"#

    static func expectsValue(_ text: String) -> Bool {
        normalized(text).range(of: labelOnlyPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Returns true when an OCR line contains a phone label (TEL/FAX/電話/etc.) or a Japanese area-code / +81 prefix
    /// that warrants a focused second-pass OCR strip to recover truncated or misread phone digits.
    static func isPhoneAnchorText(_ text: String) -> Bool {
        let norm = normalized(text)
        if norm.range(of: phoneAnchorLabelPattern, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        let noDates = replacingDateTimes(in: norm)
        if noDates.range(of: phoneAnchorPrefixPattern, options: .regularExpression) != nil {
            return true
        }
        let words = noDates.split(whereSeparator: \.isWhitespace)
        for word in words {
            let token = String(word)
            let substituted = applyLookalikesIfNumericHeavy(token)
            if substituted.range(of: phonePrefixTokenPattern, options: .regularExpression) != nil {
                return true
            }
            if (token.hasPrefix("(") || token.hasSuffix(")") || token.hasSuffix("-")),
               isAreaCodePrefixToken(token) {
                return true
            }
        }
        return false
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

        // 2. Same-line sensitive rules (labels, masked PAN, brand+last4, card-format, email, url, phone, postal, name)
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
        linearBarcodeQuads: [KMBarcodeQuad] = []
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

        // Priority 1A: Positional label binding (same-line right -> below -> above fallback)
        var lineLabels: [[LabelMatch]] = Array(repeating: [], count: visualLines.count)
        for lineIdx in visualLines.indices {
            let line = visualLines[lineIdx]
            let labels = findLabels(in: line)
            lineLabels[lineIdx] = labels

            for lm in labels {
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
                    if verticalGap <= 1.6 * max(line.height, below.height),
                       let belowIdx = overlappingFirstValueTokenIndex(in: below, labelRect: lm.labelRect, isExpiry: lm.isExpiry) {
                        for idx in belowIdx...valueEnd(in: below.tokens, after: belowIdx, isExpiry: lm.isExpiry) {
                            maskToken(lineIdx + 1, idx, rule: .labelBelow)
                        }
                        continue
                    }
                }

                // Fallback: check line immediately above if nothing was found right or below
                if lineIdx > 0 {
                    let above = visualLines[lineIdx - 1]
                    let verticalGap = above.minY - line.maxY
                    if verticalGap <= 1.6 * max(line.height, above.height),
                       let aboveIdx = overlappingFirstValueTokenIndex(in: above, labelRect: lm.labelRect, isExpiry: lm.isExpiry) {
                        for idx in aboveIdx...valueEnd(in: above.tokens, after: aboveIdx, isExpiry: lm.isExpiry) {
                            maskToken(lineIdx - 1, idx, rule: .labelAbove)
                        }
                    }
                }
            }
        }

        // Registration exceptions and protected ranges per observation, shared by the card-format and digit rules below.
        var allObsRegRanges: [Int: [Range<String.Index>]] = [:]
        var allObsProtectedRanges: [Int: [Range<String.Index>]] = [:]
        for lineIdx in visualLines.indices {
            let line = visualLines[lineIdx]
            // The observations of a line in reading order, each judged with the text read before it on the line.
            var preceding = ""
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

        // Priority 1B: Card-format PAN across tokens/columns on the same line, and 2-line split PAN
        for lineIdx in visualLines.indices {
            let tokens = visualLines[lineIdx].tokens
            for span in cardFormatSpans(in: tokens, imageWidth: width, imageHeight: height) {
                // A card-format run inside a registration number is that number, not a PAN.
                let isRegistration = span.allSatisfy { tIdx in
                    (allObsRegRanges[tokens[tIdx].obsIndex] ?? []).contains(where: { overlaps($0, tokens[tIdx].rawRange) })
                }
                if isRegistration { continue }
                // Merged 2-token spans (e.g. OCR-merged 8+8 or 12+4) must not absorb protected ranges such as dates or prices.
                let nonHyphenCount = span.filter { !isHyphenToken(tokens[$0].normalizedText) }.count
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

        // Priority 1C: Per-observation / per-line regex rules (masked PAN, brand+last4, email, url, phone, postal, name)
        var tailMaskedTokens: Set<TokenID> = []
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
                // A number inside a kept registration number is that number, not a phone or postal code.
                // Priority 1B and 4 already honour this; 1C did not, so a hyphenated T-number lost its digits.
                if match.rule == .phone || match.rule == .postal,
                   (allObsRegRanges[obsIdx] ?? []).contains(where: { overlaps($0, match.range) }) { return }
                var rect = obs.boxForRange(match.range) ?? obs.boundingBox
                // Vision trims the ends of a character-range box, and a phone number that loses its first or last digits
                // still leaks. When the number is most of the line, the whole line box is the safer cover.
                if match.rule == .phone {
                    if match.range.upperBound.utf16Offset(in: obs.text) - match.range.lowerBound.utf16Offset(in: obs.text) >= (obs.text.utf16.count * 6) / 10 {
                        rect = obs.boundingBox
                    } else {
                        // On longer mixed lines, unioning contained token boxes and clamping flush observation edges prevents prefix/suffix trim without touching neighbor words.
                        for tok in line.tokens where tok.obsIndex == obsIdx && match.range.lowerBound <= tok.rawRange.lowerBound && tok.rawRange.upperBound <= match.range.upperBound {
                            rect = rect.union(tok.rect)
                        }
                        if match.range.lowerBound == obs.text.startIndex && rect.minX > obs.boundingBox.minX {
                            rect = CGRect(x: obs.boundingBox.minX, y: rect.minY, width: rect.maxX - obs.boundingBox.minX, height: rect.height)
                        }
                        if match.range.upperBound == obs.text.endIndex && rect.maxX < obs.boundingBox.maxX {
                            rect = CGRect(x: rect.minX, y: rect.minY, width: obs.boundingBox.maxX - rect.minX, height: rect.height)
                        }
                    }
                }
                maskRect(lineIdx, rect, observationLine: obs.boundingBox, rule: match.rule)
                for (tIdx, tok) in line.tokens.enumerated() where tok.obsIndex == obsIdx && overlaps(tok.rawRange, match.range) {
                    let tokenID = TokenID(line: lineIdx, token: tIdx)
                    maskedTokenIndices.insert(tokenID)
                    if match.rule == .phone || match.rule == .postal {
                        tailMaskedTokens.insert(tokenID)
                    }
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

            // Vision may cut one printed line into several observations ("山田 太郎" | "様", "〒" | "1234567", "090-1234" | "-5678"),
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
            let groupRuns = spacedDigitGroupRuns(in: line.tokens) { tIdx in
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
                        continue
                    }

                    if isProtected { continue }

                    if (8...11).contains(part.digits.count) {
                        if part.digits.first == 0 && (10...11).contains(part.digits.count) {
                            maskDigits(lineIdx, tIdx, part, rule: .digitsLeadingZero10To11)
                            tailMaskedTokens.insert(TokenID(line: lineIdx, token: tIdx))
                        } else if isItem && tIdx != rightmostPriceIdx {
                            continue
                        } else {
                            maskDigits(lineIdx, tIdx, part, rule: .digits8To11)
                            tailMaskedTokens.insert(TokenID(line: lineIdx, token: tIdx))
                        }
                    }
                }
            }
        }

        // Recover an orphaned area-code prefix (e.g. "06-" or "O6-") left unmasked immediately left of a masked phone/postal/8-digit tail.
        for lineIdx in visualLines.indices {
            let tokens = visualLines[lineIdx].tokens
            guard tokens.count >= 2 else { continue }
            for tIdx in 1..<tokens.count {
                guard tailMaskedTokens.contains(TokenID(line: lineIdx, token: tIdx)) else { continue }
                let prevIdx = tIdx - 1
                guard !maskedTokenIndices.contains(TokenID(line: lineIdx, token: prevIdx)) else { continue }
                let prev = tokens[prevIdx]
                let curr = tokens[tIdx]
                if (allObsRegRanges[prev.obsIndex] ?? []).contains(where: { overlaps($0, prev.rawRange) }) { continue }
                if (allObsProtectedRanges[prev.obsIndex] ?? []).contains(where: { overlaps($0, prev.rawRange) }) { continue }
                guard curr.normalizedText.first?.isNumber == true else { continue }
                let gapPx = (curr.rect.minX - prev.rect.maxX) * width
                let charHeightPx = max(prev.rect.height, curr.rect.height) * height
                guard gapPx <= 2.5 * charHeightPx, isAreaCodePrefixToken(prev.normalizedText) else { continue }
                maskToken(lineIdx, prevIdx, rule: .phone)
            }
        }

        // 1D barcode HRI tokens: cover numeric/framed HRI tokens adjacent to horizontal or vertical 1D barcodes
        // (including JAN-13 leading digits printed just outside the left guard bar).
        if !linearBarcodes.isEmpty || !linearBarcodeQuads.isEmpty {
            for lineIdx in visualLines.indices {
                let line = visualLines[lineIdx]
                for (tIdx, token) in line.tokens.enumerated() {
                    if maskedTokenIndices.contains(TokenID(line: lineIdx, token: tIdx)) { continue }
                    if (allObsRegRanges[token.obsIndex] ?? []).contains(where: { overlaps($0, token.rawRange) }) { continue }
                    if (allObsProtectedRanges[token.obsIndex] ?? []).contains(where: { overlaps($0, token.rawRange) }) { continue }
                    guard isBarcodeHRIToken(token.normalizedText) else { continue }
                    let lineHeight = max(line.height, token.rect.height)
                    let nearRectBarcode = linearBarcodes.contains { barcode in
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
                    let nearQuadBarcode = !nearRectBarcode && linearBarcodeQuads.contains { quad in
                        isTokenNearLinearBarcodeQuad(
                            tokenRect: token.rect,
                            lineHeight: lineHeight,
                            quad: quad,
                            imageWidth: width,
                            imageHeight: height
                        )
                    }
                    if nearRectBarcode || nearQuadBarcode {
                        maskToken(lineIdx, tIdx, rule: .barcodeDigits)
                    }
                }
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
            // itself spans two words ("Member ID", "Card No.") is matched on the pair.
            if i + 1 < tokens.count && !tokens[i + 1].isColumnBreakBefore && matchLabelPrefix(tokens[i].normalizedText) == nil {
                let pair = tokens[i].normalizedText + " " + tokens[i + 1].normalizedText
                if let match = matchLabelPrefix(pair) {
                    result.append(LabelMatch(
                        labelTokenStart: i,
                        labelTokenEnd: i + 1,
                        inlineRemainderCount: match.remainderCount,
                        isExpiry: match.isExpiry,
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
                    labelRect: tokens[i].rect
                ))
            }
            i += 1
        }
        return result
    }

    private static func matchLabelPrefix(_ text: String) -> (isExpiry: Bool, remainderCount: Int)? {
        let pattern = "^" + anyLabelBodyPattern + labelSeparator
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else {
            return nil
        }
        let matchedPrefix = String(text[range])
        let isExpiry = matchedPrefix.range(of: singleTokenExpiryLabelPattern, options: [.regularExpression, .caseInsensitive]) != nil
        let remainderCount = text.distance(from: range.upperBound, to: text.endIndex)
        return (isExpiry, remainderCount)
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
        let text = applyLookalikesIfNumericHeavy(token.normalizedText)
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
    private static func spacedDigitGroupRuns(in tokens: [Token], isEligible: (Int) -> Bool) -> [Range<Int>] {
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
                  !tokens[end].isColumnBreakBefore,
                  isEligible(end),
                  let length = digitGroupLength(of: tokens[end]) {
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

    private static func overlappingFirstValueTokenIndex(in line: VisualLine, labelRect: CGRect, isExpiry: Bool) -> Int? {
        for (idx, tok) in line.tokens.enumerated() {
            let overlap = min(labelRect.maxX, tok.rect.maxX) - max(labelRect.minX, tok.rect.minX)
            if overlap > 0 || abs(tok.rect.minX - labelRect.minX) <= max(labelRect.width, 0.05) {
                return isValidLabelValue(tok.normalizedText, isExpiry: isExpiry) ? idx : nil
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
        let patterns = [
            #"^\d{2,4}[/.-]\d{1,2}[/.-]\d{1,2}$"#,
            #"^\d{1,2}/\d{1,2}/\d{2,4}$"#,
            #"^\d{2,4}年\d{1,2}月\d{1,2}日$"#,
        ]
        return patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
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
            (.phone, phonePattern),
            (.postal, postalPattern),
            (.maskedPanText, maskedPanSinglePattern),
        ]
        // A phone number is looked for where dates and times are blanked out, so a date cannot start or extend a match.
        let numberSource = replacingDateTimes(in: norm)
        let phoneSource = substitutingNumericLookalikes(in: numberSource)
        for (rule, pattern) in textPatterns {
            let source = rule == .phone ? phoneSource : norm
            for r in matches(pattern, in: source) {
                if rule == .phone, let matchedRange = Range(r, in: source), !isValidPhoneMatch(String(source[matchedRange])) {
                    continue
                }
                let widened = (rule == .phone || rule == .postal) ? digitLikeRun(r, in: source) : r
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
    private static let lineJoinedRules: Set<KMRedactionRule> = [.phone, .postal, .postalSymbol]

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
                let prevTail = previousText.flatMap { normalized($0).split(whereSeparator: \.isWhitespace).last.map(String.init) }
                let prevIsPhonePrefix = prevTail.map(isPhonePrefixToken) ?? false
                let nextStartsPhone = startsWithPhoneContinuation(obs.text)
                let maxJoinRatio: CGFloat = (prevIsPhonePrefix && nextStartsPhone) ? 2.5 : 1.35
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
                       next.range(of: #"^\d{4,6}$"#, options: .regularExpression) != nil {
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

    private static func isMergedCardBlockCandidate(_ text: String) -> Bool {
        let core = text.filter { $0 != "-" }
        return (2...12).contains(core.count) && core.allSatisfy { $0.isASCII && ($0.isNumber || lookalikeMap[$0] != nil) }
    }

    private static func cardFormatSpans(in tokens: [Token], imageWidth: CGFloat, imageHeight: CGFloat) -> [[Int]] {
        var spans: [[Int]] = []
        var i = 0
        while i < tokens.count {
            var groupIndices: [Int] = []
            var j = i
            while j < tokens.count {
                let t = tokens[j].normalizedText
                if isHyphenToken(t) {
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
                        // Include intervening standalone hyphen tokens so they do not enter protectedRegions and clamp padding.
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
                if !mergedIndices.isEmpty && tokens[k].isColumnBreakBefore { break }
                let t = tokens[k].normalizedText
                if isHyphenToken(t) {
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

    /// Rejects non-phone digit lengths (such as 8-digit dates or 9-digit codes) while allowing 4-3-3 toll-free/navi-dial numbers.
    private static func isValidPhoneMatch(_ matched: String) -> Bool {
        let digits = matched.filter(\.isNumber)
        let trailingDigitCount = matched.reversed().prefix(while: \.isNumber).count
        if matched.hasPrefix("+81") {
            var national = String(digits.dropFirst(2))
            if national.hasPrefix("0") { national.removeFirst() }
            guard (9...10).contains(national.count) else { return false }
            if trailingDigitCount == 3 {
                return national.hasPrefix("120") || national.hasPrefix("570") || national.hasPrefix("990")
            }
            return true
        } else {
            guard (10...11).contains(digits.count) else { return false }
            if trailingDigitCount == 3 {
                return digits.hasPrefix("0120") || digits.hasPrefix("0570") || digits.hasPrefix("0990")
            }
            return true
        }
    }

    private static func isPhonePrefixToken(_ text: String) -> Bool {
        if isAreaCodePrefixToken(text) {
            return true
        }
        let substituted = applyLookalikesIfNumericHeavy(text)
        return substituted.range(of: phonePrefixTokenPattern, options: .regularExpression) != nil
    }

    private static func startsWithPhoneContinuation(_ text: String) -> Bool {
        let trimmed = normalized(text).trimmingCharacters(in: .whitespaces)
        guard let firstSlice = trimmed.split(whereSeparator: \.isWhitespace).first else { return false }
        var token = String(firstSlice)
        if token.hasPrefix("-") {
            token.removeFirst()
        }
        guard !token.isEmpty else { return false }
        let substituted = applyLookalikesIfNumericHeavy(token)
        guard substituted.first?.isNumber == true else { return false }
        let leadingDigits = substituted.prefix(while: { $0.isNumber || $0 == "-" })
        let digitCount = leadingDigits.filter(\.isNumber).count
        return digitCount >= 3
    }

    /// Length-preserving token-wise lookalike substitution for numeric-heavy tokens (e.g. `O3-1234` -> `03-1234`).
    private static func substitutingNumericLookalikes(in text: String) -> String {
        var output = ""
        output.reserveCapacity(text.utf8.count)
        var cursor = text.startIndex
        while cursor < text.endIndex {
            if text[cursor].isWhitespace {
                output.append(text[cursor])
                cursor = text.index(after: cursor)
            } else {
                var end = cursor
                while end < text.endIndex && !text[end].isWhitespace {
                    end = text.index(after: end)
                }
                let token = String(text[cursor..<end])
                let replaced = applyLookalikesIfNumericHeavy(token)
                output += (replaced.utf16.count == token.utf16.count) ? replaced : token
                cursor = end
            }
        }
        return output.utf16.count == text.utf16.count ? output : text
    }

    private static func isTokenNearLinearBarcodeQuad(
        tokenRect: CGRect,
        lineHeight: CGFloat,
        quad: KMBarcodeQuad,
        imageWidth: CGFloat,
        imageHeight: CGFloat
    ) -> Bool {
        let pTL = CGPoint(x: quad.topLeft.x * imageWidth, y: quad.topLeft.y * imageHeight)
        let pTR = CGPoint(x: quad.topRight.x * imageWidth, y: quad.topRight.y * imageHeight)
        let pBR = CGPoint(x: quad.bottomRight.x * imageWidth, y: quad.bottomRight.y * imageHeight)
        let pBL = CGPoint(x: quad.bottomLeft.x * imageWidth, y: quad.bottomLeft.y * imageHeight)

        let avgHX = 0.5 * ((pTR.x - pTL.x) + (pBR.x - pBL.x))
        let avgHY = 0.5 * ((pTR.y - pTL.y) + (pBR.y - pBL.y))
        let avgVX = 0.5 * ((pTL.x - pBL.x) + (pTR.x - pBR.x))
        let avgVY = 0.5 * ((pTL.y - pBL.y) + (pTR.y - pBR.y))
        let lenH = hypot(avgHX, avgHY)
        let lenV = hypot(avgVX, avgVY)
        let axisX = lenH >= lenV ? avgHX : avgVX
        let axisY = lenH >= lenV ? avgHY : avgVY
        let axisLen = hypot(axisX, axisY)
        guard axisLen > 1e-3 else { return false }

        let ux = axisX / axisLen
        let uy = axisY / axisLen
        let vx = -uy
        let vy = ux

        let cx = 0.25 * (pTL.x + pTR.x + pBR.x + pBL.x)
        let cy = 0.25 * (pTL.y + pTR.y + pBR.y + pBL.y)
        let corners = [pTL, pTR, pBR, pBL]
        var qUMin = CGFloat.greatestFiniteMagnitude
        var qUMax = -CGFloat.greatestFiniteMagnitude
        var qVMin = CGFloat.greatestFiniteMagnitude
        var qVMax = -CGFloat.greatestFiniteMagnitude
        for pt in corners {
            let dx = pt.x - cx
            let dy = pt.y - cy
            let u = dx * ux + dy * uy
            let v = dx * vx + dy * vy
            if u < qUMin { qUMin = u }
            if u > qUMax { qUMax = u }
            if v < qVMin { qVMin = v }
            if v > qVMax { qVMax = v }
        }

        let tMinX = tokenRect.minX * imageWidth
        let tMaxX = tokenRect.maxX * imageWidth
        let tMinY = tokenRect.minY * imageHeight
        let tMaxY = tokenRect.maxY * imageHeight
        let tCorners = [
            CGPoint(x: tMinX, y: tMinY),
            CGPoint(x: tMaxX, y: tMinY),
            CGPoint(x: tMaxX, y: tMaxY),
            CGPoint(x: tMinX, y: tMaxY),
        ]
        var tUMin = CGFloat.greatestFiniteMagnitude
        var tUMax = -CGFloat.greatestFiniteMagnitude
        var tVMin = CGFloat.greatestFiniteMagnitude
        var tVMax = -CGFloat.greatestFiniteMagnitude
        for pt in tCorners {
            let dx = pt.x - cx
            let dy = pt.y - cy
            let u = dx * ux + dy * uy
            let v = dx * vx + dy * vy
            if u < tUMin { tUMin = u }
            if u > tUMax { tUMax = u }
            if v < tVMin { tVMin = v }
            if v > tVMax { tVMax = v }
        }

        let uMargin = 0.08 * (qUMax - qUMin)
        let uOverlap = min(qUMax + uMargin, tUMax) - max(qUMin - uMargin, tUMin)
        guard uOverlap > 0 else { return false }
        let vGap = max(0, max(qVMin - tVMax, tVMin - qVMax))
        let lineHeightPx = lineHeight * imageHeight
        return vGap <= 1.5 * lineHeightPx
    }

    private static func isAreaCodePrefixToken(_ text: String) -> Bool {
        let stripped = text.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
        let hasTrailingHyphen = stripped.hasSuffix("-")
        let core = hasTrailingHyphen ? String(stripped.dropLast()) : stripped
        guard (2...5).contains(core.count), core.contains(where: \.isNumber) else { return false }
        let mapped = String(core.map { lookalikeMap[$0] ?? $0 })
        guard mapped.hasPrefix("0"), mapped.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        return hasTrailingHyphen || text.hasPrefix("(") || text.hasSuffix(")") || (2...4).contains(mapped.count)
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
            return isDigit(value) || value == 0x29 || value == 0xff09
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

    /// `text` with each valid date and time replaced by "_" for each character, so a number pattern cannot start or run inside a date.
    private static func replacingDateTimes(in text: String) -> String {
        let spans = dateTimeSpans(in: text)
        guard !spans.isEmpty else { return text }
        var chars = Array(text)
        for span in spans {
            let lower = text.distance(from: text.startIndex, to: span.lowerBound)
            let upper = text.distance(from: text.startIndex, to: span.upperBound)
            for offset in lower..<upper { chars[offset] = "_" }
        }
        let replaced = String(chars)
        return replaced.utf16.count == text.utf16.count ? replaced : text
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
        let lineHasSensitiveLabel = !sensitiveMatches.isEmpty
        let sensitiveEnds = sensitiveMatches.map { $0.location + $0.length }
        let registrationEnds = registrationLabelEnds(in: full)
        return matches(labelledRegistrationPattern, in: full).compactMap { match -> NSRange? in
            guard match.location >= offset else { return nil }
            let start = match.location
            let nearestRegistration = registrationEnds.filter { $0 <= start }.max()
            let nearestSensitive = sensitiveEnds.filter { $0 <= start }.max()
            let keep: Bool
            if let sensitive = nearestSensitive, sensitive > (nearestRegistration ?? -1) {
                keep = false
            } else if nearestRegistration != nil {
                keep = true
            } else {
                let number = Range(match, in: full).map { String(full[$0]) } ?? ""
                let isClean = number.trimmingCharacters(in: CharacterSet(charactersIn: " -")).first == "T"
                keep = isClean && !lineHasSensitiveLabel
            }
            return keep ? NSRange(location: start - offset, length: match.length) : nil
        }
    }

    private static func covers(_ outer: Range<String.Index>, _ inner: Range<String.Index>) -> Bool {
        outer.lowerBound <= inner.lowerBound && inner.upperBound <= outer.upperBound
    }
}
