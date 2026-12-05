import Foundation

/// apps/pwa/src/local-receipts.ts receiptAllocations / distributeProportionally.
/// Order is first item appearance; full-width UInt multiplication mirrors TS BigInt exactly.
enum KMReceiptAllocation {
    struct Allocation: Equatable, Sendable {
        var categoryId: String
        var amountYen: Int
    }
    private struct MergedTax {
        var ratePercent: Int
        var taxableAmountYen: Int?
        var taxAmountYen: Int
        var hasNilTaxable: Bool
    }
    private static func fail() -> KMDataError {
        .invalidData("カテゴリ配分を確認してください。品目と値引きの合計を入力した合計金額に合わせてください。")
    }
    static func validate(_ value: KMConfirmedReceipt, allowZero: Bool) throws {
        let items = value.items ?? [], adjustments = value.adjustments ?? [], taxes = value.taxes ?? []
        guard !KMPayeeNormalization.trimmed(value.merchant).isEmpty, value.merchant.utf16.count <= 200,
              !value.categoryId.isEmpty, !value.accountId.isEmpty, (value.memo?.utf16.count ?? 0) <= 2000,
              try KMYen.checked(value.totalAmountYen) >= (allowZero ? 0 : 1), items.count <= 100, adjustments.count <= 100, taxes.count <= 100,
              Set(items.map(\.id) + adjustments.map(\.id)).count == items.count + adjustments.count else { throw fail() }
        if let time = value.purchasedTime {
            guard time.range(of: "^(?:[01][0-9]|2[0-3]):[0-5][0-9]$", options: .regularExpression) != nil else { throw fail() }
        }
        if let tax = value.taxAmountYen { guard try KMYen.checked(tax) >= 0 else { throw fail() } }
        for tax in taxes {
            guard (0...100).contains(tax.ratePercent), try KMYen.checked(tax.taxAmountYen) >= 0 else { throw fail() }
            if let taxable = tax.taxableAmountYen { guard try KMYen.checked(taxable) >= 0 else { throw fail() } }
        }
        for item in items {
            guard !item.id.isEmpty, !KMPayeeNormalization.trimmed(item.name).isEmpty, item.categoryId != "" else { throw fail() }
            if let amount = item.amountYen { guard try KMYen.checked(amount) >= 0 else { throw fail() } }
            if let price = item.unitPriceYen { guard try KMYen.checked(price) >= 0 else { throw fail() } }
            if let quantity = item.quantity { guard !quantity.isNaN, quantity > 0 else { throw fail() } }
            if let rate = item.taxRatePercent { guard (0...100).contains(rate) else { throw fail() } }
        }
        for adjustment in adjustments {
            guard !adjustment.id.isEmpty, !KMPayeeNormalization.trimmed(adjustment.label).isEmpty else { throw fail() }
            _ = try KMYen.checked(adjustment.amountYen)
            if let target = adjustment.targetItemId { guard items.contains(where: { $0.id == target }) else { throw fail() } }
        }
    }
    static func allocations(_ value: KMConfirmedReceipt) throws -> [Allocation] {
        if value.totalAmountYen == 0 { return [.init(categoryId: value.categoryId, amountYen: 0)] }
        let items = value.items ?? []
        var keys: [String] = []
        for item in items {
            let key = item.categoryId ?? value.categoryId
            if !keys.contains(key) { keys.append(key) }
        }
        if keys.count <= 1 { return [.init(categoryId: keys.first ?? value.categoryId, amountYen: value.totalAmountYen)] }
        var totals = keys.map { Allocation(categoryId: $0, amountYen: 0) }
        var groupByRate: [Int: [Int]] = [:]
        for item in items {
            guard let amount = item.amountYen, let index = keys.firstIndex(of: item.categoryId ?? value.categoryId) else { throw fail() }
            totals[index].amountYen = try KMYen.add(totals[index].amountYen, amount)
            if let rate = item.taxRatePercent {
                var row = groupByRate[rate] ?? Array(repeating: 0, count: keys.count)
                row[index] = try KMYen.add(row[index], amount)
                groupByRate[rate] = row
            }
        }
        var untargeted = 0
        for adjustment in value.adjustments ?? [] {
            guard let target = adjustment.targetItemId else { untargeted = try KMYen.add(untargeted, adjustment.amountYen); continue }
            guard let item = items.first(where: { $0.id == target }), let index = keys.firstIndex(of: item.categoryId ?? value.categoryId) else { throw fail() }
            totals[index].amountYen = try KMYen.add(totals[index].amountYen, adjustment.amountYen)
            guard totals[index].amountYen >= 0 else { throw fail() }
            if let rate = item.taxRatePercent {
                var row = groupByRate[rate] ?? Array(repeating: 0, count: keys.count)
                row[index] = try KMYen.add(row[index], adjustment.amountYen)
                guard row[index] >= 0 else { throw fail() }
                groupByRate[rate] = row
            }
        }
        if untargeted != 0 { try distribute(&totals, amount: untargeted) }
        let sum = try totals.reduce(0) { try KMYen.add($0, $1.amountYen) }
        if sum != value.totalAmountYen {
            let diff = try KMYen.add(value.totalAmountYen, -sum)
            guard sum > 0, diff > 0 else { throw fail() }
            try applyExternalTaxes(
                to: &totals,
                diff: diff,
                singleTax: value.taxAmountYen,
                taxes: value.taxes ?? [],
                groupByRate: groupByRate
            )
        }
        guard (try totals.reduce(0, { try KMYen.add($0, $1.amountYen) })) == value.totalAmountYen else { throw fail() }
        return totals.filter { $0.amountYen > 0 }
    }
    private static func applyExternalTaxes(
        to totals: inout [Allocation],
        diff: Int,
        singleTax: Int?,
        taxes: [KMReceiptTax],
        groupByRate: [Int: [Int]]
    ) throws {
        if taxes.isEmpty {
            guard let tax = singleTax, tax > 0, diff == tax else { throw fail() }
            try distribute(&totals, amount: tax)
            return
        }
        let merged = try mergeTaxes(taxes)
        let taxesTotal = try merged.reduce(0) { try KMYen.add($0, $1.taxAmountYen) }
        let applicable: [MergedTax]
        if taxesTotal > 0, diff == taxesTotal {
            applicable = merged.filter { $0.taxAmountYen > 0 }
        } else {
            let externalCandidates = try merged.filter { tax in
                guard tax.taxAmountYen > 0 else { return false }
                guard !tax.hasNilTaxable, let taxable = tax.taxableAmountYen,
                      let groupAmounts = groupByRate[tax.ratePercent] else { return true }
                let groupSum = try groupAmounts.reduce(0, KMYen.add)
                return try KMYen.add(taxable, tax.taxAmountYen) != groupSum
            }
            let candidateTotal = try externalCandidates.reduce(0) { try KMYen.add($0, $1.taxAmountYen) }
            if candidateTotal > 0, diff == candidateTotal {
                applicable = externalCandidates
            } else if let tax = singleTax, tax > 0, diff == tax {
                applicable = candidateTotal <= diff ? externalCandidates : []
            } else {
                throw fail()
            }
        }
        var increments = Array(repeating: 0, count: totals.count)
        var allocated = 0
        for tax in applicable {
            guard let row = groupByRate[tax.ratePercent] else { continue }
            let rowSum = try row.reduce(0, KMYen.add)
            guard rowSum > 0 else { continue }
            let groupShares = try shares(for: row, amount: tax.taxAmountYen)
            for index in totals.indices {
                increments[index] = try KMYen.add(increments[index], groupShares[index])
            }
            allocated = try KMYen.add(allocated, tax.taxAmountYen)
        }
        let remainingTax = try KMYen.add(diff, -allocated)
        if remainingTax > 0 {
            let fallbackShares = try shares(for: totals.map(\.amountYen), amount: remainingTax)
            for index in totals.indices {
                increments[index] = try KMYen.add(increments[index], fallbackShares[index])
            }
        }
        for index in totals.indices {
            totals[index].amountYen = try KMYen.add(totals[index].amountYen, increments[index])
        }
    }
    private static func mergeTaxes(_ taxes: [KMReceiptTax]) throws -> [MergedTax] {
        var merged: [MergedTax] = []
        for tax in taxes {
            guard (0...100).contains(tax.ratePercent), try KMYen.checked(tax.taxAmountYen) >= 0 else { throw fail() }
            if let taxable = tax.taxableAmountYen { guard try KMYen.checked(taxable) >= 0 else { throw fail() } }
            if let index = merged.firstIndex(where: { $0.ratePercent == tax.ratePercent }) {
                merged[index].taxAmountYen = try KMYen.add(merged[index].taxAmountYen, tax.taxAmountYen)
                if let current = merged[index].taxableAmountYen, let added = tax.taxableAmountYen, !merged[index].hasNilTaxable {
                    merged[index].taxableAmountYen = try KMYen.add(current, added)
                } else {
                    merged[index].taxableAmountYen = nil
                    merged[index].hasNilTaxable = true
                }
            } else {
                merged.append(.init(
                    ratePercent: tax.ratePercent,
                    taxableAmountYen: tax.taxableAmountYen,
                    taxAmountYen: tax.taxAmountYen,
                    hasNilTaxable: tax.taxableAmountYen == nil
                ))
            }
        }
        return merged
    }
    private static func distribute(_ totals: inout [Allocation], amount: Int) throws {
        let allocated = try shares(for: totals.map(\.amountYen), amount: amount)
        for index in totals.indices {
            totals[index].amountYen = try KMYen.add(totals[index].amountYen, amount < 0 ? -allocated[index] : allocated[index])
            guard totals[index].amountYen >= 0 else { throw fail() }
        }
    }
    private static func shares(for amounts: [Int], amount: Int) throws -> [Int] {
        let sum = try amounts.reduce(0, KMYen.add)
        guard sum > 0, amounts.allSatisfy({ $0 >= 0 }) else { throw fail() }
        let magnitude = UInt(try KMYen.checked(amount).magnitude), denominator = UInt(sum)
        var values: [Int] = [], remainders: [UInt] = []
        for entry in amounts {
            let product = UInt(entry).multipliedFullWidth(by: magnitude)
            let division = denominator.dividingFullWidth(product)
            values.append(Int(division.quotient)); remainders.append(division.remainder)
        }
        let remaining = Int(magnitude) - values.reduce(0, +)
        let ranked = amounts.indices.sorted { remainders[$0] == remainders[$1] ? $0 < $1 : remainders[$0] > remainders[$1] }
        for index in ranked.prefix(remaining) { values[index] += 1 }
        return values
    }
}
