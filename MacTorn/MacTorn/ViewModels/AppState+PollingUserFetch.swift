import Foundation

extension AppState {
    // MARK: - Polling

    func startPolling() {
        polling.startPolling()
    }

    func installPollingTimer() {
        polling.installPollingTimer()
    }

    func triggerReferenceDataFetchIfNeeded() {
        triggerStocksMetadataFetchIfNeeded()
        triggerItemCatalogFetchIfNeeded()
    }

    func stopPolling() {
        backgroundServicesTask?.cancel()
        backgroundServicesTask = nil
        polling.stopPolling()
    }

    func refreshNow() {
        polling.refreshNow()
    }

    // MARK: - Account-wide errors

    func handleAccountError(_ error: TornAPIError, for endpointID: String) {
        polling.handleAccountError(error, for: endpointID)
    }

    func handlePermanentKeyError(_ error: TornAPIError) {
        polling.handlePermanentKeyError(error)
    }

    // MARK: - Key capabilities

    func loadKeyInfoIfNeeded(prepared: TornPreparedRequest? = nil,
                             expectedIdentity: AccountIdentity? = nil) async {
        await polling.loadKeyInfoIfNeeded(prepared: prepared, expectedIdentity: expectedIdentity)
    }

    func validateKey(_ keyOverride: String? = nil) async {
        await polling.validateKey(keyOverride)
    }

    // MARK: - User snapshot

    @discardableResult
    func fetchData(reusingPollSequence: Bool = false) -> Bool {
        guard connectivity.isConnected else {
            if errorMsg != "No internet connection" {
                errorMsg = "No internet connection"
                logger.warning("Fetch aborted: No internet connection")
            }
            return false
        }

        companion.start()
        guard !apiKey.isEmpty else {
            errorMsg = "API Key required"
            logger.warning("Fetch aborted: API Key required")
            return false
        }
        guard requester.url("user.fast") != nil else {
            errorMsg = "MacTorn couldn't build the Torn request. Please report this."
            logger.error("Fetch aborted: Invalid URL")
            return false
        }
        guard let request = requester.prepare("user.fast") else { return false }

        if !reusingPollSequence { pollSequence &+= 1 }
        let myPollSequence = pollSequence
        isLoading = true
        errorMsg = nil
        let identity = request.identity
        logger.info("Starting data fetch from: \(tornRedactedURL(request.url))")

        // Trigger due reference catalogs immediately once capabilities are known rather than
        // waiting for user.fast and secondary endpoints to settle.
        if requester.keyInfo != nil {
            triggerReferenceDataFetchIfNeeded()
        }

        accountSession.startTask(.userSnapshot) {
            let startTime = Date()
            var loadingCleared = false
            let scheduleLoadingClear: @MainActor () -> Void = {
                guard !loadingCleared else { return }
                loadingCleared = true
                // The spinner stays up at least half a second, so a fast poll reads as a
                // refresh rather than a flicker.
                Task { @MainActor in
                    let elapsed = Date().timeIntervalSince(startTime)
                    if elapsed < 0.5 {
                        try? await Task.sleep(for: .seconds(0.5 - elapsed))
                    }
                    if self.accountSession.isCurrent(identity), self.pollSequence == myPollSequence {
                        self.isLoading = false
                    }
                }
            }
            defer { scheduleLoadingClear() }

            // Launch independent secondary endpoints concurrently with `user.fast` so due
            // requests share a single network round trip. Results are applied only after
            // `user.fast` settles so `player.serverClock` is updated first and account-wide
            // errors discard in-flight secondary results.
            let factionTask = Task { @MainActor in await self.loadFactionBasicPayload() }
            let userV2Task = Task { @MainActor in await self.loadUserV2Data() }
            let rankedWarsTask = Task { @MainActor in await self.loadFactionRankedWars() }
            let factionNewsTask = Task { @MainActor in await self.loadFactionNews() }
            let activityTask = Task { @MainActor in await self.loadActivityData() }
            let virusTask = Task { @MainActor in await self.loadVirusIfNeeded() }
            let racingTask = Task { @MainActor in await self.loadRacingIfNeeded() }

            let cancelSecondaryTasks: @Sendable () -> Void = {
                factionTask.cancel()
                userV2Task.cancel()
                rankedWarsTask.cancel()
                factionNewsTask.cancel()
                activityTask.cancel()
                virusTask.cancel()
                racingTask.cancel()
            }

            await withTaskCancellationHandler {
                // The Mac↔Torn offset is `server_time - receivedAt`, so receipt is stamped the instant the
                // transport returns, before the off-actor decode; decode time would otherwise be booked as clock skew.
                var receivedAt = self.time.now
                let requested = TornEndpointRegistry.endpoint(id: "user.fast")?.selections ?? []
                let granted = self.requester.keyInfo?.selections.user
                let result = await self.requester.send(request) { (url) async throws -> TornServiceResult<UserSnapshotPayload> in
                    let response = try await self.userSnapshotService.load(url)
                    receivedAt = self.time.now
                    guard response.statusCode == 200 else {
                        if response.statusCode != 0, let error = tornAPIError(inNon200Body: response.data) {
                            return .apiError(error, responseBytes: response.data.count)
                        }
                        return .httpError(statusCode: response.statusCode, responseBytes: response.data.count)
                    }
                    return await self.userSnapshotService.parseSnapshot(
                        data: response.data, requestedSelections: requested, grantedSelections: granted
                    )
                }

                // Scope `isLoading` to the `user.fast` lifecycle so slow secondary endpoints
                // never extend the refresh spinner.
                scheduleLoadingClear()

                switch result {
                case .loaded(let payload):
                    self.publishSnapshot(payload, receivedAt: receivedAt)
                case .failed(.malformed):
                    self.errorMsg = TornAPIError.malformedResponse(detail: "").userMessage
                    self.logger.error("Data error: Failed to decode user data")
                case .failed(.api(let error)):
                    // Account-wide errors already set the message through `handleAccountError`.
                    if !error.isAccountWide { self.errorMsg = error.userMessage }
                    cancelSecondaryTasks()
                    return
                case .failed(.http(let status)):
                    // Transport 403/404 come from the edge, not the key; the last good
                    // snapshot stays on screen.
                    self.errorMsg = TornAPIError.httpStatusMessage(status)
                    self.logger.error("HTTP Error: \(status)")
                    cancelSecondaryTasks()
                    return
                case .failed(.transport(let mapped)):
                    if mapped?.classification == .offline,
                       self.lastManualRefreshGeneration == identity.generation,
                       self.pollSequence == myPollSequence {
                        // NWPath can stay "online" briefly after the transport failed. Reopen
                        // the debounce only for the latest poll of this account.
                        self.lastManualRefreshAt = nil
                        self.lastManualRefreshGeneration = nil
                    }
                    self.errorMsg = mapped?.userMessage ?? "Network request failed. Please try again."
                    cancelSecondaryTasks()
                    return
                case .nothingToServe, .skipped, .superseded:
                    cancelSecondaryTasks()
                    return
                }

                guard !Task.isCancelled,
                      self.accountSession.isCurrent(identity),
                      !self.accountSession.isHalted else {
                    cancelSecondaryTasks()
                    return
                }

                if self.requester.keyInfo == nil, case .loaded = result {
                    self.triggerReferenceDataFetchIfNeeded()
                }

                // The snapshot above already refreshed the live timer. The secondary reads below share
                // one rebuild once they have all landed.
                self.liveNextAction.beginLiveTimerBatch()
                defer {
                    self.liveNextAction.endLiveTimerBatch(
                        flush: !Task.isCancelled && self.accountSession.isCurrent(identity) && !self.accountSession.isHalted
                    )
                }
                async let applyFaction: Void = self.awaitAndApplyFaction(factionTask, identity: identity)
                async let applyUserV2: Void = self.awaitAndApplyUserV2(userV2Task, identity: identity)
                async let applyRankedWars: Void = self.awaitAndApplyRankedWars(rankedWarsTask, identity: identity)
                async let applyFactionNews: Void = self.awaitAndApplyFactionNews(factionNewsTask, identity: identity)
                async let applyActivity: Void = self.awaitAndApplyActivity(activityTask, identity: identity)
                async let applyVirus: Void = self.awaitAndApplyVirus(virusTask, identity: identity)
                async let applyRacing: Void = self.awaitAndApplyRacing(racingTask, identity: identity)
                _ = await (applyFaction, applyUserV2, applyRankedWars, applyFactionNews, applyActivity, applyVirus, applyRacing)
            } onCancel: {
                cancelSecondaryTasks()
            }
        }
        return true
    }

    private func canPublishSecondary(for identity: AccountIdentity) -> Bool {
        !Task.isCancelled && accountSession.isCurrent(identity) && !accountSession.isHalted
    }

    private func awaitAndApplyFaction(
        _ task: Task<(payload: FactionData, fetchedAt: Date)?, Never>,
        identity: AccountIdentity
    ) async {
        guard let fetched = await task.value, canPublishSecondary(for: identity) else { return }
        applyFactionData(fetched.payload, fetchedAt: fetched.fetchedAt)
    }

    private func awaitAndApplyUserV2(
        _ task: Task<UserV2Payload?, Never>,
        identity: AccountIdentity
    ) async {
        guard let payload = await task.value, canPublishSecondary(for: identity) else { return }
        applyLoadedUserV2Data(payload)
    }

    private func awaitAndApplyRankedWars(
        _ task: Task<[RankedWar]?, Never>,
        identity: AccountIdentity
    ) async {
        guard let wars = await task.value, canPublishSecondary(for: identity) else { return }
        applyFactionRankedWars(wars)
    }

    private func awaitAndApplyFactionNews(
        _ task: Task<[FactionNews]?, Never>,
        identity: AccountIdentity
    ) async {
        guard let news = await task.value, canPublishSecondary(for: identity) else { return }
        applyFactionNews(news)
    }

    private func awaitAndApplyActivity(
        _ task: Task<UserActivityPayload?, Never>,
        identity: AccountIdentity
    ) async {
        guard let payload = await task.value, canPublishSecondary(for: identity) else { return }
        applyActivityData(payload)
    }

    private func awaitAndApplyVirus(
        _ task: Task<TornFetch<VirusProgramming?>, Never>,
        identity: AccountIdentity
    ) async {
        guard case .loaded(let value) = await task.value, canPublishSecondary(for: identity) else { return }
        applyVirusStatus(value)
    }

    private func awaitAndApplyRacing(
        _ task: Task<RacingStatus?, Never>,
        identity: AccountIdentity
    ) async {
        guard let value = await task.value, canPublishSecondary(for: identity) else { return }
        applyRacingStatus(value)
    }

    /// `receivedAt` anchors the Mac↔Torn offset and becomes `lastFetchTime`, so the two
    /// never disagree.
    func publishSnapshot(_ payload: UserSnapshotPayload, receivedAt: Date) {
        let decoded = payload.snapshot

        // The skew is re-derived from this snapshot (so it cannot accumulate or latch across a Mac clock
        // correction) and damped against the pinned value, as `CooldownEnds.merged` does for `endsAt`: the
        // raw value wobbles by a second or three per poll and would walk every countdown backwards.
        let derivedClock = ServerClock(anchor: decoded.anchorTimestamp, localNow: receivedAt)
        let mergedClock = player.serverClock.merged(with: derivedClock)
        if player.serverClock != mergedClock {
            player.serverClock = mergedClock
        }

        checkNotifications(newData: decoded, money: payload.money)
        if player.data?.equalsIgnoringTimestamps(decoded) != true {
            player.data = decoded
        }

        let nextCooldownEnds: CooldownEnds?
        if let cooldowns = decoded.cooldowns {
            // Deliberately the raw anchor: a cooldown's `endsAt` only has to agree with the
            // response that produced it, and the plausibility clamp would silently
            // re-anchor cooldowns from a payload whose timestamp is merely unusual.
            let anchor = decoded.anchorTimestamp ?? Int(receivedAt.timeIntervalSince1970)
            let fresh = CooldownEnds.from(cooldowns: cooldowns, anchor: anchor)
            nextCooldownEnds = player.cooldownEnds?.merged(with: fresh) ?? fresh
        } else {
            nextCooldownEnds = nil
        }
        if player.cooldownEnds != nextCooldownEnds {
            player.cooldownEnds = nextCooldownEnds
        }

        // Travel's alert schedules and cancels local notifications, so it still compares
        // against the previous poll; everything else latches in `notificationCoordinator`.
        if player.previousTravel != decoded.travel {
            player.previousTravel = decoded.travel
        }

        if player.moneyData != payload.money {
            player.moneyData = payload.money
        }
        if player.battleStats != payload.battleStats {
            player.battleStats = payload.battleStats
        }
        if let attacks = payload.recentAttacks, player.recentAttacks != attacks {
            player.recentAttacks = attacks
        }
        if let properties = payload.properties, player.propertiesData != properties {
            player.propertiesData = properties
        }
        if player.stocksData != payload.stocks {
            player.stocksData = payload.stocks
        }

        let now = time.now
        if player.lastUpdated != now {
            player.lastUpdated = now
        }
        if player.lastFetchTime != receivedAt {
            player.lastFetchTime = receivedAt
        }
        if errorMsg != nil {
            errorMsg = nil
        }

        scheduleLiveTimerUpdate()
        publishWidgets()
        checkFeedbackPrompt()
    }

    // MARK: - Slower user sources

    private func loadActivityData() async -> UserActivityPayload? {
        guard requester.isDue("user.activity") else { return nil }
        return await requester.fetchDecodable("user.activity", as: UserActivityPayload.self).value
    }

    private func applyActivityData(_ payload: UserActivityPayload) {
        if let events = payload.events, player.activityEvents != events { player.activityEvents = events }
        if let attacks = payload.recentAttacks, player.recentAttacks != attacks { player.recentAttacks = attacks }
    }

    /// Writing a virus takes days and Torn answers with an absolute finish time, so the
    /// endpoint is only re-read once a known virus has finished, or after the registry's
    /// half-hour floor when none is known.
    private func loadVirusIfNeeded() async -> TornFetch<VirusProgramming?> {
        if let virus = player.virus, !virus.isReady(at: serverNow) { return .skipped(nil) }
        guard requester.isDue("user.virus") else { return .skipped(nil) }
        return await requester.fetch("user.virus", decode: UserSnapshotService.decodeVirus)
    }

    private func applyVirusStatus(_ value: VirusProgramming?) {
        let wasProgramming = player.virus
        if player.virus != value {
            player.virus = value
            if menuBarNextEventEnabled {
                scheduleLiveTimerUpdate()
            }
        }
        publishWidgets()
        if let wasProgramming, value == nil || value?.itemID != wasProgramming.itemID,
           notificationCoordinator.shouldFireOnce(AlertKey.virusReady, epoch: "\(wasProgramming.until)") {
            sendAlert(title: "Virus ready 💾",
                      body: "\(wasProgramming.name) has finished programming",
                      type: .virusReady)
        }
    }

    func fetchVirusIfNeeded() async {
        guard case .loaded(let value) = await loadVirusIfNeeded() else { return }
        applyVirusStatus(value)
    }

    /// Reads `/v2/user/races` at most every 120s while idle or waiting for an open race,
    /// skips while a known active race still has time remaining, and re-reads immediately
    /// once a known finish timestamp has passed.
    private func loadRacingIfNeeded() async -> RacingStatus? {
        let current = player.racing
        var forceAfterFinish = false
        if let active = current?.activeRace, let finishesAt = active.finishesAt, finishesAt > 0 {
            if !active.hasFinished(at: serverNow) {
                return nil
            }
            let epoch = "\(active.id):\(finishesAt)"
            if player.lastRacingFinishPolledEpoch != epoch {
                player.lastRacingFinishPolledEpoch = epoch
                requester.makeDue(["user.races"])
                forceAfterFinish = true
            }
        }
        guard forceAfterFinish || requester.isDue("user.races"),
              case .loaded(let value) = await requester.fetch("user.races", decode: UserSnapshotService.decodeRacingStatus)
        else { return nil }
        return value
    }

    func fetchRacingIfNeeded() async {
        guard let value = await loadRacingIfNeeded() else { return }
        applyRacingStatus(value)
    }

    func applyRacingStatus(_ value: RacingStatus) {
        let previousActive = player.racing?.activeRace
        if player.racing != value {
            player.racing = value
            if menuBarNextEventEnabled {
                scheduleLiveTimerUpdate()
            }
        }
        publishWidgets()

        var sentFinished = false
        if let previousActive,
           let finishesAt = previousActive.finishesAt,
           finishesAt > 0,
           value.activeRace == nil || value.activeRace?.id != previousActive.id,
           notificationCoordinator.shouldFireOnce(AlertKey.raceFinished, epoch: "\(previousActive.id):\(finishesAt)") {
            if alertPreferences.raceFinishedEnabled {
                let raceName = previousActive.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Your race"
                sendAlert(
                    title: "Race finished 🏁",
                    body: "\(raceName) has finished. Click to open Torn Racing.",
                    type: .raceFinished
                )
                sentFinished = true
            }
        }

        let isIdleNow = value.isIdle(at: serverNow)
        let becameIdle = notificationCoordinator.shouldFireOnEdge(
            AlertKey.racingIdle,
            active: isIdleNow,
            seedOnFirstSight: true
        )
        if becameIdle && !sentFinished {
            sendAlert(
                title: "Racing idle 🏁",
                body: "You are not in an active race. Click to join one.",
                type: .racingIdle
            )
        }
    }

    private func loadUserV2Data() async -> UserV2Payload? {
        guard let endpoint = TornEndpointRegistry.endpoint(id: "user.v2") else { return nil }
        let requested = Set(endpoint.resolvedSelections(granted: requester.keyInfo?.grantedNames(for: endpoint)))
        return await requester.fetchDecodable(
            "user.v2",
            as: UserV2Payload.self,
            makeDecoder: UserSnapshotService.makeUserV2Decoder(requested: requested)
        ).value
    }

    private func applyLoadedUserV2Data(_ payload: UserV2Payload) {
        applyUserV2Payload(payload)
        if !payload.malformedSelections.isEmpty {
            requester.record("user.v2", .error, since: Date(), bytes: 0, errorClass: .malformedResponse)
        }
    }

    /// Applies only sections that decoded, so one bad sibling cannot erase another's
    /// last good value.
    func applyUserV2Payload(_ payload: UserV2Payload) {
        defer { publishWidgets() }
        notificationCoordinator.batched {
            var scheduleChanged = false
            switch payload.organizedCrime {
            case .unchanged:
                break
            case .replace(let value):
                if player.organizedCrime != value {
                    player.organizedCrime = value
                    scheduleChanged = true
                }
                if player.organizedCrimeUnavailableReason != nil {
                    player.organizedCrimeUnavailableReason = nil
                }
                if shouldNotifyOCReady(value), let value {
                    sendAlert(title: "OC Ready! 💼", body: "\(value.name) is ready to execute", type: .ocReady)
                }
            case .unavailable(let message):
                if player.organizedCrime != nil {
                    player.organizedCrime = nil
                    scheduleChanged = true
                }
                if player.organizedCrimeUnavailableReason != message {
                    player.organizedCrimeUnavailableReason = message
                }
            }
            if case .replace(let value) = payload.refills {
                if player.refills != value {
                    player.refills = value
                }
                checkRefillReminder(value)
            }
            if case .replace(let value) = payload.education {
                let previousCourse = player.education?.current
                if player.education != value {
                    player.education = value
                    scheduleChanged = true
                }
                if shouldNotifyEducationComplete(previous: previousCourse, current: value.current) {
                    sendAlert(
                        title: "Education complete",
                        body: "Your course finished. Enroll in the next one.",
                        type: .educationComplete
                    )
                }
            }
            if scheduleChanged && menuBarNextEventEnabled {
                scheduleLiveTimerUpdate()
            }
            if case .replace(let value) = payload.bounties {
                let incoming = payload.bountiesTimestamp.map { Date(timeIntervalSince1970: TimeInterval($0)) }
                let fetchedAt = time.now
                if player.bountiesFetchedAt != fetchedAt {
                    player.bountiesFetchedAt = fetchedAt
                }
                let cacheDelay = payload.bountiesDelay.map(TimeInterval.init)
                if player.bountiesCacheDelay != cacheDelay {
                    player.bountiesCacheDelay = cacheDelay
                }
                if incoming == nil || player.bountiesDataTimestamp == nil || incoming! > player.bountiesDataTimestamp! {
                    if player.bountiesDataTimestamp != incoming {
                        player.bountiesDataTimestamp = incoming
                    }
                    if player.bountiesOnMe != value {
                        player.bountiesOnMe = value
                    }
                    notifyBountiesOnMe()
                }
            }
            if case .replace(let counts) = payload.notifications {
                if player.notificationCounts != counts {
                    player.notificationCounts = counts
                }
                if player.unreadMessages != counts.messages {
                    player.unreadMessages = counts.messages
                }
                checkInboxNotifications(counts)
            }
        }
    }

    func shouldNotifyOCReady(_ oc: OrganizedCrime2?) -> Bool {
        guard let oc, oc.isReady(at: serverNow) else { return false }
        return notificationCoordinator.shouldFireOnce(AlertKey.ocReady, epoch: "\(oc.id)")
    }

    func shouldNotifyEducationComplete(previous: CurrentEducation?, current: CurrentEducation?) -> Bool {
        let nowUnix = Int(serverNow.timeIntervalSince1970)
        let finishedCourse: (id: Int?, until: Int)?
        if let current, let until = current.until, until > 0 {
            finishedCourse = until <= nowUnix ? (current.id, until) : nil
        } else if let previous, let until = previous.until, until > 0 {
            finishedCourse = (previous.id, until)
        } else {
            finishedCourse = nil
        }
        guard let finishedCourse else { return false }
        let epoch = "\(finishedCourse.id ?? 0):\(finishedCourse.until)"
        return notificationCoordinator.shouldFireOnce(AlertKey.educationComplete, epoch: epoch)
    }

    /// `shouldFireOnce` tests and records, keyed by the bounty id, so each bounty
    /// announces itself once and stays quiet for as long as it hangs there.
    private func notifyBountiesOnMe() {
        let fresh = notificationCoordinator.batched {
            player.bountiesOnMe.filter {
                notificationCoordinator.shouldFireOnce(AlertKey.bounty($0.id), epoch: $0.id)
            }
        }
        guard let banner = Self.bountyBanner(for: fresh) else { return }
        sendAlert(title: banner.title, body: banner.body, type: .bountyOnMe)
    }

    /// Several fresh bounties collapse into one summary banner rather than a stack.
    static func bountyBanner(for fresh: [Bounty]) -> (title: String, body: String)? {
        guard !fresh.isEmpty else { return nil }
        if fresh.count == 1 {
            let bounty = fresh[0]
            return ("⚠️ Bounty on you", "$\(TornFormatter.formatNumber(bounty.reward))\(bountyLister(bounty))")
        }
        return ("⚠️ \(fresh.count) bounties on you", "$\(bountyTotalAmount(fresh)) total")
    }

    /// Summed as Decimal: rewards are untrusted API integers and their total can exceed Int.
    static func bountyTotalAmount(_ bounties: [Bounty]) -> String {
        TornFormatter.formatNumber(bounties.reduce(Decimal.zero) { $0 + Decimal($1.reward) })
    }

    private static func bountyLister(_ bounty: Bounty) -> String {
        if bounty.isAnonymous == true { return " (anonymous)" }
        if let name = bounty.listerName { return " from \(name)" }
        return ""
    }
}
