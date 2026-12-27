import Foundation

extension AppState {
    func fetchFactionData() async {
        guard let payload = await requester.fetch("faction.basic", decode: FactionStore.decodeBasic).value else {
            return
        }
        // Torn's `chain.timeout` is seconds remaining, not a timestamp. Resolve it to an
        // absolute server-clock expiry here, at the boundary, so every consumer downstream
        // compares it against `serverNow` — see `FactionChain.resolvingExpiry`.
        let resolved = payload.resolvingChainExpiry(fetchedAt: time.now, clock: player.serverClock)
        let basicChanged = faction.basic != resolved
        if basicChanged {
            faction.basic = resolved
        }
        checkChainNotification(fromPoll: true)
        if basicChanged {
            scheduleLiveTimerUpdate()
        }
    }

    /// Ranked wars and news are heavy and slow-changing, and news is row-based, so both
    /// are read on the registry's five-minute interval rather than every poll.
    func fetchFactionV2Data() async {
        let warsDue = requester.isDue("faction.rankedwars")
        let newsDue = requester.isDue("faction.news")
        guard warsDue || newsDue else { return }
        async let warsTask: Void = fetchFactionRankedWars(isDue: warsDue)
        async let newsTask: Void = fetchFactionNews(isDue: newsDue)
        _ = await (warsTask, newsTask)
    }

    private func fetchFactionRankedWars(isDue: Bool) async {
        guard isDue,
              let wars = await requester.fetch("faction.rankedwars", decode: FactionStore.decodeWars).value else {
            return
        }
        let warsChanged = faction.wars != wars
        if warsChanged {
            faction.wars = wars
        }
        syncEnemyRosterForActiveWar()
        syncScheduledRankedWarNotifications()
        if warsChanged {
            scheduleLiveTimerUpdate()
            publishWidgets()
        }
    }

    private func fetchFactionNews(isDue: Bool) async {
        guard isDue,
              let news = await requester.fetch("faction.news", decode: FactionStore.decodeNews).value else {
            return
        }
        if faction.news != news {
            faction.news = news
        }
    }

    // MARK: - Ranked War Enemy Roster

    /// Clears cached enemy roster state and stops polling when the active Ranked War ends
    /// or the opposing faction changes.
    func syncEnemyRosterForActiveWar() {
        guard let war = faction.wars.first(where: { $0.isActive }) else {
            faction.clearEnemyRoster()
            stopEnemyRosterPolling()
            return
        }
        if let myFactionId = faction.basic?.factionId,
           let opponentId = war.opponent(of: myFactionId)?.id,
           let loadedId = faction.enemyFactionId,
           loadedId != opponentId {
            faction.clearEnemyRoster()
            stopEnemyRosterPolling()
        }
    }

    func refreshEnemyRoster(opponentFactionId: Int) {
        guard canTalkToTorn else { return }
        accountSession.startTask(.enemyRoster) {
            await self.fetchEnemyRoster(opponentFactionId: opponentFactionId)
        }
    }

    func fetchEnemyRoster(opponentFactionId: Int) async {
        guard canTalkToTorn else { return }
        let identity = accountSession.identity
        faction.isLoadingEnemyMembers = true
        faction.enemyMembersError = nil

        let result = await requester.fetch(
            "faction.members",
            parameter: opponentFactionId,
            decode: FactionStore.decodeMembers
        )

        guard !Task.isCancelled, accountSession.isCurrent(identity) else { return }
        faction.isLoadingEnemyMembers = false

        switch result {
        case .loaded(let members):
            guard faction.wars.contains(where: { $0.isActive }) else {
                faction.clearEnemyRoster()
                stopEnemyRosterPolling()
                return
            }
            faction.enemyFactionId = opponentFactionId
            faction.enemyMembers = members
            faction.enemyMembersUpdatedAt = time.now
            faction.enemyMembersError = nil
        case .failed(let failure):
            faction.enemyMembersError = failure.userMessage
        case .skipped(let denial?):
            faction.enemyMembersError = denial.userExplanation
        case .skipped(nil), .nothingToServe, .superseded:
            break
        }
    }

    func startEnemyRosterPolling(opponentFactionId: Int, cadence: EnemyRosterPollCadence) {
        guard cadence != .off,
              canTalkToTorn,
              faction.wars.contains(where: { $0.isActive }) else {
            stopEnemyRosterPolling()
            return
        }
        enemyRosterTimer.start(every: Double(cadence.rawValue)) { [weak self] in
            guard let self else { return }
            guard self.faction.wars.contains(where: { $0.isActive }) else {
                self.faction.clearEnemyRoster()
                self.stopEnemyRosterPolling()
                return
            }
            self.refreshEnemyRoster(opponentFactionId: opponentFactionId)
        }
    }

    func stopEnemyRosterPolling() {
        enemyRosterTimer.stop()
    }
}
