import Foundation

extension AppState {
    private static let persistentWidgetCategories: Set<NextActionCategory> = [
        .refills, .stockBonus, .cityBank, .racing
    ]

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
            arrival: next.travelArrivalAt.map(localDate), events: events)
    }

    func publishWidgets() {
        guard widgetStore != nil, player.data != nil, widgetPublicationTask == nil else { return }
        // Batch a burst of endpoint completions without waiting for slower siblings.
        widgetPublicationTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return }
            guard !Task.isCancelled, let self else { return }
            self.widgetPublicationTask = nil
            self.writeWidgetSnapshot()
        }
    }

    private func writeWidgetSnapshot() {
        guard let widgetStore, let snapshot = makeWidgetSnapshot() else { return }
        do {
            try widgetStore.write(snapshot)
            reloadWidgetTimelines()
        } catch { logger.error("Could not save widget display data") }
    }

    func clearWidgets() {
        widgetPublicationTask?.cancel()
        widgetPublicationTask = nil
        guard let widgetStore else { return }
        do { try widgetStore.clear() }
        catch { logger.error("Could not clear widget display data") }
        reloadWidgetTimelines()
    }
}