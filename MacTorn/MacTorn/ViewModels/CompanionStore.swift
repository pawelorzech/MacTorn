import Foundation
import Observation

struct ShopSearchIndexEntry: Sendable {
    let item: ShopItem
    let lowered: String
    let isASCII: Bool
}

struct ShopSearchIndex: Sendable {
    let allEntries: [ShopSearchIndexEntry]
    let entriesByCountry: [String: [ShopSearchIndexEntry]]

    static let empty = ShopSearchIndex(allEntries: [], entriesByCountry: [:])
}

struct ShopSearchResult: Sendable {
    let items: [ShopItem]
    let totalCount: Int

    static let empty = ShopSearchResult(items: [], totalCount: 0)
}

/// Limits concurrent companion network requests across all active feature tasks so
/// parallel refreshes do not burst Torn API rate limits.
@MainActor
private final class CompanionConcurrencyGate {
    private let limit: Int
    private var active = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) {
        precondition(limit > 0)
        self.limit = limit
    }

    func withPermit<T>(_ operation: @MainActor () async -> T) async -> T? {
        guard await acquire() else { return nil }
        defer { release() }
        guard !Task.isCancelled else { return nil }
        return await operation()
    }

    private func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if active < limit {
            active += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else if active < limit {
                    active += 1
                    continuation.resume(returning: true)
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id: id)
            }
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        active = max(0, active - 1)
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }
}

/// Optional modules share the application's request pipeline and account boundary.
/// Only preferences persist; private responses and alert baselines are session scoped.
@MainActor @Observable
final class CompanionStore {
    enum Feature: String, CaseIterable {
        case recruiting, stocks, competition, trades, shops
        var title: String {
            switch self {
            case .recruiting: return "Find open OC slots"
            case .stocks: return "Stock bonuses"
            case .competition: return "Competition tracker"
            case .trades: return "Trade monitor"
            case .shops: return "Travel shop prices"
            }
        }

        /// What the module reads; its errors, spinners and "last checked" are keyed by these.
        var endpointIDs: [String] {
            switch self {
            case .recruiting: return ["user.recruiting"]
            case .stocks: return ["user.stocksv2", "torn.stocksv2"]
            case .competition: return ["user.competition", "torn.elimination", "torn.calendar", "user.calendar"]
            case .trades: return ["user.trades"]
            case .shops: return ["torn.items"]
            }
        }

        var canAlert: Bool { [.recruiting, .stocks, .trades].contains(self) }

        static func forEndpoint(_ id: String) -> Feature? {
            if id == "user.trade" { return .trades }
            return allCases.first { $0.endpointIDs.contains(id) }
        }
    }

    /// Torn's answer when a competition or elimination round is not running (code 33).
    private static let noCompetitionCode = 33
    /// Shared concurrency cap across all companion feature tasks, matching `BoundedTaskQueue`.
    private static let maxConcurrentRequests = 4

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let notifier: Notifying
    var enabled: Set<Feature>
    var alerts: Set<Feature>
    var minimumCPR: Int { didSet { defaults.set(minimumCPR, forKey: "companion.minimumCPR") } }
    var recruiting: [RecruitingCrime] = []
    var stocks: [StockV2] = []
    var stockReferences: [StockReferenceV2] = [] {
        didSet {
            stockReferenceByID = Dictionary(stockReferences.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        }
    }
    private(set) var stockReferenceByID: [Int: StockReferenceV2] = [:]
    var competition: CompetitionV2?
    var teams: [EliminationTeam] = []
    var calendarActivities: [(activity: CalendarActivity, isCompetition: Bool)] = [] {
        didSet { rebuildCalendarEntries() }
    }
    var calendarStartTime: String? {
        didSet { rebuildCalendarEntries() }
    }
    /// Calendar activities with trustworthy dates and the user's personal start applied.
    /// Cached and rebuilt only when activities or start time change, not on every view render.
    private(set) var calendarEntries: [CalendarEntry] = []
    /// Torn code 32/33 per endpoint: healthy but nothing to serve right now. Not an error.
    var notAvailable: [String: Int] = [:]
    var trades: [TradeV2] = []
    var shops: [ShopItem] = [] {
        didSet {
            var unique = Set<String>()
            var prices: [Int: Int] = [:]
            var types: [Int: String] = [:]
            prices.reserveCapacity(shops.count)
            types.reserveCapacity(shops.count)
            for item in shops {
                for shop in item.value.shops {
                    unique.insert(shop.country)
                }
                if item.value.marketPrice > 0 {
                    prices[item.id] = item.value.marketPrice
                }
                if let type = item.type, !type.isEmpty {
                    types[item.id] = type
                }
            }
            shopCountries = unique.sorted()
            let updatedLookups = ItemCatalogLookups(prices: prices, types: types)
            if updatedLookups != shopLookups {
                shopLookups = updatedLookups
                shopLookupsVersion &+= 1
            }
            shopSearchIndex = .empty
            shopSearchIndexDirty = !shops.isEmpty
        }
    }
    /// Sorted unique countries present in `shops`, cached to avoid scanning all items per keystroke.
    private(set) var shopCountries: [String] = []
    /// Cached market prices and item types extracted from `shops`, rebuilt only when `shops` changes.
    private(set) var shopLookups: ItemCatalogLookups = .empty
    /// Monotonic version bumped whenever `shopLookups` changes.
    private(set) var shopLookupsVersion: UInt = 0
    /// Prebuilt lowercased and country-bucketed search mirror of `shops`. Built off `@MainActor`
    /// during `refreshShops`, or rebuilt lazily on the first `searchShops` call after a direct
    /// `shops` assignment.
    @ObservationIgnored var shopSearchIndex: ShopSearchIndex = .empty
    /// Tracks whether `shopSearchIndex` needs to be rebuilt on the next `searchShops` call.
    @ObservationIgnored var shopSearchIndexDirty = false
    var tradeDetails: [Int: [TradeDetailItem]] = [:]
    var warfare: [WarfareCategory: [WarfareEntry]] = [:]
    var nextWarPage: [WarfareCategory: Int] = [:]
    var errors: [String: String] = [:]
    var fetchedAt: [String: Date] = [:]
    private(set) var featureTasks: [Feature: Task<Void, Never>] = [:]
    var isRefreshing: Bool { !featureTasks.isEmpty }
    @ObservationIgnored private var featureGenerations: [Feature: UInt] = [:]
    @ObservationIgnored private var resetGeneration: UInt = 0
    @ObservationIgnored private let concurrencyGate = CompanionConcurrencyGate(limit: maxConcurrentRequests)
    @ObservationIgnored private var shopsLoadedAt: Date?
    @ObservationIgnored private var fingerprints: [Feature: Set<String>] = [:]
    @ObservationIgnored private var previousTrades: [Int: String]?

    init(defaults: UserDefaults, notifier: Notifying) {
        self.defaults = defaults
        self.notifier = notifier
        enabled = Set((defaults.stringArray(forKey: "companion.enabled") ?? []).compactMap(Feature.init))
        alerts = Set((defaults.stringArray(forKey: "companion.alerts") ?? []).compactMap(Feature.init))
        minimumCPR = min(100, max(0, defaults.integer(forKey: "companion.minimumCPR")))
    }

    func setEnabled(_ feature: Feature, _ value: Bool, app: AppState) {
        if value { enabled.insert(feature) } else { enabled.remove(feature) }
        defaults.set(enabled.map(\.rawValue), forKey: "companion.enabled")
        // An in-flight response from before this preference change must not publish.
        invalidate(feature, app: app)
        forgetAlertBaseline(feature)
    }

    func setAlerts(_ feature: Feature, _ value: Bool) {
        if value { alerts.insert(feature) } else { alerts.remove(feature) }
        defaults.set(alerts.map(\.rawValue), forKey: "companion.alerts")
        forgetAlertBaseline(feature)
    }

    private func forgetAlertBaseline(_ feature: Feature) {
        fingerprints[feature] = nil
        if feature == .trades { previousTrades = nil }
    }

    private func generation(for feature: Feature) -> UInt {
        featureGenerations[feature] ?? 0
    }

    private func bumpGeneration(for feature: Feature) {
        featureGenerations[feature, default: 0] &+= 1
    }

    private func invalidate(_ feature: Feature, app: AppState) {
        bumpGeneration(for: feature)
        featureTasks.removeValue(forKey: feature)?.cancel()
        if feature == .shops { shopsLoadedAt = nil }
        app.requester.makeDue(feature.endpointIDs)
    }

    func reset() {
        resetGeneration &+= 1
        for feature in Feature.allCases {
            bumpGeneration(for: feature)
        }
        let running = featureTasks.values
        featureTasks.removeAll()
        for task in running {
            task.cancel()
        }
        shopsLoadedAt = nil
        recruiting = []; stocks = []; stockReferences = []; competition = nil
        calendarActivities = []; calendarStartTime = nil; notAvailable = [:]
        teams = []; trades = []; tradeDetails = [:]; shops = []; warfare = [:]; nextWarPage = [:]
        errors = [:]; fetchedAt = [:]; fingerprints = [:]; previousTrades = nil
    }

    func start(app: AppState) {
        guard !enabled.isEmpty, app.canTalkToTorn else { return }
        for feature in Feature.allCases where enabled.contains(feature) {
            start(feature, app: app)
        }
    }

    private func start(_ feature: Feature, app: AppState) {
        guard featureTasks[feature] == nil, enabled.contains(feature), app.canTalkToTorn else { return }
        let token = generation(for: feature)
        let resetToken = resetGeneration
        featureTasks[feature] = Task { [weak self, weak app] in
            guard let self, let app else { return }
            await self.refresh(feature, app: app, token: token, resetToken: resetToken)
            if self.resetGeneration == resetToken && self.generation(for: feature) == token {
                self.featureTasks[feature] = nil
            }
        }
    }

    /// Seeds without alerting; only edges since a successful prior read are announced.
    func newlyAvailable(_ values: Set<String>, feature: Feature) -> Set<String> {
        let old = fingerprints.updateValue(values, forKey: feature)
        guard let old else { return [] }
        return values.subtracting(old)
    }

    var eligibleSlots: [(crime: RecruitingCrime, slot: RecruitingCrime.Slot)] {
        recruiting.filter { $0.status == "Recruiting" }.flatMap { crime in
            crime.slots.filter { $0.user == nil && $0.checkpointPassRate >= minimumCPR }.map { (crime, $0) }
        }
    }

    func isRefreshing(_ feature: Feature) -> Bool {
        featureTasks[feature] != nil
    }

    func isLoading(_ feature: Feature, app: AppState) -> Bool {
        feature.endpointIDs.contains(where: app.requester.isInFlight)
    }

    func retry(_ feature: Feature, app: AppState) {
        guard featureTasks[feature] == nil else { return }
        // A refresh within thirty seconds of the last read just waits for that read.
        app.requester.makeDue(feature.endpointIDs.filter { app.requester.isDue($0, every: 30) })
        if feature == .shops { shopsLoadedAt = nil }
        start(feature, app: app)
    }

    private func isFeatureActive(_ feature: Feature, token: UInt, resetToken: UInt) -> Bool {
        resetGeneration == resetToken && generation(for: feature) == token && !Task.isCancelled && enabled.contains(feature)
    }

    private func refresh(_ feature: Feature, app: AppState, token: UInt, resetToken: UInt) async {
        switch feature {
        case .recruiting:
            await refreshRecruiting(app: app, token: token, resetToken: resetToken)
        case .stocks:
            await refreshStocks(app: app, token: token, resetToken: resetToken)
        case .competition:
            await refreshCompetition(app: app, token: token, resetToken: resetToken)
        case .trades:
            await refreshTrades(app: app, token: token, resetToken: resetToken)
        case .shops:
            await refreshShopsFeature(app: app, token: token, resetToken: resetToken)
        }
    }

    private func refreshRecruiting(app: AppState, token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.recruiting, token: token, resetToken: resetToken),
              app.player.organizedCrime == nil,
              app.requester.isDue("user.recruiting"),
              let value: RecruitingResponse = await request("user.recruiting", app: app, feature: .recruiting),
              isFeatureActive(.recruiting, token: token, resetToken: resetToken) else { return }
        recruiting = value.organizedcrimes
        let fresh = newlyAvailable(Set(eligibleSlots.map { "\($0.crime.id):\($0.slot.positionInfo.id)" }), feature: .recruiting)
        if alerts.contains(.recruiting), !fresh.isEmpty {
            app.sendAlert(title: "Open OC slots", body: "\(fresh.count) new slots meet your CPR filter.", type: .ocOpportunity)
        }
    }

    private func refreshStocks(app: AppState, token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.stocks, token: token, resetToken: resetToken) else { return }
        async let referencesTask: Void = refreshStockReferences(app: app, token: token, resetToken: resetToken)
        async let holdingsTask: Void = refreshUserStocks(app: app, token: token, resetToken: resetToken)
        _ = await (referencesTask, holdingsTask)
    }

    private func refreshStockReferences(app: AppState, token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.stocks, token: token, resetToken: resetToken),
              app.requester.isDue("torn.stocksv2"),
              let value: StockReferencesResponse = await request("torn.stocksv2", app: app, feature: .stocks),
              isFeatureActive(.stocks, token: token, resetToken: resetToken) else { return }
        stockReferences = value.stocks
    }

    private func refreshUserStocks(app: AppState, token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.stocks, token: token, resetToken: resetToken),
              app.requester.isDue("user.stocksv2"),
              let value: StocksV2Response = await request("user.stocksv2", app: app, feature: .stocks),
              isFeatureActive(.stocks, token: token, resetToken: resetToken) else { return }
        stocks = value.stocks
        let fresh = newlyAvailable(Set(stocks.filter { $0.bonus.available }.map { String($0.id) }), feature: .stocks)
        if alerts.contains(.stocks), !fresh.isEmpty {
            app.sendAlert(title: "Stock bonus ready", body: "\(fresh.count) stock bonuses can be collected in Torn.", type: .stockBonus)
        }
    }

    private func refreshCompetition(app: AppState, token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.competition, token: token, resetToken: resetToken) else { return }
        async let statusAndElimination: Void = refreshCompetitionStatusAndElimination(app: app, token: token, resetToken: resetToken)
        async let tornCalendar: Void = refreshTornCalendar(app: app, token: token, resetToken: resetToken)
        async let userCalendar: Void = refreshUserCalendar(app: app, token: token, resetToken: resetToken)
        _ = await (statusAndElimination, tornCalendar, userCalendar)
    }

    private func refreshCompetitionStatusAndElimination(app: AppState, token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.competition, token: token, resetToken: resetToken) else { return }
        // Elimination changes by the minute; other competitions slowly; none rarely.
        let cadence: TimeInterval = competition.map { $0.isElimination ? 60 : 300 } ?? 3600
        if app.requester.isDue("user.competition", every: cadence) {
            if let value: CompetitionResponse = await request("user.competition", app: app, feature: .competition) {
                guard isFeatureActive(.competition, token: token, resetToken: resetToken) else { return }
                competition = value.competition
                if competition?.isElimination != true { teams = [] }
            } else if isFeatureActive(.competition, token: token, resetToken: resetToken),
                      notAvailable["user.competition"] == Self.noCompetitionCode {
                competition = nil; teams = []
            }
        }
        if isFeatureActive(.competition, token: token, resetToken: resetToken),
           competition?.isElimination == true,
           app.requester.isDue("torn.elimination") {
            if let value: EliminationResponse = await request("torn.elimination", app: app, feature: .competition) {
                guard isFeatureActive(.competition, token: token, resetToken: resetToken) else { return }
                teams = value.elimination.sorted { $0.position < $1.position }
            } else if isFeatureActive(.competition, token: token, resetToken: resetToken),
                      notAvailable["torn.elimination"] == Self.noCompetitionCode {
                competition = nil; teams = []
            }
        }
    }

    private func refreshTornCalendar(app: AppState, token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.competition, token: token, resetToken: resetToken),
              app.requester.isDue("torn.calendar"),
              let value: TornCalendarResponse = await request("torn.calendar", app: app, feature: .competition),
              isFeatureActive(.competition, token: token, resetToken: resetToken) else { return }
        calendarActivities = value.calendar.competitions.map { ($0, true) } + value.calendar.events.map { ($0, false) }
    }

    private func refreshUserCalendar(app: AppState, token: UInt, resetToken: UInt) async {
        // Optional: without it non-fixed events just keep the 00:00 TCT start.
        guard isFeatureActive(.competition, token: token, resetToken: resetToken),
              app.requester.isDue("user.calendar"),
              let value: UserCalendarResponse = await request("user.calendar", app: app, feature: .competition),
              isFeatureActive(.competition, token: token, resetToken: resetToken) else { return }
        calendarStartTime = value.calendar.startTime
    }

    private func refreshTrades(app: AppState, token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.trades, token: token, resetToken: resetToken),
              app.requester.isDue("user.trades"),
              let value: TradesResponse = await request("user.trades", app: app, feature: .trades),
              isFeatureActive(.trades, token: token, resetToken: resetToken) else { return }
        let current = Dictionary(value.trades.map { ($0.id, $0.signature) }, uniquingKeysWith: { _, new in new })
        if let previousTrades, alerts.contains(.trades), previousTrades != current {
            app.sendAlert(title: "Trades changed", body: "Your active trades have changed. Open Torn to review them.", type: .tradeChanged)
        }
        previousTrades = current
        trades = value.trades
        tradeDetails = [:] // Details are point-in-time; refetch after trade changes.
    }

    private func refreshShopsFeature(app: AppState, token: UInt, resetToken: UInt) async {
        guard isFeatureActive(.shops, token: token, resetToken: resetToken),
              shopsLoadedAt.map({ app.time.now.timeIntervalSince($0) >= AppState.itemCatalogMaxAge }) ?? true else { return }
        await refreshShops(app: app, isActive: { self.isFeatureActive(.shops, token: token, resetToken: resetToken) })
    }

    /// Builds a lowercased, country-bucketed search index from `shops`, preserving item order,
    /// skipping items without shops, and deduplicating repeated countries per item.
    /// `nonisolated` so `refreshShops` builds the index off `@MainActor`.
    nonisolated static func buildShopSearchIndex(from shops: [ShopItem]) -> ShopSearchIndex {
        var allEntries: [ShopSearchIndexEntry] = []
        allEntries.reserveCapacity(shops.count)
        var entriesByCountry: [String: [ShopSearchIndexEntry]] = [:]

        for item in shops {
            guard !item.value.shops.isEmpty else { continue }
            let entry = ShopSearchIndexEntry(
                item: item,
                lowered: item.name.lowercased(),
                isASCII: item.name.utf8.allSatisfy { $0 < 0x80 }
            )
            allEntries.append(entry)

            if item.value.shops.count == 1 {
                entriesByCountry[item.value.shops[0].country, default: []].append(entry)
            } else {
                var seenCountries = Set<String>()
                for shop in item.value.shops where seenCountries.insert(shop.country).inserted {
                    entriesByCountry[shop.country, default: []].append(entry)
                }
            }
        }

        return ShopSearchIndex(allEntries: allEntries, entriesByCountry: entriesByCountry)
    }

    private func installShops(_ value: [ShopItem], searchIndex: ShopSearchIndex) {
        shops = value
        shopSearchIndex = searchIndex
        shopSearchIndexDirty = false
    }

    /// Rebuilds the shop search index synchronously. Called lazily on the first `searchShops`
    /// call after a direct `shops` assignment.
    func rebuildShopSearchIndex() {
        shopSearchIndex = Self.buildShopSearchIndex(from: shops)
        shopSearchIndexDirty = false
    }

    /// Searches `shops` using the prebuilt lowercased, country-bucketed index, returning at most
    /// `limit` items while preserving the exact `totalCount` and original item order.
    func searchShops(query: String, country: String? = nil, limit: Int) -> ShopSearchResult {
        if shopSearchIndexDirty, !shops.isEmpty {
            rebuildShopSearchIndex()
        }

        let candidates: [ShopSearchIndexEntry]
        if let country {
            candidates = shopSearchIndex.entriesByCountry[country] ?? []
        } else {
            candidates = shopSearchIndex.allEntries
        }
        guard !candidates.isEmpty else { return .empty }

        let cap = max(0, limit)
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedQuery.isEmpty {
            let items = cap > 0 ? candidates.prefix(cap).map(\.item) : []
            return ShopSearchResult(items: items, totalCount: candidates.count)
        }

        let queryIsASCII = trimmedQuery.utf8.allSatisfy { $0 < 0x80 }
        let needleBytes = queryIsASCII ? Array(trimmedQuery.lowercased().utf8) : []

        var items: [ShopItem] = []
        items.reserveCapacity(min(cap, candidates.count))
        var totalCount = 0

        for entry in candidates {
            let matched: Bool
            if queryIsASCII && entry.isASCII {
                matched = AppState.utf8Contains(entry.lowered, needle: needleBytes)
            } else {
                matched = entry.item.name.localizedCaseInsensitiveContains(trimmedQuery)
            }
            if matched {
                totalCount += 1
                if items.count < cap {
                    items.append(entry.item)
                }
            }
        }

        return ShopSearchResult(items: items, totalCount: totalCount)
    }

    /// The shop module reads the same public catalogue (and cache) as item-name search,
    /// so a fresh catalogue never costs a second full download.
    private func refreshShops(app: AppState, isActive: () -> Bool) async {
        let identity = app.accountSession.identity
        shopsLoadedAt = app.time.now
        guard let wrappedResult = await concurrencyGate.withPermit({
            guard isActive(), app.accountSession.isCurrent(identity) else { return nil as ShopCatalogRefreshResult? }
            return await app.shopCatalogRefreshingIfNeeded()
        }), let result = wrappedResult else { return }
        guard isActive(), app.accountSession.isCurrent(identity) else { return }
        let value: [ShopItem]
        switch result {
        case .success(let items), .pending(let items), .denied(_, let items), .failed(let items):
            value = items
        }
        let searchIndex: ShopSearchIndex
        if value.isEmpty {
            searchIndex = .empty
        } else {
            searchIndex = await Task.detached(priority: .utility) {
                Self.buildShopSearchIndex(from: value)
            }.value
        }
        guard isActive(), app.accountSession.isCurrent(identity) else { return }
        switch result {
        case .success:
            installShops(value, searchIndex: searchIndex)
            fetchedAt["torn.items"] = app.time.now
            errors["torn.items"] = nil
        case .pending:
            installShops(value, searchIndex: searchIndex)
            // Ask again next tick, so the module notices when the shared request lands.
            shopsLoadedAt = nil
        case .denied(let message, _):
            installShops(value, searchIndex: searchIndex)
            errors["torn.items"] = message
            shopsLoadedAt = nil
        case .failed:
            installShops(value, searchIndex: searchIndex)
            errors["torn.items"] = "Could not refresh the item catalog. Previous shop data may be out of date."
            shopsLoadedAt = nil
        }
    }

    private func rebuildCalendarEntries() {
        guard !calendarActivities.isEmpty else {
            if !calendarEntries.isEmpty { calendarEntries = [] }
            return
        }
        let offset = CalendarEntry.offset(from: calendarStartTime)
        calendarEntries = calendarActivities.map {
            CalendarEntry($0.activity, isCompetition: $0.isCompetition, personalOffset: offset)
        }
    }

    func request<Value: Decodable>(_ id: String, app: AppState, feature: Feature? = nil) async -> Value? {
        await loadDecodable(id, app: app, feature: feature)
    }

    private func loadDecodable<Value: Decodable>(_ id: String, app: AppState, to: Int? = nil, parameter: Int? = nil,
                                                 feature: Feature? = nil) async -> Value? {
        await performLoad(id, app: app, to: to, parameter: parameter, feature: feature) { requester, query in
            await requester.fetchDecodable(id, as: Value.self, parameter: parameter, query: query)
        }
    }

    private func load<Value>(_ id: String, app: AppState, to: Int? = nil, parameter: Int? = nil,
                             feature: Feature? = nil,
                             parse: @escaping @Sendable (Data, [String: Any]) -> Value?) async -> Value? {
        await performLoad(id, app: app, to: to, parameter: parameter, feature: feature) { requester, query in
            await requester.fetch(id, parameter: parameter, query: query, decode: parse)
        }
    }

    private func performLoad<Value>(_ id: String, app: AppState, to: Int? = nil, parameter: Int? = nil,
                                    feature: Feature? = nil,
                                    execute: @MainActor (TornRequester, [URLQueryItem]) async -> TornFetch<Value>) async -> Value? {
        let requester = app.requester
        guard !Task.isCancelled, !requester.isInFlight(id) else { return nil }
        guard !app.apiKey.isEmpty, !app.keyHalted else {
            errors[id] = "Connect a valid API key in Settings to load this data."
            return nil
        }
        guard app.connectivity.isConnected else {
            errors[id] = "No internet connection. Reconnect and try again."
            return nil
        }
        if let denial = requester.denial(id) {
            errors[id] = denial.userExplanation
            return nil
        }
        guard requester.url(id, parameter: parameter) != nil else {
            errors[id] = "This data is unavailable with your current API key. Check Settings."
            return nil
        }
        let resolvedFeature = feature ?? Feature.forEndpoint(id)
        let resetToken = resetGeneration
        let featureToken = resolvedFeature.map { generation(for: $0) }
        let query = to.map { [URLQueryItem(name: "to", value: String($0))] } ?? []
        guard let result: TornFetch<Value> = await concurrencyGate.withPermit({
            guard !Task.isCancelled, !requester.isInFlight(id) else { return .superseded }
            guard self.resetGeneration == resetToken else { return .superseded }
            if let resolvedFeature, self.generation(for: resolvedFeature) != featureToken { return .superseded }
            return await execute(requester, query)
        }) else { return nil }
        guard resetGeneration == resetToken else { return nil }
        if let resolvedFeature, generation(for: resolvedFeature) != featureToken { return nil }
        switch result {
        case .loaded(let value):
            fetchedAt[id] = app.time.now
            errors[id] = nil
            notAvailable[id] = nil
            return value
        case .nothingToServe(let code):
            errors[id] = nil
            notAvailable[id] = code
            fetchedAt[id] = app.time.now
            return nil
        case .failed(let failure):
            errors[id] = failure.userMessage
            return nil
        case .skipped, .superseded:
            return nil
        }
    }

    func loadTrade(_ tradeID: Int, app: AppState) async {
        guard enabled.contains(.trades) else { return }
        guard let detail: TradeDetailResponse = await loadDecodable("user.trade", app: app, parameter: tradeID, feature: .trades) else { return }
        guard detail.trade.id == tradeID else { errors["user.trade"] = "Unexpected trade returned by Torn."; return }
        tradeDetails[tradeID] = detail.trade.items
    }

    func loadWarfare(_ category: WarfareCategory, app: AppState, more: Bool = false) async {
        let id = category.endpointID
        let cursor = more ? nextWarPage[category] : nil
        if more && cursor == nil { return }
        guard let page: WarfarePage = await load(id, app: app, to: cursor, parse: { _, json in
            WarfarePage.parse(json, category: category)
        }) else { return }
        var seen = Set<Int>()
        let combined = (more ? warfare[category] ?? [] : []) + page.entries
        warfare[category] = combined.filter { seen.insert($0.id).inserted }
        // Stop broken or repeating pagination instead of issuing the same request forever.
        nextWarPage[category] = page.nextTo == cursor ? nil : page.nextTo
    }
}
