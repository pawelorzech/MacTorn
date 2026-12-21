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
struct StakeoutTarget: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    var name: String
    var status: TornPlayerStatus
    var lastChecked: Date?
    var error: String?
    var alertOnOkay: Bool
    var alertOnLanded: Bool
    var alertOnOnline: Bool

    init(
        id: Int,
        name: String,
        status: TornPlayerStatus,
        lastChecked: Date? = nil,
        error: String? = nil,
        alertOnOkay: Bool = true,
        alertOnLanded: Bool = false,
        alertOnOnline: Bool = false
    ) {
        self.id = id
        self.name = name
        self.status = status
        self.lastChecked = lastChecked
        self.error = error
        self.alertOnOkay = alertOnOkay
        self.alertOnLanded = alertOnLanded
        self.alertOnOnline = alertOnOnline
    }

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
        self.init(
            id: id,
            name: name,
            status: TornPlayerStatus(
                state: statusState,
                description: statusDescription,
                details: statusDetails,
                until: statusUntil,
                lastActionStatus: lastActionStatus
            ),
            lastChecked: lastChecked,
            error: error,
            alertOnOkay: alertOnOkay,
            alertOnLanded: alertOnLanded,
            alertOnOnline: alertOnOnline
        )
    }

    var displayName: String { "\(name) [\(id)]" }

    var statusState: String? { status.state }
    var statusDescription: String? { status.description }
    var statusDetails: String? { status.details }
    /// Absolute Torn server Unix timestamp when Hospital or Jail ends (`nil` or `0` when inactive).
    var statusUntil: Int? { status.until }
    /// Player's `last_action.status` ("Online", "Idle", "Offline").
    var lastActionStatus: String? { status.lastActionStatus }

    var isOkay: Bool { status.isOkay }
    var isInHospital: Bool { status.isInHospital }
    var isInJail: Bool { status.isInJail }
    var isTraveling: Bool { status.isTraveling }
    var isAbroad: Bool { status.isAbroad }
    var isAwayFromTorn: Bool { status.isAwayFromTorn }
    var isConfined: Bool { status.isConfined }
    var isOnline: Bool { status.isOnline }
    var hasAnyAlertEnabled: Bool { alertOnOkay || alertOnLanded || alertOnOnline }

    var statusEmptyFallback: String {
        lastChecked == nil && error == nil ? "Checking…" : "Unavailable"
    }

    /// Whether this target currently has a future Hospital or Jail release timestamp.
    func hasActiveCountdown(at now: Date) -> Bool {
        status.hasActiveCountdown(at: now)
    }

    /// Seconds until Hospital or Jail release. `statusUntil` is an absolute **server**
    /// timestamp, so `now` must be Torn's now (`AppState.serverNow`).
    func releaseTimeRemaining(at now: Date) -> Int {
        status.releaseTimeRemaining(at: now)
    }

    /// Concise status line for the row: state + live countdown or online indicator.
    func statusText(at now: Date, isPaused: Bool = false) -> String {
        status.statusText(
            at: now,
            expiredLabel: isPaused ? "Stale" : "Refreshing",
            emptyFallback: statusEmptyFallback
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

/// Tolerant flat-key Codable conformance preserving legacy `UserDefaults` persistence keys so
/// adding fields or refactoring internal status storage never discards the user's stakeout list.
extension StakeoutTarget {
    enum CodingKeys: String, CodingKey {
        case id
        case name
        case statusState
        case statusDescription
        case statusDetails
        case statusUntil
        case lastActionStatus
        case lastChecked
        case error
        case alertOnOkay
        case alertOnLanded
        case alertOnOnline
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "Player #\(id)"
        status = TornPlayerStatus(
            state: try container.decodeIfPresent(String.self, forKey: .statusState),
            description: try container.decodeIfPresent(String.self, forKey: .statusDescription),
            details: try container.decodeIfPresent(String.self, forKey: .statusDetails),
            until: try container.decodeIfPresent(Int.self, forKey: .statusUntil),
            lastActionStatus: try container.decodeIfPresent(String.self, forKey: .lastActionStatus)
        )
        lastChecked = try container.decodeIfPresent(Date.self, forKey: .lastChecked)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        alertOnOkay = try container.decodeIfPresent(Bool.self, forKey: .alertOnOkay) ?? true
        alertOnLanded = try container.decodeIfPresent(Bool.self, forKey: .alertOnLanded) ?? false
        alertOnOnline = try container.decodeIfPresent(Bool.self, forKey: .alertOnOnline) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(status.state, forKey: .statusState)
        try container.encodeIfPresent(status.description, forKey: .statusDescription)
        try container.encodeIfPresent(status.details, forKey: .statusDetails)
        try container.encodeIfPresent(status.until, forKey: .statusUntil)
        try container.encodeIfPresent(status.lastActionStatus, forKey: .lastActionStatus)
        try container.encodeIfPresent(lastChecked, forKey: .lastChecked)
        try container.encodeIfPresent(error, forKey: .error)
        try container.encode(alertOnOkay, forKey: .alertOnOkay)
        try container.encode(alertOnLanded, forKey: .alertOnLanded)
        try container.encode(alertOnOnline, forKey: .alertOnOnline)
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
