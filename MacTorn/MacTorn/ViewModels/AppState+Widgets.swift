import Foundation

/// Serializes widget snapshot commits, clears, and generation transitions so a delayed
/// detached write from an earlier account/generation can never overwrite or erase a newer one.
final class WidgetPublicationCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt = 0

    func currentGeneration() -> UInt {
        lock.withLock { generation }
    }

    func clear(store: WidgetSnapshotStore?) throws -> UInt {
        try lock.withLock {
            generation &+= 1
            let newGeneration = generation
            try store?.clear()
            return newGeneration
        }
    }

    func commitIfCurrent(
        generation expectedGeneration: UInt,
        _ commit: () throws -> Void
    ) throws -> Bool {
        try lock.withLock {
            guard generation == expectedGeneration else { return false }
            try commit()
            return true
        }
    }
}

extension AppState {
    private static let persistentWidgetCategories: Set<NextActionCategory> = [
        .refills, .stockBonus, .cityBank, .racing
    ]

    var widgetPublicationGeneration: UInt {
        widgetPublicationCoordinator.currentGeneration()
    }
    func makeWidgetSnapshot() -> WidgetSnapshot? {
        guard let data = player.data else { return nil }
        func localDate(_ timestamp: Int) -> Date {
            player.serverClock.localDate(forServerTimestamp: timestamp)
        }
        let meters = data.bars.map { bars in
            WidgetSnapshot.Meter.Kind.allCases.map { kind -> WidgetSnapshot.Meter in
                let bar: Bar
                switch kind {
                case .energy: bar = bars.energy
                case .nerve: bar = bars.nerve
                case .happy: bar = bars.happy
                case .life: bar = bars.life
                }
                return WidgetSnapshot.Meter(kind, current: bar.current, maximum: bar.maximum)
            }
        } ?? []
        let next = makeNextActionSnapshot(now: time.now)
        let events = NextActionEngine().events(from: next, hidden: hiddenNextActionCategories.union([.chain, .propertyRent]))
            .map { WidgetSnapshot.Event(id: $0.id, title: $0.title, symbol: $0.systemImage,
                                        date: localDate($0.fireAt),
                                        persistsPastDate: $0.isReady || Self.persistentWidgetCategories.contains($0.category)) }
        let status: String
        if data.status?.isInHospital == true { status = "Hospital" }
        else if data.status?.isInJail == true { status = "Jail" }
        else if data.travel?.isTraveling == true { status = "Traveling" }
        else { status = data.travel?.destination ?? "Torn" }
        return WidgetSnapshot(updatedAt: player.lastFetchTime, meters: meters, status: status,
            destination: data.travel?.destination,
            departure: data.travel?.departed.flatMap { $0 > 0 ? localDate($0) : nil },
            arrival: next.travelArrivalAt.map(localDate), events: pinningReadyDates(events, from: next))
    }

    /// A ready event fires "now", so its date would differ on every publication and defeat the
    /// unchanged-content gate. Any past date reads as "Ready" in the widget, so use a fixed one.
    private func pinningReadyDates(_ events: [WidgetSnapshot.Event],
                                   from next: NextActionSnapshot) -> [WidgetSnapshot.Event] {
        let ready = Set(NextActionEngine().events(from: next).filter(\.isReady).map(\.id))
        return events.map { event in
            guard ready.contains(event.id) else { return event }
            return WidgetSnapshot.Event(id: event.id, title: event.title, symbol: event.symbol,
                                        date: .distantPast, persistsPastDate: event.persistsPastDate)
        }
    }

    func beginWidgetPublicationBatch() {
        widgetPublicationBatchDepth += 1
    }

    func endWidgetPublicationBatch(flush: Bool = true) {
        guard widgetPublicationBatchDepth > 0 else { return }
        widgetPublicationBatchDepth -= 1
        guard widgetPublicationBatchDepth == 0 else { return }
        let shouldFlush = widgetPublicationPending && flush
        widgetPublicationPending = false
        if shouldFlush {
            publishWidgets()
        }
    }

    func publishWidgets() {
        guard widgetStore != nil, player.data != nil else { return }
        if widgetPublicationBatchDepth > 0 || widgetPublicationTask != nil {
            widgetPublicationPending = true
            return
        }
        let generation = widgetPublicationGeneration
        // Batch a burst of endpoint completions without waiting for slower siblings.
        widgetPublicationTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch {
                if let self, self.widgetPublicationGeneration == generation {
                    self.widgetPublicationTask = nil
                }
                return
            }
            guard let self, self.widgetPublicationGeneration == generation else { return }
            guard !Task.isCancelled else {
                self.widgetPublicationTask = nil
                return
            }
            self.widgetPublicationPending = false
            await self.writeWidgetSnapshot(generation: generation)
            guard self.widgetPublicationGeneration == generation else { return }
            self.widgetPublicationTask = nil
            guard !Task.isCancelled else { return }
            if self.widgetPublicationPending {
                self.widgetPublicationPending = false
                self.publishWidgets()
            }
        }
    }

    private func shouldPublishWidgetSnapshot(_ snapshot: WidgetSnapshot) -> Bool {
        guard let lastPublished = lastPublishedWidgetSnapshot else { return true }
        if !snapshot.hasSameContent(as: lastPublished) { return true }
        return snapshot.updatedAt.timeIntervalSince(lastPublished.updatedAt) >= WidgetSnapshot.freshnessHeartbeat
    }

    private func writeWidgetSnapshot(generation: UInt) async {
        guard let widgetStore, let snapshot = makeWidgetSnapshot() else { return }
        guard shouldPublishWidgetSnapshot(snapshot) else { return }
        let coordinator = widgetPublicationCoordinator
        let writer = writeWidgetSnapshotToStore
        let detachedWrite = Task.detached(priority: .utility) { () throws -> Bool in
            try Task.checkCancellation()
            let encoded = try WidgetSnapshotStore.encode(snapshot)
            return try writer(widgetStore, snapshot) {
                try coordinator.commitIfCurrent(generation: generation) {
                    try Task.checkCancellation()
                    try widgetStore.writeEncoded(encoded)
                }
            }
        }
        let didCommit: Bool
        do {
            didCommit = try await withTaskCancellationHandler {
                try await detachedWrite.value
            } onCancel: {
                detachedWrite.cancel()
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, widgetPublicationGeneration == generation else { return }
            logger.error("Could not save widget display data")
            return
        }
        guard didCommit, !Task.isCancelled, widgetPublicationGeneration == generation else { return }
        lastPublishedWidgetSnapshot = snapshot
        reloadWidgetTimelines()
    }

    func clearWidgets() {
        lastPublishedWidgetSnapshot = nil
        widgetPublicationPending = false
        widgetPublicationTask?.cancel()
        widgetPublicationTask = nil
        let store = widgetStore
        do {
            _ = try widgetPublicationCoordinator.clear(store: store)
        } catch {
            logger.error("Could not clear widget display data")
        }
        guard store != nil else { return }
        reloadWidgetTimelines()
    }
}