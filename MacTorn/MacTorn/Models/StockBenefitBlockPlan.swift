import Foundation

/// Pure benefit-block progress and buy-in cost model for a Torn stock holding or watched stock.
///
/// Torn stock benefit blocks double in share requirement per tier:
/// - Block 1: `requirement` (cumulative: `1 * requirement`)
/// - Block 2: `2 * requirement` (cumulative: `3 * requirement`)
/// - Block 3: `4 * requirement` (cumulative: `7 * requirement`)
/// - Block 4: `8 * requirement` (cumulative: `15 * requirement`)
///
/// Passive benefit stocks cap at 1 block; active dividend stocks cap at 4 blocks.
struct StockBenefitBlockPlan: Equatable, Sendable {
    static let passiveMaxBlocks = 1
    static let dividendMaxBlocks = 4

    let isPassive: Bool
    let currentBlocks: Int
    let maxBlocks: Int
    let requirement: Int
    let currentBlockThreshold: Int
    let nextBlockTier: Int?
    let nextBlockSpan: Int?
    let nextBlockCumulativeTarget: Int?
    let missingShares: Int?
    let progress: Double?
    let estimatedBuyInCost: Int?

    var isMaxed: Bool {
        currentBlocks >= maxBlocks
    }

    /// Compact block tier badge for owned stock rows (e.g. `B1`, `0/1`, `0/4`, `Max 1/1`, `Max 4/4`).
    var tierBadgeText: String {
        if isMaxed {
            return "Max \(currentBlocks)/\(maxBlocks)"
        }
        if currentBlocks == 0 {
            return "0/\(maxBlocks)"
        }
        return "B\(currentBlocks)"
    }

    /// Compact inline next-block summary for owned stock rows, or `nil` when maxed.
    var nextBlockSummary: String? {
        guard !isMaxed, let nextTier = nextBlockTier, let missing = missingShares else {
            return nil
        }
        let prefix = nextTier == 1 ? "Block 1:" : "Next block (B\(nextTier)):"
        guard missing > 0 else {
            return "\(prefix) target reached"
        }
        let unit = missing == 1 ? "share" : "shares"
        let sharesText = "+\(TornFormatter.formatNumber(missing)) \(unit)"
        if let cost = estimatedBuyInCost {
            return "\(prefix) \(sharesText) (~\(TornFormatter.formatMoney(cost)))"
        }
        return "\(prefix) \(sharesText)"
    }

    /// Compact Block 1 summary for watched unowned stock rows.
    var watchedBlockOneSummary: String {
        let unit = requirement == 1 ? "share" : "shares"
        let sharesText = "\(TornFormatter.formatNumber(requirement)) \(unit)"
        if let cost = estimatedBuyInCost {
            return "Block 1: \(sharesText) (~\(TornFormatter.formatMoney(cost)))"
        }
        return "Block 1: \(sharesText)"
    }

    /// VoiceOver summary of block tier, missing shares, buy-in cost, or maxed status for owned rows.
    var accessibilityBlockSummary: String {
        if isMaxed {
            return isPassive
                ? "Passive active, maxed \(currentBlocks) of \(maxBlocks) block"
                : "Maxed \(currentBlocks) of \(maxBlocks) blocks"
        }

        let tierText = "Block \(currentBlocks) of \(maxBlocks)"
        guard let nextTier = nextBlockTier, let missing = missingShares else {
            return tierText
        }
        guard missing > 0 else {
            return "\(tierText), block \(nextTier) target reached"
        }

        let unit = missing == 1 ? "share" : "shares"
        let sharesPart = "\(TornFormatter.formatNumber(missing)) \(unit) needed for block \(nextTier)"
        if let cost = estimatedBuyInCost {
            return "\(tierText), \(sharesPart), estimated cost \(TornFormatter.formatMoney(cost))"
        }
        return "\(tierText), \(sharesPart)"
    }

    /// VoiceOver summary of Block 1 requirement and buy-in cost for watched unowned rows.
    var watchedAccessibilitySummary: String {
        let unit = requirement == 1 ? "share" : "shares"
        let sharesPart = "Block 1 requires \(TornFormatter.formatNumber(requirement)) \(unit)"
        if let cost = estimatedBuyInCost {
            return "\(sharesPart), estimated buy-in \(TornFormatter.formatMoney(cost))"
        }
        return sharesPart
    }

    /// Computes a benefit-block plan from raw share, increment, requirement, and price inputs.
    /// Returns `nil` when `requirement` is non-positive, `shares` or `currentIncrement` is negative,
    /// or any cumulative share threshold overflows `Int`.
    static func compute(
        shares: Int,
        currentIncrement: Int,
        requirement: Int,
        isPassive: Bool,
        livePrice: Double?
    ) -> StockBenefitBlockPlan? {
        guard requirement > 0, shares >= 0, currentIncrement >= 0 else {
            return nil
        }

        let maxBlocks = isPassive ? passiveMaxBlocks : dividendMaxBlocks
        let currentBlocks = min(currentIncrement, maxBlocks)

        // Cumulative shares for `k` blocks = requirement * (2^k - 1).
        // `currentBlocks` is in 0...4, so `1 << currentBlocks` is at most 16.
        let currentMultiplier = (1 << currentBlocks) - 1
        guard let currentThreshold = NumericSafety.product(requirement, currentMultiplier) else {
            return nil
        }

        if currentBlocks >= maxBlocks {
            return StockBenefitBlockPlan(
                isPassive: isPassive,
                currentBlocks: currentBlocks,
                maxBlocks: maxBlocks,
                requirement: requirement,
                currentBlockThreshold: currentThreshold,
                nextBlockTier: nil,
                nextBlockSpan: nil,
                nextBlockCumulativeTarget: nil,
                missingShares: nil,
                progress: nil,
                estimatedBuyInCost: nil
            )
        }

        // Next block span = requirement * 2^currentBlocks.
        let spanMultiplier = 1 << currentBlocks
        guard let nextSpan = NumericSafety.product(requirement, spanMultiplier) else {
            return nil
        }

        let (nextTarget, targetOverflow) = currentThreshold.addingReportingOverflow(nextSpan)
        guard !targetOverflow else {
            return nil
        }

        let missing: Int
        if shares >= nextTarget {
            missing = 0
        } else {
            let (diff, diffOverflow) = nextTarget.subtractingReportingOverflow(shares)
            guard !diffOverflow else { return nil }
            missing = diff
        }

        let sharesIntoNextBlock: Int
        if shares <= currentThreshold {
            sharesIntoNextBlock = 0
        } else {
            let (into, intoOverflow) = shares.subtractingReportingOverflow(currentThreshold)
            guard !intoOverflow else { return nil }
            sharesIntoNextBlock = into
        }
        let ratio = NumericSafety.progress(current: sharesIntoNextBlock, maximum: nextSpan)

        let cost: Int?
        if let livePrice, livePrice.isFinite, livePrice > 0 {
            let rawCost = Double(missing) * livePrice
            cost = NumericSafety.integerAmount(rawCost)
        } else {
            cost = nil
        }

        return StockBenefitBlockPlan(
            isPassive: isPassive,
            currentBlocks: currentBlocks,
            maxBlocks: maxBlocks,
            requirement: requirement,
            currentBlockThreshold: currentThreshold,
            nextBlockTier: currentBlocks + 1,
            nextBlockSpan: nextSpan,
            nextBlockCumulativeTarget: nextTarget,
            missingShares: missing,
            progress: ratio,
            estimatedBuyInCost: cost
        )
    }

    /// Computes a benefit-block plan for an owned `StockV2` holding with a loaded `StockReferenceV2`.
    static func compute(
        stock: StockV2,
        reference: StockReferenceV2,
        livePrice: Double?
    ) -> StockBenefitBlockPlan? {
        compute(
            shares: stock.shares,
            currentIncrement: stock.bonus.increment,
            requirement: reference.bonus.requirement,
            isPassive: reference.bonus.passive,
            livePrice: livePrice
        )
    }

    /// Computes a Block 1 buy-in plan for a watched unowned stock with a loaded `StockReferenceV2`.
    static func computeUnowned(
        reference: StockReferenceV2,
        livePrice: Double?
    ) -> StockBenefitBlockPlan? {
        compute(
            shares: 0,
            currentIncrement: 0,
            requirement: reference.bonus.requirement,
            isPassive: reference.bonus.passive,
            livePrice: livePrice
        )
    }
}
