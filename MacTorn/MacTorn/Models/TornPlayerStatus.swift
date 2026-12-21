import Foundation

/// Shared Torn player status snapshot used by both the Ranked War enemy roster
/// (`EnemyFactionMember`) and player stakeouts (`StakeoutTarget`, `StakeoutSnapshot`).
struct TornPlayerStatus: Codable, Equatable, Sendable {
    var state: String?
    var description: String?
    var details: String?
    /// Absolute Torn server Unix timestamp when Hospital or Jail ends (`nil` when inactive).
    var until: Int?
    /// Player's `last_action.status` ("Online", "Idle", "Offline").
    var lastActionStatus: String?

    init(
        state: String? = nil,
        description: String? = nil,
        details: String? = nil,
        until: Int? = nil,
        lastActionStatus: String? = nil
    ) {
        self.state = state
        self.description = description
        self.details = details
        self.until = until
        self.lastActionStatus = lastActionStatus
    }

    var isOkay: Bool { state == "Okay" }
    var isInHospital: Bool { state == "Hospital" }
    var isInJail: Bool { state == "Jail" }
    var isTraveling: Bool { state == "Traveling" }
    var isAbroad: Bool { state == "Abroad" }
    var isAwayFromTorn: Bool { isTraveling || isAbroad }
    var isConfined: Bool { isInHospital || isInJail }
    var isOnline: Bool { lastActionStatus == "Online" }

    /// Positive release timestamp when confined, or `nil` when no countdown schedule is needed.
    var countdownTarget: Int? {
        guard isConfined, let until, until > 0 else { return nil }
        return until
    }

    /// Seconds until Hospital or Jail release. `until` is an absolute **server**
    /// timestamp, so `now` must be Torn's now (`AppState.serverNow`).
    func releaseTimeRemaining(at now: Date) -> Int {
        guard isConfined else { return 0 }
        return NumericSafety.secondsRemaining(until: until, at: now)
    }

    /// Whether this player currently has a future Hospital or Jail release timestamp.
    func hasActiveCountdown(at now: Date) -> Bool {
        isConfined && releaseTimeRemaining(at: now) > 0
    }

    /// Concise status line for a player row: state + live countdown or online indicator.
    func statusText(
        at now: Date,
        expiredLabel: String,
        emptyFallback: String = "Unavailable"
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
            return "Hospital · \(expiredLabel)"
        }
        if isInJail {
            let remaining = releaseTimeRemaining(at: now)
            if remaining > 0 {
                return "Jail · \(TornFormatter.clock(remaining))"
            }
            return "Jail · \(expiredLabel)"
        }
        if isAwayFromTorn {
            if let desc = description, !desc.isEmpty {
                return desc
            }
            return state ?? "Traveling"
        }
        if let state, !state.isEmpty {
            return state
        }
        return emptyFallback
    }

    // MARK: - JSON Decoding & Sanitization

    static func boundedText(_ raw: Any?, maxLength: Int = WatchlistItem.maximumNameLength) -> String? {
        guard let text = raw as? String else { return nil }
        let cleaned = String(
            text.strippedHTMLAndDecodedEntities
                .sanitizedForDisplay(limit: maxLength)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(maxLength)
        )
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Decodes `status` and `last_action` fields from a Torn player JSON object.
    static func decode(from json: [String: Any]) -> TornPlayerStatus {
        let status = json["status"] as? [String: Any]
        let state = boundedText(status?["state"], maxLength: 32)
        let description = boundedText(status?["description"], maxLength: 120)
        let details = boundedText(status?["details"], maxLength: 160)

        let until: Int?
        if let rawUntil = status?["until"] as? Int {
            until = rawUntil > 0 ? rawUntil : nil
        } else if let text = status?["until"] as? String, let parsed = Int(text) {
            until = parsed > 0 ? parsed : nil
        } else {
            until = nil
        }

        let lastAction = json["last_action"] as? [String: Any]
        let lastActionStatus = boundedText(lastAction?["status"], maxLength: 32)

        return TornPlayerStatus(
            state: state,
            description: description,
            details: details,
            until: until,
            lastActionStatus: lastActionStatus
        )
    }
}
