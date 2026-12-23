import XCTest
@testable import MacTorn

final class StockBenefitBlockPlanTests: XCTestCase {
    // MARK: - Acceptance Scenario & Exponential Doubling

    func testOwnedDividendBlockOneHeadingToBlockTwo() throws {
        let stock = StockV2(
            id: 1,
            shares: 750_000,
            bonus: .init(available: false, increment: 1, progress: 4, frequency: 7),
            transactions: []
        )
        let reference = StockReferenceV2(
            id: 1,
            name: "Symbiotic Ltd.",
            acronym: "SYM",
            market: .init(price: 600.0),
            bonus: .init(passive: false, frequency: 7, requirement: 500_000, description: "1x Drug Pack every 7 days")
        )

        let plan = try XCTUnwrap(StockBenefitBlockPlan.compute(stock: stock, reference: reference, livePrice: 600.0))
        XCTAssertFalse(plan.isPassive)
        XCTAssertFalse(plan.isMaxed)
        XCTAssertEqual(plan.currentBlocks, 1)
        XCTAssertNil(plan.maxBlocks)
        XCTAssertEqual(plan.currentBlockThreshold, 500_000)
        XCTAssertEqual(plan.nextBlockTier, 2)
        XCTAssertEqual(plan.nextBlockSpan, 1_000_000)
        XCTAssertEqual(plan.nextBlockCumulativeTarget, 1_500_000)
        XCTAssertEqual(plan.missingShares, 750_000)
        XCTAssertEqual(try XCTUnwrap(plan.progress), 0.25, accuracy: 0.0001)
        XCTAssertEqual(plan.estimatedBuyInCost, 450_000_000)
        XCTAssertEqual(plan.tierBadgeText, "B1")
        XCTAssertEqual(plan.nextBlockSummary, "Next block (B2): +750,000 shares (~$450,000,000)")
        XCTAssertEqual(
            plan.accessibilityBlockSummary,
            "Block 1, 750,000 shares needed for block 2, estimated cost $450,000,000"
        )
    }

    func testExponentialDoublingThresholdsAcrossIncrementsZeroThroughFive() throws {
        let requirement = 100_000

        // Increment 0 -> Block 1 (target 100k, span 100k)
        let b0 = try XCTUnwrap(StockBenefitBlockPlan.compute(
            shares: 40_000,
            currentIncrement: 0,
            requirement: requirement,
            isPassive: false,
            livePrice: 100.0
        ))
        XCTAssertNil(b0.maxBlocks)
        XCTAssertEqual(b0.currentBlocks, 0)
        XCTAssertEqual(b0.currentBlockThreshold, 0)
        XCTAssertEqual(b0.nextBlockTier, 1)
        XCTAssertEqual(b0.nextBlockSpan, 100_000)
        XCTAssertEqual(b0.nextBlockCumulativeTarget, 100_000)
        XCTAssertEqual(b0.missingShares, 60_000)
        XCTAssertEqual(try XCTUnwrap(b0.progress), 0.4, accuracy: 0.0001)
        XCTAssertEqual(b0.estimatedBuyInCost, 6_000_000)
        XCTAssertEqual(b0.tierBadgeText, "B0")
        XCTAssertEqual(b0.nextBlockSummary, "Block 1: +60,000 shares (~$6,000,000)")

        // Increment 1 -> Block 2 (target 300k, span 200k)
        let b1 = try XCTUnwrap(StockBenefitBlockPlan.compute(
            shares: 200_000,
            currentIncrement: 1,
            requirement: requirement,
            isPassive: false,
            livePrice: 100.0
        ))
        XCTAssertEqual(b1.currentBlockThreshold, 100_000)
        XCTAssertEqual(b1.nextBlockTier, 2)
        XCTAssertEqual(b1.nextBlockSpan, 200_000)
        XCTAssertEqual(b1.nextBlockCumulativeTarget, 300_000)
        XCTAssertEqual(b1.missingShares, 100_000)
        XCTAssertEqual(try XCTUnwrap(b1.progress), 0.5, accuracy: 0.0001)
        XCTAssertEqual(b1.estimatedBuyInCost, 10_000_000)

        // Increment 2 -> Block 3 (target 700k, span 400k)
        let b2 = try XCTUnwrap(StockBenefitBlockPlan.compute(
            shares: 400_000,
            currentIncrement: 2,
            requirement: requirement,
            isPassive: false,
            livePrice: 100.0
        ))
        XCTAssertEqual(b2.currentBlockThreshold, 300_000)
        XCTAssertEqual(b2.nextBlockTier, 3)
        XCTAssertEqual(b2.nextBlockSpan, 400_000)
        XCTAssertEqual(b2.nextBlockCumulativeTarget, 700_000)
        XCTAssertEqual(b2.missingShares, 300_000)
        XCTAssertEqual(try XCTUnwrap(b2.progress), 0.25, accuracy: 0.0001)
        XCTAssertEqual(b2.estimatedBuyInCost, 30_000_000)
        XCTAssertEqual(b2.tierBadgeText, "B2")

        // Increment 3 -> Block 4 (target 1.5M, span 800k)
        let b3 = try XCTUnwrap(StockBenefitBlockPlan.compute(
            shares: 1_100_000,
            currentIncrement: 3,
            requirement: requirement,
            isPassive: false,
            livePrice: 100.0
        ))
        XCTAssertEqual(b3.currentBlockThreshold, 700_000)
        XCTAssertEqual(b3.nextBlockTier, 4)
        XCTAssertEqual(b3.nextBlockSpan, 800_000)
        XCTAssertEqual(b3.nextBlockCumulativeTarget, 1_500_000)
        XCTAssertEqual(b3.missingShares, 400_000)
        XCTAssertEqual(try XCTUnwrap(b3.progress), 0.5, accuracy: 0.0001)
        XCTAssertEqual(b3.estimatedBuyInCost, 40_000_000)
        XCTAssertEqual(b3.tierBadgeText, "B3")
        XCTAssertEqual(b3.nextBlockSummary, "Next block (B4): +400,000 shares (~$40,000,000)")

        // Increment 4 at exact 15x requirement -> still uncapped, heading to Block 5 (target 3.1M, span 1.6M)
        let b4 = try XCTUnwrap(StockBenefitBlockPlan.compute(
            shares: 1_500_000,
            currentIncrement: 4,
            requirement: requirement,
            isPassive: false,
            acronym: "SYM",
            livePrice: 100.0
        ))
        XCTAssertFalse(b4.isMaxed)
        XCTAssertEqual(b4.currentBlocks, 4)
        XCTAssertNil(b4.maxBlocks)
        XCTAssertEqual(b4.currentBlockThreshold, 1_500_000)
        XCTAssertEqual(b4.nextBlockTier, 5)
        XCTAssertEqual(b4.nextBlockSpan, 1_600_000)
        XCTAssertEqual(b4.nextBlockCumulativeTarget, 3_100_000)
        XCTAssertEqual(b4.missingShares, 1_600_000)
        XCTAssertEqual(try XCTUnwrap(b4.progress), 0.0, accuracy: 0.0001)
        XCTAssertEqual(b4.estimatedBuyInCost, 160_000_000)
        XCTAssertEqual(b4.tierBadgeText, "B4")
        XCTAssertEqual(b4.nextBlockSummary, "Next block (B5): +1,600,000 shares (~$160,000,000)")
        XCTAssertEqual(
            b4.accessibilityBlockSummary,
            "Block 4, 1,600,000 shares needed for block 5, estimated cost $160,000,000"
        )

        // Increment 5 -> uncapped active stock displays B5 heading to Block 6 (target 6.3M, span 3.2M)
        let b5 = try XCTUnwrap(StockBenefitBlockPlan.compute(
            shares: 3_900_000,
            currentIncrement: 5,
            requirement: requirement,
            isPassive: false,
            acronym: "SYM",
            livePrice: 100.0
        ))
        XCTAssertFalse(b5.isMaxed)
        XCTAssertEqual(b5.currentBlocks, 5)
        XCTAssertNil(b5.maxBlocks)
        XCTAssertEqual(b5.currentBlockThreshold, 3_100_000)
        XCTAssertEqual(b5.nextBlockTier, 6)
        XCTAssertEqual(b5.nextBlockSpan, 3_200_000)
        XCTAssertEqual(b5.nextBlockCumulativeTarget, 6_300_000)
        XCTAssertEqual(b5.missingShares, 2_400_000)
        XCTAssertEqual(try XCTUnwrap(b5.progress), 0.25, accuracy: 0.0001)
        XCTAssertEqual(b5.estimatedBuyInCost, 240_000_000)
        XCTAssertEqual(b5.tierBadgeText, "B5")
        XCTAssertEqual(b5.nextBlockSummary, "Next block (B6): +2,400,000 shares (~$240,000,000)")
        XCTAssertEqual(
            b5.accessibilityBlockSummary,
            "Block 5, 2,400,000 shares needed for block 6, estimated cost $240,000,000"
        )
    }

    // MARK: - Passive & MCS-Specific Caps

    func testPassiveStockBelowBlockOneAndAtCap() throws {
        let underThreshold = try XCTUnwrap(StockBenefitBlockPlan.compute(
            shares: 500_000,
            currentIncrement: 0,
            requirement: 1_000_000,
            isPassive: true,
            livePrice: 620.0
        ))
        XCTAssertTrue(underThreshold.isPassive)
        XCTAssertFalse(underThreshold.isMaxed)
        XCTAssertEqual(underThreshold.maxBlocks, 1)
        XCTAssertEqual(underThreshold.nextBlockTier, 1)
        XCTAssertEqual(underThreshold.missingShares, 500_000)
        XCTAssertEqual(try XCTUnwrap(underThreshold.progress), 0.5, accuracy: 0.0001)
        XCTAssertEqual(underThreshold.estimatedBuyInCost, 310_000_000)
        XCTAssertEqual(underThreshold.tierBadgeText, "0/1")
        XCTAssertEqual(underThreshold.nextBlockSummary, "Block 1: +500,000 shares (~$310,000,000)")

        let maxedPassive = try XCTUnwrap(StockBenefitBlockPlan.compute(
            shares: 100_000,
            currentIncrement: 1,
            requirement: 100_000,
            isPassive: true,
            livePrice: 4_735.0
        ))
        XCTAssertTrue(maxedPassive.isPassive)
        XCTAssertTrue(maxedPassive.isMaxed)
        XCTAssertEqual(maxedPassive.currentBlocks, 1)
        XCTAssertEqual(maxedPassive.maxBlocks, 1)
        XCTAssertNil(maxedPassive.nextBlockTier)
        XCTAssertNil(maxedPassive.missingShares)
        XCTAssertNil(maxedPassive.progress)
        XCTAssertNil(maxedPassive.estimatedBuyInCost)
        XCTAssertNil(maxedPassive.nextBlockSummary)
        XCTAssertEqual(maxedPassive.tierBadgeText, "Max 1/1")
        XCTAssertEqual(maxedPassive.accessibilityBlockSummary, "Passive active, maxed 1 of 1 block")

        // Passive increments above 1 clamp cleanly to 1/1.
        let clampedPassive = try XCTUnwrap(StockBenefitBlockPlan.compute(
            shares: 500_000,
            currentIncrement: 3,
            requirement: 100_000,
            isPassive: true,
            livePrice: 50.0
        ))
        XCTAssertTrue(clampedPassive.isMaxed)
        XCTAssertEqual(clampedPassive.currentBlocks, 1)
        XCTAssertEqual(clampedPassive.maxBlocks, 1)
        XCTAssertEqual(clampedPassive.tierBadgeText, "Max 1/1")
    }

    func testMCSSpecificTenBlockCapAtNineAndTen() throws {
        let mcsReference = StockReferenceV2(
            id: 29,
            name: "Mc Smoogle Corp",
            acronym: "MCS",
            market: .init(price: 1_000.0),
            bonus: .init(passive: false, frequency: 7, requirement: 350_000, description: "100 energy every 7 days")
        )

        // Increment 9 -> Block 10 (currentThreshold = 350k * 511 = 178,850,000; span = 350k * 512 = 179,200,000)
        let mcs9Stock = StockV2(
            id: 29,
            shares: 268_450_000,
            bonus: .init(available: false, increment: 9, progress: 3, frequency: 7),
            transactions: []
        )
        let mcs9 = try XCTUnwrap(StockBenefitBlockPlan.compute(stock: mcs9Stock, reference: mcsReference, livePrice: 1_000.0))
        XCTAssertFalse(mcs9.isMaxed)
        XCTAssertEqual(mcs9.currentBlocks, 9)
        XCTAssertEqual(mcs9.maxBlocks, 10)
        XCTAssertEqual(mcs9.currentBlockThreshold, 178_850_000)
        XCTAssertEqual(mcs9.nextBlockTier, 10)
        XCTAssertEqual(mcs9.nextBlockSpan, 179_200_000)
        XCTAssertEqual(mcs9.nextBlockCumulativeTarget, 358_050_000)
        XCTAssertEqual(mcs9.missingShares, 89_600_000)
        XCTAssertEqual(try XCTUnwrap(mcs9.progress), 0.5, accuracy: 0.0001)
        XCTAssertEqual(mcs9.estimatedBuyInCost, 89_600_000_000)
        XCTAssertEqual(mcs9.tierBadgeText, "B9")
        XCTAssertEqual(mcs9.nextBlockSummary, "Next block (B10): +89,600,000 shares (~$89,600,000,000)")
        XCTAssertEqual(
            mcs9.accessibilityBlockSummary,
            "Block 9 of 10, 89,600,000 shares needed for block 10, estimated cost $89,600,000,000"
        )

        // Increment 10 -> Maxed MCS (10/10)
        let mcs10Stock = StockV2(
            id: 29,
            shares: 358_050_000,
            bonus: .init(available: true, increment: 10, progress: 7, frequency: 7),
            transactions: []
        )
        let mcs10 = try XCTUnwrap(StockBenefitBlockPlan.compute(stock: mcs10Stock, reference: mcsReference, livePrice: 1_000.0))
        XCTAssertTrue(mcs10.isMaxed)
        XCTAssertEqual(mcs10.currentBlocks, 10)
        XCTAssertEqual(mcs10.maxBlocks, 10)
        XCTAssertEqual(mcs10.currentBlockThreshold, 358_050_000)
        XCTAssertNil(mcs10.nextBlockTier)
        XCTAssertNil(mcs10.nextBlockSpan)
        XCTAssertNil(mcs10.nextBlockCumulativeTarget)
        XCTAssertNil(mcs10.missingShares)
        XCTAssertNil(mcs10.progress)
        XCTAssertNil(mcs10.estimatedBuyInCost)
        XCTAssertNil(mcs10.nextBlockSummary)
        XCTAssertEqual(mcs10.tierBadgeText, "Max 10/10")
        XCTAssertEqual(mcs10.accessibilityBlockSummary, "Maxed 10 of 10 blocks")

        // MCS increments above 10 clamp cleanly to 10/10 (case-insensitive acronym match).
        let mcsClamped = try XCTUnwrap(StockBenefitBlockPlan.compute(
            shares: 400_000_000,
            currentIncrement: 12,
            requirement: 350_000,
            isPassive: false,
            acronym: "mcs",
            livePrice: 1_000.0
        ))
        XCTAssertTrue(mcsClamped.isMaxed)
        XCTAssertEqual(mcsClamped.currentBlocks, 10)
        XCTAssertEqual(mcsClamped.maxBlocks, 10)
        XCTAssertEqual(mcsClamped.tierBadgeText, "Max 10/10")
    }

    // MARK: - Unowned Watched Stocks

    func testUnownedWatchedStockPlanWithAndWithoutPrice() throws {
        let reference = StockReferenceV2(
            id: 29,
            name: "Mc Smoogle Corp",
            acronym: "MCS",
            market: .init(price: 1_840.0),
            bonus: .init(passive: false, frequency: 7, requirement: 350_000, description: "100 energy every 7 days")
        )

        let withPrice = try XCTUnwrap(StockBenefitBlockPlan.computeUnowned(reference: reference, livePrice: 1_840.0))
        XCTAssertEqual(withPrice.currentBlocks, 0)
        XCTAssertEqual(withPrice.maxBlocks, 10)
        XCTAssertEqual(withPrice.tierBadgeText, "0/10")
        XCTAssertEqual(withPrice.nextBlockTier, 1)
        XCTAssertEqual(withPrice.missingShares, 350_000)
        XCTAssertEqual(try XCTUnwrap(withPrice.progress), 0.0, accuracy: 0.0001)
        XCTAssertEqual(withPrice.estimatedBuyInCost, 644_000_000)
        XCTAssertEqual(withPrice.watchedBlockOneSummary, "Block 1: 350,000 shares (~$644,000,000)")
        XCTAssertEqual(
            withPrice.watchedAccessibilitySummary,
            "Block 1 requires 350,000 shares, estimated buy-in $644,000,000"
        )

        let withoutPrice = try XCTUnwrap(StockBenefitBlockPlan.computeUnowned(reference: reference, livePrice: nil))
        XCTAssertEqual(withoutPrice.missingShares, 350_000)
        XCTAssertNil(withoutPrice.estimatedBuyInCost)
        XCTAssertEqual(withoutPrice.watchedBlockOneSummary, "Block 1: 350,000 shares")
        XCTAssertEqual(withoutPrice.watchedAccessibilitySummary, "Block 1 requires 350,000 shares")
    }

    // MARK: - Missing, Zero, Negative, and Non-Finite Prices

    func testZeroNegativeAndNonFinitePricesOmitBuyInCost() throws {
        for invalidPrice in [0.0, -10.0, Double.nan, Double.infinity, -Double.infinity] {
            let plan = try XCTUnwrap(StockBenefitBlockPlan.compute(
                shares: 100_000,
                currentIncrement: 0,
                requirement: 500_000,
                isPassive: false,
                livePrice: invalidPrice
            ))
            XCTAssertNil(plan.estimatedBuyInCost, "Expected nil cost for price \(invalidPrice)")
            XCTAssertEqual(plan.nextBlockSummary, "Block 1: +400,000 shares")
            XCTAssertEqual(plan.watchedBlockOneSummary, "Block 1: 500,000 shares")
            XCTAssertEqual(plan.accessibilityBlockSummary, "Block 0, 400,000 shares needed for block 1")
        }
    }

    // MARK: - Overflow & Defensive Guards

    func testIntegerOverflowAndInvalidInputsFailSafely() throws {
        // Invalid non-positive requirement or negative counts return nil.
        XCTAssertNil(StockBenefitBlockPlan.compute(shares: 0, currentIncrement: 0, requirement: 0, isPassive: false, livePrice: 100.0))
        XCTAssertNil(StockBenefitBlockPlan.compute(shares: 0, currentIncrement: 0, requirement: -500, isPassive: false, livePrice: 100.0))
        XCTAssertNil(StockBenefitBlockPlan.compute(shares: -1, currentIncrement: 0, requirement: 500, isPassive: false, livePrice: 100.0))
        XCTAssertNil(StockBenefitBlockPlan.compute(shares: 0, currentIncrement: -1, requirement: 500, isPassive: false, livePrice: 100.0))

        // Huge requirement or high increment that overflows Int thresholds returns nil rather than trapping.
        XCTAssertNil(StockBenefitBlockPlan.compute(
            shares: 0,
            currentIncrement: 1,
            requirement: Int.max / 2,
            isPassive: false,
            livePrice: 100.0
        ))
        XCTAssertNil(StockBenefitBlockPlan.compute(
            shares: 0,
            currentIncrement: 4,
            requirement: Int.max / 10,
            isPassive: false,
            livePrice: 100.0
        ))
        XCTAssertNil(StockBenefitBlockPlan.compute(
            shares: 0,
            currentIncrement: 63,
            requirement: 1,
            isPassive: false,
            livePrice: 100.0
        ))
        XCTAssertNil(StockBenefitBlockPlan.compute(
            shares: 0,
            currentIncrement: 50,
            requirement: 1_000_000,
            isPassive: false,
            livePrice: 100.0
        ))

        // Huge price that overflows Int buy-in cost yields nil cost while keeping valid share counts.
        let hugeCostPlan = try XCTUnwrap(StockBenefitBlockPlan.compute(
            shares: 0,
            currentIncrement: 0,
            requirement: 1_000_000,
            isPassive: false,
            livePrice: 1e18
        ))
        XCTAssertEqual(hugeCostPlan.missingShares, 1_000_000)
        XCTAssertNil(hugeCostPlan.estimatedBuyInCost)
        XCTAssertEqual(hugeCostPlan.nextBlockSummary, "Block 1: +1,000,000 shares")

        // Shares already at or above next target clamp missing shares to 0 and progress to 1.0.
        let reached = try XCTUnwrap(StockBenefitBlockPlan.compute(
            shares: 1_600_000,
            currentIncrement: 1,
            requirement: 500_000,
            isPassive: false,
            livePrice: 500.0
        ))
        XCTAssertEqual(reached.missingShares, 0)
        XCTAssertEqual(try XCTUnwrap(reached.progress), 1.0, accuracy: 0.0001)
        XCTAssertEqual(reached.nextBlockSummary, "Next block (B2): target reached")
        XCTAssertEqual(reached.accessibilityBlockSummary, "Block 1, block 2 target reached")

        // Shares below current threshold clamp progress to 0.0 and compute missing shares safely.
        let belowThreshold = try XCTUnwrap(StockBenefitBlockPlan.compute(
            shares: 1_500_000,
            currentIncrement: 1,
            requirement: 2_000_000,
            isPassive: false,
            livePrice: 1_000.0
        ))
        XCTAssertEqual(belowThreshold.missingShares, 4_500_000)
        XCTAssertEqual(try XCTUnwrap(belowThreshold.progress), 0.0, accuracy: 0.0001)
    }
}
