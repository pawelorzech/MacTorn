import XCTest
@testable import MacTorn

final class TradeValuationTests: XCTestCase {
    private func makeTrade(
        id: Int = 88231,
        user: Participant = Participant(id: 123456, name: "TestPlayer"),
        trader: Participant = Participant(id: 777, name: "Duke"),
        description: String = "Plushie set for cash"
    ) -> TradeV2 {
        TradeV2(
            id: id,
            user: user,
            trader: trader,
            description: description,
            completedAt: nil,
            expiresAt: 1_700_020_000,
            modifiedAt: 1_700_000_000
        )
    }

    func testGroupsSidesAndComputesMockupTotalsAndReceipt() {
        let trade = makeTrade()
        let items: [TradeDetailItem] = [
            TradeDetailItem(userId: 123456, type: "Item", details: .init(id: 206, name: "Xanax", amount: 10, days: nil)),
            TradeDetailItem(userId: 123456, type: "Item", details: .init(id: 384, name: "Camel Plushie", amount: 25, days: nil)),
            TradeDetailItem(userId: 777, type: "Money", details: .init(id: nil, name: nil, amount: 10_000_000, days: nil)),
        ]

        let valuation = TradeValuation(
            trade: trade,
            items: items,
            playerId: 123456,
            watchlistPrices: [206: 834_500],
            catalogPrices: [206: 800_000, 384: 61_250]
        )

        XCTAssertEqual(valuation.you.title, "You offer")
        XCTAssertEqual(valuation.you.cashTotal, 0)
        XCTAssertEqual(valuation.you.itemTotal, 9_876_250)
        XCTAssertEqual(valuation.you.total, 9_876_250)
        XCTAssertEqual(valuation.you.formattedTotal, "$9,876,250")
        XCTAssertFalse(valuation.you.isPartial)

        XCTAssertEqual(valuation.partner.title, "Duke offers")
        XCTAssertEqual(valuation.partner.cashTotal, 10_000_000)
        XCTAssertEqual(valuation.partner.itemTotal, 0)
        XCTAssertEqual(valuation.partner.total, 10_000_000)
        XCTAssertEqual(valuation.partner.formattedTotal, "$10,000,000")
        XCTAssertFalse(valuation.partner.isPartial)

        XCTAssertEqual(valuation.netDifference, 123_750)
        XCTAssertEqual(valuation.formattedNetDifference, "+$123,750")
        XCTAssertFalse(valuation.isPartial)
        XCTAssertFalse(valuation.hasOverflow)

        XCTAssertEqual(
            valuation.receiptText,
            """
            Trade #88231 with Duke
            You offer ($9,876,250):
            - Xanax × 10 @ $834,500 = $8,345,000
            - Camel Plushie × 25 @ $61,250 = $1,531,250
            Duke offers ($10,000,000):
            - Cash: $10,000,000
            Net difference: +$123,750
            """
        )
    }

    func testFallsBackToTradeUserIdWhenPlayerIdIsNil() {
        let trade = makeTrade(
            user: Participant(id: 500, name: "Owner"),
            trader: Participant(id: 900, name: nil)
        )
        let items: [TradeDetailItem] = [
            TradeDetailItem(userId: 500, type: "Money", details: .init(id: nil, name: nil, amount: 250_000, days: nil)),
            TradeDetailItem(userId: 900, type: "Money", details: .init(id: nil, name: nil, amount: 250_000, days: nil)),
        ]

        let valuation = TradeValuation(
            trade: trade,
            items: items,
            playerId: nil,
            watchlistPrices: [:],
            catalogPrices: [:]
        )

        XCTAssertEqual(valuation.partnerName, "Player 900")
        XCTAssertEqual(valuation.partner.title, "Player 900 offers")
        XCTAssertEqual(valuation.you.total, 250_000)
        XCTAssertEqual(valuation.partner.total, 250_000)
        XCTAssertEqual(valuation.netDifference, 0)
        XCTAssertEqual(valuation.formattedNetDifference, "$0")
    }

    func testWatchlistPricePrecedenceAndCatalogFallback() {
        let trade = makeTrade()
        let items: [TradeDetailItem] = [
            // Positive watchlist price beats catalog price
            TradeDetailItem(userId: 123456, type: "Item", details: .init(id: 1, name: "Alpha", amount: 2, days: nil)),
            // Non-positive watchlist price falls back to positive catalog price
            TradeDetailItem(userId: 123456, type: "Item", details: .init(id: 2, name: nil, amount: 3, days: nil)),
            // Missing or non-positive in both -> unpriced
            TradeDetailItem(userId: 123456, type: "Item", details: .init(id: 3, name: "Gamma", amount: 1, days: nil)),
        ]

        let valuation = TradeValuation(
            trade: trade,
            items: items,
            playerId: 123456,
            watchlistPrices: [1: 1_200, 2: 0, 3: 0],
            catalogPrices: [1: 1_000, 2: 500, 3: 0],
            itemNames: [2: "Beta"]
        )

        XCTAssertEqual(valuation.you.lines.count, 3)
        XCTAssertEqual(valuation.you.lines[0].valuation, .priced(unitPrice: 1_200, total: 2_400))
        XCTAssertEqual(valuation.you.lines[0].detailLabel, "$1,200 ea")
        XCTAssertEqual(valuation.you.lines[1].primaryLabel, "Beta × 3")
        XCTAssertEqual(valuation.you.lines[1].valuation, .priced(unitPrice: 500, total: 1_500))
        XCTAssertEqual(valuation.you.lines[2].valuation, .unpriced)
        XCTAssertEqual(valuation.you.lines[2].formattedTotal, "Unpriced")

        XCTAssertEqual(valuation.you.itemTotal, 3_900)
        XCTAssertEqual(valuation.you.total, 3_900)
        XCTAssertTrue(valuation.you.isPartial)
        XCTAssertEqual(valuation.you.formattedTotal, "$3,900 (partial)")
        XCTAssertTrue(valuation.isPartial)
        XCTAssertEqual(valuation.netDifference, -3_900)
        XCTAssertEqual(valuation.formattedNetDifference, "-$3,900 (partial)")
    }

    func testMarksNonCashNonItemAssetsAsUnpricedInsteadOfZero() {
        let trade = makeTrade()
        let items: [TradeDetailItem] = [
            TradeDetailItem(userId: 123456, type: "Property", details: .init(id: 42, name: "Private Island", amount: nil, days: nil)),
            TradeDetailItem(userId: 123456, type: "NAP", details: .init(id: nil, name: nil, amount: nil, days: 30)),
            TradeDetailItem(userId: 777, type: "Faction", details: .init(id: 99, name: "Monarch", amount: nil, days: nil)),
            TradeDetailItem(userId: 777, type: "Company", details: .init(id: 12, name: "Oil Rig", amount: nil, days: nil)),
        ]

        let valuation = TradeValuation(
            trade: trade,
            items: items,
            playerId: 123456,
            watchlistPrices: [:],
            catalogPrices: [:]
        )

        XCTAssertTrue(valuation.you.hasUnpricedItems)
        XCTAssertFalse(valuation.you.hasPricedItems)
        XCTAssertEqual(valuation.you.formattedTotal, "Unpriced")
        XCTAssertEqual(valuation.you.lines[0].primaryLabel, "Property: Private Island")
        XCTAssertEqual(valuation.you.lines[0].formattedTotal, "Unpriced")
        XCTAssertEqual(valuation.you.lines[1].primaryLabel, "NAP")
        XCTAssertEqual(valuation.you.lines[1].detailLabel, "30 days")
        XCTAssertEqual(valuation.you.lines[1].formattedTotal, "Unpriced")

        XCTAssertTrue(valuation.partner.hasUnpricedItems)
        XCTAssertFalse(valuation.partner.hasPricedItems)
        XCTAssertEqual(valuation.partner.formattedTotal, "Unpriced")
        XCTAssertEqual(valuation.partner.lines[0].primaryLabel, "Faction: Monarch")
        XCTAssertEqual(valuation.partner.lines[1].primaryLabel, "Company: Oil Rig")

        XCTAssertTrue(valuation.isPartial)
        XCTAssertEqual(valuation.formattedNetDifference, "Unpriced")
        XCTAssertTrue(valuation.receiptText.contains("- Property: Private Island (Unpriced)"))
        XCTAssertTrue(valuation.receiptText.contains("- NAP (30 days) (Unpriced)"))
        XCTAssertTrue(valuation.receiptText.contains("Net difference: Unpriced"))
    }

    func testNegativeNetDifferenceWhenOfferingMoreThanPartner() {
        let trade = makeTrade()
        let items: [TradeDetailItem] = [
            TradeDetailItem(userId: 123456, type: "Money", details: .init(id: nil, name: nil, amount: 5_000_000, days: nil)),
            TradeDetailItem(userId: 777, type: "Money", details: .init(id: nil, name: nil, amount: 4_250_000, days: nil)),
        ]

        let valuation = TradeValuation(
            trade: trade,
            items: items,
            playerId: 123456,
            watchlistPrices: [:],
            catalogPrices: [:]
        )

        XCTAssertEqual(valuation.netDifference, -750_000)
        XCTAssertEqual(valuation.formattedNetDifference, "-$750,000")
        XCTAssertFalse(valuation.isPartial)
    }

    func testOverflowSafetyProducesUnavailable() {
        let trade = makeTrade()
        let hugeQuantityItems: [TradeDetailItem] = [
            TradeDetailItem(userId: 123456, type: "Item", details: .init(id: 206, name: "Xanax", amount: Int.max, days: nil)),
            TradeDetailItem(userId: 777, type: "Money", details: .init(id: nil, name: nil, amount: 1_000, days: nil)),
        ]

        let productOverflow = TradeValuation(
            trade: trade,
            items: hugeQuantityItems,
            playerId: 123456,
            watchlistPrices: [206: 834_500],
            catalogPrices: [:]
        )

        XCTAssertTrue(productOverflow.you.lines[0].isOverflow)
        XCTAssertEqual(productOverflow.you.lines[0].formattedTotal, "Unavailable")
        XCTAssertNil(productOverflow.you.itemTotal)
        XCTAssertNil(productOverflow.you.total)
        XCTAssertEqual(productOverflow.you.formattedTotal, "Unavailable")
        XCTAssertNil(productOverflow.netDifference)
        XCTAssertEqual(productOverflow.formattedNetDifference, "Unavailable")
        XCTAssertTrue(productOverflow.hasOverflow)
        XCTAssertFalse(productOverflow.isPartial)

        let combinedSumOverflowItems: [TradeDetailItem] = [
            TradeDetailItem(userId: 123456, type: "Money", details: .init(id: nil, name: nil, amount: Int.max - 10, days: nil)),
            TradeDetailItem(userId: 123456, type: "Item", details: .init(id: 1, name: "Item", amount: 1, days: nil)),
        ]

        let sumOverflow = TradeValuation(
            trade: trade,
            items: combinedSumOverflowItems,
            playerId: 123456,
            watchlistPrices: [:],
            catalogPrices: [1: 100]
        )

        XCTAssertEqual(sumOverflow.you.cashTotal, Int.max - 10)
        XCTAssertEqual(sumOverflow.you.itemTotal, 100)
        XCTAssertNil(sumOverflow.you.total)
        XCTAssertEqual(sumOverflow.you.formattedTotal, "Unavailable")
        XCTAssertNil(sumOverflow.netDifference)
        XCTAssertEqual(sumOverflow.formattedNetDifference, "Unavailable")
    }

    func testEmptySideRendersNoneInReceipt() {
        let trade = makeTrade()
        let items: [TradeDetailItem] = [
            TradeDetailItem(userId: 777, type: "Money", details: .init(id: nil, name: nil, amount: 500_000, days: nil)),
        ]

        let valuation = TradeValuation(
            trade: trade,
            items: items,
            playerId: 123456,
            watchlistPrices: [:],
            catalogPrices: [:]
        )

        XCTAssertEqual(valuation.you.total, 0)
        XCTAssertEqual(valuation.you.formattedTotal, "$0")
        XCTAssertEqual(valuation.netDifference, 500_000)
        XCTAssertEqual(
            valuation.receiptText,
            """
            Trade #88231 with Duke
            You offer ($0):
            - None
            Duke offers ($500,000):
            - Cash: $500,000
            Net difference: +$500,000
            """
        )
    }
}
