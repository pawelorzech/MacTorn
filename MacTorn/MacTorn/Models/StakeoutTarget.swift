import Foundation

/// Per-target transition triggers that can fire a stakeout alert.
enum StakeoutTrigger: String, CaseIterable, Sendable {
    case okay
    case landed
    case online
}

/// Origin of a watched stakeout target.
enum StakeoutSource: String, Codable, Equatable, Sendable {
    case manual
    case torn
    case yata

    var displayName: String {
        switch self {
        case .manual: return "Manual"
        case .torn: return "Torn"
        case .yata: return "YATA"
        }
    }
}

/// A Torn player watched from the Attacks tab.
///
/// Persisted locally so the list and per-target alert preferences survive restarts.
/// Live status transitions are deduplicated through `NotificationCoordinator` rather
/// than in-memory snapshots so relaunching never produces an alert storm.
struct StakeoutTarget: Codable, Identifiable, Equatable, Sendable {
    static let maximumNoteLength = 240

    let id: Int
    var name: String
    var status: TornPlayerStatus
    var lastChecked: Date?
    var error: String?
    var alertOnOkay: Bool
    var alertOnLanded: Bool
    var alertOnOnline: Bool
    var note: String?
    var source: StakeoutSource?
    var lastSyncedAt: Date?

    init(
        id: Int,
        name: String,
        status: TornPlayerStatus = TornPlayerStatus(),
        lastChecked: Date? = nil,
        error: String? = nil,
        alertOnOkay: Bool = true,
        alertOnLanded: Bool = false,
        alertOnOnline: Bool = false,
        note: String? = nil,
        source: StakeoutSource? = nil,
        lastSyncedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.status = status
        self.lastChecked = lastChecked
        self.error = error
        self.alertOnOkay = alertOnOkay
        self.alertOnLanded = alertOnLanded
        self.alertOnOnline = alertOnOnline
        self.note = Self.normalizedNote(note)
        self.source = source
        self.lastSyncedAt = lastSyncedAt
    }

    static func normalizedNote(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(maximumNoteLength))
    }

    var displayName: String { "\(name) [\(id)]" }
    var hasAnyAlertEnabled: Bool { alertOnOkay || alertOnLanded || alertOnOnline }

    var statusEmptyFallback: String {
        lastChecked == nil && error == nil ? "Checking…" : "Unavailable"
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
        case note
        case source
        case lastSyncedAt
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
        note = Self.normalizedNote(try container.decodeIfPresent(String.self, forKey: .note))
        source = (try container.decodeIfPresent(String.self, forKey: .source))
            .flatMap(StakeoutSource.init(rawValue:))
        lastSyncedAt = try container.decodeIfPresent(Date.self, forKey: .lastSyncedAt)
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
        try container.encodeIfPresent(note, forKey: .note)
        try container.encodeIfPresent(source?.rawValue, forKey: .source)
        try container.encodeIfPresent(lastSyncedAt, forKey: .lastSyncedAt)
    }
}

/// Polling preferences for player stakeouts.
struct StakeoutConfig: Codable, Equatable, Sendable {
    /// Supported stakeout polling cadences in seconds.
    static let pollingIntervals = [30, 60, 120]
    static let defaultPollingInterval = 30
    /// Cap on watched players to keep polling well inside Torn's 100 req/min rate limit.
    static let maxTargets = 50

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
