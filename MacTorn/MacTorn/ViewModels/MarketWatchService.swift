import Foundation
import Observation
import os.log

/// Price alerts latched during one watchlist refresh run, announced together when it ends.
@MainActor
final class PriceAlertBatch {
    var alerts: [MarketPriceAlert] = []
}

/// Why an Item ID typed into the watchlist panel was rejected.
enum WatchlistAddOutcome: Equatable {
    case added(itemId: Int)
    /// Empty, non-numeric, zero or negative.
    case notANumber
    /// Numeric and positive, but outside the range Torn item ids occupy.
    case outOfRange(maximum: Int)
    case alreadyWatched
}

struct MarketPriceSnapshot: Equatable {
    let lowestPrice: Int
    let lowestPriceQuantity: Int
    let secondLowestPrice: Int
    let dataTimestamp: Date?
    let cacheDelay: TimeInterval?

    init(lowestPrice: Int, lowestPriceQuantity: Int, secondLowestPrice: Int,
         dataTimestamp: Date? = nil, cacheDelay: TimeInterval? = nil) {
        self.lowestPrice = lowestPrice
        self.lowestPriceQuantity = lowestPriceQuantity
        self.secondLowestPrice = secondLowestPrice
        self.dataTimestamp = dataTimestamp
        self.cacheDelay = cacheDelay
    }

    /// Longest `cache_delay` honoured. The value comes off the wire and is persisted, so an
    /// absurd one would otherwise freeze the item's refresh indefinitely.
    ///
    /// Torn raised the item-market global cache from 30 seconds to one hour on 2026-11-11
    /// and the live response now reports `cache_delay: 3600`. Two hours leaves room for
    /// that without trusting an arbitrary number; the old five-minute cap turned every
    /// hourly snapshot into twelve identical requests.
    static let maxCacheDelay: TimeInterval = 2 * 60 * 60

    /// Re-expresses Torn's `cache_timestamp` (server clock) on the Mac's clock and clamps
    /// the delay, so the refresh filter and the "Price data from … ago" label — both of
    /// which compare against `Date()` — stay correct when the Mac clock is skewed.
    func localized(using clock: ServerClock) -> MarketPriceSnapshot {
        MarketPriceSnapshot(
            lowestPrice: lowestPrice,
            lowestPriceQuantity: lowestPriceQuantity,
            secondLowestPrice: secondLowestPrice,
            dataTimestamp: dataTimestamp.map {
                clock.localDate(forServerTimestamp: Int($0.timeIntervalSince1970))
            },
            cacheDelay: cacheDelay.map { min(max($0, 0), Self.maxCacheDelay) }
        )
    }
}

struct MarketPriceAlert: Equatable {
    let name: String
    let price: Int
}

/// Owns watchlist state, persistence, market-response decoding, and price refresh orchestration.
@MainActor
@Observable
final class MarketWatchService {
    private static let logger = Logger(subsystem: TornConstants.logSubsystem, category: "Watchlist")
    typealias AddOutcome = WatchlistAddOutcome

    var items: [WatchlistItem] = [] {
        didSet {
            let updatedPrices = Dictionary(
                items.compactMap { $0.lowestPrice > 0 ? ($0.id, $0.lowestPrice) : nil },
                uniquingKeysWith: { first, _ in first }
            )
            if updatedPrices != lowestPricesByItemID {
                lowestPricesByItemID = updatedPrices
                lowestPricesVersion &+= 1
            }
            onItemsChanged()
        }
    }
    /// Cached map of `itemID -> lowestPrice (> 0)` for watched items, rebuilt only when `items` changes.
    private(set) var lowestPricesByItemID: [Int: Int] = [:]
    /// Monotonic version bumped only when `lowestPricesByItemID` actually changes.
    private(set) var lowestPricesVersion: UInt = 0
    /// AppState keeps the price-alert timer in step with the thresholds through this.
    @ObservationIgnored var onItemsChanged: () -> Void = {}

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var accountSession: AccountSessionStore?
    @ObservationIgnored private var requester: TornRequester?
    @ObservationIgnored private var connectivity: NetworkConnectivity?
    @ObservationIgnored private var notifications: NotificationSettingsStore?
    @ObservationIgnored private var referenceCatalog: ReferenceCatalogStore?
    @ObservationIgnored private var time: TimeSource = SystemTimeSource()
    @ObservationIgnored private var serverClockProvider: @MainActor () -> ServerClock = { .synchronized }

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func configure(
        accountSession: AccountSessionStore,
        requester: TornRequester,
        connectivity: NetworkConnectivity,
        notifications: NotificationSettingsStore,
        referenceCatalog: ReferenceCatalogStore,
        time: TimeSource,
        serverClockProvider: @escaping @MainActor () -> ServerClock
    ) {
        self.accountSession = accountSession
        self.requester = requester
        self.connectivity = connectivity
        self.notifications = notifications
        self.referenceCatalog = referenceCatalog
        self.time = time
        self.serverClockProvider = serverClockProvider
    }

    private var canTalkToTorn: Bool {
        guard let accountSession, let connectivity else { return false }
        return !accountSession.apiKey.isEmpty && !accountSession.isHalted && connectivity.isConnected
    }

    var hasPriceThresholds: Bool {
        items.contains { $0.priceThreshold != nil }
    }

    @ObservationIgnored private var stored = PersistedList<WatchlistItem>(key: "watchlist")

    func load() {
        if let saved = stored.load(from: defaults) { items = saved }
    }

    func save() {
        stored.save(items, to: defaults)
    }

    private func allowPersistenceAfterUserEdit() {
        stored.userEdited()
    }

    /// Upper bound for Torn item ids. Exposed so the UI can tell the user *why* an id
    /// was rejected instead of guessing; see `AppState.WatchlistAddOutcome`.
    static let maximumItemID = 100_000

    func add(itemID: Int, name: String) -> Bool {
        guard itemID > 0, itemID < Self.maximumItemID else { return false }
        let trimmed = String(
            name.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(WatchlistItem.maximumNameLength)
        )
        guard !trimmed.isEmpty,
              !items.contains(where: { $0.id == itemID }) else {
            return false
        }
        items.append(
            WatchlistItem(
                id: itemID,
                name: trimmed,
                lowestPrice: 0,
                lowestPriceQuantity: 0,
                secondLowestPrice: 0,
                lastUpdated: nil,
                error: nil
            )
        )
        allowPersistenceAfterUserEdit()
        save()
        return true
    }

    func remove(itemID: Int) {
        items.removeAll { $0.id == itemID }
        allowPersistenceAfterUserEdit()
        save()
    }

    func restore(_ item: WatchlistItem, at originalIndex: Int) -> Bool {
        guard items.reinsert(item, at: originalIndex) else { return false }
        allowPersistenceAfterUserEdit()
        save()
        return true
    }

    /// Records one answer from Torn, read at `now`. Returns the alert it latched, if any.
    func apply(_ snapshot: MarketPriceSnapshot, to itemID: Int, at now: Date) -> MarketPriceAlert? {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return nil }
        var item = items[index]
        let previousRead = item.lastFetchedAt
        item.lastFetchedAt = now
        item.cacheDelay = snapshot.cacheDelay
        if let incoming = snapshot.dataTimestamp,
           let current = item.dataTimestamp,
           incoming <= current {
            item.error = nil
            items[index] = item
            return nil
        }
        // Torn moved to a newer snapshot some time after `previousRead`, which still got
        // the old one. Snapshots are a full `cacheDelay` apart, so the next cannot show up
        // before `previousRead + cacheDelay` (`WatchlistItem.isRefreshDue`). A first
        // price, or one without a timestamp, says nothing about when the change happened.
        if snapshot.dataTimestamp != nil, item.dataTimestamp != nil,
           let previousRead, let delay = snapshot.cacheDelay {
            item.refreshNotBefore = previousRead.addingTimeInterval(delay)
        } else {
            item.refreshNotBefore = nil
        }
        item.lowestPrice = snapshot.lowestPrice
        item.lowestPriceQuantity = snapshot.lowestPriceQuantity
        item.secondLowestPrice = snapshot.secondLowestPrice
        item.dataTimestamp = snapshot.dataTimestamp ?? now
        item.lastUpdated = item.dataTimestamp
        item.error = nil
        items[index] = item
        return latchAlert(for: itemID)
    }

    /// Latches the alert the held price has earned, if it has not been announced yet.
    ///
    /// Called for every new snapshot, and also for prices that were not re-read: a
    /// threshold set since the last read can already be met, and with Torn's hourly cache
    /// the next new snapshot may be an hour away. A row showing an error is left alone —
    /// its price is the last one known, not necessarily Torn's current one.
    func latchAlert(for itemID: Int) -> MarketPriceAlert? {
        guard let index = items.firstIndex(where: { $0.id == itemID }),
              items[index].error == nil, items[index].shouldFirePriceAlert else { return nil }
        items[index].lastAlertedPrice = items[index].lowestPrice
        return MarketPriceAlert(name: items[index].name, price: items[index].lowestPrice)
    }

    /// How far behind the live market Torn publishes these prices, for the one line that
    /// tells the user so. `nil` while nothing has been priced, or while the delay is too
    /// short to matter to anyone watching a price.
    var publishedPriceLag: TimeInterval? {
        guard let delay = items.compactMap(\.cacheDelay).max(), delay >= 300 else { return nil }
        return delay
    }

    /// `checkedAt` stamps a read that succeeded but found nothing, so the item waits out
    /// `WatchlistItem.minimumRecheckInterval` instead of being asked again on every tick.
    func setError(_ error: String, for itemID: Int, checkedAt: Date? = nil) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        items[index].error = error
        if let checkedAt { items[index].lastFetchedAt = checkedAt }
    }

    // MARK: - Orchestration

    /// Adds an item and prices it straight away. `false` when it was rejected (already
    /// watched, or an invalid id), so the add panel can stay open and say so.
    @discardableResult
    func addToWatchlist(itemId: Int, name: String) -> Bool {
        guard add(itemID: itemId, name: name) else {
            Self.logger.warning("addToWatchlist rejected invalid or duplicate item \(itemId)")
            return false
        }
        Task { await fetchPrices(for: items.filter { $0.id == itemId }) }
        return true
    }

    /// Adds an item typed by id. The name is the catalogue's, or a placeholder the
    /// catalogue backfills later.
    func addToWatchlist(input: String) -> WatchlistAddOutcome {
        guard let itemId = PositiveIntegerInput.value(from: input) else { return .notANumber }
        guard itemId < Self.maximumItemID else {
            return .outOfRange(maximum: Self.maximumItemID)
        }
        guard !items.contains(where: { $0.id == itemId }) else {
            return .alreadyWatched
        }
        let resolvedName = referenceCatalog?.itemName(for: itemId)
            ?? ReferenceCatalogStore.placeholderItemName(for: itemId)
        guard addToWatchlist(itemId: itemId, name: resolvedName) else { return .notANumber }
        return .added(itemId: itemId)
    }

    func refreshWatchlistPrices() {
        accountSession?.startTask(.watchlist) {
            await self.fetchPrices(for: self.items)
        }
    }

    func refreshPriceAlerts() {
        guard let accountSession, !accountSession.isHalted, hasPriceThresholds else { return }
        accountSession.startTask(.priceAlerts) {
            await self.fetchPrices(for: self.items.filter { $0.priceThreshold != nil })
        }
    }

    /// Prices every item Torn can have re-cached since its last read
    /// (`WatchlistItem.isRefreshDue`), four at a time. Alerts are announced and the list
    /// saved once, at the end of the run — deliberately even when a newer refresh
    /// superseded this one, because `apply` has already spent each alert's epoch. Only an
    /// account change voids them.
    private func fetchPrices(for targetItems: [WatchlistItem]) async {
        guard canTalkToTorn, let accountSession else { return }
        let identity = accountSession.identity
        let now = time.now
        let due = targetItems.filter { $0.isRefreshDue(at: now) }.map(\.id)
        let batch = PriceAlertBatch()
        await ConcurrencyLimiter.run(due, limit: ConcurrencyLimiter.defaultLimit) { [weak self] itemID in
            await self?.fetchPrice(itemID: itemID, into: batch)
        }
        guard accountSession.isCurrent(identity) else { return }
        // Prices that were not re-read still answer to their thresholds: one set a minute
        // ago must not wait an hour for Torn's next snapshot to be noticed.
        batch.alerts += targetItems.compactMap { latchAlert(for: $0.id) }
        postPriceAlerts(batch.alerts)
        save()
    }

    private func fetchPrice(itemID: Int, into batch: PriceAlertBatch) async {
        guard let requester else { return }
        switch await requester.fetch("market.item", parameter: itemID, decode: Self.decodePrice) {
        case .loaded(let snapshot?):
            if let alert = apply(snapshot.localized(using: serverClockProvider()), to: itemID, at: time.now) {
                batch.alerts.append(alert)
            }
        case .loaded(nil):
            setError("No listings", for: itemID, checkedAt: time.now)
        case .failed(let failure):
            setError(failure.userMessage, for: itemID)
        case .skipped(let denial?):
            setError(denial.userExplanation, for: itemID)
        case .skipped(nil), .nothingToServe, .superseded:
            break
        }
    }

    /// One banner for a single alert, a summary for several.
    func postPriceAlerts(_ alerts: [MarketPriceAlert]) {
        guard let first = alerts.first else { return }
        if alerts.count == 1 {
            notifications?.sendAlert(
                title: "Price Alert: \(first.name)",
                body: "Lowest price dropped to \(TornFormatter.formatMoney(first.price))",
                type: .priceAlert
            )
            return
        }
        let preview = alerts.prefix(3).map(\.name).joined(separator: ", ")
        let extra = alerts.count > 3 ? " +\(alerts.count - 3) more" : ""
        notifications?.sendAlert(
            title: "\(alerts.count) price alerts",
            body: "\(preview)\(extra)",
            type: .priceAlert
        )
    }

    /// Sets or clears an item's alert threshold. A new threshold re-arms the alert.
    func setWatchlistThreshold(_ threshold: Int?, for itemId: Int) {
        guard let index = items.firstIndex(where: { $0.id == itemId }) else { return }
        items[index].priceThreshold = threshold
        items[index].lastAlertedPrice = nil
        save()
    }

    /// Puts back a cleared threshold exactly as it was, for the Undo banner.
    @discardableResult
    func restoreWatchlistThreshold(itemId: Int, threshold: Int?, lastAlertedPrice: Int?) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == itemId }) else { return false }
        items[index].priceThreshold = threshold
        items[index].lastAlertedPrice = lastAlertedPrice
        save()
        return true
    }

    /// Replaces the `Item #id` placeholders on the watchlist once real names are known.
    func backfillNames(from catalog: [Int: String]) {
        guard !catalog.isEmpty else { return }
        var changed = false
        for index in items.indices {
            let item = items[index]
            guard item.name == ReferenceCatalogStore.placeholderItemName(for: item.id),
                  let real = catalog[item.id] else { continue }
            items[index] = item.renamed(to: real)
            changed = true
        }
        if changed {
            save()
            Self.logger.info("Backfilled watchlist item names from the catalog")
        }
    }

    /// The lowest item-market listings, or `.some(nil)` when nobody is selling. `nil` is a
    /// response MacTorn cannot read: one malformed listing rejects the whole answer.
    nonisolated static func decodePrice(_ data: Data, _ json: [String: Any]) -> MarketPriceSnapshot?? {
        let market = json["itemmarket"] as? [String: Any]
        let rows: [[String: Any]]
        let priceKey: String
        let amountKey: String
        if let v2Rows = market?["listings"] as? [[String: Any]] {
            rows = v2Rows
            priceKey = "price"
            amountKey = "amount"
        } else if let v1Rows = json["itemmarket"] as? [[String: Any]] {
            rows = v1Rows
            priceKey = "cost"
            amountKey = "quantity"
        } else {
            return nil
        }

        // Single O(n) pass for the lowest and second-lowest prices, preserving stable
        // first-seen tie-breaking without allocating or sorting the full listing array.
        var bestPrice: Int?
        var bestAmount = 1
        var secondLowest: Int?

        for row in rows {
            guard let price = row[priceKey] as? Int else { return nil }
            let amount = row[amountKey] as? Int ?? 1
            if let currentBest = bestPrice {
                if price < currentBest {
                    secondLowest = currentBest
                    bestPrice = price
                    bestAmount = amount
                } else if let currentSecond = secondLowest {
                    if price < currentSecond {
                        secondLowest = price
                    }
                } else {
                    secondLowest = price
                }
            } else {
                bestPrice = price
                bestAmount = amount
            }
        }

        guard let lowestPrice = bestPrice else { return .some(nil) }
        return MarketPriceSnapshot(
            lowestPrice: lowestPrice,
            lowestPriceQuantity: bestAmount,
            secondLowestPrice: secondLowest ?? 0,
            dataTimestamp: (market?["cache_timestamp"] as? Int).map { Date(timeIntervalSince1970: TimeInterval($0)) },
            cacheDelay: (market?["cache_delay"] as? Int).map(TimeInterval.init)
        )
    }
}
