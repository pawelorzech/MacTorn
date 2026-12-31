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
        cancelCompanyPreResetAlertSchedule()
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
        checkCompanyPreResetAlerts()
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
                return
            case .failed(.http(let status)):
                // Transport 403/404 come from the edge, not the key; the last good
                // snapshot stays on screen.
                self.errorMsg = TornAPIError.httpStatusMessage(status)
                self.logger.error("HTTP Error: \(status)")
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
                return
            case .nothingToServe, .skipped, .superseded:
                return
            }

            guard !Task.isCancelled,
                  self.accountSession.isCurrent(identity),
                  !self.accountSession.isHalted else {
                return
            }

            // Trigger due reference catalogs immediately once `user.fast` loads so they overlap
            // with the secondary wave instead of waiting for secondary endpoints to settle.
            if case .loaded = result {
                self.triggerReferenceDataFetchIfNeeded()
            }

            // The snapshot above already refreshed the live timer and widget state. The secondary
            // reads below share one rebuild and at most one widget check once they have all landed.
            self.liveNextAction.beginLiveTimerBatch()
            self.beginWidgetPublicationBatch()
            defer {
                let flush = !Task.isCancelled
                    && self.accountSession.isCurrent(identity)
                    && !self.accountSession.isHalted
                self.liveNextAction.endLiveTimerBatch(flush: flush)
                self.endWidgetPublicationBatch(flush: flush)
            }
            async let faction: Void = self.fetchFactionData()
            async let userV2: Void = self.fetchUserV2Data()
            async let factionV2: Void = self.fetchFactionV2Data()
            async let activity: Void = self.fetchActivityData()
            async let virusRead: Void = self.fetchVirusIfNeeded()
            async let racingRead: Void = self.fetchRacingIfNeeded()
            async let missionsRead: Void = self.fetchMissionsIfNeeded()
            async let personalStatsRead: Void = self.fetchPersonalDrugStatsIfNeeded()
            async let calendarRead: Void = self.companion.refreshCalendar()
            _ = await (faction, userV2, factionV2, activity, virusRead, racingRead, missionsRead, personalStatsRead, calendarRead)
        }
        return true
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
            if !faction.wars.isEmpty {
                syncScheduledRankedWarNotifications()
            }
            if let entries = companion.loadedCalendarEntries, !entries.isEmpty {
                syncScheduledCalendarNotifications()
            }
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

        let hadPreviousSnapshot = player.data != nil
        let previousAddictionTier = StatusIconCatalog.addictionTier(from: player.data?.icons)
        let currentAddictionTier = StatusIconCatalog.addictionTier(from: decoded.icons)
        let leftSwitzerland = player.previousTravel?.destination == TornDestination.switzerland.rawValue
            && decoded.travel?.destination != TornDestination.switzerland.rawValue
        let addictionTierChanged = hadPreviousSnapshot && previousAddictionTier != currentAddictionTier
        if leftSwitzerland || addictionTierChanged {
            requester.makeDue(["user.personalstats"])
        }

        checkNotifications(newData: decoded, money: payload.money, properties: payload.properties)
        if player.data?.equalsIgnoringTimestamps(decoded) != true {
            player.data = decoded
        }

        // Travel's alert schedules and cancels local notifications, so it still compares
        // against the previous poll; everything else latches in `notificationCoordinator`.
        if player.previousTravel != decoded.travel {
            player.previousTravel = decoded.travel
        }

        if player.moneyData != payload.money {
            player.moneyData = payload.money
        }
        if player.networthData != payload.networth {
            player.networthData = payload.networth
        }
        if let networth = payload.networth {
            let serverDate = Date(timeIntervalSince1970: TimeInterval(player.serverClock.serverUnix(receivedAt)))
            let nextBaseline: DailyNetworthBaseline
            if let playerID = decoded.playerId ?? requester.keyInfo?.user.id {
                nextBaseline = NetworthBaselineStore.resolveBaseline(
                    playerID: playerID,
                    currentTotal: networth.total,
                    at: serverDate,
                    defaults: defaults
                )
            } else {
                let today = NetworthBaselineStore.tctDayKey(for: serverDate)
                if let existing = player.dailyNetworthBaseline, existing.tctDay == today {
                    nextBaseline = existing
                } else {
                    nextBaseline = DailyNetworthBaseline(
                        playerID: 0,
                        tctDay: today,
                        baselineTotal: networth.total,
                        recordedAt: serverDate
                    )
                }
            }
            if player.dailyNetworthBaseline != nextBaseline {
                player.dailyNetworthBaseline = nextBaseline
            }
        } else if player.dailyNetworthBaseline != nil {
            player.dailyNetworthBaseline = nil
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

    private func fetchActivityData() async {
        guard requester.isDue("user.activity"),
              let payload = await requester.fetchDecodable("user.activity", as: UserActivityPayload.self).value
        else { return }
        if let events = payload.events, player.activityEvents != events { player.activityEvents = events }
        if let attacks = payload.recentAttacks, player.recentAttacks != attacks { player.recentAttacks = attacks }
    }

    /// Writing a virus takes days and Torn answers with an absolute finish time, so the
    /// endpoint is only re-read once a known virus has finished, or after the registry's
    /// half-hour floor when none is known.
    func fetchVirusIfNeeded() async {
        if let virus = player.virus, !virus.isReady(at: serverNow) { return }
        guard requester.isDue("user.virus"),
              case .loaded(let value) = await requester.fetch("user.virus", decode: UserSnapshotService.decodeVirus)
        else { return }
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

    /// Reads `/v2/user/races` at most every 120s while idle or waiting for an open race,
    /// skips while a known active race still has time remaining, and re-reads immediately
    /// once a known finish timestamp has passed.
    func fetchRacingIfNeeded() async {
        let current = player.racing
        var forceAfterFinish = false
        if let active = current?.activeRace, let finishesAt = active.finishesAt, finishesAt > 0 {
            if !active.hasFinished(at: serverNow) {
                return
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
        else { return }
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

    /// Reads `/v2/user/missions` at most every 300s, and forces a single immediate re-read
    /// once a known accepted contract or Mission Reward expiry timestamp has passed.
    func fetchMissionsIfNeeded() async {
        var forceAfterExpiry = false
        if let missions = player.missions,
           let expiredEpoch = missions.expiredEpoch(at: Int(serverNow.timeIntervalSince1970)),
           player.lastMissionExpiryPolledEpoch != expiredEpoch {
            player.lastMissionExpiryPolledEpoch = expiredEpoch
            requester.makeDue(["user.missions"])
            forceAfterExpiry = true
        }
        guard forceAfterExpiry || requester.isDue("user.missions"),
              case .loaded(let value) = await requester.fetch("user.missions", decode: UserSnapshotService.decodeMissions)
        else { return }
        applyMissions(value)
    }

    func applyMissions(_ value: UserMissions) {
        if player.missions != value {
            player.missions = value
            if menuBarNextEventEnabled {
                scheduleLiveTimerUpdate()
            }
        }
        publishWidgets()
        checkMissionNotifications(value)
    }

    /// Reads `/v2/user/personalstats?cat=drugs` at most every 900s, or immediately when
    /// marked due after returning from Switzerland or changing addiction icon tier.
    func fetchPersonalDrugStatsIfNeeded() async {
        guard requester.isDue("user.personalstats"),
              case .loaded(let value) = await requester.fetch(
                  "user.personalstats",
                  decode: UserSnapshotService.decodePersonalDrugStats
              )
        else { return }
        if player.personalDrugStats != value {
            player.personalDrugStats = value
        }
    }

    /// Personal addiction indicator combining company effectiveness penalty (when loaded),
    /// active battle-stat addiction status icon (`icon57`–`icon61`), and cumulative drug
    /// rehabilitation history. Returns `nil` when no addiction indicator is active.
    /// Note: Torn's API does not expose the live Switzerland rehab slider maximum, so
    /// `safePlan` remains `nil` for API-only snapshots.
    var personalRehabEstimate: RehabEstimate? {
        let companyPenalty: Int? = {
            guard let playerId = player.data?.playerId,
                  let employee = companion.companyEmployees.first(where: { $0.id == playerId }),
                  employee.addictionMagnitude > 0 else {
                return nil
            }
            return employee.addictionPenalty
        }()
        let tier = StatusIconCatalog.addictionTier(from: player.data?.icons)
        return RehabEstimator.estimate(
            companyAddictionPenalty: companyPenalty,
            addictionTier: tier,
            personalDrugStats: player.personalDrugStats
        )
    }

    private func fetchUserV2Data() async {
        guard let endpoint = TornEndpointRegistry.endpoint(id: "user.v2") else { return }
        let requested = Set(endpoint.resolvedSelections(granted: requester.keyInfo?.grantedNames(for: endpoint)))
        guard let payload = await requester.fetchDecodable(
            "user.v2",
            as: UserV2Payload.self,
            makeDecoder: UserSnapshotService.makeUserV2Decoder(requested: requested)
        ).value else { return }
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
                if !player.organizedCrimeAnswered {
                    player.organizedCrimeAnswered = true
                }
                if shouldNotifyOCReady(value), let value {
                    sendAlert(title: "OC Ready! 💼", body: "\(value.name) is ready to execute", type: .ocReady)
                }
                if let missing = shouldNotifyOCMissingItem(value), let oc = value {
                    let resolvedName = itemName(for: missing.itemID)
                    let itemLabel = missing.usageLabel.map { "\(resolvedName) (\($0))" } ?? resolvedName
                    sendAlert(
                        title: "Missing OC item",
                        body: "\(itemLabel) is needed for \(oc.name). Click to open Item Market.",
                        type: .ocMissingItem,
                        url: TornLink.itemMarket(itemID: missing.itemID)
                    )
                }
                if isInFaction {
                    let becameIdle = notificationCoordinator.shouldFireOnEdge(
                        AlertKey.ocIdle,
                        active: value == nil,
                        seedOnFirstSight: true
                    )
                    if becameIdle {
                        sendAlert(
                            title: "No OC joined",
                            body: "You are not in an active Organized Crime. Click to join one.",
                            type: .ocIdle,
                            url: TornLink.factionCrimes
                        )
                    }
                }
            case .unavailable(let message):
                if player.organizedCrimeAnswered {
                    player.organizedCrimeAnswered = false
                }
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
        if let playerId = effectivePlayerId, oc.missingItemRequirement(playerId: playerId) != nil {
            return false
        }
        return notificationCoordinator.shouldFireOnce(AlertKey.ocReady, epoch: "\(oc.id)")
    }

    func shouldNotifyOCMissingItem(_ oc: OrganizedCrime2?) -> (itemID: Int, usageLabel: String?)? {
        guard let playerId = effectivePlayerId else {
            return nil
        }
        guard let oc,
              let requirement = oc.missingItemRequirement(playerId: playerId),
              let itemID = requirement.id,
              itemID > 0 else {
            // Remember that nothing was missing, so a later missing item counts as news.
            notificationCoordinator.shouldFireOnce(AlertKey.ocMissingItem, epoch: "none")
            return nil
        }
        guard notificationCoordinator.shouldFireOnce(
            AlertKey.ocMissingItem,
            epoch: "\(oc.id):\(itemID)",
            seedOnFirstSight: true
        ) else {
            return nil
        }
        return (itemID: itemID, usageLabel: requirement.usageLabel)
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
