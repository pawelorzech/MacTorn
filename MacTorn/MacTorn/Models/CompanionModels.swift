import Foundation

// Wire models for the optional API v2 modules (OpenAPI 6.13.8).
struct RecruitingCrime: Decodable, Identifiable, Equatable {
    let id: Int
    let name: String
    let status: String
    let slots: [Slot]
    struct Slot: Decodable, Equatable {
        let position: String
        let positionInfo: Position
        let checkpointPassRate: Int
        let user: Participant?
        let itemRequirement: OCItemRequirement?
        struct Position: Decodable, Equatable { let id: String; let label: String }
        enum CodingKeys: String, CodingKey {
            case position, user
            case positionInfo = "position_info", checkpointPassRate = "checkpoint_pass_rate"
            case itemRequirement = "item_requirement"
        }

        init(
            position: String,
            positionInfo: Position,
            checkpointPassRate: Int,
            user: Participant? = nil,
            itemRequirement: OCItemRequirement? = nil
        ) {
            self.position = position
            self.positionInfo = positionInfo
            self.checkpointPassRate = checkpointPassRate
            self.user = user
            self.itemRequirement = itemRequirement
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            position = try container.decode(String.self, forKey: .position)
            positionInfo = try container.decode(Position.self, forKey: .positionInfo)
            checkpointPassRate = try container.decode(Int.self, forKey: .checkpointPassRate)
            user = try container.decodeIfPresent(Participant.self, forKey: .user)
            itemRequirement = try? container.decodeIfPresent(OCItemRequirement.self, forKey: .itemRequirement)
        }
    }
}
struct Participant: Decodable, Equatable { let id: Int; let name: String? }
struct StockV2: Decodable, Identifiable, Equatable {
    let id: Int
    let shares: Int
    let bonus: Bonus
    let transactions: [Transaction]
    struct Bonus: Decodable, Equatable { let available: Bool; let increment: Int; let progress: Int; let frequency: Int }
    struct Transaction: Decodable, Equatable { let id: Int; let shares: Int; let price: Double; let timestamp: Int }
    var costBasis: Double { transactions.reduce(0) { $0 + Double($1.shares) * $1.price } }
}
struct StockReferenceV2: Decodable, Identifiable, Equatable {
    let id: Int
    let name: String
    let acronym: String
    let market: Market
    let bonus: Bonus
    struct Market: Decodable, Equatable { let price: Double }
    struct Bonus: Decodable, Equatable { let passive: Bool; let frequency: Int; let requirement: Int; let description: String }
}
/// One struct for all four `UserCompetitionResponse` variants (discriminated by `name`);
/// each variant fills only its own optionals.
struct CompetitionV2: Decodable, Equatable {
    let name: String
    let score: Int?          // Elimination, Easter Egg Hunt
    let attacks: Int?
    let team: String?
    let teamId: Int?
    let status: String?      // Rock, Paper, Scissors: rock | paper | scissors
    let hp: HP?
    let treatsCollected: Int? // Halloween
    let basket: Basket?
    let total: Int?          // Easter Egg Hunt
    struct HP: Decodable, Equatable { let current: Int; let maximum: Int }
    struct Basket: Decodable, Equatable { let id: Int; let name: String }
    enum CodingKeys: String, CodingKey {
        case name, score, attacks, team, status, hp, basket, total
        case teamId = "team_id", treatsCollected = "treats_collected"
    }
    var isElimination: Bool { name == "Elimination" }
}
struct EliminationTeam: Decodable, Identifiable, Equatable {
    let id: Int
    let name: String
    let participantsLeft: Int
    let position: Int
    let score: Int
    let lives: Int
    let eliminated: Bool
    let attackingSummary: [AttackSummary]
    struct AttackSummary: Decodable, Equatable {
        let teamId: Int
        let attacks: Int
        enum CodingKeys: String, CodingKey { case attacks; case teamId = "team_id" }
    }
    enum CodingKeys: String, CodingKey {
        case id, name, position, score, lives, eliminated
        case participantsLeft = "participants_left", attackingSummary = "attacking_summary"
    }
}
struct TradeV2: Decodable, Identifiable, Equatable {
    let id: Int
    let user: Participant
    let trader: Participant
    let description: String
    let completedAt: Int?
    let expiresAt: Int?
    let modifiedAt: Int?
    enum CodingKeys: String, CodingKey {
        case id, user, trader, description
        case completedAt = "completed_at", expiresAt = "expires_at", modifiedAt = "modified_at"
    }
    var signature: String { "\(modifiedAt ?? 0):\(completedAt ?? 0):\(expiresAt ?? 0):\(description)" }
}
struct ShopItem: Decodable, Identifiable, Sendable {
    let id: Int
    let name: String
    let value: Value
    let type: String?

    init(id: Int, name: String, value: Value, type: String? = nil) {
        self.id = id
        self.name = name
        self.value = value
        self.type = type
    }

    struct Value: Decodable, Sendable {
        let marketPrice: Int
        let shops: [Shop]
        enum CodingKeys: String, CodingKey { case shops; case marketPrice = "market_price" }
    }
    struct Shop: Decodable, Sendable {
        let country: String
        let shop: String
        let buyPrice: Int?
        let sellPrice: Int?
        enum CodingKeys: String, CodingKey { case country, shop; case buyPrice = "buy_price", sellPrice = "sell_price" }
    }
}

enum WarfareCategory: String, CaseIterable, Identifiable {
    case ranked = "warfareranked", raids = "warfareraids", territory = "warfareterritory"
    case chains = "warfarechains", bombs = "dirtybombs"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .ranked: return "Ranked wars"
        case .raids: return "Raids"
        case .territory: return "Territory wars"
        case .chains: return "Completed chains"
        case .bombs: return "Dirty bombs"
        }
    }

    var endpointID: String { "faction.\(rawValue)" }

    /// Newest first; chains are limited to completed ones. Dirty bombs take neither and
    /// come back as one unpaged list.
    var query: [String: String] {
        switch self {
        case .chains: return ["cat": "complete", "sort": "DESC"]
        case .bombs: return [:]
        default: return ["sort": "DESC"]
        }
    }

    var pageSize: Int? { self == .bombs ? nil : 20 }
}
struct WarfareEntry: Identifiable, Equatable {
    let id: Int
    let title: String
    let detail: String
    let timestamp: Int
}
struct WarfarePage {
    let entries: [WarfareEntry]
    let nextTo: Int?
    // Never follow server-provided URLs with a key: extract only the paging timestamp.
    static func parse(_ json: [String: Any], category: WarfareCategory) -> WarfarePage? {
        guard let rows = json[category.rawValue] as? [[String: Any]] else { return nil }
        var entries: [WarfareEntry] = []
        for row in rows {
            guard let id = row["id"] as? Int else { return nil }
            let faction = row["faction"] as? [String: Any]
            let aggressor = row["aggressor"] as? [String: Any]
            let defender = row["defender"] as? [String: Any]
            let factions = row["factions"] as? [[String: Any]]
            let names = factions?.compactMap { $0["name"] as? String }.joined(separator: " vs ")
            let title = names ?? [aggressor?["name"] as? String, defender?["name"] as? String]
                .compactMap { $0 }.joined(separator: " vs ")
            let end = row["end"] as? Int
            let timestamp = row["start"] as? Int ?? row["detonated_at"] as? Int ?? 0
            var detail = end == nil || end == 0 ? "Ongoing" : "Completed"
            if let result = row["result"] as? String { detail = result }
            if let chain = row["chain"] as? Int { detail = "\(chain) hits" }
            if let lost = faction?["respect_lost"] as? Int { detail = "\(lost) respect lost" }
            entries.append(WarfareEntry(id: id, title: title.isEmpty ? (faction?["name"] as? String ?? category.title) : title,
                                        detail: detail, timestamp: timestamp))
        }
        let links = (json["_metadata"] as? [String: Any])?["links"] as? [String: Any]
        let next = (links?["next"] as? String).flatMap { URLComponents(string: $0) }?
            .queryItems?.first(where: { $0.name == "to" })?.value.flatMap(Int.init)
        return WarfarePage(entries: entries, nextTo: next)
    }
}

struct RecruitingResponse: Decodable { let organizedcrimes: [RecruitingCrime] }
struct StocksV2Response: Decodable { let stocks: [StockV2] }
struct StockReferencesResponse: Decodable { let stocks: [StockReferenceV2] }
struct CompetitionResponse: Decodable { let competition: CompetitionV2? }
struct TornCalendarResponse: Decodable {
    let calendar: Calendar
    struct Calendar: Decodable { let competitions: [CalendarActivity]; let events: [CalendarActivity] }
}
struct UserCalendarResponse: Decodable {
    let calendar: Calendar
    struct Calendar: Decodable { let startTime: String?; enum CodingKeys: String, CodingKey { case startTime = "start_time" } }
}
struct CalendarActivity: Decodable, Equatable {
    let title: String
    let description: String
    let start: Int
    let end: Int
    let fixedStartTime: Bool?
    enum CodingKeys: String, CodingKey { case title, description, start, end; case fixedStartTime = "fixed_start_time" }
}
/// An activity with trustworthy dates. Torn reports activities already past this year with
/// `start` moved to NEXT year's occurrence while `end` stays in this year (`end < start`);
/// the duration then is `end - (start shifted back a year)` and the occurrence ends at
/// `start + duration`.
struct CalendarEntry: Equatable {
    let title: String
    let description: String
    let isCompetition: Bool
    let start: Date
    let end: Date

    private static let utcCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }()

    /// `personalOffset` (seconds after 00:00 TCT) applies to activities that are not fixed-time.
    init(_ raw: CalendarActivity, isCompetition: Bool, personalOffset: TimeInterval?) {
        var start = Date(timeIntervalSince1970: TimeInterval(raw.start))
        var end = Date(timeIntervalSince1970: TimeInterval(raw.end))
        if end < start {
            let previous = Self.utcCalendar.date(byAdding: .year, value: -1, to: start) ?? start
            end = start.addingTimeInterval(max(0, end.timeIntervalSince(previous)))
        }
        if raw.fixedStartTime == false, let personalOffset {
            start.addTimeInterval(personalOffset); end.addTimeInterval(personalOffset)
        }
        self.title = raw.title
        self.description = raw.description
        self.isCompetition = isCompetition
        self.start = start
        self.end = end
    }

    var trimmedDescription: String {
        description.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Formats `start` and `end` as a compact TCT clock window (e.g. `"14:00–14:00"`).
    var personalTCTWindow: String {
        "\(Self.tctClock(start))–\(Self.tctClock(end))"
    }

    /// Formats `end` in TCT for notifications (e.g. `"14:00 TCT"`).
    var personalTCTEndLabel: String {
        "\(Self.tctClock(end)) TCT"
    }

    /// Stable identifier key combining sanitized title and start Unix timestamp.
    var stableIdentifierKey: String {
        let slug = title
            .lowercased()
            .unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" }
        let collapsed = String(slug)
            .split(separator: "-")
            .joined(separator: "-")
        let namePart = collapsed.isEmpty ? "event" : collapsed
        return "\(namePart).\(Int(start.timeIntervalSince1970))"
    }

    private static func tctClock(_ date: Date) -> String {
        let comps = utcCalendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }

    /// "HH:MM TCT" -> seconds after midnight; anything else -> nil (no shift).
    static func offset(from startTime: String?) -> TimeInterval? {
        guard let startTime else { return nil }
        let parts = startTime.split(separator: " ")
        guard parts.count == 2, parts[1] == "TCT" else { return nil }
        let clock = parts[0].split(separator: ":")
        guard clock.count == 2, let hours = Int(clock[0]), let minutes = Int(clock[1]),
              (0..<24).contains(hours), (0..<60).contains(minutes) else { return nil }
        return TimeInterval(hours * 3600 + minutes * 60)
    }

    /// Activities running at `now` (soonest end first) and the next `limit` to start.
    static func select(_ entries: [CalendarEntry], now: Date, limit: Int = 3) -> (active: [CalendarEntry], upcoming: [CalendarEntry]) {
        let active = entries.filter { $0.start <= now && now < $0.end }.sorted { $0.end < $1.end }
        let upcoming = entries.filter { $0.start > now }.sorted { $0.start < $1.start }.prefix(limit)
        return (active, Array(upcoming))
    }
}
struct EliminationResponse: Decodable { let elimination: [EliminationTeam] }
struct TradesResponse: Decodable { let trades: [TradeV2] }

struct TradeDetailResponse: Decodable {
    let trade: Detail
    struct Detail: Decodable { let id: Int; let items: [TradeDetailItem] }
}
struct TradeDetailItem: Decodable, Equatable {
    let userId: Int
    let type: String
    let details: Details
    struct Details: Decodable, Equatable {
        let id: Int?
        let name: String?
        let amount: Int?
        let days: Int?
    }
    enum CodingKeys: String, CodingKey { case type, details; case userId = "user_id" }
    var summary: String {
        let label = details.name ?? details.id.map { "#\($0)" } ?? ""
        let quantity = details.amount.map { " × \($0.formatted())" } ?? details.days.map { " \($0) days" } ?? ""
        return "\(type) \(label)\(quantity) · Player #\(userId)"
    }
}

/// Inline valuation and plain-text receipt model for an open Torn trade.
/// Groups offered items into `you` and `partner`, prices `Item` rows from cached
/// watchlist/catalog prices, sums totals with `NumericSafety`, and flags unpriced
/// non-cash/non-item assets or missing prices instead of inventing `$0`.
struct TradeValuation: Equatable {
    enum LineValuation: Equatable {
        case cash(Int)
        case priced(unitPrice: Int, total: Int)
        case unpriced
        case overflow(unitPrice: Int?)
    }

    struct Line: Equatable {
        let primaryLabel: String
        let detailLabel: String?
        let valuation: LineValuation

        var isPriced: Bool {
            switch valuation {
            case .cash, .priced: return true
            case .unpriced, .overflow: return false
            }
        }

        var isUnpriced: Bool {
            if case .unpriced = valuation { return true }
            return false
        }

        var isOverflow: Bool {
            if case .overflow = valuation { return true }
            return false
        }

        var formattedTotal: String {
            switch valuation {
            case .cash(let amount):
                return TornFormatter.formatMoney(amount)
            case .priced(_, let total):
                return TornFormatter.formatMoney(total)
            case .unpriced:
                return "Unpriced"
            case .overflow:
                return TornFormatter.formatMoney(nil)
            }
        }

        var receiptLine: String {
            switch valuation {
            case .cash(let amount):
                return "- \(primaryLabel): \(TornFormatter.formatMoney(amount))"
            case .priced(let unitPrice, let total):
                return "- \(primaryLabel) @ \(TornFormatter.formatMoney(unitPrice)) = \(TornFormatter.formatMoney(total))"
            case .unpriced:
                if let detailLabel, !detailLabel.isEmpty {
                    return "- \(primaryLabel) (\(detailLabel)) (Unpriced)"
                }
                return "- \(primaryLabel) (Unpriced)"
            case .overflow(let unitPrice):
                if let unitPrice {
                    return "- \(primaryLabel) @ \(TornFormatter.formatMoney(unitPrice)) = \(TornFormatter.formatMoney(nil))"
                }
                return "- \(primaryLabel): \(TornFormatter.formatMoney(nil))"
            }
        }
    }

    struct Side: Equatable {
        let title: String
        let lines: [Line]
        let cashTotal: Int?
        let itemTotal: Int?
        let total: Int?
        let hasUnpricedItems: Bool
        let hasPricedItems: Bool

        var hasOverflow: Bool { total == nil }
        var isPartial: Bool { hasUnpricedItems && !hasOverflow }

        var formattedTotal: String {
            guard let total else { return TornFormatter.formatMoney(nil) }
            if hasUnpricedItems {
                return hasPricedItems ? "\(TornFormatter.formatMoney(total)) (partial)" : "Unpriced"
            }
            return TornFormatter.formatMoney(total)
        }
    }

    let tradeID: Int
    let partnerName: String
    let you: Side
    let partner: Side
    /// Signed difference from your perspective (`partner.total - you.total`).
    /// Positive means you receive more value than you offer; `nil` means overflow/unavailable.
    let netDifference: Int?

    var hasOverflow: Bool {
        you.hasOverflow || partner.hasOverflow || netDifference == nil
    }

    var isPartial: Bool {
        !hasOverflow && (you.hasUnpricedItems || partner.hasUnpricedItems)
    }

    var formattedNetDifference: String {
        guard let netDifference else { return TornFormatter.formatMoney(nil) }
        if isPartial && !you.hasPricedItems && !partner.hasPricedItems {
            return "Unpriced"
        }
        let signed = Self.formatSignedMoney(netDifference)
        return isPartial ? "\(signed) (partial)" : signed
    }

    var receiptText: String {
        var rows: [String] = ["Trade #\(tradeID) with \(partnerName)"]
        appendReceipt(for: you, to: &rows)
        appendReceipt(for: partner, to: &rows)
        rows.append("Net difference: \(formattedNetDifference)")
        return rows.joined(separator: "\n")
    }

    init(
        trade: TradeV2,
        items: [TradeDetailItem],
        playerId: Int?,
        watchlistPrices: [Int: Int],
        catalogPrices: [Int: Int],
        itemNames: [Int: String] = [:]
    ) {
        let ownerId = playerId ?? trade.user.id
        let partnerParticipant = ownerId == trade.trader.id ? trade.user : trade.trader
        let resolvedPartnerName = partnerParticipant.name.flatMap { $0.isEmpty ? nil : $0 }
            ?? "Player \(partnerParticipant.id)"

        var yourItems: [TradeDetailItem] = []
        var partnerItems: [TradeDetailItem] = []
        for item in items {
            if item.userId == ownerId {
                yourItems.append(item)
            } else {
                partnerItems.append(item)
            }
        }

        let yourSide = Self.buildSide(
            title: "You offer",
            items: yourItems,
            watchlistPrices: watchlistPrices,
            catalogPrices: catalogPrices,
            itemNames: itemNames
        )
        let partnerSide = Self.buildSide(
            title: "\(resolvedPartnerName) offers",
            items: partnerItems,
            watchlistPrices: watchlistPrices,
            catalogPrices: catalogPrices,
            itemNames: itemNames
        )

        self.tradeID = trade.id
        self.partnerName = resolvedPartnerName
        self.you = yourSide
        self.partner = partnerSide
        if let partnerTotal = partnerSide.total, let yourTotal = yourSide.total {
            self.netDifference = NumericSafety.scoreLead(mine: partnerTotal, opponent: yourTotal)
        } else {
            self.netDifference = nil
        }
    }

    private static func buildSide(
        title: String,
        items: [TradeDetailItem],
        watchlistPrices: [Int: Int],
        catalogPrices: [Int: Int],
        itemNames: [Int: String]
    ) -> Side {
        var lines: [Line] = []
        var cashAmounts: [Int] = []
        var itemSubtotals: [Int] = []
        var cashOverflowed = false
        var itemOverflowed = false
        var hasUnpriced = false
        var hasPriced = false

        for item in items {
            let normalizedType = item.type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch normalizedType {
            case "money", "cash":
                if let amount = item.details.amount {
                    if amount >= 0 {
                        cashAmounts.append(amount)
                        hasPriced = true
                        lines.append(Line(primaryLabel: "Cash", detailLabel: nil, valuation: .cash(amount)))
                    } else {
                        cashOverflowed = true
                        lines.append(Line(primaryLabel: "Cash", detailLabel: nil, valuation: .overflow(unitPrice: nil)))
                    }
                } else {
                    hasUnpriced = true
                    lines.append(Line(primaryLabel: "Cash", detailLabel: nil, valuation: .unpriced))
                }

            case "item":
                let quantity = item.details.amount ?? 1
                let trimmedName = item.details.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                let baseName: String
                if let trimmedName, !trimmedName.isEmpty {
                    baseName = trimmedName
                } else if let id = item.details.id, let catalogName = itemNames[id], !catalogName.isEmpty {
                    baseName = catalogName
                } else if let id = item.details.id {
                    baseName = "Item #\(id)"
                } else {
                    baseName = "Item"
                }
                let primaryLabel = "\(baseName) × \(TornFormatter.formatNumber(quantity))"

                let watchedPrice = item.details.id.flatMap { watchlistPrices[$0] }.flatMap { $0 > 0 ? $0 : nil }
                let catalogPrice = item.details.id.flatMap { catalogPrices[$0] }.flatMap { $0 > 0 ? $0 : nil }
                let unitPrice = watchedPrice ?? catalogPrice

                if let unitPrice {
                    let detailLabel = "\(TornFormatter.formatMoney(unitPrice)) ea"
                    if let subtotal = NumericSafety.product(unitPrice, quantity) {
                        itemSubtotals.append(subtotal)
                        hasPriced = true
                        lines.append(Line(
                            primaryLabel: primaryLabel,
                            detailLabel: detailLabel,
                            valuation: .priced(unitPrice: unitPrice, total: subtotal)
                        ))
                    } else {
                        itemOverflowed = true
                        lines.append(Line(
                            primaryLabel: primaryLabel,
                            detailLabel: detailLabel,
                            valuation: .overflow(unitPrice: unitPrice)
                        ))
                    }
                } else {
                    hasUnpriced = true
                    lines.append(Line(
                        primaryLabel: primaryLabel,
                        detailLabel: nil,
                        valuation: .unpriced
                    ))
                }

            default:
                hasUnpriced = true
                let rawType = item.type.trimmingCharacters(in: .whitespacesAndNewlines)
                let typeLabel = rawType.isEmpty ? "Asset" : rawType
                let trimmedName = item.details.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                let primaryLabel: String
                if let trimmedName, !trimmedName.isEmpty {
                    primaryLabel = "\(typeLabel): \(trimmedName)"
                } else if let id = item.details.id {
                    primaryLabel = "\(typeLabel) #\(id)"
                } else {
                    primaryLabel = typeLabel
                }
                let detailLabel: String?
                if let days = item.details.days {
                    detailLabel = "\(TornFormatter.formatNumber(days)) \(days == 1 ? "day" : "days")"
                } else if let amount = item.details.amount {
                    detailLabel = "× \(TornFormatter.formatNumber(amount))"
                } else {
                    detailLabel = nil
                }
                lines.append(Line(
                    primaryLabel: primaryLabel,
                    detailLabel: detailLabel,
                    valuation: .unpriced
                ))
            }
        }

        let cashTotal: Int? = cashOverflowed ? nil : NumericSafety.total(cashAmounts)
        let itemTotal: Int? = itemOverflowed ? nil : NumericSafety.total(itemSubtotals)
        let combinedTotal = NumericSafety.optionalTotal([cashTotal, itemTotal])

        return Side(
            title: title,
            lines: lines,
            cashTotal: cashTotal,
            itemTotal: itemTotal,
            total: combinedTotal,
            hasUnpricedItems: hasUnpriced,
            hasPricedItems: hasPriced
        )
    }

    private func appendReceipt(for side: Side, to rows: inout [String]) {
        rows.append("\(side.title) (\(side.formattedTotal)):")
        if side.lines.isEmpty {
            rows.append("- None")
        } else {
            for line in side.lines {
                rows.append(line.receiptLine)
            }
        }
    }

    private static func formatSignedMoney(_ amount: Int) -> String {
        if amount > 0 {
            return "+\(TornFormatter.formatMoney(amount))"
        }
        if amount < 0 {
            if amount == Int.min {
                return TornFormatter.formatMoney(nil)
            }
            return "-\(TornFormatter.formatMoney(-amount))"
        }
        return TornFormatter.formatMoney(0)
    }
}

// MARK: - Seller Listings (Item Market + Bazaar)

/// One active listing from Torn API v2 `GET /v2/user/itemmarket`.
struct UserItemMarketListing: Decodable, Identifiable, Equatable, Sendable {
    struct Item: Decodable, Equatable, Sendable {
        let id: Int
        let name: String
        let type: String?

        init(id: Int, name: String, type: String? = nil) {
            self.id = id
            self.name = name
            self.type = type
        }
    }

    let id: Int
    let price: Int
    let averagePrice: Int?
    let amount: Int
    let isAnonymous: Bool?
    let available: Int?
    let item: Item

    enum CodingKeys: String, CodingKey {
        case id, price, amount, available, item
        case averagePrice = "average_price"
        case isAnonymous = "is_anonymous"
    }

    init(
        id: Int,
        price: Int,
        averagePrice: Int? = nil,
        amount: Int,
        isAnonymous: Bool? = nil,
        available: Int? = nil,
        item: Item
    ) {
        self.id = id
        self.price = price
        self.averagePrice = averagePrice
        self.amount = amount
        self.isAnonymous = isAnonymous
        self.available = available
        self.item = item
    }

    var lineTotal: Int? {
        NumericSafety.product(price, amount)
    }

    var tornURL: URL {
        TornLink.itemMarket(itemID: item.id)
    }
}

struct UserItemMarketResponse: Decodable, Equatable, Sendable {
    struct Metadata: Decodable, Equatable, Sendable {
        struct Links: Decodable, Equatable, Sendable {
            let next: String?
            let prev: String?

            enum CodingKeys: String, CodingKey {
                case next
                case prev
            }

            init(next: String? = nil, prev: String? = nil) {
                self.next = next
                self.prev = prev
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                guard container.contains(.next) else {
                    throw DecodingError.keyNotFound(
                        CodingKeys.next,
                        DecodingError.Context(
                            codingPath: decoder.codingPath,
                            debugDescription: "Missing required 'next' key in '_metadata.links'."
                        )
                    )
                }
                guard container.contains(.prev) else {
                    throw DecodingError.keyNotFound(
                        CodingKeys.prev,
                        DecodingError.Context(
                            codingPath: decoder.codingPath,
                            debugDescription: "Missing required 'prev' key in '_metadata.links'."
                        )
                    )
                }
                next = try container.decodeNil(forKey: .next) ? nil : try container.decode(String.self, forKey: .next)
                prev = try container.decodeNil(forKey: .prev) ? nil : try container.decode(String.self, forKey: .prev)
            }
        }

        let links: Links

        init(links: Links) {
            self.links = links
        }
    }

    /// Outcome of inspecting `_metadata.links.next` for bounded pagination.
    enum NextPageCursor: Equatable, Sendable {
        /// No further pages (`_metadata.links.next` is explicitly `null`).
        case end
        /// Valid non-negative `offset` extracted from `_metadata.links.next`.
        case offset(Int)
        /// `links.next` was non-null, but empty or missing a valid non-negative integer `offset`.
        case invalid
    }

    let itemmarket: [UserItemMarketListing]
    let metadata: Metadata

    enum CodingKeys: String, CodingKey {
        case itemmarket
        case metadata = "_metadata"
    }

    init(
        itemmarket: [UserItemMarketListing],
        metadata: Metadata = Metadata(links: .init(next: nil, prev: nil))
    ) {
        self.itemmarket = itemmarket
        self.metadata = metadata
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        itemmarket = try container.decode([UserItemMarketListing].self, forKey: .itemmarket)
        metadata = try container.decode(Metadata.self, forKey: .metadata)
    }

    /// Never follow server-provided URLs with a key: extract only the `offset` query integer.
    var nextPageCursor: NextPageCursor {
        guard let rawNext = metadata.links.next else {
            return .end
        }
        let trimmed = rawNext.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let rawOffset = components.queryItems?.first(where: { $0.name == "offset" })?.value,
              let parsed = Int(rawOffset),
              parsed >= 0 else {
            return .invalid
        }
        return .offset(parsed)
    }
}

/// One active item from Torn API v1 `GET /user/?selections=bazaar`.
struct UserBazaarListing: Decodable, Identifiable, Equatable, Sendable {
    let itemId: Int
    let uid: Int?
    let name: String
    let type: String?
    let quantity: Int
    let price: Int
    let marketPrice: Int?

    var id: String {
        if let uid {
            return "\(itemId):\(uid)"
        }
        return "\(itemId):\(price):\(quantity)"
    }

    var lineTotal: Int? {
        NumericSafety.product(price, quantity)
    }

    var tornURL: URL {
        TornLink.bazaar
    }

    enum CodingKeys: String, CodingKey {
        case itemId = "ID"
        case itemIdLower = "id"
        case uid = "UID"
        case uidLower = "uid"
        case name, type, quantity, price
        case marketPrice = "market_price"
    }

    init(
        itemId: Int,
        uid: Int? = nil,
        name: String,
        type: String? = nil,
        quantity: Int,
        price: Int,
        marketPrice: Int? = nil
    ) {
        self.itemId = itemId
        self.uid = uid
        self.name = name
        self.type = type
        self.quantity = quantity
        self.price = price
        self.marketPrice = marketPrice
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let upper = try container.decodeIfPresent(Int.self, forKey: .itemId) {
            itemId = upper
        } else {
            itemId = try container.decode(Int.self, forKey: .itemIdLower)
        }
        if let upperUID = try container.decodeIfPresent(Int.self, forKey: .uid) {
            uid = upperUID
        } else {
            uid = try container.decodeIfPresent(Int.self, forKey: .uidLower)
        }
        name = try container.decode(String.self, forKey: .name)
        type = try container.decodeIfPresent(String.self, forKey: .type)
        quantity = try container.decode(Int.self, forKey: .quantity)
        price = try container.decodeIfPresent(Int.self, forKey: .price) ?? 0
        marketPrice = try container.decodeIfPresent(Int.self, forKey: .marketPrice)
    }
}

struct UserBazaarResponse: Decodable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        /// Validated open v1 array (`bazaar_is_open` absent or `1`/`true`) or open v2 bazaar (`exists == true && is_open == true`).
        case available
        /// Documented closed/non-existent bazaar (v1 `bazaar_is_open == 0`/`false` or v2 `exists == false || is_open == false`).
        case closed
    }

    let bazaar: [UserBazaarListing]
    let state: State

    private struct V2BazaarContainer: Decodable {
        let exists: Bool
        let isOpen: Bool
        let items: [UserBazaarListing]

        enum CodingKeys: String, CodingKey {
            case exists
            case isOpen = "is_open"
            case items
        }
    }

    enum CodingKeys: String, CodingKey {
        case bazaar
        case bazaarIsOpen = "bazaar_is_open"
    }

    init(bazaar: [UserBazaarListing], state: State = .available) {
        self.bazaar = bazaar
        self.state = state
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.contains(.bazaar) else {
            throw DecodingError.keyNotFound(
                CodingKeys.bazaar,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Missing required 'bazaar' key."
                )
            )
        }
        if try container.decodeNil(forKey: .bazaar) {
            throw DecodingError.valueNotFound(
                [UserBazaarListing].self,
                DecodingError.Context(
                    codingPath: container.codingPath + [CodingKeys.bazaar],
                    debugDescription: "Expected array or bazaar object for 'bazaar', found null."
                )
            )
        }
        // Distinguish validated v1 array vs documented v2 object without swallowing element errors.
        if (try? container.nestedUnkeyedContainer(forKey: .bazaar)) != nil {
            bazaar = try container.decode([UserBazaarListing].self, forKey: .bazaar)
            if container.contains(.bazaarIsOpen) {
                if try container.decodeNil(forKey: .bazaarIsOpen) {
                    throw DecodingError.valueNotFound(
                        Bool.self,
                        DecodingError.Context(
                            codingPath: container.codingPath + [CodingKeys.bazaarIsOpen],
                            debugDescription: "Expected boolean or 0/1 integer for 'bazaar_is_open', found null."
                        )
                    )
                }
                let isOpen: Bool
                if let boolValue = try? container.decode(Bool.self, forKey: .bazaarIsOpen) {
                    isOpen = boolValue
                } else {
                    let intValue = try container.decode(Int.self, forKey: .bazaarIsOpen)
                    guard intValue == 0 || intValue == 1 else {
                        throw DecodingError.dataCorruptedError(
                            forKey: .bazaarIsOpen,
                            in: container,
                            debugDescription: "Expected 0 or 1 for 'bazaar_is_open', found \(intValue)."
                        )
                    }
                    isOpen = intValue == 1
                }
                state = isOpen ? .available : .closed
            } else {
                state = .available
            }
        } else {
            let v2 = try container.decode(V2BazaarContainer.self, forKey: .bazaar)
            bazaar = v2.items
            state = (v2.exists && v2.isOpen) ? .available : .closed
        }
    }
}

/// Per-source availability state for the Seller listings panel.
enum SellerListingsSourceStatus: Equatable, Sendable {
    /// Snapshot loaded and active.
    case available
    /// Bazaar is closed (v1 `bazaar_is_open == 0/false` or v2 `exists == false || is_open == false`).
    case closed
    /// Endpoint is denied by API key permissions or failed without a valid snapshot.
    case unavailable
    /// Endpoint has not been fetched yet.
    case notLoaded
}

/// Aggregated counts and pending revenue for active Item Market and Bazaar listings,
/// computed with `NumericSafety` so overflow or negative remote values degrade to `nil`.
struct SellerListingsSummary: Equatable, Sendable {
    let itemMarketStatus: SellerListingsSourceStatus
    let bazaarStatus: SellerListingsSourceStatus
    let itemMarketCount: Int?
    let itemMarketValue: Int?
    let bazaarCount: Int?
    let bazaarValue: Int?

    var isComplete: Bool {
        itemMarketStatus == .available && bazaarStatus == .available
    }

    var totalItemCount: Int? {
        switch (itemMarketStatus, bazaarStatus) {
        case (.available, .available):
            return NumericSafety.optionalTotal([itemMarketCount, bazaarCount])
        case (.available, _):
            return itemMarketCount
        case (_, .available):
            return bazaarCount
        default:
            return nil
        }
    }

    var totalPendingValue: Int? {
        switch (itemMarketStatus, bazaarStatus) {
        case (.available, .available):
            return NumericSafety.optionalTotal([itemMarketValue, bazaarValue])
        case (.available, _):
            return itemMarketValue
        case (_, .available):
            return bazaarValue
        default:
            return nil
        }
    }

    var totalLabel: String {
        if isComplete {
            return "Total pending"
        }
        if itemMarketStatus == .available || bazaarStatus == .available {
            return "Known subtotal"
        }
        return "Total pending"
    }

    var totalValueText: String {
        if itemMarketStatus != .available && bazaarStatus != .available {
            if itemMarketStatus == .notLoaded && bazaarStatus == .notLoaded {
                return "—"
            }
            return "Unavailable"
        }
        return TornFormatter.formatMoney(totalPendingValue)
    }

    var totalDetailText: String {
        if isComplete {
            return Self.itemCountLabel(totalItemCount)
        }
        if itemMarketStatus == .available {
            return "\(Self.itemCountLabel(itemMarketCount)) · Bazaar \(Self.shortStatusLabel(bazaarStatus))"
        }
        if bazaarStatus == .available {
            return "\(Self.itemCountLabel(bazaarCount)) · Item Market \(Self.shortStatusLabel(itemMarketStatus))"
        }
        if itemMarketStatus == .notLoaded && bazaarStatus == .notLoaded {
            return "Not loaded yet"
        }
        if itemMarketStatus == .unavailable && bazaarStatus == .unavailable {
            return "Sources unavailable"
        }
        return "Item Market \(Self.shortStatusLabel(itemMarketStatus)) · Bazaar \(Self.shortStatusLabel(bazaarStatus))"
    }

    init(
        itemMarket: [UserItemMarketListing],
        bazaar: [UserBazaarListing],
        itemMarketStatus: SellerListingsSourceStatus = .available,
        bazaarStatus: SellerListingsSourceStatus = .available
    ) {
        self.itemMarketStatus = itemMarketStatus
        self.bazaarStatus = bazaarStatus
        if itemMarketStatus == .available {
            self.itemMarketCount = NumericSafety.total(itemMarket.map(\.amount))
            self.itemMarketValue = NumericSafety.optionalTotal(itemMarket.map(\.lineTotal))
        } else {
            self.itemMarketCount = nil
            self.itemMarketValue = nil
        }
        if bazaarStatus == .available {
            self.bazaarCount = NumericSafety.total(bazaar.map(\.quantity))
            self.bazaarValue = NumericSafety.optionalTotal(bazaar.map(\.lineTotal))
        } else {
            self.bazaarCount = nil
            self.bazaarValue = nil
        }
    }

    static func itemCountLabel(_ count: Int?) -> String {
        guard let count else { return "Unavailable" }
        return "\(TornFormatter.formatNumber(count)) \(count == 1 ? "item" : "items")"
    }

    static func groupSummary(
        status: SellerListingsSourceStatus = .available,
        count: Int?,
        value: Int?,
        isEmpty: Bool,
        emptyLabel: String = "None"
    ) -> String {
        switch status {
        case .available:
            guard !isEmpty else { return emptyLabel }
            return "\(itemCountLabel(count)) · \(TornFormatter.formatMoney(value))"
        case .closed:
            return "Closed"
        case .unavailable:
            return "Unavailable"
        case .notLoaded:
            return "Not loaded"
        }
    }

    private static func shortStatusLabel(_ status: SellerListingsSourceStatus) -> String {
        switch status {
        case .available: return "available"
        case .closed: return "closed"
        case .unavailable: return "unavailable"
        case .notLoaded: return "pending"
        }
    }
}

/// Change notification payload produced when active Item Market or Bazaar quantities decrease
/// between complete snapshots. Because snapshot diffs cannot distinguish a sale from a manual
/// delisting or Bazaar stock withdrawal without corroborating transaction logs, copy always
/// describes observed decreases as "removed or sold".
struct SellerListingsChange: Equatable, Sendable {
    let title: String
    let body: String
    let url: URL

    static func itemMarketQuantities(for listings: [UserItemMarketListing]) -> [Int: Int] {
        var totals: [Int: Int] = [:]
        for listing in listings where listing.amount > 0 {
            let current = totals[listing.item.id] ?? 0
            let (sum, overflow) = current.addingReportingOverflow(listing.amount)
            totals[listing.item.id] = overflow ? Int.max : sum
        }
        return totals
    }

    static func bazaarQuantities(for listings: [UserBazaarListing]) -> [Int: Int] {
        var totals: [Int: Int] = [:]
        for listing in listings where listing.quantity > 0 {
            let current = totals[listing.itemId] ?? 0
            let (sum, overflow) = current.addingReportingOverflow(listing.quantity)
            totals[listing.itemId] = overflow ? Int.max : sum
        }
        return totals
    }

    static func detect(
        previousItemMarket: [Int: Int]?,
        currentItemMarket: [UserItemMarketListing]?,
        previousBazaar: [Int: Int]?,
        currentBazaar: [UserBazaarListing]?,
        bazaarState: UserBazaarResponse.State = .available
    ) -> SellerListingsChange? {
        let itemMarketDecreased: Int
        if let previousItemMarket, let currentItemMarket {
            itemMarketDecreased = decreasedQuantity(
                previous: previousItemMarket,
                current: itemMarketQuantities(for: currentItemMarket)
            )
        } else {
            itemMarketDecreased = 0
        }

        let bazaarDecreased: Int
        let previousBazaarTotal: Int
        let currentBazaarTotal: Int
        if bazaarState == .available, let previousBazaar, let currentBazaar {
            let currentBazaarMap = bazaarQuantities(for: currentBazaar)
            bazaarDecreased = decreasedQuantity(previous: previousBazaar, current: currentBazaarMap)
            previousBazaarTotal = saturatingSum(previousBazaar.values)
            currentBazaarTotal = saturatingSum(currentBazaarMap.values)
        } else {
            bazaarDecreased = 0
            previousBazaarTotal = 0
            currentBazaarTotal = 0
        }

        let bazaarCleared = bazaarState == .available && previousBazaarTotal > 0 && currentBazaarTotal == 0

        if bazaarCleared && itemMarketDecreased > 0 {
            let marketNoun = itemMarketDecreased == 1 ? "item" : "items"
            let marketVerb = itemMarketDecreased == 1 ? "was" : "were"
            return SellerListingsChange(
                title: "Listings removed or sold",
                body: "Your Bazaar is now empty and \(TornFormatter.formatNumber(itemMarketDecreased)) Item Market \(marketNoun) \(marketVerb) removed or sold.",
                url: TornLink.bazaar
            )
        }

        if bazaarCleared {
            let noun = previousBazaarTotal == 1 ? "item" : "items"
            let verb = previousBazaarTotal == 1 ? "was" : "were"
            return SellerListingsChange(
                title: "Bazaar now empty",
                body: "All \(TornFormatter.formatNumber(previousBazaarTotal)) Bazaar \(noun) \(verb) removed or sold.",
                url: TornLink.bazaar
            )
        }

        if itemMarketDecreased > 0 && bazaarDecreased > 0 {
            let (combined, overflow) = itemMarketDecreased.addingReportingOverflow(bazaarDecreased)
            let countText = overflow ? "Multiple" : TornFormatter.formatNumber(combined)
            return SellerListingsChange(
                title: "Listings removed or sold",
                body: "\(countText) listed items were removed or sold across Item Market and Bazaar.",
                url: TornLink.itemMarket
            )
        }

        if itemMarketDecreased > 0 {
            let noun = itemMarketDecreased == 1 ? "item" : "items"
            let verb = itemMarketDecreased == 1 ? "was" : "were"
            return SellerListingsChange(
                title: "Item Market listing changed",
                body: "\(TornFormatter.formatNumber(itemMarketDecreased)) Item Market \(noun) \(verb) removed or sold.",
                url: TornLink.itemMarket
            )
        }

        if bazaarDecreased > 0 {
            let noun = bazaarDecreased == 1 ? "item" : "items"
            let verb = bazaarDecreased == 1 ? "was" : "were"
            return SellerListingsChange(
                title: "Bazaar listing changed",
                body: "\(TornFormatter.formatNumber(bazaarDecreased)) Bazaar \(noun) \(verb) removed or sold.",
                url: TornLink.bazaar
            )
        }

        return nil
    }

    private static func decreasedQuantity(previous: [Int: Int], current: [Int: Int]) -> Int {
        var decreased = 0
        for (itemId, prevQty) in previous {
            let currQty = current[itemId] ?? 0
            if currQty < prevQty {
                let delta = prevQty - currQty
                let (sum, overflow) = decreased.addingReportingOverflow(delta)
                decreased = overflow ? Int.max : sum
            }
        }
        return decreased
    }

    private static func saturatingSum<S: Sequence>(_ values: S) -> Int where S.Element == Int {
        var total = 0
        for value in values where value > 0 {
            let (sum, overflow) = total.addingReportingOverflow(value)
            total = overflow ? Int.max : sum
        }
        return total
    }
}

