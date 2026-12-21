import Foundation

/// Shared Torn player status contract used by models that display live Hospital/Jail
/// release countdowns and online/travel states (e.g. `EnemyFactionMember` and `StakeoutTarget`).
protocol PlayerStatusRepresentable {
    var statusState: String? { get }
    var statusDescription: String? { get }
    /// Absolute Torn server Unix timestamp when Hospital or Jail ends (`nil` or `0` when inactive).
    var statusUntil: Int? { get }
    /// Player's `last_action.status` ("Online", "Idle", "Offline").
    var lastActionStatus: String? { get }
}

extension PlayerStatusRepresentable {
    var isOkay: Bool { statusState == "Okay" }
    var isInHospital: Bool { statusState == "Hospital" }
    var isInJail: Bool { statusState == "Jail" }
    var isTraveling: Bool { statusState == "Traveling" }
    var isAbroad: Bool { statusState == "Abroad" }
    var isAwayFromTorn: Bool { isTraveling || isAbroad }
    var isConfined: Bool { isInHospital || isInJail }
    var isOnline: Bool { lastActionStatus == "Online" }

    /// Seconds until Hospital or Jail release. `statusUntil` is an absolute **server**
    /// timestamp, so `now` must be Torn's now (`AppState.serverNow`).
    func releaseTimeRemaining(at now: Date) -> Int {
        guard isConfined else { return 0 }
        return NumericSafety.secondsRemaining(until: statusUntil, at: now)
    }

    /// Whether this player currently has a future Hospital or Jail release timestamp.
    func hasActiveCountdown(at now: Date) -> Bool {
        isConfined && releaseTimeRemaining(at: now) > 0
    }

    /// Concise status line for a player row: state + live countdown or online indicator.
    ///
    /// Callers pass explicit `expiredConfinedLabel` (e.g. `"Refreshing"` vs `"Stale"`) and
    /// `unknownStatusFallback` (e.g. `"Checking…"` vs `"Unavailable"`) so per-feature copy
    /// remains explicit without duplicating status formatting.
    func statusText(
        at now: Date,
        expiredConfinedLabel: String,
        unknownStatusFallback: String
    ) -> String {
        if isOkay {
            if let online = lastActionStatus, !online.isEmpty {
                return "Okay · \(online)"
            }
            return "Okay"
        }
        if isInHospital {
            let remaining = releaseTimeRemaining(at: now)
            if remaining > 0 {
                return "Hospital · \(TornFormatter.clock(remaining))"
            }
            return "Hospital · \(expiredConfinedLabel)"
        }
        if isInJail {
            let remaining = releaseTimeRemaining(at: now)
            if remaining > 0 {
                return "Jail · \(TornFormatter.clock(remaining))"
            }
            return "Jail · \(expiredConfinedLabel)"
        }
        if isAwayFromTorn {
            if let desc = statusDescription, !desc.isEmpty {
                return desc
            }
            return statusState ?? "Traveling"
        }
        if let state = statusState, !state.isEmpty {
            return state
        }
        return unknownStatusFallback
    }
}
