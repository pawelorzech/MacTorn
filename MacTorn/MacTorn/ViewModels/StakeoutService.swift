import Foundation
import Observation

/// Parsed subset of another player's `/v2/user/{id}/profile` (or v1 fallback) response.
struct StakeoutSnapshot: Equatable, Sendable {
    let name: String?
    let status: TornPlayerStatus

    init(name: String?, status: TornPlayerStatus = TornPlayerStatus()) {
        self.name = name
        self.status = status
    }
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

/// Single target change shown inside an inline sync merge preview.
struct StakeoutImportPreviewItem: Identifiable, Equatable, Sendable {
    enum Change: Equatable, Sendable {
        case added
        case noteUpdated
    }

    let id: Int
    let name: String
    let note: String?
    let change: Change
}

/// Snapshot of local target IDs and notes captured when building a sync preview,
/// used to detect edits or removals made before Apply.
struct StakeoutLocalTargetSnapshot: Equatable, Sendable {
    let id: Int
    let note: String?
}

/// Diff preview calculated before applying a Torn or YATA target import.
struct StakeoutImportPreview: Equatable, Sendable {
    let source: StakeoutSource
    let accountIdentity: AccountIdentity?
    let localSnapshot: [StakeoutLocalTargetSnapshot]
    let candidates: [ImportedStakeoutTarget]
    let added: [StakeoutImportPreviewItem]
    let updated: [StakeoutImportPreviewItem]
    let skippedOverLimit: Int
    let unchangedCount: Int
    let resultingTotalCount: Int

    var hasChanges: Bool { !added.isEmpty || !updated.isEmpty }
    var skippedCount: Int { skippedOverLimit }
    var allChangeItems: [StakeoutImportPreviewItem] { added + updated }
}

/// Single non-conflicting change shown inside an inline YATA export preview.
struct StakeoutExportPreviewItem: Identifiable, Equatable, Sendable {
    enum Change: Equatable, Sendable {
        case newTarget
        case noteAdded
    }

    let id: Int
    let name: String
    let note: String?
    let preservedColor: Int?
    let change: Change
}

/// Conflicting target note detected before exporting local targets to YATA.
struct StakeoutExportConflictItem: Identifiable, Equatable, Sendable {
    let id: Int
    let name: String
    let localNote: String
    let remoteNote: String
    let preservedColor: Int?
}

/// Diff preview calculated before pushing local targets and notes to YATA.
struct StakeoutExportPreview: Equatable, Sendable {
    let accountIdentity: AccountIdentity?
    let localSnapshot: [StakeoutLocalTargetSnapshot]
    let newTargets: [StakeoutExportPreviewItem]
    let noteAdditions: [StakeoutExportPreviewItem]
    let conflicts: [StakeoutExportConflictItem]
    let unchangedCount: Int

    var hasChanges: Bool { !newTargets.isEmpty || !noteAdditions.isEmpty || !conflicts.isEmpty }
    var hasNonConflictChanges: Bool { !newTargets.isEmpty || !noteAdditions.isEmpty }
    var hasConflicts: Bool { !conflicts.isEmpty }

    func exportPayloadTargets(overwriteConflicts: Bool) -> [YATAExportTarget] {
        var items: [YATAExportTarget] = []
        items.reserveCapacity(newTargets.count + noteAdditions.count + (overwriteConflicts ? conflicts.count : 0))
        for item in newTargets {
            items.append(YATAExportTarget(id: item.id, note: item.note, color: nil))
        }
        for item in noteAdditions {
            items.append(YATAExportTarget(id: item.id, note: item.note, color: item.preservedColor))
        }
        if overwriteConflicts {
            for conflict in conflicts {
                items.append(YATAExportTarget(
                    id: conflict.id,
                    note: conflict.localNote,
                    color: conflict.preservedColor
                ))
            }
        }
        return items
    }
}

/// Outcome of applying an imported target list into `StakeoutService`.
struct StakeoutImportApplyResult: Equatable, Sendable {
    let addedIDs: [Int]
    let updatedCount: Int
    let skippedCount: Int
}

/// Owns player-stakeout state, config, persistence, input parsing, and response decoding.
/// Poll timers, bounded fan-out, account cancellation, budgets, and notifications stay in `AppState`.
@MainActor
@Observable
final class StakeoutService: AccountResettable {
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

    /// Inline merge preview waiting for user confirmation in `AttacksView`.
    var pendingImportPreview: StakeoutImportPreview?
    /// Inline YATA export preview waiting for user confirmation in `AttacksView`.
    var pendingExportPreview: StakeoutExportPreview?
    /// True while a Torn list import or YATA import/export request is in flight.
    var isSyncingTargets: Bool = false
    /// Non-error sync completion feedback shown inline in `AttacksView`.
    var syncStatusMessage: String?
    /// Sync error feedback shown inline in `AttacksView`.
    var syncErrorMessage: String?
    /// Explicit opt-in consent before sending the user's Torn API key to `yata.yt`.
    private(set) var yataSyncConsentGranted: Bool

    /// AppState re-syncs the stakeout poll timer when cadence, pause state, or target count changes.
    @ObservationIgnored var onConfigChanged: () -> Void = {}
    @ObservationIgnored var onTargetsChanged: () -> Void = {}
    @ObservationIgnored private(set) var targetsHydrationGeneration: UInt = 0
    @ObservationIgnored private(set) var configHydrationGeneration: UInt = 0
    @ObservationIgnored private var isApplyingHydration = false
    @ObservationIgnored private var activeSyncToken: UUID?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var storedTargets = PersistedList<StakeoutTarget>(key: "stakeoutTargets")
    @ObservationIgnored private var targetsDirty = false
    @ObservationIgnored private var lastPersistedConfig: StakeoutConfig?
    @ObservationIgnored private let configEncoder = JSONEncoder()
    private static let configKey = "stakeoutConfig"
    private static let yataConsentKey = "stakeoutYATASyncConsentGranted"

    init(defaults: UserDefaults) {
        self.defaults = defaults
        self.yataSyncConsentGranted = defaults.bool(forKey: Self.yataConsentKey)
    }

    func grantYATASyncConsent() {
        yataSyncConsentGranted = true
        defaults.set(true, forKey: Self.yataConsentKey)
    }

    func clearSyncFeedback() {
        syncStatusMessage = nil
        syncErrorMessage = nil
    }

    func beginSync() -> UUID {
        let token = UUID()
        activeSyncToken = token
        isSyncingTargets = true
        clearSyncFeedback()
        return token
    }

    func endSync(_ token: UUID) {
        guard activeSyncToken == token else { return }
        activeSyncToken = nil
        isSyncingTargets = false
    }

    func resetForAccountChange() {
        activeSyncToken = nil
        isSyncingTargets = false
        pendingImportPreview = nil
        pendingExportPreview = nil
        clearSyncFeedback()
    }

    func currentLocalSnapshot() -> [StakeoutLocalTargetSnapshot] {
        targets.map { StakeoutLocalTargetSnapshot(id: $0.id, note: $0.note) }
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
        targets.append(StakeoutTarget(id: playerID, name: displayName, source: .manual))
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

    func updateNote(_ note: String?, for playerID: Int) {
        guard let index = targets.firstIndex(where: { $0.id == playerID }) else { return }
        let normalized = StakeoutTarget.normalizedNote(note)
        guard targets[index].note != normalized else { return }
        targets[index].note = normalized
        allowPersistenceAfterUserEdit()
        saveTargets()
    }

    func previewImport(
        _ incoming: [ImportedStakeoutTarget],
        source: StakeoutSource,
        accountIdentity: AccountIdentity? = nil
    ) -> StakeoutImportPreview {
        let snapshot = currentLocalSnapshot()
        let deduplicated = Self.deduplicatedCandidates(incoming)
        let existingByID = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0) })
        var remainingSlots = max(0, StakeoutConfig.maxTargets - targets.count)

        var added: [StakeoutImportPreviewItem] = []
        var updated: [StakeoutImportPreviewItem] = []
        var skippedOverLimit = 0
        var unchangedCount = 0

        for candidate in deduplicated {
            if let existing = existingByID[candidate.id] {
                if let incomingNote = candidate.note, incomingNote != existing.note {
                    updated.append(StakeoutImportPreviewItem(
                        id: existing.id,
                        name: existing.name,
                        note: incomingNote,
                        change: .noteUpdated
                    ))
                } else {
                    unchangedCount += 1
                }
            } else if remainingSlots > 0 {
                remainingSlots -= 1
                let name = candidate.name ?? "Player #\(candidate.id)"
                added.append(StakeoutImportPreviewItem(
                    id: candidate.id,
                    name: name,
                    note: candidate.note,
                    change: .added
                ))
            } else {
                skippedOverLimit += 1
            }
        }

        return StakeoutImportPreview(
            source: source,
            accountIdentity: accountIdentity,
            localSnapshot: snapshot,
            candidates: deduplicated,
            added: added,
            updated: updated,
            skippedOverLimit: skippedOverLimit,
            unchangedCount: unchangedCount,
            resultingTotalCount: targets.count + added.count
        )
    }

    func previewYATAExport(
        remoteTargets: [ImportedStakeoutTarget],
        accountIdentity: AccountIdentity? = nil
    ) -> StakeoutExportPreview {
        let snapshot = currentLocalSnapshot()
        let remoteByID = Dictionary(
            Self.deduplicatedCandidates(remoteTargets).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var newTargets: [StakeoutExportPreviewItem] = []
        var noteAdditions: [StakeoutExportPreviewItem] = []
        var conflicts: [StakeoutExportConflictItem] = []
        var unchangedCount = 0

        for target in targets where target.id > 0 {
            let localNote = StakeoutTarget.normalizedNote(target.note)
            guard let remote = remoteByID[target.id] else {
                newTargets.append(StakeoutExportPreviewItem(
                    id: target.id,
                    name: target.name,
                    note: localNote,
                    preservedColor: nil,
                    change: .newTarget
                ))
                continue
            }

            let remoteNote = StakeoutTarget.normalizedNote(remote.note)
            guard let localNote else {
                // Omitted local note: do not send empty string or overwrite remote note/color.
                unchangedCount += 1
                continue
            }

            if localNote == remoteNote {
                unchangedCount += 1
            } else if let remoteNote {
                conflicts.append(StakeoutExportConflictItem(
                    id: target.id,
                    name: target.name,
                    localNote: localNote,
                    remoteNote: remoteNote,
                    preservedColor: remote.color
                ))
            } else {
                noteAdditions.append(StakeoutExportPreviewItem(
                    id: target.id,
                    name: target.name,
                    note: localNote,
                    preservedColor: remote.color,
                    change: .noteAdded
                ))
            }
        }

        return StakeoutExportPreview(
            accountIdentity: accountIdentity,
            localSnapshot: snapshot,
            newTargets: newTargets,
            noteAdditions: noteAdditions,
            conflicts: conflicts,
            unchangedCount: unchangedCount
        )
    }

    @discardableResult
    func applyImport(
        _ incoming: [ImportedStakeoutTarget],
        source: StakeoutSource,
        at now: Date = Date()
    ) -> StakeoutImportApplyResult {
        let deduplicated = Self.deduplicatedCandidates(incoming)
        var indexByID = Dictionary(uniqueKeysWithValues: targets.enumerated().map { ($0.element.id, $0.offset) })
        var remainingSlots = max(0, StakeoutConfig.maxTargets - targets.count)

        var addedIDs: [Int] = []
        var updatedCount = 0
        var skippedOverLimit = 0

        for candidate in deduplicated {
            if let index = indexByID[candidate.id] {
                var didUpdate = false
                if let incomingNote = candidate.note, incomingNote != targets[index].note {
                    targets[index].note = incomingNote
                    targets[index].lastSyncedAt = now
                    didUpdate = true
                }
                if let incomingName = candidate.name,
                   (targets[index].name == "Loading..." || targets[index].name == "Player #\(candidate.id)") {
                    targets[index].name = incomingName
                    didUpdate = true
                }
                if didUpdate {
                    updatedCount += 1
                }
            } else if remainingSlots > 0 {
                remainingSlots -= 1
                let displayName = candidate.name ?? "Loading..."
                let target = StakeoutTarget(
                    id: candidate.id,
                    name: displayName,
                    note: candidate.note,
                    source: source,
                    lastSyncedAt: now
                )
                indexByID[candidate.id] = targets.count
                targets.append(target)
                addedIDs.append(candidate.id)
            } else {
                skippedOverLimit += 1
            }
        }

        if !addedIDs.isEmpty || updatedCount > 0 {
            allowPersistenceAfterUserEdit()
            saveTargets()
        }
        if !addedIDs.isEmpty {
            onTargetsChanged()
        }

        return StakeoutImportApplyResult(
            addedIDs: addedIDs,
            updatedCount: updatedCount,
            skippedCount: skippedOverLimit
        )
    }

    func markSynced(playerIDs: Set<Int>, at now: Date = Date()) {
        guard !playerIDs.isEmpty else { return }
        var changed = false
        for index in targets.indices where playerIDs.contains(targets[index].id) {
            targets[index].lastSyncedAt = now
            changed = true
        }
        if changed {
            allowPersistenceAfterUserEdit()
            saveTargets()
        }
    }

    private static func deduplicatedCandidates(_ incoming: [ImportedStakeoutTarget]) -> [ImportedStakeoutTarget] {
        var seen = Set<Int>()
        var result: [ImportedStakeoutTarget] = []
        result.reserveCapacity(incoming.count)
        for item in incoming {
            guard item.id > 0, seen.insert(item.id).inserted else { continue }
            result.append(item)
        }
        return result
    }

    func apply(_ snapshot: StakeoutSnapshot, to playerID: Int, at now: Date = Date()) -> StakeoutTransitionContext? {
        guard let index = targets.firstIndex(where: { $0.id == playerID }) else { return nil }
        let previous = targets[index]
        let previousState = previous.status.state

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

    /// Decodes Torn v2 `/v2/user/list?cat=Targets` responses (`{"list": [{"id": ..., "name": ...}]}`).
    /// Also tolerates dictionary-keyed `list` maps for resilience.
    nonisolated static func decodeTornTargetList(_ data: Data, _ json: [String: Any]) -> [ImportedStakeoutTarget]? {
        guard let rawList = json["list"] else { return nil }

        var parsed: [ImportedStakeoutTarget] = []
        var seen = Set<Int>()

        if let rows = rawList as? [[String: Any]] {
            for row in rows {
                guard let id = CommunityFeedSupport.parseInt(row["id"]), id > 0,
                      seen.insert(id).inserted else { continue }
                let name = row["name"] as? String
                let note = row["note"] as? String
                parsed.append(ImportedStakeoutTarget(id: id, name: name, note: note))
            }
            return parsed
        }

        if let map = rawList as? [String: Any] {
            for (key, value) in map {
                let row = value as? [String: Any]
                let id = CommunityFeedSupport.parseInt(row?["id"]) ?? Int(key.trimmingCharacters(in: .whitespacesAndNewlines))
                guard let id, id > 0, seen.insert(id).inserted else { continue }
                let name = row?["name"] as? String
                let note = row?["note"] as? String
                parsed.append(ImportedStakeoutTarget(id: id, name: name, note: note))
            }
            return parsed.sorted { $0.id < $1.id }
        }

        return nil
    }
}
