import Foundation
import Observation

/// Parsed subset of another player's `/v2/user/{id}/profile` (or v1 fallback) response.
struct StakeoutSnapshot: Equatable, Sendable {
    let name: String?
    let status: TornPlayerStatus

    init(name: String?, status: TornPlayerStatus) {
        self.name = name
        self.status = status
    }

    init(
        name: String?,
        statusState: String? = nil,
        statusDescription: String? = nil,
        statusDetails: String? = nil,
        statusUntil: Int? = nil,
        lastActionStatus: String? = nil
    ) {
        self.init(
            name: name,
            status: TornPlayerStatus(
                state: statusState,
                description: statusDescription,
                details: statusDetails,
                until: statusUntil,
                lastActionStatus: lastActionStatus
            )
        )
    }

    var statusState: String? { status.state }
    var statusDescription: String? { status.description }
    var statusDetails: String? { status.details }
    var statusUntil: Int? { status.until }
    var lastActionStatus: String? { status.lastActionStatus }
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

    var targets: [StakeoutTarget] = [] {
        didSet {
            let updatedIDs = Set(targets.map(\.id))
            if updatedIDs != watchedPlayerIDs {
                watchedPlayerIDs = updatedIDs
            }
            if !isApplyingHydration {
                targetsHydrationGeneration &+= 1
            }
        }
    }
    private(set) var watchedPlayerIDs: Set<Int> = []
    var config = StakeoutConfig() {
        didSet {
            if !isApplyingHydration {
                configHydrationGeneration &+= 1
            }
            guard config != oldValue else { return }
            onConfigChanged()
        }
    }

    /// AppState re-syncs the stakeout poll timer when cadence, pause state, or target count changes.
    @ObservationIgnored var onConfigChanged: () -> Void = {}
    @ObservationIgnored var onTargetsChanged: () -> Void = {}
    @ObservationIgnored private(set) var targetsHydrationGeneration: UInt = 0
    @ObservationIgnored private(set) var configHydrationGeneration: UInt = 0
    @ObservationIgnored private var isApplyingHydration = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var storedTargets = PersistedList<StakeoutTarget>(key: "stakeoutTargets")
    @ObservationIgnored private var targetsDirty = false
    @ObservationIgnored private var lastPersistedConfig: StakeoutConfig?
    @ObservationIgnored private let configEncoder = JSONEncoder()
    private static let configKey = "stakeoutConfig"

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func load() {
        if let saved = storedTargets.load(from: defaults) {
            targets = Array(saved.prefix(StakeoutConfig.maxTargets))
        }
        targetsDirty = false
        if let decoded = defaults.decoded(StakeoutConfig.self, forKey: Self.configKey) {
            config = decoded
            lastPersistedConfig = decoded
        } else {
            lastPersistedConfig = nil
        }
    }

    func applyHydratedTargets(
        _ result: PersistedListDecodeResult<StakeoutTarget>,
        expectedGeneration: UInt
    ) {
        guard targetsHydrationGeneration == expectedGeneration else { return }
        isApplyingHydration = true
        defer { isApplyingHydration = false }
        if let saved = storedTargets.applyDecoded(result, to: defaults) {
            targets = Array(saved.prefix(StakeoutConfig.maxTargets))
            if !targets.isEmpty {
                onTargetsChanged()
            }
        }
        targetsDirty = false
    }

    func applyHydratedConfig(
        _ result: PersistedValueDecodeResult<StakeoutConfig>,
        expectedGeneration: UInt
    ) {
        guard configHydrationGeneration == expectedGeneration else { return }
        guard case .decoded(let decoded) = result else { return }
        isApplyingHydration = true
        defer { isApplyingHydration = false }
        config = decoded
        lastPersistedConfig = decoded
    }

    func save() {
        saveTargets()
        saveConfig()
    }

    func saveTargets() {
        storedTargets.save(targets, to: defaults)
        targetsDirty = false
    }

    func saveTargetsIfDirty() {
        guard targetsDirty else { return }
        saveTargets()
    }

    func saveConfig() {
        guard lastPersistedConfig != config else { return }
        if let data = try? configEncoder.encode(config) {
            defaults.set(data, forKey: Self.configKey)
            lastPersistedConfig = config
        }
    }

    struct BackupState {
        let targets: [StakeoutTarget]
        let config: StakeoutConfig
        let targetsDirty: Bool
        let lastPersistedConfig: StakeoutConfig?
        let persistedTargets: PersistedList<StakeoutTarget>.BackupState
        let configEntry: UserDefaultsBackupEntry
    }

    func captureBackupState() -> BackupState {
        BackupState(
            targets: targets,
            config: config,
            targetsDirty: targetsDirty,
            lastPersistedConfig: lastPersistedConfig,
            persistedTargets: storedTargets.captureBackupState(from: defaults),
            configEntry: defaults.captureBackupEntry(forKey: Self.configKey)
        )
    }

    @discardableResult
    func applyPreEncodedAll(
        targets boundedTargets: [StakeoutTarget],
        targetsData: Data,
        config validatedConfig: StakeoutConfig,
        configData: Data
    ) -> Bool {
        allowPersistenceAfterUserEdit()
        targets = boundedTargets
        config = validatedConfig
        let savedTargets = storedTargets.writePreEncoded(targetsData, elements: boundedTargets, to: defaults)
        targetsDirty = false
        defaults.set(configData, forKey: Self.configKey)
        lastPersistedConfig = validatedConfig
        onTargetsChanged()
        return savedTargets && UserDefaults.backupValuesEqual(defaults.object(forKey: Self.configKey), configData)
    }

    @discardableResult
    func restoreBackupState(_ state: BackupState) -> Bool {
        isApplyingHydration = true
        targets = state.targets
        config = state.config
        isApplyingHydration = false
        targetsDirty = state.targetsDirty
        lastPersistedConfig = state.lastPersistedConfig
        let restoredTargets = storedTargets.restoreBackupState(state.persistedTargets, to: defaults)
        let restoredConfig = defaults.restoreBackupEntry(state.configEntry)
        onTargetsChanged()
        return restoredTargets && restoredConfig
    }

    @discardableResult
    func replaceAll(targets newTargets: [StakeoutTarget], config newConfig: StakeoutConfig) -> Bool {
        let boundedTargets = Array(newTargets.prefix(StakeoutConfig.maxTargets))
        var validatedConfig = newConfig
        if !StakeoutConfig.pollingIntervals.contains(validatedConfig.pollingIntervalSeconds) {
            validatedConfig.pollingIntervalSeconds = StakeoutConfig.defaultPollingInterval
        }
        guard let targetsData = try? JSONEncoder().encode(boundedTargets),
              let configData = try? configEncoder.encode(validatedConfig) else {
            return false
        }
        return applyPreEncodedAll(
            targets: boundedTargets,
            targetsData: targetsData,
            config: validatedConfig,
            configData: configData
        )
    }

    private func allowPersistenceAfterUserEdit() {
        targetsHydrationGeneration &+= 1
        storedTargets.userEdited()
    }

    func setPollingInterval(_ seconds: Int) {
        guard StakeoutConfig.pollingIntervals.contains(seconds) else { return }
        config.pollingIntervalSeconds = seconds
        saveConfig()
    }

    func setPaused(_ paused: Bool) {
        config.isPaused = paused
        saveConfig()
    }

    func isWatching(_ playerID: Int) -> Bool {
        watchedPlayerIDs.contains(playerID)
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
        if watchedPlayerIDs.contains(playerID) {
            return .duplicate(playerID)
        }
        guard targets.count < StakeoutConfig.maxTargets else {
            return .limitReached(StakeoutConfig.maxTargets)
        }
        let displayName = TornPlayerStatus.boundedText(name) ?? "Loading..."
        targets.append(StakeoutTarget(id: playerID, name: displayName))
        allowPersistenceAfterUserEdit()
        saveTargets()
        onTargetsChanged()
        return .added(playerID)
    }

    func remove(playerID: Int) {
        let before = targets.count
        targets.removeAll { $0.id == playerID }
        guard targets.count != before else { return }
        allowPersistenceAfterUserEdit()
        saveTargets()
        onTargetsChanged()
    }

    @discardableResult
    func restore(_ target: StakeoutTarget, at originalIndex: Int) -> Bool {
        guard targets.count < StakeoutConfig.maxTargets else { return false }
        guard targets.reinsert(target, at: originalIndex) else { return false }
        allowPersistenceAfterUserEdit()
        saveTargets()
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
        saveTargets()
    }

    func apply(_ snapshot: StakeoutSnapshot, to playerID: Int, at now: Date = Date()) -> StakeoutTransitionContext? {
        guard let index = targets.firstIndex(where: { $0.id == playerID }) else { return nil }
        let previous = targets[index]
        let previousState = previous.statusState

        let resolvedName: String
        if let name = snapshot.name {
            resolvedName = name
        } else if previous.name == "Loading..." {
            resolvedName = "Player #\(playerID)"
        } else {
            resolvedName = previous.name
        }

        let isFirstCheck = previous.lastChecked == nil
        let durableFieldsChanged =
            previous.name != resolvedName ||
            previous.status != snapshot.status ||
            previous.error != nil

        targets[index].name = resolvedName
        targets[index].status = snapshot.status
        targets[index].lastChecked = now
        targets[index].error = nil

        if isFirstCheck || durableFieldsChanged {
            targetsDirty = true
        }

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
        var changed = false
        if targets[index].error != error {
            targets[index].error = error
            changed = true
        }
        if targets[index].lastChecked == nil, targets[index].name == "Loading..." {
            targets[index].name = "Player #\(playerID)"
            changed = true
        }
        if changed {
            targetsDirty = true
        }
    }

    // MARK: - Response decoding

    /// Decodes Torn v2 `/v2/user/{id}/profile` (`{"profile": { ... }}`) as well as
    /// top-level v1-style user profile responses.
    nonisolated static func decodeProfile(_ data: Data, _ json: [String: Any]) -> StakeoutSnapshot? {
        let root = (json["profile"] as? [String: Any]) ?? json
        let name = TornPlayerStatus.boundedText(root["name"])
        let status = TornPlayerStatus.decode(from: root)

        // Require at least a status state or player name so an empty `{}` response is
        // treated as malformed instead of overwriting a target's status with blanks.
        guard status.state != nil || name != nil else {
            return nil
        }

        return StakeoutSnapshot(name: name, status: status)
    }
}
