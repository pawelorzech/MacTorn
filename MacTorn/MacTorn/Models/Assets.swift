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

/// One non-zero category in Torn's official `networth` breakdown.
struct NetworthBucket: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    /// Signed dollar value; liabilities (`loan`, `unpaidfees`) are negative.
    let amount: Int
    let isLiability: Bool
}

/// Official Torn `user/?selections=networth` snapshot covering all asset and liability buckets.
struct NetworthData: Equatable, Sendable {
    let total: Int
    let pending: Int
    let wallet: Int
    let bank: Int
    let points: Int
    let cayman: Int
    let vault: Int
    let piggybank: Int
    let items: Int
    let displaycase: Int
    let bazaar: Int
    let itemmarket: Int
    let properties: Int
    let stockmarket: Int
    let auctionhouse: Int
    let company: Int
    let bookie: Int
    let enlistedcars: Int
    let loan: Int
    let unpaidfees: Int
    let trade: Int

    init(
        total: Int = 0,
        pending: Int = 0,
        wallet: Int = 0,
        bank: Int = 0,
        points: Int = 0,
        cayman: Int = 0,
        vault: Int = 0,
        piggybank: Int = 0,
        items: Int = 0,
        displaycase: Int = 0,
        bazaar: Int = 0,
        itemmarket: Int = 0,
        properties: Int = 0,
        stockmarket: Int = 0,
        auctionhouse: Int = 0,
        company: Int = 0,
        bookie: Int = 0,
        enlistedcars: Int = 0,
        loan: Int = 0,
        unpaidfees: Int = 0,
        trade: Int = 0
    ) {
        self.total = total
        self.pending = pending
        self.wallet = wallet
        self.bank = bank
        self.points = points
        self.cayman = cayman
        self.vault = vault
        self.piggybank = piggybank
        self.items = items
        self.displaycase = displaycase
        self.bazaar = bazaar
        self.itemmarket = itemmarket
        self.properties = properties
        self.stockmarket = stockmarket
        self.auctionhouse = auctionhouse
        self.company = company
        self.bookie = bookie
        self.enlistedcars = enlistedcars
        self.loan = loan
        self.unpaidfees = unpaidfees
        self.trade = trade
    }

    /// All non-zero asset buckets (sorted largest first) followed by non-zero liability
    /// deductions (`loan`, `unpaidfees`, and any negative bucket).
    var breakdownBuckets: [NetworthBucket] {
        let rawAssets: [(id: String, label: String, value: Int)] = [
            ("stockmarket", "Stocks", stockmarket),
            ("properties", "Properties", properties),
            ("bank", "City Bank", bank),
            ("vault", "Vault", vault),
            ("cayman", "Cayman", cayman),
            ("items", "Inventory", items),
            ("bazaar", "Bazaar", bazaar),
            ("itemmarket", "Item market", itemmarket),
            ("displaycase", "Display case", displaycase),
            ("points", "Points", points),
            ("wallet", "Wallet", wallet),
            ("company", "Company", company),
            ("auctionhouse", "Auction house", auctionhouse),
            ("trade", "Trade", trade),
            ("bookie", "Bookie", bookie),
            ("enlistedcars", "Enlisted cars", enlistedcars),
            ("piggybank", "Piggy bank", piggybank),
            ("pending", "Pending", pending),
        ]

        let rawLiabilities: [(id: String, label: String, value: Int)] = [
            ("loan", "Loan", loan > 0 ? -loan : loan),
            ("unpaidfees", "Unpaid fees", unpaidfees > 0 ? -unpaidfees : unpaidfees),
        ]

        var assets: [(order: Int, bucket: NetworthBucket)] = []
        var liabilities: [(order: Int, bucket: NetworthBucket)] = []

        for (index, item) in rawAssets.enumerated() where item.value != 0 {
            if item.value < 0 {
                liabilities.append((
                    index,
                    NetworthBucket(id: item.id, label: item.label, amount: item.value, isLiability: true)
                ))
            } else {
                assets.append((
                    index,
                    NetworthBucket(id: item.id, label: item.label, amount: item.value, isLiability: false)
                ))
            }
        }

        let liabilityOffset = rawAssets.count
        for (index, item) in rawLiabilities.enumerated() where item.value != 0 {
            liabilities.append((
                liabilityOffset + index,
                NetworthBucket(id: item.id, label: item.label, amount: item.value, isLiability: true)
            ))
        }

        let sortedAssets = assets.sorted { lhs, rhs in
            if lhs.bucket.amount != rhs.bucket.amount {
                return lhs.bucket.amount > rhs.bucket.amount
            }
            return lhs.order < rhs.order
        }.map(\.bucket)

        let sortedLiabilities = liabilities.sorted { lhs, rhs in
            if lhs.bucket.amount != rhs.bucket.amount {
                return lhs.bucket.amount < rhs.bucket.amount
            }
            return lhs.order < rhs.order
        }.map(\.bucket)

        return sortedAssets + sortedLiabilities
    }
}

/// Signed networth change relative to the day's baseline snapshot.
struct NetworthDelta: Equatable, Sendable {
    let amount: Int
    /// Percentage change relative to the baseline, or `nil` when the baseline is zero
    /// or the calculation is non-finite.
    let percent: Double?
}

/// Persisted per-account baseline for daily networth delta tracking (keyed by TCT calendar day).
struct DailyNetworthBaseline: Codable, Equatable, Sendable {
    let playerID: Int
    /// UTC/TCT calendar day in `YYYY-MM-DD` format (`00:00 TCT` boundary).
    let tctDay: String
    let baselineTotal: Int
    let recordedAt: Date

    /// Computes the signed delta from this baseline to `currentTotal`, returning `nil` on overflow.
    func delta(currentTotal: Int) -> NetworthDelta? {
        let (diff, overflow) = currentTotal.subtractingReportingOverflow(baselineTotal)
        guard !overflow else { return nil }
        let percent: Double?
        if baselineTotal != 0 {
            let ratio = (Double(diff) / abs(Double(baselineTotal))) * 100.0
            percent = ratio.isFinite ? ratio : nil
        } else {
            percent = nil
        }
        return NetworthDelta(amount: diff, percent: percent)
    }
}

/// Stores one `DailyNetworthBaseline` per player ID in `UserDefaults`, rolling over at `00:00 TCT`.
enum NetworthBaselineStore {
    static let storageKey = "dailyNetworthBaselines"

    private static let tctCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    /// Formats `date` into its UTC/TCT calendar day key (`YYYY-MM-DD`).
    static func tctDayKey(for date: Date) -> String {
        let components = tctCalendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// Loads the stored baseline for `playerID` if it matches `date`'s TCT day; otherwise
    /// records `currentTotal` as the new baseline for that player and TCT day.
    @discardableResult
    static func resolveBaseline(
        playerID: Int,
        currentTotal: Int,
        at date: Date,
        defaults: UserDefaults
    ) -> DailyNetworthBaseline {
        let today = tctDayKey(for: date)
        var all = loadAll(from: defaults)
        let key = String(playerID)
        if let existing = all[key], existing.playerID == playerID, existing.tctDay == today {
            return existing
        }
        let fresh = DailyNetworthBaseline(
            playerID: playerID,
            tctDay: today,
            baselineTotal: currentTotal,
            recordedAt: date
        )
        all[key] = fresh
        saveAll(all, to: defaults)
        return fresh
    }

    static func loadBaseline(playerID: Int, defaults: UserDefaults) -> DailyNetworthBaseline? {
        loadAll(from: defaults)[String(playerID)]
    }

    /// Forgets every stored baseline. Called when the API key is removed or replaced.
    static func clear(defaults: UserDefaults) {
        defaults.removeObject(forKey: storageKey)
    }

    private static func loadAll(from defaults: UserDefaults) -> [String: DailyNetworthBaseline] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: DailyNetworthBaseline].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private static func saveAll(_ baselines: [String: DailyNetworthBaseline], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(baselines) else { return }
        defaults.set(data, forKey: storageKey)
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
