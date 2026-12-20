import Foundation
import Observation

/// Parsed subset of another player's `/v2/user/{id}/profile` (or v1 fallback) response.
struct StakeoutSnapshot: Equatable, Sendable {
    let name: String?
    let statusState: String?
    let statusDescription: String?
    let statusDetails: String?
    let statusUntil: Int?
    let lastActionStatus: String?
}

/// Previous status captured right before applying a fresh snapshot, used to phrase
/// transition notification banners ("Left hospital", "Left jail", "Arrived in Torn").
struct StakeoutTransitionContext: Equatable, Sendable {
    let playerID: Int
    let playerName: String
    let previousState: String?
    let snapshot: StakeoutSnapshot
    let alertOnOkay: Bool
    let alertOnLanded: Bool
    let alertOnOnline: Bool
}

/// Owns player-stakeout state, config, persistence, input parsing, and response decoding.
/// Poll timers, bounded fan-out, account cancellation, budgets, and notifications stay in `AppState`.
@MainActor
@Observable
final class StakeoutService {
    enum AddResult: Equatable {
        case added(Int)
        case invalidInput
        case duplicate(Int)
        case limitReached(Int)
    }

    var targets: [StakeoutTarget] = []
    var config = StakeoutConfig() {
        didSet {
            guard config != oldValue else { return }
            onConfigChanged()
        }
    }

    /// AppState re-syncs the stakeout poll timer when cadence, pause state, or target count changes.
    @ObservationIgnored var onConfigChanged: () -> Void = {}
    @ObservationIgnored var onTargetsChanged: () -> Void = {}

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var storedTargets = PersistedList<StakeoutTarget>(key: "stakeoutTargets")
    private static let configKey = "stakeoutConfig"

    @ObservationIgnored private var accountSession: AccountSessionStore?
    @ObservationIgnored private var requester: TornRequester?
    @ObservationIgnored private var connectivity: NetworkConnectivity?
    @ObservationIgnored private var notifications: NotificationSettingsStore?
    @ObservationIgnored private var time: TimeSource = SystemTimeSource()
    @ObservationIgnored private var onSyncPolling: (() -> Void)?
    @ObservationIgnored private var onStopPolling: (() -> Void)?
    @ObservationIgnored private var onFetchCompleted: ((Date) -> Void)?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func configure(
        accountSession: AccountSessionStore,
        requester: TornRequester,
        connectivity: NetworkConnectivity,
        notifications: NotificationSettingsStore,
        time: TimeSource,
        onSyncPolling: @escaping () -> Void,
        onStopPolling: @escaping () -> Void,
        onFetchCompleted: @escaping (Date) -> Void
    ) {
        self.accountSession = accountSession
        self.requester = requester
        self.connectivity = connectivity
        self.notifications = notifications
        self.time = time
        self.onSyncPolling = onSyncPolling
        self.onStopPolling = onStopPolling
        self.onFetchCompleted = onFetchCompleted
    }

    private var canTalkToTorn: Bool {
        guard let accountSession, let connectivity else { return false }
        return !accountSession.apiKey.isEmpty && !accountSession.isHalted && connectivity.isConnected
    }

    func load() {
        if let saved = storedTargets.load(from: defaults) {
            targets = Array(saved.prefix(StakeoutConfig.maxTargets))
        }
        if let decoded = defaults.decoded(StakeoutConfig.self, forKey: Self.configKey) {
            config = decoded
        }
    }

    func save() {
        storedTargets.save(targets, to: defaults)
        defaults.setEncoded(config, forKey: Self.configKey)
    }

    private func allowPersistenceAfterUserEdit() {
        storedTargets.userEdited()
    }

    func setPollingInterval(_ seconds: Int) {
        guard StakeoutConfig.pollingIntervals.contains(seconds) else { return }
        config.pollingIntervalSeconds = seconds
        save()
    }

    func setPaused(_ paused: Bool) {
        config.isPaused = paused
        save()
    }

    func isWatching(_ playerID: Int) -> Bool {
        targets.contains { $0.id == playerID }
    }

    /// Parses a positive numeric player ID, a Torn profile URL (`XID=<id>`),
    /// or a Torn attack URL (`user2ID=<id>`).
    func parsePlayerInput(_ input: String) -> Int? {
        func valid(_ id: Int?) -> Int? {
            guard let id, id > 0 else { return nil }
            return id
        }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let id = Int(trimmed) {
            return valid(id)
        }
        if let range = trimmed.range(
            of: #"(?:[?&#]|^)(?:xid|user2id)=(\d+)"#,
            options: [.regularExpression, .caseInsensitive]
        ) {
            let match = trimmed[range]
            if let eq = match.lastIndex(of: "=") {
                let digits = match[match.index(after: eq)...]
                return valid(Int(digits))
            }
        }
        return nil
    }

    @discardableResult
    func add(input: String, initialName: String? = nil) -> AddResult {
        guard let playerID = parsePlayerInput(input) else {
            return .invalidInput
        }
        return add(playerID: playerID, name: initialName)
    }

    @discardableResult
    func add(playerID: Int, name: String? = nil) -> AddResult {
        guard playerID > 0 else { return .invalidInput }
        if targets.contains(where: { $0.id == playerID }) {
            return .duplicate(playerID)
        }
        guard targets.count < StakeoutConfig.maxTargets else {
            return .limitReached(StakeoutConfig.maxTargets)
        }
        let displayName = Self.boundedText(name) ?? "Loading..."
        targets.append(StakeoutTarget(id: playerID, name: displayName))
        allowPersistenceAfterUserEdit()
        save()
        onTargetsChanged()
        return .added(playerID)
    }

    func remove(playerID: Int) {
        let before = targets.count
        targets.removeAll { $0.id == playerID }
        guard targets.count != before else { return }
        allowPersistenceAfterUserEdit()
        save()
        onTargetsChanged()
    }

    @discardableResult
    func restore(_ target: StakeoutTarget, at originalIndex: Int) -> Bool {
        guard targets.count < StakeoutConfig.maxTargets else { return false }
        guard targets.reinsert(target, at: originalIndex) else { return false }
        allowPersistenceAfterUserEdit()
        save()
        onTargetsChanged()
        return true
    }

    func toggleAlert(_ trigger: StakeoutTrigger, for playerID: Int) {
        guard let index = targets.firstIndex(where: { $0.id == playerID }) else { return }
        switch trigger {
        case .okay:
            targets[index].alertOnOkay.toggle()
        case .landed:
            targets[index].alertOnLanded.toggle()
        case .online:
            targets[index].alertOnOnline.toggle()
        }
        allowPersistenceAfterUserEdit()
        save()
    }

    func apply(_ snapshot: StakeoutSnapshot, to playerID: Int, at now: Date = Date()) -> StakeoutTransitionContext? {
        guard let index = targets.firstIndex(where: { $0.id == playerID }) else { return nil }
        let previousState = targets[index].statusState

        if let name = snapshot.name {
            targets[index].name = name
        } else if targets[index].name == "Loading..." {
            targets[index].name = "Player #\(playerID)"
        }
        targets[index].statusState = snapshot.statusState
        targets[index].statusDescription = snapshot.statusDescription
        targets[index].statusDetails = snapshot.statusDetails
        targets[index].statusUntil = snapshot.statusUntil
        targets[index].lastActionStatus = snapshot.lastActionStatus
        targets[index].lastChecked = now
        targets[index].error = nil

        let updated = targets[index]
        return StakeoutTransitionContext(
            playerID: playerID,
            playerName: updated.name,
            previousState: previousState,
            snapshot: snapshot,
            alertOnOkay: updated.alertOnOkay,
            alertOnLanded: updated.alertOnLanded,
            alertOnOnline: updated.alertOnOnline
        )
    }

    func setError(_ error: String, for playerID: Int) {
        guard let index = targets.firstIndex(where: { $0.id == playerID }) else { return }
        targets[index].error = error
        if targets[index].lastChecked == nil, targets[index].name == "Loading..." {
            targets[index].name = "Player #\(playerID)"
        }
    }

    // MARK: - Orchestration

    @discardableResult
    func addStakeout(input: String, initialName: String? = nil) -> AddResult {
        let result = add(input: input, initialName: initialName)
        if case .added(let playerID) = result {
            fetchNewlyAddedStakeout(playerID: playerID)
        }
        return result
    }

    @discardableResult
    func addStakeout(playerID: Int, name: String? = nil) -> AddResult {
        let result = add(playerID: playerID, name: name)
        if case .added(let addedID) = result {
            fetchNewlyAddedStakeout(playerID: addedID)
        }
        return result
    }

    private func fetchNewlyAddedStakeout(playerID: Int) {
        onSyncPolling?()
        guard canTalkToTorn, let accountSession else { return }
        let identity = accountSession.identity
        Task { [weak self] in
            guard let self else { return }
            await self.checkStakeoutTarget(playerID)
            if accountSession.isCurrent(identity) {
                self.save()
            }
        }
    }

    func refreshStakeouts() {
        guard canTalkToTorn, !targets.isEmpty else {
            if targets.isEmpty {
                onStopPolling?()
            }
            return
        }
        accountSession?.startTask(.stakeouts) {
            await self.fetchStakeoutUpdates()
        }
    }

    private func fetchStakeoutUpdates() async {
        guard canTalkToTorn, let accountSession else { return }
        let playerIDs = targets.map(\.id)
        guard !playerIDs.isEmpty else {
            onStopPolling?()
            return
        }
        let identity = accountSession.identity
        await ConcurrencyLimiter.run(playerIDs, limit: 3) { [weak self] playerID in
            await self?.checkStakeoutTarget(playerID)
        }
        guard !Task.isCancelled, accountSession.isCurrent(identity) else { return }
        onFetchCompleted?(time.now)
        save()
    }

    /// Fetches one watched player's profile and evaluates persistent edge latches for
    /// Okay, Landed, and Online transitions.
    func checkStakeoutTarget(_ playerID: Int) async {
        guard let requester else { return }
        switch await requester.fetch("user.stakeout", parameter: playerID, decode: Self.decodeProfile) {
        case .loaded(let snapshot):
            if let context = apply(snapshot, to: playerID, at: time.now) {
                evaluateStakeoutTransitions(for: context)
            }
        case .failed(let failure):
            setError(failure.userMessage, for: playerID)
        case .skipped(let denial?):
            setError(denial.userExplanation, for: playerID)
        case .skipped(nil), .nothingToServe, .superseded:
            break
        }
    }

    /// Evaluates rising-edge latches (`seedOnFirstSight: true`) for a freshly observed target
    /// snapshot. First fetches and stale post-restart observations seed silently without firing.
    func evaluateStakeoutTransitions(for context: StakeoutTransitionContext) {
        guard let notifications else { return }
        let coordinator = notifications.coordinator
        let playerID = context.playerID
        let state = context.snapshot.statusState
        let isOkay = state == "Okay"
        let isAwayFromTorn = state == "Traveling" || state == "Abroad"

        var firedOkay = false
        var firedLanded = false
        var firedOnline = false

        coordinator.batched {
            if state != nil {
                firedOkay = coordinator.shouldFireOnEdge(
                    AlertKey.stakeoutOkay(playerID),
                    active: isOkay,
                    seedOnFirstSight: true
                )

                // Landed only fires on a direct away-from-Torn (Traveling/Abroad) -> Okay
                // transition. Any known non-away status (e.g. Hospital or Jail in Torn)
                // latches the key as non-away without alerting, so a later release to Okay
                // emits the expected Okay/release alert instead of a false landing.
                let returnedFromAway = coordinator.shouldFireOnEdge(
                    AlertKey.stakeoutLanded(playerID),
                    active: !isAwayFromTorn,
                    seedOnFirstSight: true
                )
                firedLanded = isOkay && returnedFromAway
            }

            if let onlineStatus = context.snapshot.lastActionStatus {
                firedOnline = coordinator.shouldFireOnEdge(
                    AlertKey.stakeoutOnline(playerID),
                    active: onlineStatus == "Online",
                    seedOnFirstSight: true
                )
            }
        }

        let shouldAlertOkay = firedOkay && context.alertOnOkay
        let shouldAlertLanded = firedLanded && context.alertOnLanded
        let shouldAlertOnline = firedOnline && context.alertOnOnline
        let attackURL = TornLink.attack(playerID)

        // Coalesce simultaneous Landed + Okay transitions into a single actionable banner.
        if shouldAlertLanded {
            notifications.sendAlert(
                title: "Stakeout: \(context.playerName) landed",
                body: "Arrived in Torn · Click to attack",
                type: .stakeout,
                url: attackURL,
                identifier: "stakeout.\(playerID).landed"
            )
        } else if shouldAlertOkay {
            let detail: String
            switch context.previousState {
            case "Hospital":
                detail = "Left hospital · Click to attack"
            case "Jail":
                detail = "Left jail · Click to attack"
            case "Traveling", "Abroad":
                detail = "Arrived in Torn · Click to attack"
            default:
                detail = "Status is now Okay · Click to attack"
            }
            notifications.sendAlert(
                title: "Stakeout: \(context.playerName) is Okay",
                body: detail,
                type: .stakeout,
                url: attackURL,
                identifier: "stakeout.\(playerID).okay"
            )
        }

        if shouldAlertOnline {
            let statusPart = state ?? "Active"
            notifications.sendAlert(
                title: "Stakeout: \(context.playerName) is Online",
                body: "\(statusPart) · Click to attack",
                type: .stakeout,
                url: attackURL,
                identifier: "stakeout.\(playerID).online"
            )
        }
    }

    // MARK: - Response decoding

    nonisolated static func boundedText(_ raw: Any?, maxLength: Int = WatchlistItem.maximumNameLength) -> String? {
        guard let text = raw as? String else { return nil }
        let cleaned = String(
            text.strippedHTMLAndDecodedEntities
                .sanitizedForDisplay(limit: maxLength)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(maxLength)
        )
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Decodes Torn v2 `/v2/user/{id}/profile` (`{"profile": { ... }}`) as well as
    /// top-level v1-style user profile responses.
    nonisolated static func decodeProfile(_ data: Data, _ json: [String: Any]) -> StakeoutSnapshot? {
        let root = (json["profile"] as? [String: Any]) ?? json
        let name = boundedText(root["name"])
        let status = root["status"] as? [String: Any]
        let statusState = boundedText(status?["state"], maxLength: 32)
        let statusDescription = boundedText(status?["description"], maxLength: 120)
        let statusDetails = boundedText(status?["details"], maxLength: 160)

        let statusUntil: Int?
        if let rawUntil = status?["until"] as? Int {
            statusUntil = rawUntil > 0 ? rawUntil : nil
        } else if let text = status?["until"] as? String, let parsed = Int(text) {
            statusUntil = parsed > 0 ? parsed : nil
        } else {
            statusUntil = nil
        }

        let lastAction = root["last_action"] as? [String: Any]
        let lastActionStatus = boundedText(lastAction?["status"], maxLength: 32)

        // Require at least a status state or player name so an empty `{}` response is
        // treated as malformed instead of overwriting a target's status with blanks.
        guard statusState != nil || name != nil else {
            return nil
        }

        return StakeoutSnapshot(
            name: name,
            statusState: statusState,
            statusDescription: statusDescription,
            statusDetails: statusDetails,
            statusUntil: statusUntil,
            lastActionStatus: lastActionStatus
        )
    }
}
