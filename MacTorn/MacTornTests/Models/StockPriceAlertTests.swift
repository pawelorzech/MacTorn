import XCTest
@testable import MacTorn

final class StockPriceAlertTests: XCTestCase {
    // MARK: - StockProfitLoss

    func testStockProfitLossComputesGainLossAndFlat() throws {
        let gain = try XCTUnwrap(StockProfitLoss.compute(marketValue: 342_100_000.0, costBasis: 327_900_000.0))
        XCTAssertEqual(gain.dollarDelta, 14_200_000)
        XCTAssertEqual(gain.percentDelta, 4.33058859, accuracy: 0.001)
        XCTAssertEqual(gain.direction, .gain)
        XCTAssertEqual(gain.formatted, "+$14,200,000 (+4.3%)")

        let loss = try XCTUnwrap(StockProfitLoss.compute(marketValue: 90_000_000.0, costBasis: 100_000_000.0))
        XCTAssertEqual(loss.dollarDelta, -10_000_000)
        XCTAssertEqual(loss.percentDelta, -10.0, accuracy: 0.001)
        XCTAssertEqual(loss.direction, .loss)
        XCTAssertEqual(loss.formatted, "-$10,000,000 (-10.0%)")

        let flat = try XCTUnwrap(StockProfitLoss.compute(marketValue: Int?(50_000), costBasis: Int?(50_000)))
        XCTAssertEqual(flat.dollarDelta, 0)
        XCTAssertEqual(flat.direction, .flat)
        XCTAssertEqual(flat.formatted, "$0 (0.0%)")
    }

    func testStockProfitLossRejectsInvalidOrZeroCostBasis() {
        XCTAssertNil(StockProfitLoss.compute(marketValue: 100_000.0, costBasis: 0.0))
        XCTAssertNil(StockProfitLoss.compute(marketValue: 100_000.0, costBasis: -50.0))
        XCTAssertNil(StockProfitLoss.compute(marketValue: -1.0, costBasis: 100.0))
        XCTAssertNil(StockProfitLoss.compute(marketValue: Double.nan, costBasis: 100.0))
        XCTAssertNil(StockProfitLoss.compute(marketValue: Double.infinity, costBasis: 100.0))
        XCTAssertNil(StockProfitLoss.compute(marketValue: nil, costBasis: Int?(100)))
        XCTAssertNil(StockProfitLoss.compute(marketValue: Int?(100), costBasis: nil))
    }

    // MARK: - StockTargetPriceInput

    func testStockTargetPriceInputParsesValidDecimalsAndIntegers() {
        XCTAssertEqual(StockTargetPriceInput.parse("690"), .valid(690))
        XCTAssertEqual(StockTargetPriceInput.parse("690.50"), .valid(690.5))
        XCTAssertEqual(StockTargetPriceInput.parse(" $1,250.25 "), .valid(1250.25))
        XCTAssertEqual(StockTargetPriceInput.parse(".50"), .valid(0.5))
        XCTAssertEqual(StockTargetPriceInput.parse("   "), .empty)
    }

    func testStockTargetPriceInputTreatsCommaOnlyAsThousandsSeparator() {
        XCTAssertEqual(StockTargetPriceInput.parse("1,250"), .valid(1250))
        XCTAssertEqual(StockTargetPriceInput.parse("1,234,567.5"), .valid(1_234_567.5))
        XCTAssertEqual(StockTargetPriceInput.parse("690,50"), .invalid)
        XCTAssertEqual(StockTargetPriceInput.parse(",5"), .invalid)
        XCTAssertEqual(StockTargetPriceInput.parse("1,25.0"), .invalid)
        XCTAssertEqual(StockTargetPriceInput.parse("1.000,50"), .invalid)
    }

    func testStockTargetPriceInputRejectsInvalidNonPositiveAndHugeValues() {
        XCTAssertEqual(StockTargetPriceInput.parse("0"), .nonPositive)
        XCTAssertEqual(StockTargetPriceInput.parse("0.00"), .nonPositive)
        XCTAssertEqual(StockTargetPriceInput.parse("-10"), .nonPositive)
        XCTAssertEqual(StockTargetPriceInput.parse("-$10.50"), .nonPositive)
        XCTAssertEqual(StockTargetPriceInput.parse("abc"), .invalid)
        XCTAssertEqual(StockTargetPriceInput.parse("12.34.56"), .invalid)
        XCTAssertEqual(StockTargetPriceInput.parse("999999999999999"), .tooLarge)
        XCTAssertNotNil(StockTargetPriceInput.errorMessage(for: "0", fieldName: "Buy below"))
        XCTAssertNotNil(StockTargetPriceInput.errorMessage(for: "abc", fieldName: "Sell above"))
    }

    func testValidatePairRejectsEmptyWhenRequiredAndInvertedRange() {
        let emptyRequired = StockTargetPriceInput.validatePair(buyBelow: "", sellAbove: "", requireAtLeastOne: true)
        if case .failure = emptyRequired {
            // expected
        } else {
            XCTFail("Expected failure when both fields are empty and at least one is required")
        }

        let emptyOptional = StockTargetPriceInput.validatePair(buyBelow: "", sellAbove: "", requireAtLeastOne: false)
        if case .success(let pair) = emptyOptional {
            XCTAssertNil(pair.priceFalls)
            XCTAssertNil(pair.priceReaches)
        } else {
            XCTFail("Expected success when both fields are optional")
        }

        let inverted = StockTargetPriceInput.validatePair(buyBelow: "750", sellAbove: "700")
        if case .failure(let error) = inverted {
            XCTAssertTrue(error.message.contains("lower"))
        } else {
            XCTFail("Expected failure when buyBelow >= sellAbove")
        }

        let valid = StockTargetPriceInput.validatePair(buyBelow: "690.00", sellAbove: "750.00")
        if case .success(let pair) = valid {
            XCTAssertEqual(pair.priceFalls, 690.0)
            XCTAssertEqual(pair.priceReaches, 750.0)
        } else {
            XCTFail("Expected valid pair")
        }
    }

    func testPresetPriceComputesRoundedBuyAndSellTargets() throws {
        // Exact & 2-decimal rounded negative presets
        let minus5 = try XCTUnwrap(StockTargetPriceInput.presetPrice(from: 684.20, percentDelta: -5))
        XCTAssertEqual(minus5, 649.99, accuracy: 0.0001)
        XCTAssertEqual(StockTargetPriceInput.formatForEditor(minus5), "649.99")

        let minus10 = try XCTUnwrap(StockTargetPriceInput.presetPrice(from: 684.20, percentDelta: -10))
        XCTAssertEqual(minus10, 615.78, accuracy: 0.0001)

        let minus15 = try XCTUnwrap(StockTargetPriceInput.presetPrice(from: 684.20, percentDelta: -15))
        XCTAssertEqual(minus15, 581.57, accuracy: 0.0001)

        // Positive presets with fractional rounding
        let plus5 = try XCTUnwrap(StockTargetPriceInput.presetPrice(from: 100.01, percentDelta: 5))
        XCTAssertEqual(plus5, 105.01, accuracy: 0.0001)

        let plus10 = try XCTUnwrap(StockTargetPriceInput.presetPrice(from: 700.0, percentDelta: 10))
        XCTAssertEqual(plus10, 770.0, accuracy: 0.0001)

        let plus15 = try XCTUnwrap(StockTargetPriceInput.presetPrice(from: 221.40, percentDelta: 15))
        XCTAssertEqual(plus15, 254.61, accuracy: 0.0001)

        // Downward preset from maximumPrice stays within bounds
        let maxDown = try XCTUnwrap(StockTargetPriceInput.presetPrice(from: StockTargetPriceInput.maximumPrice, percentDelta: -5))
        XCTAssertEqual(maxDown, 950_000_000_000.0, accuracy: 0.01)
    }

    func testPresetPriceRejectsInvalidBoundsAndNonFiniteInputs() {
        // Non-positive or non-finite current prices
        XCTAssertNil(StockTargetPriceInput.presetPrice(from: 0, percentDelta: -5))
        XCTAssertNil(StockTargetPriceInput.presetPrice(from: -100, percentDelta: 5))
        XCTAssertNil(StockTargetPriceInput.presetPrice(from: .nan, percentDelta: -5))
        XCTAssertNil(StockTargetPriceInput.presetPrice(from: .infinity, percentDelta: -5))
        XCTAssertNil(StockTargetPriceInput.presetPrice(from: -.infinity, percentDelta: 5))

        // Invalid percentage deltas
        XCTAssertNil(StockTargetPriceInput.presetPrice(from: 100, percentDelta: 0))
        XCTAssertNil(StockTargetPriceInput.presetPrice(from: 100, percentDelta: -100))
        XCTAssertNil(StockTargetPriceInput.presetPrice(from: 100, percentDelta: -150))

        // Rounded result falls to 0 or exceeds maximumPrice
        XCTAssertNil(StockTargetPriceInput.presetPrice(from: 0.001, percentDelta: -5))
        XCTAssertNil(StockTargetPriceInput.presetPrice(from: StockTargetPriceInput.maximumPrice, percentDelta: 5))
    }

    // MARK: - StockPriceAlertRule State Machine

    func testRuleTriggersOncePerCrossingAndRearmsAfterMovingBack() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var rule = StockPriceAlertRule(
            stockId: 7,
            acronym: "FHG",
            name: "Feathery Hotels Group",
            priceFalls: 690.0,
            priceReaches: 750.0
        )

        // Neutral price inside band: no trigger
        let neutral = rule.evaluate(currentPrice: 720.0, acronym: "FHG", name: "Feathery Hotels Group", at: now)
        XCTAssertTrue(neutral.triggers.isEmpty)
        XCTAssertFalse(rule.fallsTriggered)
        XCTAssertFalse(rule.reachesTriggered)

        // Cross sell-above target -> fires once
        let firstSell = rule.evaluate(currentPrice: 755.0, acronym: "FHG", name: "Feathery Hotels Group", at: now)
        XCTAssertEqual(firstSell.triggers.count, 1)
        XCTAssertEqual(firstSell.triggers[0].direction, .sellAbove)
        XCTAssertTrue(rule.reachesTriggered)
        XCTAssertEqual(rule.lastTriggeredReachesAt, now)

        // Subsequent poll still above target -> suppressed
        let repeatSell = rule.evaluate(currentPrice: 760.0, acronym: "FHG", name: "Feathery Hotels Group", at: now.addingTimeInterval(300))
        XCTAssertTrue(repeatSell.triggers.isEmpty)
        XCTAssertTrue(rule.reachesTriggered)

        // Price drops back below sell-above -> re-arms without firing
        let rearm = rule.evaluate(currentPrice: 740.0, acronym: "FHG", name: "Feathery Hotels Group", at: now.addingTimeInterval(600))
        XCTAssertTrue(rearm.triggers.isEmpty)
        XCTAssertTrue(rearm.stateChanged)
        XCTAssertFalse(rule.reachesTriggered)

        // Cross sell-above again -> fires again
        let secondSell = rule.evaluate(currentPrice: 750.0, acronym: "FHG", name: "Feathery Hotels Group", at: now.addingTimeInterval(900))
        XCTAssertEqual(secondSell.triggers.count, 1)
        XCTAssertEqual(secondSell.triggers[0].direction, .sellAbove)

        // Cross buy-below independently -> fires once and suppresses repeat
        let firstBuy = rule.evaluate(currentPrice: 685.0, acronym: "FHG", name: "Feathery Hotels Group", at: now.addingTimeInterval(1200))
        XCTAssertEqual(firstBuy.triggers.count, 1)
        XCTAssertEqual(firstBuy.triggers[0].direction, .buyBelow)
        XCTAssertTrue(rule.fallsTriggered)
        XCTAssertFalse(rule.reachesTriggered)

        let repeatBuy = rule.evaluate(currentPrice: 680.0, acronym: "FHG", name: "Feathery Hotels Group", at: now.addingTimeInterval(1500))
        XCTAssertTrue(repeatBuy.triggers.isEmpty)
    }

    func testDisabledRuleDoesNotFire() {
        var rule = StockPriceAlertRule(stockId: 2, acronym: "TCT", name: "Torn City Times", priceFalls: 215.0, isEnabled: false)
        let result = rule.evaluate(currentPrice: 200.0, acronym: "TCT", name: "Torn City Times", at: Date())
        XCTAssertTrue(result.triggers.isEmpty)
        XCTAssertFalse(rule.fallsTriggered)
    }

    func testRuleCodableRoundTripAndTolerantDecoding() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let original = StockPriceAlertRule(
            stockId: 12,
            acronym: "SYMP",
            name: "Symbiotic Ltd.",
            priceFalls: 650.0,
            priceReaches: 700.0,
            isEnabled: true,
            isWatched: true,
            fallsTriggered: false,
            reachesTriggered: true,
            lastTriggeredFallsAt: nil,
            lastTriggeredReachesAt: now
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(StockPriceAlertRule.self, from: data)
        XCTAssertEqual(decoded, original)

        // Partial legacy payload with only stockId and priceFalls decodes safely with defaults.
        let minimal = Data(#"{"stockId":5,"priceFalls":215.5}"#.utf8)
        let minimalDecoded = try JSONDecoder().decode(StockPriceAlertRule.self, from: minimal)
        XCTAssertEqual(minimalDecoded.stockId, 5)
        XCTAssertEqual(minimalDecoded.priceFalls, 215.5)
        XCTAssertTrue(minimalDecoded.isEnabled)
        XCTAssertFalse(minimalDecoded.isWatched)
        XCTAssertFalse(minimalDecoded.fallsTriggered)
    }

    // MARK: - Formatting & Notification Routing

    func testBatchFormatterFormatsSingleAndMultipleTriggers() throws {
        let t1 = StockPriceAlertTrigger(
            stockId: 1, acronym: "SYMP", name: "Symbiotic Ltd.",
            direction: .sellAbove, currentPrice: 705.0, targetPrice: 700.0
        )
        let single = try XCTUnwrap(StockPriceAlertBatchFormatter.notification(for: [t1]))
        XCTAssertEqual(single.title, "Stock sell target hit: SYMP")
        XCTAssertTrue(single.body.contains("$705.00"))
        XCTAssertTrue(single.body.contains("$700.00"))

        let t2 = StockPriceAlertTrigger(
            stockId: 2, acronym: "TCT", name: "Torn City Times",
            direction: .buyBelow, currentPrice: 212.5, targetPrice: 215.0
        )
        let batched = try XCTUnwrap(StockPriceAlertBatchFormatter.notification(for: [t1, t2]))
        XCTAssertEqual(batched.title, "2 stock price alerts")
        XCTAssertTrue(batched.body.contains("SYMP ↑ $705.00"))
        XCTAssertTrue(batched.body.contains("TCT ↓ $212.50"))
    }

    func testStockPriceAlertNotificationRoutesToTornStocks() {
        XCTAssertEqual(NotificationType.stockPriceAlert.url, TornLink.stocks)
    }

    func testStockPriceFormatters() {
        XCTAssertEqual(TornFormatter.formatStockPrice(684.2), "$684.20")
        XCTAssertEqual(TornFormatter.formatStockPrice(1250), "$1,250.00")
        XCTAssertEqual(TornFormatter.formatStockPrice(.nan), "Unavailable")
        XCTAssertEqual(TornFormatter.formatStockTarget(700.0), "$700")
        XCTAssertEqual(TornFormatter.formatStockTarget(690.5), "$690.50")
    }
}
