import Foundation
import Observation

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

/// Owns watchlist state, persistence and market-response decoding. Request budgets,
/// account identity, bounded fan-out and notification delivery remain AppState policy.
@MainActor
@Observable
final class MarketWatchService {
    var items: [WatchlistItem] = [] {
        didSet {
            if !isApplyingHydration {
                hydrationGeneration &+= 1
            }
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
    @ObservationIgnored private(set) var hydrationGeneration: UInt = 0
    @ObservationIgnored private var isApplyingHydration = false

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    @ObservationIgnored private var stored = PersistedList<WatchlistItem>(key: "watchlist")

    func load() {
        if let saved = stored.load(from: defaults) { items = saved }
    }

    func applyHydratedWatchlist(
        _ result: PersistedListDecodeResult<WatchlistItem>,
        expectedGeneration: UInt
    ) {
        guard hydrationGeneration == expectedGeneration else { return }
        isApplyingHydration = true
        defer { isApplyingHydration = false }
        if let saved = stored.applyDecoded(result, to: defaults) {
            items = saved
        }
    }

    func save() {
        stored.save(items, to: defaults)
    }

    struct BackupState {
        let items: [WatchlistItem]
        let persistedList: PersistedList<WatchlistItem>.BackupState
    }

    func captureBackupState() -> BackupState {
        BackupState(
            items: items,
            persistedList: stored.captureBackupState(from: defaults)
        )
    }

    @discardableResult
    func applyPreEncodedItems(_ newItems: [WatchlistItem], encodedData: Data) -> Bool {
        allowPersistenceAfterUserEdit()
        items = newItems
        return stored.writePreEncoded(encodedData, elements: newItems, to: defaults)
    }

    @discardableResult
    func restoreBackupState(_ state: BackupState) -> Bool {
        isApplyingHydration = true
        items = state.items
        isApplyingHydration = false
        return stored.restoreBackupState(state.persistedList, to: defaults)
    }

    @discardableResult
    func replaceItems(_ newItems: [WatchlistItem]) -> Bool {
        guard let encoded = try? JSONEncoder().encode(newItems) else { return false }
        return applyPreEncodedItems(newItems, encodedData: encoded)
    }

    private func allowPersistenceAfterUserEdit() {
        hydrationGeneration &+= 1
        stored.userEdited()
    }

    /// Upper bound for Torn item ids. Exposed so the UI can tell the user *why* an id
    /// was rejected instead of guessing; see `AppState.WatchlistAddOutcome`.
    nonisolated static let maximumItemID = 100_000

    func add(itemID: Int, name: String, priceThreshold: Int? = nil) -> Bool {
        guard itemID > 0, itemID < Self.maximumItemID else { return false }
        if let priceThreshold, priceThreshold <= 0 { return false }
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
                error: nil,
                priceThreshold: priceThreshold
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
