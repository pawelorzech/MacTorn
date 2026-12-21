import Foundation

/// Per-target transition triggers that can fire a stakeout alert.
enum StakeoutTrigger: String, CaseIterable, Sendable {
    case okay
    case landed
    case online
}

/// A Torn player watched from the Attacks tab.
///
/// Persisted locally so the list and per-target alert preferences survive restarts.
/// Live status transitions are deduplicated through `NotificationCoordinator` rather
/// than in-memory snapshots so relaunching never produces an alert storm.
struct StakeoutTarget: Codable, Identifiable, Equatable, Sendable, PlayerStatusRepresentable {
    let id: Int
    var name: String
    var statusState: String?
    var statusDescription: String?
    var statusDetails: String?
    /// Absolute Torn server Unix timestamp when Hospital or Jail ends (`nil` or `0` when inactive).
    var statusUntil: Int?
    /// Player's `last_action.status` ("Online", "Idle", "Offline").
    var lastActionStatus: String?
    var lastChecked: Date?
    var error: String?
    var alertOnOkay: Bool
    var alertOnLanded: Bool
    var alertOnOnline: Bool

    init(
        id: Int,
        name: String,
        statusState: String? = nil,
        statusDescription: String? = nil,
        statusDetails: String? = nil,
        statusUntil: Int? = nil,
        lastActionStatus: String? = nil,
        lastChecked: Date? = nil,
        error: String? = nil,
        alertOnOkay: Bool = true,
        alertOnLanded: Bool = false,
        alertOnOnline: Bool = false
    ) {
        self.id = id
        self.name = name
        self.statusState = statusState
        self.statusDescription = statusDescription
        self.statusDetails = statusDetails
        self.statusUntil = statusUntil
        self.lastActionStatus = lastActionStatus
        self.lastChecked = lastChecked
        self.error = error
        self.alertOnOkay = alertOnOkay
        self.alertOnLanded = alertOnLanded
        self.alertOnOnline = alertOnOnline
    }

    var displayName: String { "\(name) [\(id)]" }
    var hasAnyAlertEnabled: Bool { alertOnOkay || alertOnLanded || alertOnOnline }

    /// Concise status line for the row: state + live countdown or online indicator.
    func statusText(at now: Date, isPaused: Bool = false) -> String {
        statusText(
            at: now,
            expiredConfinedLabel: isPaused ? "Stale" : "Refreshing",
            unknownStatusFallback: lastChecked == nil && error == nil ? "Checking…" : "Unavailable"
        )
    }

    func isAlertEnabled(_ trigger: StakeoutTrigger) -> Bool {
        switch trigger {
        case .okay: return alertOnOkay
        case .landed: return alertOnLanded
        case .online: return alertOnOnline
        }
    }
}

/// Tolerant decoding so adding fields in future releases never discards the user's stakeout list.
extension StakeoutTarget {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "Player #\(id)"
        statusState = try container.decodeIfPresent(String.self, forKey: .statusState)
        statusDescription = try container.decodeIfPresent(String.self, forKey: .statusDescription)
        statusDetails = try container.decodeIfPresent(String.self, forKey: .statusDetails)
        statusUntil = try container.decodeIfPresent(Int.self, forKey: .statusUntil)
        lastActionStatus = try container.decodeIfPresent(String.self, forKey: .lastActionStatus)
        lastChecked = try container.decodeIfPresent(Date.self, forKey: .lastChecked)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        alertOnOkay = try container.decodeIfPresent(Bool.self, forKey: .alertOnOkay) ?? true
        alertOnLanded = try container.decodeIfPresent(Bool.self, forKey: .alertOnLanded) ?? false
        alertOnOnline = try container.decodeIfPresent(Bool.self, forKey: .alertOnOnline) ?? false
    }
}

/// Polling preferences for player stakeouts.
struct StakeoutConfig: Codable, Equatable, Sendable {
    /// Supported stakeout polling cadences in seconds.
    static let pollingIntervals = [30, 60, 120]
    static let defaultPollingInterval = 30
    /// Cap on watched players to keep polling well inside Torn's 100 req/min rate limit.
    static let maxTargets = 15

    var pollingIntervalSeconds: Int
    var isPaused: Bool

    init(
        pollingIntervalSeconds: Int = StakeoutConfig.defaultPollingInterval,
        isPaused: Bool = false
    ) {
        self.pollingIntervalSeconds = pollingIntervalSeconds
        self.isPaused = isPaused
    }
}

extension StakeoutConfig {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let interval = try container.decodeIfPresent(Int.self, forKey: .pollingIntervalSeconds)
            ?? Self.defaultPollingInterval
        pollingIntervalSeconds = Self.pollingIntervals.contains(interval)
            ? interval
            : Self.defaultPollingInterval
        isPaused = try container.decodeIfPresent(Bool.self, forKey: .isPaused) ?? false
    }
}
