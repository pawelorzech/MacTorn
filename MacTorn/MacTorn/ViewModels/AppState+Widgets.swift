import Foundation

extension AppState {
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
        let events = NextActionEngine().events(from: next, hidden: hiddenNextActionCategories.union([.chain]))
            .map { WidgetSnapshot.Event(id: $0.id, title: $0.title, symbol: $0.systemImage,
                                        date: localDate($0.fireAt),
                                        persistsPastDate: $0.category == .refills) }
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

    func shouldPublishWidgetSnapshot(_ candidate: WidgetSnapshot) -> Bool {
        guard let lastPublished = lastPublishedWidgetSnapshot else { return true }
        if !candidate.hasSameDisplayedContent(as: lastPublished) { return true }
        return candidate.updatedAt.timeIntervalSince(lastPublished.updatedAt) >= WidgetSnapshot.freshnessHeartbeat
    }

    func publishWidgets() {
        guard widgetStore != nil, player.data != nil else { return }
        if widgetPublicationTask != nil {
            widgetPublicationPending = true
            return
        }
        let generation = widgetPublicationGeneration
        let clearTask = widgetClearTask
        widgetPublicationTask = Task { [weak self] in
            await clearTask?.value
            await self?.runWidgetPublicationLoop(generation: generation)
        }
    }

    private func runWidgetPublicationLoop(generation: UInt) async {
        defer {
            if widgetPublicationGeneration == generation {
                widgetPublicationTask = nil
                widgetPublicationPending = false
            }
        }
        repeat {
            widgetPublicationPending = false
            guard !Task.isCancelled,
                  widgetPublicationGeneration == generation,
                  let widgetStore,
                  let snapshot = makeWidgetSnapshot() else { return }

            guard shouldPublishWidgetSnapshot(snapshot) else { continue }

            do {
                try await widgetStore.write(snapshot)
            } catch is CancellationError {
                return
            } catch {
                logger.error("Could not save widget display data")
                continue
            }

            guard !Task.isCancelled, widgetPublicationGeneration == generation else { return }
            lastPublishedWidgetSnapshot = snapshot
            reloadWidgetTimelines()
        } while widgetPublicationPending
    }

    func clearWidgets() {
        widgetPublicationGeneration &+= 1
        lastPublishedWidgetSnapshot = nil
        widgetPublicationPending = false
        let previousPublish = widgetPublicationTask
        previousPublish?.cancel()
        widgetPublicationTask = nil
        let previousClear = widgetClearTask
        guard let widgetStore else { return }
        let generation = widgetPublicationGeneration
        widgetClearTask = Task { [weak self] in
            await previousPublish?.value
            await previousClear?.value
            do { try await widgetStore.clear() }
            catch { self?.logger.error("Could not clear widget display data") }
            guard let self, self.widgetPublicationGeneration == generation else { return }
            self.widgetClearTask = nil
            self.reloadWidgetTimelines()
        }
    }
}