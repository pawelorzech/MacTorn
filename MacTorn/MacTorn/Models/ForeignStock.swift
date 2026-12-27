import Foundation

struct ForeignStockWatchQuantityPreset: Identifiable, Equatable, Sendable {
    let quantity: Int
    let title: String
    let accessibilityLabel: String

    var id: Int { quantity }
}

/// Validation bounds for third-party foreign stock payloads and travel capacity inputs.
enum ForeignStockLimits {
    static let maxEntries = 2_000
    static let maxQuantity = 1_000_000
    static let maxPrice = 10_000_000_000
    /// 2100-01-01T00:00:00Z — upper bound so absurd timestamps cannot overflow date math.
    static let maxTimestamp = CommunityFeedSupport.maxTimestamp
    static let minCapacity = 1
    static let maxCapacity = 35
    static let defaultCapacity = 10
    static let minWatchQuantity = 1

    static func clampedCapacity(_ value: Int) -> Int {
        min(maxCapacity, max(minCapacity, value))
    }

    static func clampedWatchQuantity(_ value: Int) -> Int {
        min(maxQuantity, max(minWatchQuantity, value))
    }

    static func watchQuantityPresets(travelCapacity: Int) -> [ForeignStockWatchQuantityPreset] {
        let capacity = clampedCapacity(travelCapacity)
        let values = Array(Set([minWatchQuantity, capacity, 50, 100])).sorted()
        return values.map { value in
            let isCapacity = value == capacity && value != minWatchQuantity
            return ForeignStockWatchQuantityPreset(
                quantity: value,
                title: isCapacity ? "Cap (\(value))" : TornFormatter.formatNumber(value),
                accessibilityLabel: isCapacity
                    ? "travel capacity, \(value) items"
                    : "\(value) \(value == 1 ? "item" : "items")"
            )
        }
    }

    static func validatedQuantity(_ raw: Int) -> Int {
        min(maxQuantity, max(0, raw))
    }

    static func validatedPrice(_ raw: Int) -> Int? {
        guard raw >= 0, raw <= maxPrice else { return nil }
        return raw
    }

    static func validatedTimestamp(_ raw: Int) -> Int {
        CommunityFeedSupport.validatedTimestamp(raw)
    }
}

/// Community foreign stock feed providers queried in fallback order.
/// None of these endpoints receive the user's Torn API key, player ID, or private data.
enum ForeignStockProvider: String, CaseIterable, Identifiable, Sendable {
    case yata
    case prometheus

    static let fallbackOrder: [ForeignStockProvider] = [.yata, .prometheus]

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .yata: return "YATA"
        case .prometheus: return "Prometheus"
        }
    }

    var url: URL {
        switch self {
        case .yata: return URL(string: "https://yata.yt/api/v1/travel/export/")!
        case .prometheus: return URL(string: "https://prombot.co.uk:8443/api/travel")!
        }
    }
}

enum ForeignStockItemType: String, Codable, CaseIterable, Identifiable, Sendable {
    case all = "All types"
    case plushiesAndFlowers = "Plushies & Flowers"
    case plushie = "Plushies"
    case flower = "Flowers"
    case drug = "Drugs"
    case weapon = "Weapons"
    case armor = "Armor"
    case other = "Other"

    var id: String { rawValue }

    func matches(_ classifiedType: ForeignStockItemType) -> Bool {
        switch self {
        case .all:
            return true
        case .plushiesAndFlowers:
            return classifiedType == .plushie || classifiedType == .flower
        case .plushie, .flower, .drug, .weapon, .armor, .other:
            return classifiedType == self
        }
    }

    private static let knownFlowerNames: Set<String> = [
        "african violet",
        "banana orchid",
        "ceibo flower",
        "cherry blossom",
        "crocus",
        "dahlia",
        "edelweiss",
        "heather",
        "orchid",
        "peony",
        "tribulus omanense",
    ]

    private static let knownDrugNames: Set<String> = [
        "cannabis",
        "ecstasy",
        "ketamine",
        "lsd",
        "opium",
        "pcp",
        "shrooms",
        "speed",
        "vicodin",
        "xanax",
    ]

    static func classify(catalogType: String?, itemName: String) -> ForeignStockItemType {
        if let rawType = catalogType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawType.isEmpty {
            switch rawType {
            case "plushie": return .plushie
            case "flower": return .flower
            case "drug": return .drug
            case "primary", "secondary", "melee", "temporary", "weapon": return .weapon
            case "defensive", "armor": return .armor
            default: break
            }
        }

        let lowered = itemName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowered.contains("plushie") { return .plushie }
        if knownFlowerNames.contains(lowered) { return .flower }
        if knownDrugNames.contains(lowered) { return .drug }
        return .other
    }
}

enum ForeignStockSort: String, Codable, CaseIterable, Identifiable, Sendable {
    case profitPerHour = "Profit / hr"
    case profitPerTrip = "Profit / trip"
    case quantity = "Stock"
    case updateAge = "Updated"

    var id: String { rawValue }
}

enum ForeignStockMarketPriceSource: Equatable, Sendable {
    case watchlist
    case catalog
    case unavailable
}

struct ForeignStockEntry: Identifiable, Equatable, Sendable {
    let itemId: Int
    let name: String
    let country: TornDestination
    let quantity: Int
    let buyPrice: Int
    let updatedAt: Int

    var id: String { "\(country.rawValue):\(itemId)" }
}

struct ForeignStockSnapshot: Equatable, Sendable {
    let provider: ForeignStockProvider
    let fetchedAt: Date
    let entries: [ForeignStockEntry]
    let countryUpdatedAt: [TornDestination: Int]
}

/// A persisted country-item restock alert rule configured inline in `ForeignStockPanel`.
struct ForeignStockWatchRule: Codable, Identifiable, Equatable, Sendable {
    let country: TornDestination
    let itemId: Int
    var itemName: String
    var minimumQuantity: Int
    var enabled: Bool

    var id: String { Self.makeID(country: country, itemId: itemId) }

    static func makeID(country: TornDestination, itemId: Int) -> String {
        "\(country.rawValue):\(itemId)"
    }

    init(
        country: TornDestination,
        itemId: Int,
        itemName: String,
        minimumQuantity: Int = ForeignStockLimits.minWatchQuantity,
        enabled: Bool = true
    ) {
        self.country = country
        self.itemId = itemId
        self.itemName = itemName
        self.minimumQuantity = ForeignStockLimits.clampedWatchQuantity(minimumQuantity)
        self.enabled = enabled
    }
}

/// See "Tolerant decoding for persisted preferences" in `Preferences.swift`.
extension ForeignStockWatchRule {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawCountry = try container.decode(String.self, forKey: .country)
        guard let decodedCountry = TornDestination(rawValue: rawCountry)
            ?? TornDestination.fromFeedCode(rawCountry) else {
            throw DecodingError.dataCorruptedError(
                forKey: .country,
                in: container,
                debugDescription: "Unknown foreign stock destination: \(rawCountry)"
            )
        }
        let decodedItemId = try container.decode(Int.self, forKey: .itemId)
        guard decodedItemId > 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: .itemId,
                in: container,
                debugDescription: "Invalid foreign stock item id: \(decodedItemId)"
            )
        }
        self.country = decodedCountry
        self.itemId = decodedItemId
        let decodedName = try container.decodeIfPresent(String.self, forKey: .itemName)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.itemName = (decodedName?.isEmpty == false ? decodedName : nil) ?? "Item #\(decodedItemId)"
        let rawMinimumQuantity = try container.decodeIfPresent(Int.self, forKey: .minimumQuantity)
            ?? ForeignStockLimits.minWatchQuantity
        self.minimumQuantity = ForeignStockLimits.clampedWatchQuantity(rawMinimumQuantity)
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    private struct LossyElement: Decodable {
        let value: ForeignStockWatchRule?

        init(from decoder: Decoder) throws {
            self.value = try? ForeignStockWatchRule(from: decoder)
        }
    }

    /// Decodes a persisted JSON array of watch rules element-by-element so a single invalid or
    /// unrecognized entry is skipped instead of dropping all valid rules, and collapses duplicate
    /// rule IDs (keeping the latest occurrence). Returns `nil` only if `data` is not a JSON array.
    static func decodeLossyList(from data: Data) -> [ForeignStockWatchRule]? {
        guard let decoded = try? JSONDecoder().decode([LossyElement].self, from: data) else {
            return nil
        }
        return deduplicated(decoded.compactMap(\.value))
    }

    static func deduplicated(_ rules: [ForeignStockWatchRule]) -> [ForeignStockWatchRule] {
        var result: [ForeignStockWatchRule] = []
        var indexByID: [String: Int] = [:]
        for rule in rules {
            if let existingIndex = indexByID[rule.id] {
                result[existingIndex] = rule
            } else {
                indexByID[rule.id] = result.count
                result.append(rule)
            }
        }
        return result
    }
}

struct ForeignStockRestockAlert: Equatable, Sendable {
    let rule: ForeignStockWatchRule
    let entry: ForeignStockEntry
}

struct ForeignStockProfitRow: Identifiable, Equatable, Sendable {
    let entry: ForeignStockEntry
    let itemType: ForeignStockItemType
    let marketPrice: Int?
    let marketPriceSource: ForeignStockMarketPriceSource
    let capacity: Int
    let roundTripMinutes: Int
    let totalBuyCost: Int?
    let profitPerItem: Int?
    let profitPerTrip: Int?
    let profitPerHour: Int?

    var id: String { entry.id }

    init(
        entry: ForeignStockEntry,
        itemType: ForeignStockItemType,
        marketPrice: Int?,
        marketPriceSource: ForeignStockMarketPriceSource,
        capacity: Int,
        flightMethod: TornDestination.FlightMethod
    ) {
        self.entry = entry
        self.itemType = itemType
        let clampedCapacity = ForeignStockLimits.clampedCapacity(capacity)
        self.capacity = clampedCapacity
        let oneWay = entry.country.flightTimeMinutes(method: flightMethod)
        let roundTrip = oneWay * 2
        self.roundTripMinutes = roundTrip

        if entry.buyPrice > 0 {
            let (totalCost, costOverflow) = entry.buyPrice.multipliedReportingOverflow(by: clampedCapacity)
            self.totalBuyCost = costOverflow ? nil : totalCost
        } else {
            self.totalBuyCost = nil
        }

        if let marketPrice, marketPrice > 0, entry.buyPrice > 0 {
            self.marketPrice = marketPrice
            self.marketPriceSource = marketPriceSource
            let (perItem, subOverflow) = marketPrice.subtractingReportingOverflow(entry.buyPrice)
            if subOverflow {
                self.profitPerItem = nil
                self.profitPerTrip = nil
                self.profitPerHour = nil
            } else {
                self.profitPerItem = perItem
                let (perTrip, mulOverflow) = perItem.multipliedReportingOverflow(by: clampedCapacity)
                if mulOverflow {
                    self.profitPerTrip = nil
                    self.profitPerHour = nil
                } else {
                    self.profitPerTrip = perTrip
                    self.profitPerHour = Self.computeProfitPerHour(profitPerTrip: perTrip, roundTripMinutes: roundTrip)
                }
            }
        } else {
            self.marketPrice = nil
            self.marketPriceSource = .unavailable
            self.profitPerItem = nil
            self.profitPerTrip = nil
            self.profitPerHour = nil
        }
    }

    /// Exact dollar shortfall to purchase a full load (`capacity` items) with `cashOnHand`.
    /// Returns `nil` when `cashOnHand` or `totalBuyCost` is unavailable, or when `cashOnHand`
    /// covers the full load cost.
    func cashShortfall(cashOnHand: Int?) -> Int? {
        guard let cashOnHand, let totalBuyCost else { return nil }
        let availableCash = max(0, cashOnHand)
        let shortfall = totalBuyCost - availableCash
        return shortfall > 0 ? shortfall : nil
    }

    private static func computeProfitPerHour(profitPerTrip: Int, roundTripMinutes: Int) -> Int? {
        guard roundTripMinutes > 0 else { return nil }
        let hourly = (Double(profitPerTrip) * 60.0) / Double(roundTripMinutes)
        guard hourly.isFinite,
              hourly >= Double(Int.min / 2),
              hourly <= Double(Int.max / 2) else { return nil }
        return Int(hourly.rounded())
    }
}

struct ClassifiedForeignStockEntry: Equatable, Sendable {
    let entry: ForeignStockEntry
    let itemType: ForeignStockItemType
}

struct ForeignStockFilterQuery: Equatable, Sendable {
    var capacity: Int = ForeignStockLimits.defaultCapacity
    var flightMethod: TornDestination.FlightMethod = .standard
    var country: TornDestination?
    var search: String = ""
    var itemType: ForeignStockItemType = .all
    var inStockOnly: Bool = false
    var sort: ForeignStockSort = .profitPerHour
    var watchedOnly: Bool = false
    var watchedRuleIDs: Set<String> = []
    var fitsTimerWindow: Bool = false
    var conflictingDestinations: Set<TornDestination> = []
}

enum ForeignStockCatalog {
    /// Pre-classifies all entries in a snapshot against the current catalog type map so
    /// filtering and sorting can reuse item types without re-running string classification.
    static func classifyEntries(
        from snapshot: ForeignStockSnapshot,
        catalogTypes: [Int: String]
    ) -> [ClassifiedForeignStockEntry] {
        snapshot.entries.map { entry in
            ClassifiedForeignStockEntry(
                entry: entry,
                itemType: ForeignStockItemType.classify(
                    catalogType: catalogTypes[entry.itemId],
                    itemName: entry.name
                )
            )
        }
    }

    private static func matchesEntry(
        _ classified: ClassifiedForeignStockEntry,
        query: ForeignStockFilterQuery,
        trimmedSearch: String
    ) -> Bool {
        let entry = classified.entry
        if let country = query.country, entry.country != country { return false }
        if query.inStockOnly && entry.quantity <= 0 { return false }
        if query.watchedOnly && !query.watchedRuleIDs.contains(entry.id) { return false }
        if query.fitsTimerWindow && query.conflictingDestinations.contains(entry.country) { return false }
        if !query.itemType.matches(classified.itemType) { return false }

        if !trimmedSearch.isEmpty {
            let matchesName = entry.name.localizedCaseInsensitiveContains(trimmedSearch)
            let matchesCountry = entry.country.rawValue.localizedCaseInsensitiveContains(trimmedSearch)
            guard matchesName || matchesCountry else { return false }
        }
        return true
    }

    private static func matchesOrphanedWatchRule(
        _ rule: ForeignStockWatchRule,
        presentEntryIDs: Set<String>,
        catalogTypes: [Int: String],
        query: ForeignStockFilterQuery,
        trimmedSearch: String
    ) -> Bool {
        guard !presentEntryIDs.contains(rule.id) else { return false }
        if let country = query.country, rule.country != country { return false }
        if query.fitsTimerWindow && query.conflictingDestinations.contains(rule.country) { return false }
        if query.itemType != .all {
            let itemType = ForeignStockItemType.classify(
                catalogType: catalogTypes[rule.itemId],
                itemName: rule.itemName
            )
            if !query.itemType.matches(itemType) { return false }
        }
        if !trimmedSearch.isEmpty {
            let matchesName = rule.itemName.localizedCaseInsensitiveContains(trimmedSearch)
            let matchesCountry = rule.country.rawValue.localizedCaseInsensitiveContains(trimmedSearch)
            guard matchesName || matchesCountry else { return false }
        }
        return true
    }

    static func rows(
        from classifiedEntries: [ClassifiedForeignStockEntry],
        catalogPrices: [Int: Int],
        watchlistPrices: [Int: Int],
        query: ForeignStockFilterQuery
    ) -> [ForeignStockProfitRow] {
        let trimmedSearch = query.search.trimmingCharacters(in: .whitespacesAndNewlines)

        let built: [ForeignStockProfitRow] = classifiedEntries.compactMap { classified in
            guard matchesEntry(classified, query: query, trimmedSearch: trimmedSearch) else {
                return nil
            }
            let entry = classified.entry

            let marketPrice: Int?
            let source: ForeignStockMarketPriceSource
            if let watched = watchlistPrices[entry.itemId], watched > 0 {
                marketPrice = watched
                source = .watchlist
            } else if let catalog = catalogPrices[entry.itemId], catalog > 0 {
                marketPrice = catalog
                source = .catalog
            } else {
                marketPrice = nil
                source = .unavailable
            }

            return ForeignStockProfitRow(
                entry: entry,
                itemType: classified.itemType,
                marketPrice: marketPrice,
                marketPriceSource: source,
                capacity: query.capacity,
                flightMethod: query.flightMethod
            )
        }

        return built.sorted { lhs, rhs in
            switch query.sort {
            case .profitPerHour:
                if lhs.profitPerHour != rhs.profitPerHour {
                    return compareOptionalDescending(lhs.profitPerHour, rhs.profitPerHour)
                }
            case .profitPerTrip:
                if lhs.profitPerTrip != rhs.profitPerTrip {
                    return compareOptionalDescending(lhs.profitPerTrip, rhs.profitPerTrip)
                }
            case .quantity:
                if lhs.entry.quantity != rhs.entry.quantity {
                    return lhs.entry.quantity > rhs.entry.quantity
                }
            case .updateAge:
                if lhs.entry.updatedAt != rhs.entry.updatedAt {
                    return lhs.entry.updatedAt > rhs.entry.updatedAt
                }
            }
            let nameOrder = lhs.entry.name.localizedCaseInsensitiveCompare(rhs.entry.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.entry.country.rawValue < rhs.entry.country.rawValue
        }
    }

    static func rows(
        from snapshot: ForeignStockSnapshot,
        catalogPrices: [Int: Int],
        watchlistPrices: [Int: Int],
        catalogTypes: [Int: String],
        capacity: Int,
        flightMethod: TornDestination.FlightMethod,
        country: TornDestination? = nil,
        search: String = "",
        itemType: ForeignStockItemType = .all,
        inStockOnly: Bool = false,
        sort: ForeignStockSort = .profitPerHour,
        watchedOnly: Bool = false,
        watchedRuleIDs: Set<String> = [],
        fitsTimerWindow: Bool = false,
        conflictingDestinations: Set<TornDestination> = []
    ) -> [ForeignStockProfitRow] {
        let classified = classifyEntries(from: snapshot, catalogTypes: catalogTypes)
        let query = ForeignStockFilterQuery(
            capacity: capacity,
            flightMethod: flightMethod,
            country: country,
            search: search,
            itemType: itemType,
            inStockOnly: inStockOnly,
            sort: sort,
            watchedOnly: watchedOnly,
            watchedRuleIDs: watchedRuleIDs,
            fitsTimerWindow: fitsTimerWindow,
            conflictingDestinations: conflictingDestinations
        )
        return rows(
            from: classified,
            catalogPrices: catalogPrices,
            watchlistPrices: watchlistPrices,
            query: query
        )
    }

    /// Returns watch rules whose `(country, itemId)` is absent from `snapshot` when `watchedOnly`
    /// is active, so orphaned rules remain visible and removable in the UI instead of polling
    /// indefinitely without a row.
    static func orphanedWatchRules(
        from watchRules: [ForeignStockWatchRule],
        snapshot: ForeignStockSnapshot?,
        catalogTypes: [Int: String] = [:],
        query: ForeignStockFilterQuery,
        snapshotEntryIDs: Set<String>? = nil
    ) -> [ForeignStockWatchRule] {
        guard query.watchedOnly, !watchRules.isEmpty else { return [] }
        let presentEntryIDs = snapshotEntryIDs ?? Set(snapshot?.entries.map(\.id) ?? [])
        let trimmedSearch = query.search.trimmingCharacters(in: .whitespacesAndNewlines)

        return watchRules.filter { rule in
            matchesOrphanedWatchRule(
                rule,
                presentEntryIDs: presentEntryIDs,
                catalogTypes: catalogTypes,
                query: query,
                trimmedSearch: trimmedSearch
            )
        }
        .sorted { lhs, rhs in
            let nameOrder = lhs.itemName.localizedCaseInsensitiveCompare(rhs.itemName)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.country.rawValue < rhs.country.rawValue
        }
    }

    /// True when preclassified entries or orphaned watch rules would match `query` with
    /// "Fits timer window" off, using a short-circuiting linear scan without building or sorting rows.
    static func timerFilterHidesMatches(
        from classifiedEntries: [ClassifiedForeignStockEntry],
        snapshotEntryIDs: Set<String>?,
        catalogTypes: [Int: String],
        watchRules: [ForeignStockWatchRule],
        query: ForeignStockFilterQuery
    ) -> Bool {
        guard query.fitsTimerWindow, !query.conflictingDestinations.isEmpty else { return false }
        var unfiltered = query
        unfiltered.fitsTimerWindow = false
        let trimmedSearch = unfiltered.search.trimmingCharacters(in: .whitespacesAndNewlines)

        if classifiedEntries.contains(where: {
            matchesEntry($0, query: unfiltered, trimmedSearch: trimmedSearch)
        }) {
            return true
        }

        guard unfiltered.watchedOnly, !watchRules.isEmpty else { return false }
        let presentEntryIDs = snapshotEntryIDs ?? Set(classifiedEntries.map(\.entry.id))
        return watchRules.contains { rule in
            matchesOrphanedWatchRule(
                rule,
                presentEntryIDs: presentEntryIDs,
                catalogTypes: catalogTypes,
                query: unfiltered,
                trimmedSearch: trimmedSearch
            )
        }
    }

    /// True when rows or orphaned watch rules would match `query` with "Fits timer window" off,
    /// so an empty list can be blamed on timers and not on the search or another filter.
    static func timerFilterHidesMatches(
        from snapshot: ForeignStockSnapshot,
        catalogTypes: [Int: String],
        watchRules: [ForeignStockWatchRule],
        query: ForeignStockFilterQuery
    ) -> Bool {
        guard query.fitsTimerWindow, !query.conflictingDestinations.isEmpty else { return false }
        let classified = classifyEntries(from: snapshot, catalogTypes: catalogTypes)
        return timerFilterHidesMatches(
            from: classified,
            snapshotEntryIDs: nil,
            catalogTypes: catalogTypes,
            watchRules: watchRules,
            query: query
        )
    }

    private static func compareOptionalDescending(_ lhs: Int?, _ rhs: Int?) -> Bool {
        switch (lhs, rhs) {
        case let (l?, r?): return l > r
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil): return false
        }
    }
}
