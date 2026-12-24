import Foundation

// MARK: - Unrealized Profit / Loss

/// Unrealized profit or loss for a single stock holding or the total portfolio.
struct StockProfitLoss: Equatable, Sendable {
    enum Direction: Equatable, Sendable {
        case gain
        case loss
        case flat
    }

    let dollarDelta: Int
    let percentDelta: Double

    var direction: Direction {
        if dollarDelta > 0 { return .gain }
        if dollarDelta < 0 { return .loss }
        return .flat
    }

    /// Computes unrealized P/L from floating-point market value and cost basis.
    /// Returns `nil` when cost basis is non-positive or either value is invalid/overflowing.
    static func compute(marketValue: Double, costBasis: Double) -> StockProfitLoss? {
        guard marketValue.isFinite, costBasis.isFinite,
              marketValue >= 0, costBasis > 0 else { return nil }
        let rawDelta = marketValue - costBasis
        guard rawDelta.isFinite, abs(rawDelta) < Double(Int.max) else { return nil }
        let percent = (rawDelta / costBasis) * 100.0
        guard percent.isFinite else { return nil }
        return StockProfitLoss(dollarDelta: Int(rawDelta.rounded()), percentDelta: percent)
    }

    /// Computes unrealized P/L from optional integer market value and cost basis.
    static func compute(marketValue: Int?, costBasis: Int?) -> StockProfitLoss? {
        guard let marketValue, let costBasis,
              marketValue >= 0, costBasis > 0 else { return nil }
        return compute(marketValue: Double(marketValue), costBasis: Double(costBasis))
    }

    /// Formatted signed delta string, e.g. `+$14,200,000 (+4.3%)` or `-$2,100,000 (-1.2%)`.
    var formatted: String {
        let magnitude = TornFormatter.formatMoney(abs(dollarDelta))
        let percentText = String(format: "%.1f%%", abs(percentDelta))
        switch direction {
        case .gain:
            return "+\(magnitude) (+\(percentText))"
        case .loss:
            return "-\(magnitude) (-\(percentText))"
        case .flat:
            return "\(magnitude) (0.0%)"
        }
    }
}

// MARK: - Target Price Input Validation

/// Validates positive decimal or integer stock target prices (e.g. "690", "690.50", "$1,250.25").
enum StockTargetPriceInput {
    /// Upper bound preventing overflow or absurdly large floating-point targets.
    static let maximumPrice: Double = 1_000_000_000_000

    enum ParseResult: Equatable, Sendable {
        case empty
        case valid(Double)
        case nonPositive
        case tooLarge
        case invalid
    }

    static func parse(_ input: String) -> ParseResult {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }

        var compact = String(trimmed.filter { !$0.isWhitespace })
        guard !compact.isEmpty else { return .invalid }

        var isNegative = false
        if compact.hasPrefix("-") {
            isNegative = true
            compact.removeFirst()
        }
        if compact.hasPrefix("$") {
            compact.removeFirst()
        }
        if !isNegative && compact.hasPrefix("-") {
            isNegative = true
            compact.removeFirst()
        }
        guard !compact.isEmpty else { return .invalid }

        let parts = compact.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return .invalid }
        var wholePart = String(parts[0])
        // A comma is only a thousands separator. "690,50" must not silently become 69050.
        if wholePart.contains(",") {
            let groups = wholePart.split(separator: ",", omittingEmptySubsequences: false)
            guard (1...3).contains(groups[0].count), groups.dropFirst().allSatisfy({ $0.count == 3 }) else {
                return .invalid
            }
            wholePart = groups.joined()
        }
        let fracPart = parts.count == 2 ? String(parts[1]) : ""
        guard wholePart.allSatisfy({ $0.isASCII && $0.isNumber }),
              fracPart.allSatisfy({ $0.isASCII && $0.isNumber }),
              (!wholePart.isEmpty || !fracPart.isEmpty) else {
            return .invalid
        }

        let normalized = parts.count == 2 ? "\(wholePart.isEmpty ? "0" : wholePart).\(fracPart)" : wholePart
        guard let raw = Double(normalized), raw.isFinite else { return .invalid }
        let signed = isNegative ? -raw : raw
        guard signed > 0 else { return .nonPositive }
        guard signed <= maximumPrice else { return .tooLarge }
        return .valid(signed)
    }

    static func errorMessage(for input: String, fieldName: String = "Price") -> String? {
        switch parse(input) {
        case .valid, .empty:
            return nil
        case .nonPositive:
            return "\(fieldName) must be greater than zero."
        case .tooLarge:
            return "\(fieldName) is too large."
        case .invalid:
            return "\(fieldName) must be a positive number (e.g. 690 or 690.50)."
        }
    }

    /// Validates a pair of optional Buy-below and Sell-above inputs.
    /// When `requireAtLeastOne` is true, rejects when both fields are empty.
    static func validatePair(
        buyBelow: String,
        sellAbove: String,
        requireAtLeastOne: Bool = true
    ) -> Result<(priceFalls: Double?, priceReaches: Double?), StockTargetValidationError> {
        let fallsResult = parse(buyBelow)
        let reachesResult = parse(sellAbove)

        let priceFalls: Double?
        switch fallsResult {
        case .empty:
            priceFalls = nil
        case .valid(let v):
            priceFalls = v
        default:
            return .failure(StockTargetValidationError(
                message: errorMessage(for: buyBelow, fieldName: "Buy below") ?? "Enter a valid buy-below price."
            ))
        }

        let priceReaches: Double?
        switch reachesResult {
        case .empty:
            priceReaches = nil
        case .valid(let v):
            priceReaches = v
        default:
            return .failure(StockTargetValidationError(
                message: errorMessage(for: sellAbove, fieldName: "Sell above") ?? "Enter a valid sell-above price."
            ))
        }

        if requireAtLeastOne && priceFalls == nil && priceReaches == nil {
            return .failure(StockTargetValidationError(
                message: "Enter a buy-below or sell-above target price."
            ))
        }

        if let falls = priceFalls, let reaches = priceReaches, falls >= reaches {
            return .failure(StockTargetValidationError(
                message: "Buy below must be lower than sell above."
            ))
        }

        return .success((priceFalls, priceReaches))
    }

    /// Formats a persisted target price for prefilling a text field (e.g. "690.00").
    static func formatForEditor(_ price: Double?) -> String {
        guard let price, price.isFinite, price > 0 else { return "" }
        return String(format: "%.2f", price)
    }
}

struct StockTargetValidationError: Error, Equatable, Sendable {
    let message: String
}

// MARK: - Stock Price Alert Rule & Evaluation

enum StockPriceAlertDirection: String, Codable, Equatable, Sendable {
    case buyBelow
    case sellAbove
}

struct StockPriceAlertTrigger: Equatable, Sendable {
    let stockId: Int
    let acronym: String
    let name: String
    let direction: StockPriceAlertDirection
    let currentPrice: Double
    let targetPrice: Double
}

/// Persisted per-stock price alert rule and watchlist membership, keyed by `stockId`.
struct StockPriceAlertRule: Codable, Identifiable, Equatable, Sendable {
    let stockId: Int
    var acronym: String?
    var name: String?
    /// Buy-below target: fires when `market.price <= priceFalls`.
    var priceFalls: Double?
    /// Sell-above target: fires when `market.price >= priceReaches`.
    var priceReaches: Double?
    var isEnabled: Bool
    var isWatched: Bool
    var fallsTriggered: Bool
    var reachesTriggered: Bool
    var lastTriggeredFallsAt: Date?
    var lastTriggeredReachesAt: Date?

    var id: Int { stockId }

    var hasAnyTarget: Bool {
        priceFalls != nil || priceReaches != nil
    }

    init(
        stockId: Int,
        acronym: String? = nil,
        name: String? = nil,
        priceFalls: Double? = nil,
        priceReaches: Double? = nil,
        isEnabled: Bool = true,
        isWatched: Bool = false,
        fallsTriggered: Bool = false,
        reachesTriggered: Bool = false,
        lastTriggeredFallsAt: Date? = nil,
        lastTriggeredReachesAt: Date? = nil
    ) {
        self.stockId = stockId
        self.acronym = acronym
        self.name = name
        self.priceFalls = Self.sanitizedTarget(priceFalls)
        self.priceReaches = Self.sanitizedTarget(priceReaches)
        self.isEnabled = isEnabled
        self.isWatched = isWatched
        self.fallsTriggered = fallsTriggered
        self.reachesTriggered = reachesTriggered
        self.lastTriggeredFallsAt = lastTriggeredFallsAt
        self.lastTriggeredReachesAt = lastTriggeredReachesAt
    }

    enum CodingKeys: String, CodingKey {
        case stockId
        case acronym
        case name
        case priceFalls
        case priceReaches
        case isEnabled
        case isWatched
        case fallsTriggered
        case reachesTriggered
        case lastTriggeredFallsAt
        case lastTriggeredReachesAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = try container.decode(Int.self, forKey: .stockId)
        guard decodedId > 0 else {
            throw DecodingError.dataCorruptedError(forKey: .stockId, in: container, debugDescription: "Stock ID must be positive")
        }
        stockId = decodedId
        acronym = try container.decodeIfPresent(String.self, forKey: .acronym)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        priceFalls = Self.sanitizedTarget(try container.decodeIfPresent(Double.self, forKey: .priceFalls))
        priceReaches = Self.sanitizedTarget(try container.decodeIfPresent(Double.self, forKey: .priceReaches))
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        isWatched = try container.decodeIfPresent(Bool.self, forKey: .isWatched) ?? false
        fallsTriggered = try container.decodeIfPresent(Bool.self, forKey: .fallsTriggered) ?? false
        reachesTriggered = try container.decodeIfPresent(Bool.self, forKey: .reachesTriggered) ?? false
        lastTriggeredFallsAt = try container.decodeIfPresent(Date.self, forKey: .lastTriggeredFallsAt)
        lastTriggeredReachesAt = try container.decodeIfPresent(Date.self, forKey: .lastTriggeredReachesAt)
    }

    private static func sanitizedTarget(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0, value <= StockTargetPriceInput.maximumPrice else {
            return nil
        }
        return value
    }

    /// Evaluates this rule against a live stock price, updating trigger/re-arming state in place.
    ///
    /// - Triggers `.buyBelow` once when `currentPrice <= priceFalls` while armed (`!fallsTriggered`),
    ///   and re-arms automatically when `currentPrice > priceFalls`.
    /// - Triggers `.sellAbove` once when `currentPrice >= priceReaches` while armed (`!reachesTriggered`),
    ///   and re-arms automatically when `currentPrice < priceReaches`.
    /// - Returns the list of newly fired triggers (0, 1, or 2) and whether the rule's persisted state changed.
    mutating func evaluate(
        currentPrice: Double,
        acronym liveAcronym: String,
        name liveName: String,
        at now: Date
    ) -> (triggers: [StockPriceAlertTrigger], stateChanged: Bool) {
        guard currentPrice.isFinite, currentPrice > 0 else { return ([], false) }

        var stateChanged = false
        if !liveAcronym.isEmpty && acronym != liveAcronym {
            acronym = liveAcronym
            stateChanged = true
        }
        if !liveName.isEmpty && name != liveName {
            name = liveName
            stateChanged = true
        }

        guard isEnabled else { return ([], stateChanged) }

        let displayAcronym = liveAcronym.isEmpty ? (acronym ?? "Stock #\(stockId)") : liveAcronym
        let displayName = liveName.isEmpty ? (name ?? displayAcronym) : liveName
        var fired: [StockPriceAlertTrigger] = []

        if let target = priceFalls {
            if currentPrice <= target {
                if !fallsTriggered {
                    fallsTriggered = true
                    lastTriggeredFallsAt = now
                    stateChanged = true
                    fired.append(StockPriceAlertTrigger(
                        stockId: stockId,
                        acronym: displayAcronym,
                        name: displayName,
                        direction: .buyBelow,
                        currentPrice: currentPrice,
                        targetPrice: target
                    ))
                }
            } else if fallsTriggered {
                fallsTriggered = false
                stateChanged = true
            }
        } else if fallsTriggered {
            fallsTriggered = false
            stateChanged = true
        }

        if let target = priceReaches {
            if currentPrice >= target {
                if !reachesTriggered {
                    reachesTriggered = true
                    lastTriggeredReachesAt = now
                    stateChanged = true
                    fired.append(StockPriceAlertTrigger(
                        stockId: stockId,
                        acronym: displayAcronym,
                        name: displayName,
                        direction: .sellAbove,
                        currentPrice: currentPrice,
                        targetPrice: target
                    ))
                }
            } else if reachesTriggered {
                reachesTriggered = false
                stateChanged = true
            }
        } else if reachesTriggered {
            reachesTriggered = false
            stateChanged = true
        }

        return (fired, stateChanged)
    }

    /// Compact summary of configured targets for row badges, e.g. `↓ $690 · ↑ $750`.
    var compactTargetSummary: String? {
        var parts: [String] = []
        if let falls = priceFalls {
            parts.append("↓ \(TornFormatter.formatStockTarget(falls))")
        }
        if let reaches = priceReaches {
            parts.append("↑ \(TornFormatter.formatStockTarget(reaches))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Plain-language summary of configured targets for VoiceOver (no arrows or separator glyphs),
    /// e.g. `"buy below $690 and sell above $750"`.
    var spokenTargetSummary: String? {
        var parts: [String] = []
        if let falls = priceFalls {
            parts.append("buy below \(TornFormatter.formatStockTarget(falls))")
        }
        if let reaches = priceReaches {
            parts.append("sell above \(TornFormatter.formatStockTarget(reaches))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " and ")
    }

    /// Human-readable alert summary for watched unowned stock rows.
    var watchedDetailSummary: String {
        switch (priceFalls, priceReaches) {
        case let (falls?, reaches?):
            return "Unowned · Alert below \(TornFormatter.formatStockPrice(falls)) · above \(TornFormatter.formatStockPrice(reaches))"
        case let (falls?, nil):
            return "Unowned · Alert below \(TornFormatter.formatStockPrice(falls))"
        case let (nil, reaches?):
            return "Unowned · Alert above \(TornFormatter.formatStockPrice(reaches))"
        case (nil, nil):
            return "Unowned · Tap to set price alert"
        }
    }

    /// Plain-language alert summary for watched unowned stock rows in VoiceOver.
    var spokenWatchedDetailSummary: String {
        switch (priceFalls, priceReaches) {
        case let (falls?, reaches?):
            return "Unowned, buy below \(TornFormatter.formatStockTarget(falls)) and sell above \(TornFormatter.formatStockTarget(reaches))"
        case let (falls?, nil):
            return "Unowned, buy below \(TornFormatter.formatStockTarget(falls))"
        case let (nil, reaches?):
            return "Unowned, sell above \(TornFormatter.formatStockTarget(reaches))"
        case (nil, nil):
            return "Unowned, no price alert set"
        }
    }
}

// MARK: - Watched Stock Return-Key Submission

enum WatchStockSubmissionResult<Candidate: Equatable>: Equatable {
    case ready(candidate: Candidate, priceFalls: Double?, priceReaches: Double?)
    case error(String)
}

/// Validates Return-key submission in the add-watched-stock panel against the top matching candidate.
enum WatchStockSubmission {
    static func resolve<Candidate: Equatable>(
        query: String,
        buyBelow: String,
        sellAbove: String,
        hasCatalog: Bool,
        candidates: [Candidate]
    ) -> WatchStockSubmissionResult<Candidate> {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasCatalog else {
            return .error("Stock catalog is still loading. Try again after the next refresh.")
        }
        guard let topCandidate = candidates.first else {
            if trimmed.isEmpty {
                return .error("All available stocks are already owned or watched.")
            }
            return .error("No stock matches \u{201C}\(trimmed)\u{201D}.")
        }
        // With nothing typed, the first of several stocks is not a choice anyone made.
        if trimmed.isEmpty && candidates.count > 1 {
            return .error("Type a stock name or pick one from the list.")
        }
        switch StockTargetPriceInput.validatePair(
            buyBelow: buyBelow,
            sellAbove: sellAbove,
            requireAtLeastOne: false
        ) {
        case .success(let pair):
            return .ready(
                candidate: topCandidate,
                priceFalls: pair.priceFalls,
                priceReaches: pair.priceReaches
            )
        case .failure(let error):
            return .error(error.message)
        }
    }
}

// MARK: - Notification Batch Formatting

/// Formats one or more simultaneous stock price alert triggers into a single banner.
enum StockPriceAlertBatchFormatter {
    static func notification(for triggers: [StockPriceAlertTrigger]) -> (title: String, body: String)? {
        guard !triggers.isEmpty else { return nil }
        if triggers.count == 1, let trigger = triggers.first {
            let current = TornFormatter.formatStockPrice(trigger.currentPrice)
            let target = TornFormatter.formatStockPrice(trigger.targetPrice)
            switch trigger.direction {
            case .buyBelow:
                return (
                    title: "Stock buy target hit: \(trigger.acronym)",
                    body: "\(trigger.name) dropped to \(current) (target ≤ \(target))."
                )
            case .sellAbove:
                return (
                    title: "Stock sell target hit: \(trigger.acronym)",
                    body: "\(trigger.name) reached \(current) (target ≥ \(target))."
                )
            }
        }

        let maxListed = 4
        let listed = triggers.prefix(maxListed).map { trigger -> String in
            let arrow = trigger.direction == .buyBelow ? "↓" : "↑"
            return "\(trigger.acronym) \(arrow) \(TornFormatter.formatStockPrice(trigger.currentPrice))"
        }
        var summary = listed.joined(separator: ", ")
        let remaining = triggers.count - maxListed
        if remaining > 0 {
            summary += ", +\(remaining) more"
        }
        return (
            title: "\(triggers.count) stock price alerts",
            body: summary
        )
    }
}
