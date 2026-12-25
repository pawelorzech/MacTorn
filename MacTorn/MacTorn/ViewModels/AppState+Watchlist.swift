import Foundation

/// Price alerts latched during one watchlist refresh run, announced together when it ends.
@MainActor
final class PriceAlertBatch {
    var alerts: [MarketPriceAlert] = []
}

extension AppState {
    /// Why an Item ID typed into the watchlist panel was rejected.
    enum WatchlistAddOutcome: Equatable {
        case added(itemId: Int)
        /// Empty, non-numeric, zero or negative.
        case notANumber
        /// Numeric and positive, but outside the range Torn item ids occupy.
        case outOfRange(maximum: Int)
        case alreadyWatched
    }

    /// Adds an item and prices it straight away. `false` when it was rejected (already
    /// watched, or an invalid id), so the add panel can stay open and say so.
    @discardableResult
    func addToWatchlist(itemId: Int, name: String, priceThreshold: Int? = nil) -> Bool {
        guard watchlist.add(itemID: itemId, name: name, priceThreshold: priceThreshold) else {
            logger.warning("addToWatchlist rejected invalid or duplicate item \(itemId)")
            return false
        }
        Task { await fetchPrices(for: watchlist.items.filter { $0.id == itemId }) }
        return true
    }

    /// Adds an item typed by id. The name is the catalogue's, or a placeholder the
    /// catalogue backfills later.
    func addToWatchlist(input: String, priceThreshold: Int? = nil) -> WatchlistAddOutcome {
        guard let itemId = PositiveIntegerInput.value(from: input) else { return .notANumber }
        guard itemId < MarketWatchService.maximumItemID else {
            return .outOfRange(maximum: MarketWatchService.maximumItemID)
        }
        guard !watchlist.items.contains(where: { $0.id == itemId }) else {
            return .alreadyWatched
        }
        guard addToWatchlist(itemId: itemId, name: itemName(for: itemId), priceThreshold: priceThreshold) else {
            return .notANumber
        }
        return .added(itemId: itemId)
    }

    func refreshWatchlistPrices() {
        accountSession.startTask(.watchlist) {
            await self.fetchPrices(for: self.watchlist.items)
        }
    }

    /// Prices every item Torn can have re-cached since its last read
    /// (`WatchlistItem.isRefreshDue`), four at a time. Alerts are announced and the list
    /// saved once, at the end of the run — deliberately even when a newer refresh
    /// superseded this one, because `apply` has already spent each alert's epoch. Only an
    /// account change voids them.
    func fetchPrices(for items: [WatchlistItem]) async {
        guard canTalkToTorn else { return }
        let identity = accountSession.identity
        let now = time.now
        let due = items.filter { $0.isRefreshDue(at: now) }.map(\.id)
        let batch = PriceAlertBatch()
        await ConcurrencyLimiter.run(due, limit: ConcurrencyLimiter.defaultLimit) { [weak self] itemID in
            await self?.fetchPrice(itemID: itemID, into: batch)
        }
        guard accountSession.isCurrent(identity) else { return }
        // Prices that were not re-read still answer to their thresholds: one set a minute
        // ago must not wait an hour for Torn's next snapshot to be noticed.
        batch.alerts += items.compactMap { watchlist.latchAlert(for: $0.id) }
        postPriceAlerts(batch.alerts)
        guard !due.isEmpty || !batch.alerts.isEmpty else { return }
        watchlist.save()
    }

    private func fetchPrice(itemID: Int, into batch: PriceAlertBatch) async {
        let result = await requester.fetch("market.item", parameter: itemID, decode: MarketWatchService.decodePrice)
        switch result {
        case .loaded(let snapshot?):
            if let alert = watchlist.apply(snapshot.localized(using: player.serverClock), to: itemID, at: time.now) {
                batch.alerts.append(alert)
            }
        case .loaded(nil):
            watchlist.setError("No listings", for: itemID, checkedAt: time.now)
        default:
            if let message = result.userErrorMessage {
                watchlist.setError(message, for: itemID)
            }
        }
    }

    /// One banner for a single alert, a summary for several.
    func postPriceAlerts(_ alerts: [MarketPriceAlert]) {
        postBatchAlert(
            alerts,
            type: .priceAlert,
            single: { alert in
                (
                    title: "Price Alert: \(alert.name)",
                    body: "Lowest price dropped to \(TornFormatter.formatMoney(alert.price))"
                )
            },
            batchTitle: { "\($0) price alerts" },
            summaryLabel: \.name
        )
    }

    /// Sets or clears an item's alert threshold. A new threshold re-arms the alert.
    func setWatchlistThreshold(_ threshold: Int?, for itemId: Int) {
        guard let index = watchlist.items.firstIndex(where: { $0.id == itemId }) else { return }
        watchlist.items[index].priceThreshold = threshold
        watchlist.items[index].lastAlertedPrice = nil
        watchlist.save()
    }

    /// Puts back a cleared threshold exactly as it was, for the Undo banner.
    @discardableResult
    func restoreWatchlistThreshold(itemId: Int, threshold: Int?, lastAlertedPrice: Int?) -> Bool {
        guard let index = watchlist.items.firstIndex(where: { $0.id == itemId }) else { return false }
        guard watchlist.items[index].priceThreshold == nil else { return false }
        watchlist.items[index].priceThreshold = threshold
        watchlist.items[index].lastAlertedPrice = lastAlertedPrice
        watchlist.save()
        return true
    }

    // MARK: - Background price alerts

    /// How often the alert timer looks for items that are due. It is not a request rate:
    /// Torn's item-market cache changes once an hour, and `WatchlistItem.isRefreshDue`
    /// leaves an item alone until a newer snapshot can exist. The tick only bounds how
    /// soon after that change MacTorn notices it.
    static let priceAlertPollInterval: TimeInterval = PollingSessionCoordinator.priceAlertPollInterval

    var hasPriceThresholds: Bool {
        polling.hasPriceThresholds
    }

    func syncPriceAlertPolling() {
        polling.syncPriceAlertPolling()
    }

    func refreshPriceAlerts() {
        guard !keyHalted, hasPriceThresholds else { return }
        accountSession.startTask(.priceAlerts) {
            await self.fetchPrices(for: self.watchlist.items.filter { $0.priceThreshold != nil })
        }
    }
}
