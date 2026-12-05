import Foundation
import Testing
@testable import KakeiMatchCore

/// Exact input/expected yen from src/lib/local-receipts.test.ts, "receipt category allocations".
struct ReceiptAllocationTests {
    private func value() throws -> KMConfirmedReceipt {
        .init(merchant: "Synthetic", purchasedDate: try KMDate("2026-09-30"), purchasedTime: nil, totalAmountYen: 1400,
            categoryId: "food", accountId: "cash", items: [
                .init(id: "a", name: "Synthetic apple", amountYen: 1000, categoryId: "food"),
                .init(id: "b", name: "Synthetic soap", amountYen: 500, categoryId: "household")],
            adjustments: [.init(id: "discount", label: "値引き", amountYen: -100, targetItemId: "a")])
    }
    private func amounts(_ value: KMConfirmedReceipt) throws -> [Int] { try KMReceiptAllocation.allocations(value).map(\.amountYen) }
    @Test func targetedDiscountAndInclusiveExternalTax() throws {
        var input = try value()
        #expect(try amounts(input) == [900, 500])
        input.taxAmountYen = 140 // inclusive: do not add it twice.
        #expect(try amounts(input) == [900, 500])
        input.totalAmountYen = 1540
        #expect(try amounts(input) == [990, 550])
        input.totalAmountYen = 1541
        #expect(throws: (any Error).self) { try amounts(input) }
    }
    @Test func untargetedDiscountAfterTargetedBeforeTaxAndPositiveAdjustment() throws {
        var input = try value()
        input.adjustments = [.init(id: "d", label: "クーポン", amountYen: -100)]
        #expect(try amounts(input) == [933, 467])
        input.adjustments = [.init(id: "t", label: "値引き", amountYen: -100, targetItemId: "a"), .init(id: "u", label: "クーポン", amountYen: -140)]
        input.totalAmountYen = 1260
        #expect(try amounts(input) == [810, 450])
        input.totalAmountYen = 1386; input.taxAmountYen = 126
        #expect(try amounts(input) == [891, 495])
        input.adjustments = [.init(id: "u", label: "調整", amountYen: 30)]; input.totalAmountYen = 1530; input.taxAmountYen = nil
        #expect(try amounts(input) == [1020, 510])
    }
    @Test func roundingStableTiesAndLargeProductsAreExact() throws {
        var input = try value(); input.adjustments = []; input.taxAmountYen = 1; input.totalAmountYen = 4
        input.items![0].amountYen = 1; input.items![1].amountYen = 2
        #expect(try amounts(input) == [1, 3])
        input.items![1].amountYen = 1; input.totalAmountYen = 3
        #expect(try amounts(input) == [2, 1])
        input.items![0].amountYen = 4_000_000_000; input.items![1].amountYen = 2_000_000_000
        input.totalAmountYen = 6_600_000_000; input.taxAmountYen = 600_000_000
        #expect(try amounts(input) == [4_400_000_000, 2_200_000_000])
        // Product exceeds UInt64, but quotient/remainder stay exact inside JS safe yen limits.
        input.items![0].amountYen = 4_000_000_000_000_000; input.items![1].amountYen = 2_000_000_000_000_000
        input.totalAmountYen = 6_600_000_000_000_000; input.taxAmountYen = 600_000_000_000_000
        #expect(try amounts(input) == [4_400_000_000_000_000, 2_200_000_000_000_000])
    }
    @Test func fullyDiscountedCategorySingleCategoryUncertaintyAndZero() throws {
        var input = try value()
        input.adjustments![0].amountYen = -1000; input.totalAmountYen = 550; input.taxAmountYen = 50
        #expect(try KMReceiptAllocation.allocations(input) == [.init(categoryId: "household", amountYen: 550)])
        input = try value(); input.items = [.init(id: "a", name: "Synthetic", amountYen: nil)]
        #expect(try KMReceiptAllocation.allocations(input) == [.init(categoryId: "food", amountYen: 1400)])
        input.totalAmountYen = 0
        #expect(try amounts(input) == [0])
        #expect(throws: (any Error).self) { try KMReceiptAllocation.validate(input, allowZero: false) }
        try KMReceiptAllocation.validate(input, allowZero: true)
    }
    @Test func invalidTargetMissingAmountsMismatchNegativeAndOverflow() throws {
        var input = try value(); input.adjustments![0].targetItemId = "deleted"
        #expect(throws: (any Error).self) { try amounts(input) }
        input = try value(); input.totalAmountYen = 1500
        #expect(throws: (any Error).self) { try amounts(input) }
        input = try value(); input.items![0].amountYen = nil
        #expect(throws: (any Error).self) { try amounts(input) }
        input = try value(); input.adjustments![0].amountYen = -1001
        #expect(throws: (any Error).self) { try amounts(input) }
        input = try value(); input.items![0].amountYen = KMYen.maxSafe
        #expect(throws: (any Error).self) { try amounts(input) }
        input = try value(); input.items![0].id = input.items![1].id
        #expect(throws: (any Error).self) { try KMReceiptAllocation.validate(input, allowZero: true) }
    }

    @Test func taxRateGroupsAllocateWithTargetedDiscountAndTotalMatch() throws {
        let input = KMConfirmedReceipt(
            merchant: "Synthetic Mart",
            purchasedDate: try KMDate("2026-10-14"),
            purchasedTime: nil,
            totalAmountYen: 2331,
            categoryId: "food",
            accountId: "cash",
            taxAmountYen: 183,
            items: [
                .init(id: "food-1", name: "Synthetic rice", amountYen: 1120, categoryId: "food", taxRatePercent: 8),
                .init(id: "food-2", name: "Synthetic milk", amountYen: 500, categoryId: "food", taxRatePercent: 8),
                .init(id: "daily-1", name: "Synthetic detergent", amountYen: 598, categoryId: "household", taxRatePercent: 10),
            ],
            adjustments: [
                .init(id: "discount-1", label: "値引き", amountYen: -70, targetItemId: "food-1"),
            ],
            taxes: [
                .init(ratePercent: 8, taxableAmountYen: 1550, taxAmountYen: 124),
                .init(ratePercent: 10, taxableAmountYen: 598, taxAmountYen: 59),
            ]
        )
        try KMReceiptAllocation.validate(input, allowZero: false)
        let allocations = try KMReceiptAllocation.allocations(input)
        #expect(allocations == [
            .init(categoryId: "food", amountYen: 1674),
            .init(categoryId: "household", amountYen: 657),
        ])
        #expect(allocations.reduce(0) { $0 + $1.amountYen } == 2331)
    }

    @Test func taxRateGroupLargestRemainderAndPartialTaxRateFallback() throws {
        // Multiple categories within the same tax rate group use largest remainder on the group subtotal.
        let sameGroup = KMConfirmedReceipt(
            merchant: "Synthetic Mart",
            purchasedDate: try KMDate("2026-10-14"),
            purchasedTime: nil,
            totalAmountYen: 1676,
            categoryId: "food",
            accountId: "cash",
            taxAmountYen: 126,
            items: [
                .init(id: "a", name: "Synthetic apple", amountYen: 1000, categoryId: "food", taxRatePercent: 8),
                .init(id: "b", name: "Synthetic snack", amountYen: 550, categoryId: "entertainment", taxRatePercent: 8),
                .init(id: "c", name: "Synthetic soap", amountYen: 100, categoryId: "household", taxRatePercent: 10),
            ],
            adjustments: [
                .init(id: "d", label: "値引き", amountYen: -100, targetItemId: "a"),
            ],
            taxes: [
                .init(ratePercent: 8, taxableAmountYen: 1450, taxAmountYen: 116),
                .init(ratePercent: 10, taxableAmountYen: 100, taxAmountYen: 10),
            ]
        )
        // 8% group subtotal = 900 + 550 = 1450, tax = 116 -> 116*900/1450 = 72, 116*550/1450 = 44.
        #expect(try KMReceiptAllocation.allocations(sameGroup) == [
            .init(categoryId: "food", amountYen: 972),
            .init(categoryId: "entertainment", amountYen: 594),
            .init(categoryId: "household", amountYen: 110),
        ])

        // Partial tax-rate assignment: 8% group gets its 80 yen tax, remaining 50 yen falls back to overall amount ratio.
        let partial = KMConfirmedReceipt(
            merchant: "Synthetic Partial",
            purchasedDate: try KMDate("2026-10-14"),
            purchasedTime: nil,
            totalAmountYen: 1630,
            categoryId: "food",
            accountId: "cash",
            taxAmountYen: 130,
            items: [
                .init(id: "a", name: "Synthetic food", amountYen: 1000, categoryId: "food", taxRatePercent: 8),
                .init(id: "b", name: "Synthetic soap", amountYen: 500, categoryId: "household", taxRatePercent: nil),
            ],
            adjustments: nil,
            taxes: [
                .init(ratePercent: 8, taxableAmountYen: 1000, taxAmountYen: 80),
            ]
        )
        // Overall ratio 1000:500 = 2:1 on remaining 50 yen -> +33 to food, +17 to household.
        let partialAllocations = try KMReceiptAllocation.allocations(partial)
        #expect(partialAllocations == [
            .init(categoryId: "food", amountYen: 1113),
            .init(categoryId: "household", amountYen: 517),
        ])
        #expect(partialAllocations.reduce(0) { $0 + $1.amountYen } == 1630)
    }

    @Test func mixedInclusiveAndExclusiveGroupsAndValidationRejectsInvalidRates() throws {
        // 8% printed tax-inclusive (1080 = 1000 + 80), 10% printed tax-exclusive (500 + 50).
        let mixed = KMConfirmedReceipt(
            merchant: "Synthetic Mixed",
            purchasedDate: try KMDate("2026-10-14"),
            purchasedTime: nil,
            totalAmountYen: 1630,
            categoryId: "food",
            accountId: "cash",
            taxAmountYen: 130,
            items: [
                .init(id: "a", name: "Synthetic bento", amountYen: 1080, categoryId: "food", taxRatePercent: 8),
                .init(id: "b", name: "Synthetic wrap", amountYen: 500, categoryId: "household", taxRatePercent: 10),
            ],
            adjustments: nil,
            taxes: [
                .init(ratePercent: 8, taxableAmountYen: 1000, taxAmountYen: 80),
                .init(ratePercent: 10, taxableAmountYen: 500, taxAmountYen: 50),
            ]
        )
        #expect(try KMReceiptAllocation.allocations(mixed) == [
            .init(categoryId: "food", amountYen: 1080),
            .init(categoryId: "household", amountYen: 550),
        ])

        var invalidRate = mixed
        invalidRate.items![0].taxRatePercent = 101
        #expect(throws: (any Error).self) { try KMReceiptAllocation.validate(invalidRate, allowZero: true) }

        var negativeTax = mixed
        negativeTax.taxes![0].taxAmountYen = -1
        #expect(throws: (any Error).self) { try KMReceiptAllocation.validate(negativeTax, allowZero: true) }
        #expect(throws: (any Error).self) { try KMReceiptAllocation.allocations(negativeTax) }
    }
}
