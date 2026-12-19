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
            fetchSingleStakeoutTarget(playerID: playerID)
        }
        return result
    }

    @discardableResult
    func addStakeout(playerID: Int, name: String? = nil) -> StakeoutService.AddResult {
        let result = stakeouts.add(playerID: playerID, name: name)
        if case .added(let addedID) = result {
            fetchSingleStakeoutTarget(playerID: addedID)
        }
        return result
    }

    @discardableResult
    func restoreStakeout(_ target: StakeoutTarget, at originalIndex: Int) -> Bool {
        guard stakeouts.restore(target, at: originalIndex) else { return false }
        fetchSingleStakeoutTarget(playerID: target.id)
        return true
    }

    private func fetchSingleStakeoutTarget(playerID: Int) {
        syncStakeoutPolling()
        guard canTalkToTorn, !stakeouts.config.isPaused else { return }
        let identity = accountSession.identity
        let stopGeneration = stakeoutStopGeneration
        let targetGeneration = nextStakeoutTargetGeneration(for: playerID)
        stakeoutSingleTargetTasks[playerID]?.cancel()
        stakeoutSingleTargetTasks[playerID] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.stakeoutTargetGenerations[playerID] == targetGeneration {
                    self.stakeoutSingleTargetTasks.removeValue(forKey: playerID)
                }
            }
            let updated = await self.checkStakeoutTarget(
                playerID,
                expectedIdentity: identity,
                expectedStopGeneration: stopGeneration,
                targetGeneration: targetGeneration
            )
            guard updated,
                  !Task.isCancelled,
                  self.accountSession.isCurrent(identity),
                  self.stakeoutStopGeneration == stopGeneration,
                  self.stakeoutTargetGenerations[playerID] == targetGeneration,
                  !self.stakeouts.config.isPaused else { return }
            self.stakeouts.save()
        }
    }

    func handleStakeoutConfigChanged(from oldConfig: StakeoutConfig, to newConfig: StakeoutConfig) {
        syncStakeoutPolling()
        if oldConfig.isPaused && !newConfig.isPaused && isStakeoutPollingEligible {
            refreshStakeouts()
        }
    }

    func cancelStakeoutFetch(for playerID: Int) {
        stakeoutTargetGenerations[playerID, default: 0] &+= 1
        stakeoutSingleTargetTasks.removeValue(forKey: playerID)?.cancel()
    }

    private func nextStakeoutTargetGeneration(for playerID: Int) -> UInt {
        let next = stakeoutTargetGenerations[playerID, default: 0] &+ 1
        stakeoutTargetGenerations[playerID] = next
        return next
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
        stakeoutStopGeneration &+= 1
        accountSession.cancelTask(.stakeouts)
        for task in stakeoutSingleTargetTasks.values {
            task.cancel()
        }
        stakeoutSingleTargetTasks.removeAll(keepingCapacity: true)
    }

    func refreshStakeouts() {
        guard canTalkToTorn, !stakeouts.targets.isEmpty, !stakeouts.config.isPaused else {
            if stakeouts.targets.isEmpty || stakeouts.config.isPaused {
                stopStakeoutPolling()
            }
            return
        }
        for task in stakeoutSingleTargetTasks.values {
            task.cancel()
        }
        stakeoutSingleTargetTasks.removeAll(keepingCapacity: true)
        accountSession.startTask(.stakeouts) {
            await self.fetchStakeoutUpdates()
        }
    }

    private func fetchStakeoutUpdates() async {
        guard !Task.isCancelled, canTalkToTorn, !stakeouts.config.isPaused else { return }
        let playerIDs = stakeouts.targets.map(\.id)
        guard !playerIDs.isEmpty else {
            stopStakeoutPolling()
            return
        }
        let identity = accountSession.identity
        let stopGeneration = stakeoutStopGeneration
        await BoundedTaskQueue.run(playerIDs, limit: 3) { [weak self] playerID in
            await self?.checkStakeoutTarget(
                playerID,
                expectedIdentity: identity,
                expectedStopGeneration: stopGeneration
            )
        }
        guard !Task.isCancelled,
              accountSession.isCurrent(identity),
              stakeoutStopGeneration == stopGeneration,
              canTalkToTorn,
              !stakeouts.config.isPaused else { return }
        lastStakeoutFetchAt = time.now
        stakeouts.save()
    }

    /// Fetches one watched player's profile and evaluates persistent edge latches for
    /// Okay, Landed, and Online transitions.
    @discardableResult
    func checkStakeoutTarget(
        _ playerID: Int,
        expectedIdentity: AccountIdentity? = nil,
        expectedStopGeneration: UInt? = nil,
        targetGeneration: UInt? = nil
    ) async -> Bool {
        guard !Task.isCancelled, canTalkToTorn, !stakeouts.config.isPaused else { return false }
        let identity = expectedIdentity ?? accountSession.identity
        let stopGeneration = expectedStopGeneration ?? stakeoutStopGeneration
        guard accountSession.isCurrent(identity), stakeoutStopGeneration == stopGeneration else {
            return false
        }
        let generation = targetGeneration ?? nextStakeoutTargetGeneration(for: playerID)

        let result = await requester.fetch(
            "user.stakeout",
            parameter: playerID,
            decode: StakeoutService.decodeProfile
        )

        guard !Task.isCancelled,
              accountSession.isCurrent(identity),
              stakeoutStopGeneration == stopGeneration,
              stakeoutTargetGenerations[playerID] == generation,
              canTalkToTorn,
              !stakeouts.config.isPaused else {
            return false
        }

        switch result {
        case .loaded(let snapshot):
            if let context = stakeouts.apply(snapshot, to: playerID, at: time.now) {
                evaluateStakeoutTransitions(for: context)
                return true
            }
            return false
        case .failed(let failure):
            stakeouts.setError(failure.userMessage, for: playerID)
            return true
        case .skipped(let denial?):
            stakeouts.setError(denial.userExplanation, for: playerID)
            return true
        case .skipped(nil), .nothingToServe, .superseded:
            return false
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
