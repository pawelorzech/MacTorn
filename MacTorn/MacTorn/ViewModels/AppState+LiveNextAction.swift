import Foundation

/// A cached future Next Action deadline sorted ascending by `(fireAt, category.order)`.
struct CachedNextEventDeadline: Equatable {
    let category: NextActionCategory
    let fireAt: Int
}

/// Identifies the input state from which `cachedFutureNextEvents` was built.
struct NextActionScheduleCacheKey: Equatable {
    let playerID: ObjectIdentifier
    let playerInputsVersion: UInt
    let factionInputsVersion: UInt
    let hiddenCategoriesVersion: UInt
}

/// Adaptive cadence for `LiveNextActionStore.liveTimer`.
enum LiveTimerCadence: Equatable, Sendable {
    case oneSecond
    case coarse

    var interval: TimeInterval {
        switch self {
        case .oneSecond: return 1.0
        case .coarse: return 60.0
        }
    }

    var tolerance: TimeInterval {
        switch self {
        case .oneSecond: return 0.1
        case .coarse: return 1.0
        }
    }
}

extension AppState {
    static let fastLiveTimerInterval: TimeInterval = LiveNextActionStore.fastLiveTimerInterval
    static let fastLiveTimerTolerance: TimeInterval = LiveNextActionStore.fastLiveTimerTolerance
    static let coarseLiveTimerInterval: TimeInterval = LiveNextActionStore.coarseLiveTimerInterval
    static let coarseLiveTimerTolerance: TimeInterval = LiveNextActionStore.coarseLiveTimerTolerance

    func manageLiveTimer() {
        liveNextAction.manageLiveTimer()
    }

    func tick() {
        liveNextAction.tick()
    }

    func loadHiddenNextActionCategories() {
        liveNextAction.loadHiddenNextActionCategories()
    }

    func saveHiddenNextActionCategories() {
        liveNextAction.saveHiddenNextActionCategories()
    }

    func makeNextActionSnapshot(now: Date? = nil) -> NextActionSnapshot {
        liveNextAction.makeNextActionSnapshot(now: now)
    }

    func cityBankMaturesAt() -> Int? {
        liveNextAction.cityBankMaturesAt()
    }

    func nextEvents(now: Date? = nil) -> [NextEvent] {
        liveNextAction.nextEvents(now: now)
    }
}
