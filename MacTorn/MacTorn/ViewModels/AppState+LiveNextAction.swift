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
    let factionWarsVersion: UInt
    let hiddenCategoriesVersion: UInt
    let npcLootVersion: UInt
    let calendarVersion: UInt
    let propertyRentLeadDays: Int
    let propertyRentIncludeTenants: Bool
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
    static let coarseLiveTimerInterval: TimeInterval = LiveNextActionStore.coarseLiveTimerInterval

    func manageLiveTimer() {
        liveNextAction.manageLiveTimer()
    }

    func scheduleLiveTimerUpdate() {
        liveNextAction.scheduleLiveTimerUpdate()
    }

    func tick() {
        liveNextAction.tick()
    }

    func makeNextActionSnapshot(now: Date? = nil) -> NextActionSnapshot {
        liveNextAction.makeNextActionSnapshot(now: now)
    }

    func makeTravelConflictSnapshot(now: Date? = nil) -> NextActionSnapshot {
        liveNextAction.makeTravelConflictSnapshot(now: now)
    }

    func cityBankMaturesAt() -> Int? {
        liveNextAction.cityBankMaturesAt()
    }

    func nextEvents(now: Date? = nil) -> [NextEvent] {
        liveNextAction.nextEvents(now: now)
    }
}
