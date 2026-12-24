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

    func testSpokenTargetSummaryUsesNaturalLanguageWithoutRawGlyphs() {
        let both = StockPriceAlertRule(stockId: 1, priceFalls: 690.0, priceReaches: 750.0)
        XCTAssertEqual(both.spokenTargetSummary, "buy below $690 and sell above $750")

        let buyOnly = StockPriceAlertRule(stockId: 2, priceFalls: 690.5, priceReaches: nil)
        XCTAssertEqual(buyOnly.spokenTargetSummary, "buy below $690.50")

        let sellOnly = StockPriceAlertRule(stockId: 3, priceFalls: nil, priceReaches: 750.0)
        XCTAssertEqual(sellOnly.spokenTargetSummary, "sell above $750")

        let none = StockPriceAlertRule(stockId: 4, priceFalls: nil, priceReaches: nil, isWatched: true)
        XCTAssertNil(none.spokenTargetSummary)

        for summary in [both.spokenTargetSummary, buyOnly.spokenTargetSummary, sellOnly.spokenTargetSummary].compactMap({ $0 }) {
            XCTAssertFalse(summary.contains("·"))
            XCTAssertFalse(summary.contains("↓"))
            XCTAssertFalse(summary.contains("↑"))
            XCTAssertFalse(summary.contains("/sh"))
        }
    }

    func testSpokenWatchedDetailSummaryUsesNaturalLanguageWithoutRawGlyphs() {
        let both = StockPriceAlertRule(stockId: 1, priceFalls: 690.0, priceReaches: 750.0, isWatched: true)
        XCTAssertEqual(both.spokenWatchedDetailSummary, "Unowned, buy below $690 and sell above $750")

        let buyOnly = StockPriceAlertRule(stockId: 2, priceFalls: 215.0, priceReaches: nil, isWatched: true)
        XCTAssertEqual(buyOnly.spokenWatchedDetailSummary, "Unowned, buy below $215")

        let sellOnly = StockPriceAlertRule(stockId: 3, priceFalls: nil, priceReaches: 700.0, isWatched: true)
        XCTAssertEqual(sellOnly.spokenWatchedDetailSummary, "Unowned, sell above $700")

        let none = StockPriceAlertRule(stockId: 4, priceFalls: nil, priceReaches: nil, isWatched: true)
        XCTAssertEqual(none.spokenWatchedDetailSummary, "Unowned, no price alert set")

        for summary in [
            both.spokenWatchedDetailSummary,
            buyOnly.spokenWatchedDetailSummary,
            sellOnly.spokenWatchedDetailSummary,
            none.spokenWatchedDetailSummary,
        ] {
            XCTAssertFalse(summary.contains("·"))
            XCTAssertFalse(summary.contains("↓"))
            XCTAssertFalse(summary.contains("↑"))
            XCTAssertFalse(summary.contains("/sh"))
        }
    }

    func testWatchStockSubmissionResolvesTopCandidateAndValidatesErrors() {
        let validWithTargets = WatchStockSubmission.resolve(
            query: "TCT",
            buyBelow: "210",
            sellAbove: "250.50",
            hasCatalog: true,
            candidates: ["TCT", "TSB"]
        )
        XCTAssertEqual(validWithTargets, .ready(candidate: "TCT", priceFalls: 210.0, priceReaches: 250.5))

        let validWithoutTargets = WatchStockSubmission.resolve(
            query: "",
            buyBelow: "",
            sellAbove: "",
            hasCatalog: true,
            candidates: ["FHG"]
        )
        XCTAssertEqual(validWithoutTargets, .ready(candidate: "FHG", priceFalls: nil, priceReaches: nil))

        let emptySearchSeveralCandidates = WatchStockSubmission.resolve(
            query: "   ",
            buyBelow: "",
            sellAbove: "",
            hasCatalog: true,
            candidates: ["FHG", "SYMP"]
        )
        XCTAssertEqual(emptySearchSeveralCandidates, .error("Type a stock name or pick one from the list."))

        let noCatalog = WatchStockSubmission.resolve(
            query: "TCT",
            buyBelow: "",
            sellAbove: "",
            hasCatalog: false,
            candidates: [String]()
        )
        if case .error(let message) = noCatalog {
            XCTAssertTrue(message.contains("catalog"))
        } else {
            XCTFail("Expected catalog loading error")
        }

        let unmatched = WatchStockSubmission.resolve(
            query: "ZZZZ",
            buyBelow: "",
            sellAbove: "",
            hasCatalog: true,
            candidates: [String]()
        )
        if case .error(let message) = unmatched {
            XCTAssertTrue(message.contains("ZZZZ"))
        } else {
            XCTFail("Expected unmatched stock error")
        }

        let allWatched = WatchStockSubmission.resolve(
            query: "   ",
            buyBelow: "",
            sellAbove: "",
            hasCatalog: true,
            candidates: [String]()
        )
        if case .error(let message) = allWatched {
            XCTAssertTrue(message.contains("already owned or watched"))
        } else {
            XCTFail("Expected all-watched error")
        }

        let invalidPrice = WatchStockSubmission.resolve(
            query: "TCT",
            buyBelow: "abc",
            sellAbove: "",
            hasCatalog: true,
            candidates: ["TCT"]
        )
        if case .error(let message) = invalidPrice {
            XCTAssertTrue(message.contains("Buy below"))
        } else {
            XCTFail("Expected invalid price error")
        }

        let invertedRange = WatchStockSubmission.resolve(
            query: "TCT",
            buyBelow: "750",
            sellAbove: "700",
            hasCatalog: true,
            candidates: ["TCT"]
        )
        if case .error(let message) = invertedRange {
            XCTAssertTrue(message.contains("lower"))
        } else {
            XCTFail("Expected inverted range error")
        }
    }

    func testPendingStockAlertUndoMessagesAndAnnouncements() {
        let rule = StockPriceAlertRule(stockId: 7, acronym: "FHG", name: "Feathery Hotels Group", priceFalls: 690.0, isWatched: true)

        let cleared = PendingStockAlertUndo.targetsCleared(rule: rule, label: "FHG")
        XCTAssertEqual(cleared.rule, rule)
        XCTAssertFalse(cleared.expectsRemovedRule)
        XCTAssertEqual(cleared.message, "FHG price alert cleared")
        XCTAssertEqual(cleared.scheduleAnnouncement, "FHG price alert cleared. Undo available.")
        XCTAssertEqual(cleared.restoreAnnouncement, "FHG price alert restored.")

        let removed = PendingStockAlertUndo.watchRemoved(rule: rule, label: "FHG")
        XCTAssertEqual(removed.rule, rule)
        XCTAssertTrue(removed.expectsRemovedRule)
        XCTAssertEqual(removed.message, "FHG removed from watched stocks")
        XCTAssertEqual(removed.scheduleAnnouncement, "FHG removed from watched stocks. Undo available.")
        XCTAssertEqual(removed.restoreAnnouncement, "FHG restored to watched stocks.")
    }

    @MainActor
    func testStockAlertUndoInvalidatesOnlyWhenMatchingStockIsEditedOrReadded() {
        let controller = UndoController<PendingStockAlertUndo>(window: .seconds(60)) { _ in }
        let rule = StockPriceAlertRule(stockId: 7, acronym: "FHG", name: "Feathery Hotels Group", priceFalls: 690.0, isWatched: true)

        // Sequence 1: Clear targets, edit a different stock (keeps pending), then edit same stock (invalidates).
        let cleared = PendingStockAlertUndo.targetsCleared(rule: rule, label: "FHG")
        controller.schedule(cleared, reduceMotion: true, announcement: cleared.scheduleAnnouncement) {}
        XCTAssertEqual(controller.pending, cleared)

        controller.invalidateIfMatching(stockId: 2, reduceMotion: true)
        XCTAssertEqual(controller.pending, cleared)

        controller.invalidateIfMatching(stockId: 7, reduceMotion: true)
        XCTAssertNil(controller.pending)

        // Sequence 2: Remove watch, re-add a different stock (keeps pending), then re-add same stock (invalidates).
        let removed = PendingStockAlertUndo.watchRemoved(rule: rule, label: "FHG")
        controller.schedule(removed, reduceMotion: true, announcement: removed.scheduleAnnouncement) {}
        XCTAssertEqual(controller.pending, removed)

        controller.invalidateIfMatching(stockId: 2, reduceMotion: true)
        XCTAssertEqual(controller.pending, removed)

        controller.invalidateIfMatching(stockId: 7, reduceMotion: true)
        XCTAssertNil(controller.pending)
    }
}
