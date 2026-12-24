import Foundation

struct MoneyData: Equatable {
    let cash: Int
    let vault: Int
    let points: Int
    let tokens: Int
    let cayman: Int
    let cityBankAmount: Int
    /// Remaining seconds until City Bank maturity, `0` when confirmed ready to collect,
    /// or `nil` when `city_bank` or its `time_left` field was missing or invalid.
    let cityBankTimeLeft: Int?

    init(
        cash: Int = 0,
        vault: Int = 0,
        points: Int = 0,
        tokens: Int = 0,
        cayman: Int = 0,
        cityBankAmount: Int = 0,
        cityBankTimeLeft: Int? = nil
    ) {
        self.cash = cash
        self.vault = vault
        self.points = points
        self.tokens = tokens
        self.cayman = cayman
        self.cityBankAmount = cityBankAmount
        self.cityBankTimeLeft = cityBankTimeLeft
    }
}

// Field semantics (verified against real Torn API on 2026-04-18):
// - `cost`: purchase price you paid
// - `marketprice`: current resale value (use for net worth)
// - `status`: residency context. Examples: "Owned by them" (you own it but live elsewhere),
//   "Rented from {user}", "Owned by you and rented to {user}". Empty/missing for default state.
// - `upkeep` / `staffCost`: per-day RATES that ONLY apply when you currently reside in
//   the property. We deliberately do NOT show these — labeling them is too easy to mistake
//   for current debt or unconditional cost.
// - `rented`: object|null in API. Non-null means RENTED OUT to another player.
enum PropertyLeaseRole: Equatable, Sendable {
    case none
    case rentedByPlayer
    case rentedToTenant
}

struct PropertyInfo: Identifiable, Equatable {
    let id: Int
    let propertyType: String
    let status: String
    let cost: Int
    let marketprice: Int
    let happy: Int
    let rented: Bool
    let rentDaysLeft: Int?

    init(id: Int = 0, propertyType: String = "", status: String = "", cost: Int = 0, marketprice: Int = 0, happy: Int = 0, rented: Bool = false, rentDaysLeft: Int? = nil) {
        self.id = id
        self.propertyType = propertyType
        self.status = status
        self.cost = cost
        self.marketprice = marketprice
        self.happy = happy
        self.rented = rented
        self.rentDaysLeft = rentDaysLeft
    }

    /// Distinguishes the player's own rented lease (`"Rented from ..."`) from a property
    /// owned by the player and rented out to a tenant (`"Owned by you and rented to ..."` or
    /// `rented == true` without a `"Rented from"` status).
    var leaseRole: PropertyLeaseRole {
        let normalizedStatus = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedStatus.hasPrefix("rented from") || normalizedStatus.contains("rented from") {
            return .rentedByPlayer
        }
        if normalizedStatus.contains("rented to") || rented {
            return .rentedToTenant
        }
        return .none
    }

    var displayPropertyType: String {
        let trimmed = propertyType.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Property" : trimmed
    }

    func isEligibleForRentAlert(leadDays: Int, includeTenants: Bool) -> Bool {
        guard let daysLeft = rentDaysLeft, daysLeft > 0, daysLeft <= leadDays else {
            return false
        }
        switch leaseRole {
        case .rentedByPlayer:
            return true
        case .rentedToTenant:
            return includeTenants
        case .none:
            return false
        }
    }
}

struct StockHolding: Codable, Identifiable, Equatable {
    let stockId: Int
    let totalShares: Int
    let transactions: [StockTransaction]?

    var id: Int { stockId }

    enum CodingKeys: String, CodingKey {
        case stockId = "stock_id"
        case totalShares = "total_shares"
        case transactions
    }

    init(stockId: Int, totalShares: Int, transactions: [StockTransaction]?) {
        self.stockId = stockId
        self.totalShares = totalShares
        self.transactions = transactions
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        stockId = (try? container.decode(Int.self, forKey: .stockId)) ?? 0
        totalShares = (try? container.decode(Int.self, forKey: .totalShares)) ?? 0
        // Torn API returns `transactions` as a dict keyed by transaction_id.
        // Try dict first, fall back to array for forward compatibility.
        if let dict = try? container.decode([String: StockTransaction].self, forKey: .transactions) {
            transactions = dict
                .sorted { lhs, rhs in
                    if lhs.value.timeBought != rhs.value.timeBought {
                        return lhs.value.timeBought < rhs.value.timeBought
                    }
                    if lhs.value.shares != rhs.value.shares {
                        return lhs.value.shares < rhs.value.shares
                    }
                    if lhs.value.boughtPrice != rhs.value.boughtPrice {
                        return lhs.value.boughtPrice < rhs.value.boughtPrice
                    }
                    return lhs.key < rhs.key
                }
                .map(\.value)
        } else if let array = try? container.decode([StockTransaction].self, forKey: .transactions) {
            transactions = array
        } else {
            transactions = nil
        }
    }

    var totalCostBasis: Int? {
        guard let txns = transactions else { return 0 }
        return NumericSafety.optionalTotal(txns.map { NumericSafety.product($0.shares, $0.boughtPrice) })
    }

    func marketValue(using metadata: [Int: StockMetadata]) -> Int? {
        guard let meta = metadata[stockId] else { return 0 }
        guard totalShares >= 0, StockMetadata.isValidPrice(meta.currentPrice) else { return nil }
        return NumericSafety.integerAmount(Double(totalShares) * meta.currentPrice)
    }
}

// MARK: - Stock Metadata (global lookup from torn/?selections=stocks)
struct StockMetadata: Codable, Identifiable, Equatable, Sendable {
    static func isValidPrice(_ value: Double) -> Bool {
        NumericSafety.integerAmount(value) != nil
    }

    let id: Int
    let name: String
    let acronym: String
    let currentPrice: Double

    enum CodingKeys: String, CodingKey {
        case stockId = "stock_id"
        case name
        case acronym
        case currentPrice = "current_price"
    }

    init(id: Int, name: String, acronym: String, currentPrice: Double) {
        self.id = id
        self.name = name
        self.acronym = acronym
        self.currentPrice = currentPrice
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decode(Int.self, forKey: .stockId)) ?? 0
        name = (try? container.decode(String.self, forKey: .name)) ?? ""
        acronym = (try? container.decode(String.self, forKey: .acronym)) ?? ""
        currentPrice = try container.decodeIfPresent(Double.self, forKey: .currentPrice) ?? 0
        guard Self.isValidPrice(currentPrice) else {
            throw DecodingError.dataCorruptedError(forKey: .currentPrice, in: container, debugDescription: "Invalid stock price")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .stockId)
        try container.encode(name, forKey: .name)
        try container.encode(acronym, forKey: .acronym)
        try container.encode(currentPrice, forKey: .currentPrice)
    }
}

// `torn/?selections=stocks` is parsed with JSONSerialization (`AppState.parseStocksMetadata(json:logger:)`)
// to stay resilient to extra or changing fields in the live response.

struct StockTransaction: Codable, Equatable {
    let shares: Int
    let boughtPrice: Int
    let timeBought: Int

    enum CodingKeys: String, CodingKey {
        case shares
        case boughtPrice = "bought_price"
        case timeBought = "time_bought"
    }

    init(shares: Int, boughtPrice: Int, timeBought: Int) {
        self.shares = shares
        self.boughtPrice = boughtPrice
        self.timeBought = timeBought
    }
}
