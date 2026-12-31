import Foundation

extension AppState {
    /// Stakeout polling runs only when authenticated, not halted on a permanent key error,
    /// not paused by the user, and at least one player is being watched.
    var isStakeoutPollingEligible: Bool {
        polling.isStakeoutPollingEligible
    }

    @discardableResult
    func addStakeout(input: String, initialName: String? = nil) -> StakeoutService.AddResult {
        let result = stakeouts.add(input: input, initialName: initialName)
        if case .added(let playerID) = result {
            fetchNewlyAddedStakeout(playerID: playerID)
        }
        return result
    }

    @discardableResult
    func addStakeout(playerID: Int, name: String? = nil) -> StakeoutService.AddResult {
        let result = stakeouts.add(playerID: playerID, name: name)
        if case .added(let addedID) = result {
            fetchNewlyAddedStakeout(playerID: addedID)
        }
        return result
    }

    private func fetchNewlyAddedStakeout(playerID: Int) {
        fetchNewlyAddedStakeouts(playerIDs: [playerID])
    }

    private func fetchNewlyAddedStakeouts(playerIDs: [Int]) {
        guard !playerIDs.isEmpty else { return }
        syncStakeoutPolling()
        guard canTalkToTorn else { return }
        let identity = accountSession.identity
        Task { [weak self] in
            guard let self else { return }
            let collector = StakeoutTransitionCollector()
            await ConcurrencyLimiter.run(playerIDs, limit: 3) { [weak self] playerID in
                guard let self else { return }
                if let context = await self.fetchStakeoutTarget(playerID) {
                    await collector.append(context)
                }
            }
            guard !Task.isCancelled, self.accountSession.isCurrent(identity) else { return }
            if !collector.contexts.isEmpty {
                self.notificationCoordinator.batched {
                    for context in collector.contexts {
                        self.evaluateStakeoutTransitions(for: context)
                    }
                }
            }
            self.stakeouts.saveTargetsIfDirty()
        }
    }

    /// Fetches the user's native Torn target list (`v2/user/list?cat=Targets`) and builds an
    /// inline merge preview. Keys lacking the `list` capability are skipped cleanly via `TornEndpointGate`.
    func importTornTargets() async {
        guard !stakeouts.isSyncingTargets else { return }
        guard canTalkToTorn else {
            stakeouts.syncErrorMessage = "Connect a valid Torn API key while online to import Torn targets."
            return
        }

        let identity = accountSession.identity
        let syncToken = stakeouts.beginSync()
        defer { stakeouts.endSync(syncToken) }

        let result = await requester.fetch("user.targets", decode: StakeoutService.decodeTornTargetList)
        guard !Task.isCancelled, accountSession.isCurrent(identity) else { return }

        switch result {
        case .loaded(let imported):
            stakeouts.pendingExportPreview = nil
            let preview = stakeouts.previewImport(imported, source: .torn, accountIdentity: identity)
            if !preview.hasChanges && preview.skippedCount == 0 {
                stakeouts.pendingImportPreview = nil
                stakeouts.syncStatusMessage = imported.isEmpty
                    ? "Your Torn target list is empty."
                    : "All Torn targets are already in Stakeouts."
            } else {
                stakeouts.pendingImportPreview = preview
            }
        case .nothingToServe:
            stakeouts.pendingImportPreview = nil
            stakeouts.pendingExportPreview = nil
            stakeouts.syncStatusMessage = "Your Torn target list is empty."
        case .skipped(let denial):
            stakeouts.syncErrorMessage = denial?.userExplanation ?? "Torn target import is unavailable for this key."
        case .failed(let failure):
            stakeouts.syncErrorMessage = failure.userMessage
        case .superseded:
            break
        }
    }

    /// Fetches targets and notes from YATA on demand and builds an inline merge preview.
    /// Requires explicit prior user consent (`stakeouts.yataSyncConsentGranted`).
    func importYATATargets() async {
        guard !stakeouts.isSyncingTargets else { return }
        guard stakeouts.yataSyncConsentGranted else {
            stakeouts.syncErrorMessage = "Confirm YATA sync consent before sending your API key to yata.yt."
            return
        }
        guard canTalkToTorn else {
            stakeouts.syncErrorMessage = "Connect a valid Torn API key while online to sync with YATA."
            return
        }

        let identity = accountSession.identity
        let key = accountSession.apiKey
        let syncToken = stakeouts.beginSync()
        defer { stakeouts.endSync(syncToken) }

        let service = YATATargetSyncService(session: requester.session)
        let result = await service.importTargets(apiKey: key)
        guard !Task.isCancelled, accountSession.isCurrent(identity) else { return }

        switch result {
        case .loaded(let imported):
            stakeouts.pendingExportPreview = nil
            let preview = stakeouts.previewImport(imported, source: .yata, accountIdentity: identity)
            if !preview.hasChanges && preview.skippedCount == 0 {
                stakeouts.pendingImportPreview = nil
                stakeouts.syncStatusMessage = imported.isEmpty
                    ? "No targets found in YATA."
                    : "Stakeouts are already up to date with YATA."
            } else {
                stakeouts.pendingImportPreview = preview
            }
        case .failed(let message):
            stakeouts.syncErrorMessage = message
        }
    }

    /// Fetches current YATA targets and builds an inline export preview showing new targets,
    /// safe note additions, and any conflicting remote notes before writing to YATA.
    /// Requires explicit prior user consent (`stakeouts.yataSyncConsentGranted`).
    func exportYATATargets() async {
        guard !stakeouts.isSyncingTargets else { return }
        guard stakeouts.yataSyncConsentGranted else {
            stakeouts.syncErrorMessage = "Confirm YATA sync consent before sending your API key to yata.yt."
            return
        }
        guard canTalkToTorn else {
            stakeouts.syncErrorMessage = "Connect a valid Torn API key while online to sync with YATA."
            return
        }
        guard !stakeouts.targets.isEmpty else {
            stakeouts.syncStatusMessage = "No stakeout targets to export."
            return
        }

        let identity = accountSession.identity
        let key = accountSession.apiKey
        let syncToken = stakeouts.beginSync()
        defer { stakeouts.endSync(syncToken) }

        let service = YATATargetSyncService(session: requester.session)
        let result = await service.importTargets(apiKey: key)
        guard !Task.isCancelled, accountSession.isCurrent(identity) else { return }

        switch result {
        case .loaded(let remoteTargets):
            stakeouts.pendingImportPreview = nil
            let preview = stakeouts.previewYATAExport(
                remoteTargets: remoteTargets,
                accountIdentity: identity
            )
            if !preview.hasChanges {
                stakeouts.pendingExportPreview = nil
                stakeouts.syncStatusMessage = "YATA is already up to date with your Stakeouts."
            } else {
                stakeouts.pendingExportPreview = preview
            }
        case .failed(let message):
            stakeouts.syncErrorMessage = message
        }
    }

    /// Applies the active YATA export preview. Conflicting remote notes are skipped unless
    /// `overwriteConflicts` is explicitly `true`, and existing remote colors are preserved.
    func applyPendingYATAExport(overwriteConflicts: Bool = false) async {
        guard !stakeouts.isSyncingTargets else { return }
        guard let preview = stakeouts.pendingExportPreview else { return }
        guard stakeouts.yataSyncConsentGranted else {
            stakeouts.syncErrorMessage = "Confirm YATA sync consent before sending your API key to yata.yt."
            return
        }
        guard let previewIdentity = preview.accountIdentity,
              accountSession.isCurrent(previewIdentity) else {
            stakeouts.pendingExportPreview = nil
            stakeouts.syncErrorMessage = "Account changed since this export preview was loaded. Please export again."
            return
        }
        guard stakeouts.currentLocalSnapshot() == preview.localSnapshot else {
            stakeouts.pendingExportPreview = nil
            stakeouts.syncErrorMessage = "Stakeouts changed since this export preview was loaded. Export again to review updated changes."
            return
        }
        guard canTalkToTorn else {
            stakeouts.syncErrorMessage = "Connect a valid Torn API key while online to sync with YATA."
            return
        }

        let itemsToExport = preview.exportPayloadTargets(overwriteConflicts: overwriteConflicts)
        guard !itemsToExport.isEmpty else {
            stakeouts.pendingExportPreview = nil
            let conflictCount = preview.conflicts.count
            stakeouts.syncStatusMessage = "Skipped \(conflictCount) conflicting YATA \(conflictCount == 1 ? "note" : "notes"). No targets exported."
            return
        }

        let key = accountSession.apiKey
        let syncToken = stakeouts.beginSync()
        defer { stakeouts.endSync(syncToken) }

        let service = YATATargetSyncService(session: requester.session)
        let result = await service.exportTargets(itemsToExport, apiKey: key)
        guard !Task.isCancelled, accountSession.isCurrent(previewIdentity) else { return }

        switch result {
        case .exported(let count, _):
            stakeouts.pendingExportPreview = nil
            stakeouts.markSynced(playerIDs: Set(itemsToExport.map(\.id)), at: time.now)
            let skippedConflicts = overwriteConflicts ? 0 : preview.conflicts.count
            if skippedConflicts > 0 {
                stakeouts.syncStatusMessage = "Exported \(count) \(count == 1 ? "target" : "targets") to YATA (skipped \(skippedConflicts) conflicting \(skippedConflicts == 1 ? "note" : "notes"))."
            } else {
                stakeouts.syncStatusMessage = "Exported \(count) \(count == 1 ? "target" : "targets") to YATA."
            }
        case .failed(let message):
            stakeouts.pendingExportPreview = nil
            stakeouts.syncErrorMessage = message
        }
    }

    func cancelPendingYATAExport() {
        stakeouts.pendingExportPreview = nil
    }

    /// Applies the active inline sync preview, persists changes, and polls newly added player IDs.
    @discardableResult
    func applyPendingStakeoutImport() -> StakeoutImportApplyResult? {
        guard let preview = stakeouts.pendingImportPreview else { return nil }
        guard let previewIdentity = preview.accountIdentity,
              accountSession.isCurrent(previewIdentity) else {
            stakeouts.pendingImportPreview = nil
            stakeouts.syncErrorMessage = "Account changed since this sync preview was loaded. Please sync again."
            return nil
        }
        guard stakeouts.currentLocalSnapshot() == preview.localSnapshot else {
            stakeouts.pendingImportPreview = nil
            stakeouts.syncErrorMessage = "Stakeouts changed since this preview was loaded. Sync again to review updated changes."
            return nil
        }

        let result = stakeouts.applyImport(preview.candidates, source: preview.source, at: time.now)
        stakeouts.pendingImportPreview = nil

        var parts: [String] = []
        if !result.addedIDs.isEmpty {
            parts.append("added \(result.addedIDs.count)")
        }
        if result.updatedCount > 0 {
            parts.append("updated \(result.updatedCount) \(result.updatedCount == 1 ? "note" : "notes")")
        }
        if result.skippedCount > 0 {
            parts.append("skipped \(result.skippedCount) over cap")
        }
        if !parts.isEmpty {
            stakeouts.syncStatusMessage = "\(preview.source.displayName) sync applied: \(parts.joined(separator: ", "))."
        }

        if !result.addedIDs.isEmpty {
            fetchNewlyAddedStakeouts(playerIDs: result.addedIDs)
        }
        return result
    }

    func cancelPendingStakeoutImport() {
        stakeouts.pendingImportPreview = nil
    }

    func syncStakeoutPolling() {
        polling.syncStakeoutPolling()
    }

    func startStakeoutPolling() {
        polling.startStakeoutPolling()
    }

    func installStakeoutTimer() {
        polling.installStakeoutTimer()
    }

    func stopStakeoutPolling() {
        polling.stopStakeoutPolling()
    }

    /// Unpauses stakeout polling and triggers an immediate refresh so stale targets update right away.
    func resumeStakeouts() {
        stakeouts.setPaused(false)
        refreshStakeouts()
    }

    /// Enables both global and stakeout alerts in a single preference update.
    func enableStakeoutAlerts() {
        var prefs = alertPreferences
        prefs.masterEnabled = true
        prefs.stakeoutEnabled = true
        alertPreferences = prefs
    }

    func refreshStakeouts() {
        guard canTalkToTorn, !stakeouts.targets.isEmpty else {
            if stakeouts.targets.isEmpty {
                stopStakeoutPolling()
            }
            return
        }
        accountSession.startTask(.stakeouts) {
            await self.fetchStakeoutUpdates()
        }
    }

    func fetchStakeoutUpdates() async {
        guard canTalkToTorn else { return }
        let playerIDs = stakeouts.targets.map(\.id)
        guard !playerIDs.isEmpty else {
            stopStakeoutPolling()
            return
        }
        let identity = accountSession.identity
        let collector = StakeoutTransitionCollector()
        await ConcurrencyLimiter.run(playerIDs, limit: 3) { [weak self] playerID in
            guard let self else { return }
            if let context = await self.fetchStakeoutTarget(playerID) {
                await collector.append(context)
            }
        }
        guard !Task.isCancelled, accountSession.isCurrent(identity) else { return }
        if !collector.contexts.isEmpty {
            notificationCoordinator.batched {
                for context in collector.contexts {
                    evaluateStakeoutTransitions(for: context)
                }
            }
        }
        lastStakeoutFetchAt = time.now
        stakeouts.saveTargetsIfDirty()
    }

    /// Fetches one watched player's profile and evaluates persistent edge latches for
    /// Okay, Landed, and Online transitions.
    func checkStakeoutTarget(_ playerID: Int) async {
        if let context = await fetchStakeoutTarget(playerID) {
            evaluateStakeoutTransitions(for: context)
        }
    }

    private func fetchStakeoutTarget(_ playerID: Int) async -> StakeoutTransitionContext? {
        let result = await requester.fetch("user.stakeout", parameter: playerID, decode: StakeoutService.decodeProfile)
        switch result {
        case .loaded(let snapshot):
            return stakeouts.apply(snapshot, to: playerID, at: time.now)
        default:
            if let message = result.userErrorMessage {
                stakeouts.setError(message, for: playerID)
            }
            return nil
        }
    }

    /// Evaluates rising-edge latches (`seedOnFirstSight: true`) for a freshly observed target
    /// snapshot. First fetches and stale post-restart observations seed silently without firing.
    func evaluateStakeoutTransitions(for context: StakeoutTransitionContext) {
        let playerID = context.playerID
        let state = context.snapshot.status.state
        let isOkay = state == "Okay"
        let isAwayFromTorn = state == "Traveling" || state == "Abroad"

        var firedOkay = false
        var firedLanded = false
        var firedOnline = false

        notificationCoordinator.batched {
            if state != nil {
                firedOkay = notificationCoordinator.shouldFireOnEdge(
                    AlertKey.stakeoutOkay(playerID),
                    active: isOkay,
                    seedOnFirstSight: true
                )

                // Landed only fires on a direct away-from-Torn (Traveling/Abroad) -> Okay
                // transition. Any known non-away status (e.g. Hospital or Jail in Torn)
                // latches the key as non-away without alerting, so a later release to Okay
                // emits the expected Okay/release alert instead of a false landing.
                let returnedFromAway = notificationCoordinator.shouldFireOnEdge(
                    AlertKey.stakeoutLanded(playerID),
                    active: !isAwayFromTorn,
                    seedOnFirstSight: true
                )
                firedLanded = isOkay && returnedFromAway
            }

            if let onlineStatus = context.snapshot.status.lastActionStatus {
                firedOnline = notificationCoordinator.shouldFireOnEdge(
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
            sendAlert(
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
            sendAlert(
                title: "Stakeout: \(context.playerName) is Okay",
                body: detail,
                type: .stakeout,
                url: attackURL,
                identifier: "stakeout.\(playerID).okay"
            )
        }

        if shouldAlertOnline {
            let statusPart = state ?? "Active"
            sendAlert(
                title: "Stakeout: \(context.playerName) is Online",
                body: "\(statusPart) · Click to attack",
                type: .stakeout,
                url: attackURL,
                identifier: "stakeout.\(playerID).online"
            )
        }
    }
}

@MainActor
private final class StakeoutTransitionCollector {
    private(set) var contexts: [StakeoutTransitionContext] = []

    func append(_ context: StakeoutTransitionContext) {
        contexts.append(context)
    }
}
