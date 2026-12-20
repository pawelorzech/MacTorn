import Foundation
import WidgetKit
import os.log

/// Builds, debounces, and publishes widget snapshots to the shared App Group store.
@MainActor
final class WidgetPublicationCoordinator {
    private static let logger = Logger(subsystem: TornConstants.logSubsystem, category: "Widgets")

    var widgetStore: WidgetSnapshotStore?
    var widgetPublicationTask: Task<Void, Never>?
    var reloadWidgetTimelines: () -> Void = { WidgetCenter.shared.reloadAllTimelines() }

    private let time: TimeSource
    private let liveNextAction: LiveNextActionStore
    var playerProvider: @MainActor () -> PlayerState

    init(
        time: TimeSource,
        liveNextAction: LiveNextActionStore,
        playerProvider: @escaping @MainActor () -> PlayerState
    ) {
        self.time = time
        self.liveNextAction = liveNextAction
        self.playerProvider = playerProvider
    }

    func makeWidgetSnapshot() -> WidgetSnapshot? {
        let player = playerProvider()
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
        let next = liveNextAction.makeNextActionSnapshot(now: time.now)
        let events = NextActionEngine().events(
            from: next,
            hidden: liveNextAction.hiddenNextActionCategories.union([.chain])
        ).map {
            WidgetSnapshot.Event(
                id: $0.id,
                title: $0.title,
                symbol: $0.systemImage,
                date: localDate($0.fireAt),
                persistsPastDate: $0.category == .refills
            )
        }
        let status: String
        if data.status?.isInHospital == true { status = "Hospital" }
        else if data.status?.isInJail == true { status = "Jail" }
        else if data.travel?.isTraveling == true { status = "Traveling" }
        else { status = data.travel?.destination ?? "Torn" }
        return WidgetSnapshot(
            updatedAt: player.lastFetchTime,
            meters: meters,
            status: status,
            destination: data.travel?.destination,
            departure: data.travel?.departed.flatMap { $0 > 0 ? localDate($0) : nil },
            arrival: next.travelArrivalAt.map(localDate),
            events: events
        )
    }

    func publishWidgets() {
        guard widgetStore != nil, playerProvider().data != nil, widgetPublicationTask == nil else { return }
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
        } catch { Self.logger.error("Could not save widget display data") }
    }

    func clearWidgets() {
        widgetPublicationTask?.cancel()
        widgetPublicationTask = nil
        guard let widgetStore else { return }
        do { try widgetStore.clear() }
        catch { Self.logger.error("Could not clear widget display data") }
        reloadWidgetTimelines()
    }
}
