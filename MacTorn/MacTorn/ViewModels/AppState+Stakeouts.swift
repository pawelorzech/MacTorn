import Foundation

extension AppState {
    /// Stakeout polling runs only when authenticated, not halted on a permanent key error,
    /// not paused by the user, and at least one player is being watched.
    var isStakeoutPollingEligible: Bool {
        !keyHalted && !apiKey.isEmpty && !stakeouts.targets.isEmpty && !stakeouts.config.isPaused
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
        syncStakeoutPolling()
        guard canTalkToTorn else { return }
        let identity = accountSession.identity
        Task { [weak self] in
            guard let self else { return }
            await self.checkStakeoutTarget(playerID)
            if self.accountSession.isCurrent(identity) {
                self.stakeouts.save()
            }
        }
    }

    func syncStakeoutPolling() {
        guard isStakeoutPollingEligible else {
            stopStakeoutPolling()
            return
        }
        let desiredInterval = Double(stakeouts.config.pollingIntervalSeconds)
        if !stakeoutTimer.isRunning || stakeoutTimer.interval != desiredInterval {
            installStakeoutTimer()
        }
    }

    func startStakeoutPolling() {
        guard isStakeoutPollingEligible else {
            stopStakeoutPolling()
            return
        }
        if stakeoutTimer.isRunning,
           let last = lastStakeoutFetchAt,
           time.now.timeIntervalSince(last) < Double(stakeouts.config.pollingIntervalSeconds) / 2 {
            return
        }
        stakeoutTimer.stop()
        refreshStakeouts()
        installStakeoutTimer()
    }

    func installStakeoutTimer() {
        stakeoutTimer.start(every: Double(stakeouts.config.pollingIntervalSeconds)) { [weak self] in
            self?.refreshStakeouts()
        }
    }

    func stopStakeoutPolling() {
        stakeoutTimer.stop()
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
        stakeouts.save()
    }

    /// Fetches one watched player's profile and evaluates persistent edge latches for
    /// Okay, Landed, and Online transitions.
    func checkStakeoutTarget(_ playerID: Int) async {
        if let context = await fetchStakeoutTarget(playerID) {
            evaluateStakeoutTransitions(for: context)
        }
    }

    private func fetchStakeoutTarget(_ playerID: Int) async -> StakeoutTransitionContext? {
        switch await requester.fetch("user.stakeout", parameter: playerID, decode: StakeoutService.decodeProfile) {
        case .loaded(let snapshot):
            return stakeouts.apply(snapshot, to: playerID, at: time.now)
        case .failed(let failure):
            stakeouts.setError(failure.userMessage, for: playerID)
            return nil
        case .skipped(let denial?):
            stakeouts.setError(denial.userExplanation, for: playerID)
            return nil
        case .skipped(nil), .nothingToServe, .superseded:
            return nil
        }
    }

    /// Evaluates rising-edge latches (`seedOnFirstSight: true`) for a freshly observed target
    /// snapshot. First fetches and stale post-restart observations seed silently without firing.
    func evaluateStakeoutTransitions(for context: StakeoutTransitionContext) {
        let playerID = context.playerID
        let state = context.snapshot.statusState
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

            if let onlineStatus = context.snapshot.lastActionStatus {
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
