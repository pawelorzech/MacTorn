import Foundation
import os.log

/// Orchestrates user snapshot, v2, activity, and virus fetches and publishes decoded
/// payloads onto the active `PlayerState`.
@MainActor
final class UserSnapshotCoordinator {
    private static let logger = Logger(subsystem: TornConstants.logSubsystem, category: "UserSnapshots")

    private let connectivity: NetworkConnectivity
    private let accountSession: AccountSessionStore
    private let requester: TornRequester
    private let userSnapshotService: UserSnapshotServicing
    private let polling: PollingSessionCoordinator
    private let companion: CompanionStore
    private let faction: FactionStore
    private let notifications: NotificationSettingsStore
    private let liveNextAction: LiveNextActionStore
    private let referenceCatalog: ReferenceCatalogStore
    private let widgets: WidgetPublicationCoordinator
    private let feedback: AppFeedbackStore
    private let time: TimeSource
    var playerProvider: @MainActor () -> PlayerState

    init(
        connectivity: NetworkConnectivity,
        accountSession: AccountSessionStore,
        requester: TornRequester,
        userSnapshotService: UserSnapshotServicing,
        polling: PollingSessionCoordinator,
        companion: CompanionStore,
        faction: FactionStore,
        notifications: NotificationSettingsStore,
        liveNextAction: LiveNextActionStore,
        referenceCatalog: ReferenceCatalogStore,
        widgets: WidgetPublicationCoordinator,
        feedback: AppFeedbackStore,
        time: TimeSource,
        playerProvider: @escaping @MainActor () -> PlayerState
    ) {
        self.connectivity = connectivity
        self.accountSession = accountSession
        self.requester = requester
        self.userSnapshotService = userSnapshotService
        self.polling = polling
        self.companion = companion
        self.faction = faction
        self.notifications = notifications
        self.liveNextAction = liveNextAction
        self.referenceCatalog = referenceCatalog
        self.widgets = widgets
        self.feedback = feedback
        self.time = time
        self.playerProvider = playerProvider
    }

    private var player: PlayerState { playerProvider() }

    private var serverNow: Date { player.serverClock.serverNow(time.now) }

    @discardableResult
    func fetchData(reusingPollSequence: Bool = false) -> Bool {
        guard connectivity.isConnected else {
            if polling.errorMsg != "No internet connection" {
                polling.errorMsg = "No internet connection"
                Self.logger.warning("Fetch aborted: No internet connection")
            }
            return false
        }

        companion.start()
        guard !accountSession.apiKey.isEmpty else {
            polling.errorMsg = "API Key required"
            Self.logger.warning("Fetch aborted: API Key required")
            return false
        }
        guard requester.url("user.fast") != nil else {
            polling.errorMsg = "MacTorn couldn't build the Torn request. Please report this."
            Self.logger.error("Fetch aborted: Invalid URL")
            return false
        }
        guard let request = requester.prepare("user.fast") else { return false }

        if !reusingPollSequence { polling.pollSequence &+= 1 }
        let myPollSequence = polling.pollSequence
        polling.isLoading = true
        polling.errorMsg = nil
        let identity = request.identity
        Self.logger.info("Starting data fetch from: \(tornRedactedURL(request.url))")

        accountSession.startTask(.userSnapshot) {
            let startTime = Date()
            defer {
                // The spinner stays up at least half a second, so a fast poll reads as a
                // refresh rather than a flicker.
                Task { @MainActor in
                    let elapsed = Date().timeIntervalSince(startTime)
                    if elapsed < 0.5 {
                        try? await Task.sleep(for: .seconds(0.5 - elapsed))
                    }
                    if self.accountSession.isCurrent(identity), self.polling.pollSequence == myPollSequence {
                        self.polling.isLoading = false
                    }
                }
            }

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

            switch result {
            case .loaded(let payload):
                self.publishSnapshot(payload, receivedAt: receivedAt)
            case .failed(.malformed):
                self.polling.errorMsg = TornAPIError.malformedResponse(detail: "").userMessage
                Self.logger.error("Data error: Failed to decode user data")
            case .failed(.api(let error)):
                // Account-wide errors already set the message through `handleAccountError`.
                if !error.isAccountWide { self.polling.errorMsg = error.userMessage }
                return
            case .failed(.http(let status)):
                // Transport 403/404 come from the edge, not the key; the last good
                // snapshot stays on screen.
                self.polling.errorMsg = TornAPIError.httpStatusMessage(status)
                Self.logger.error("HTTP Error: \(status)")
                return
            case .failed(.transport(let mapped)):
                if mapped?.classification == .offline,
                   self.polling.lastManualRefreshGeneration == identity.generation,
                   self.polling.pollSequence == myPollSequence {
                    // NWPath can stay "online" briefly after the transport failed. Reopen
                    // the debounce only for the latest poll of this account.
                    self.polling.lastManualRefreshAt = nil
                    self.polling.lastManualRefreshGeneration = nil
                }
                self.polling.errorMsg = mapped?.userMessage ?? "Network request failed. Please try again."
                return
            case .nothingToServe, .skipped, .superseded:
                return
            }

            async let factionFetch: Void = self.faction.fetchFactionData()
            async let userV2: Void = self.fetchUserV2Data()
            async let factionV2: Void = self.faction.fetchFactionV2Data()
            async let activity: Void = self.fetchActivityData()
            async let virusRead: Void = self.fetchVirusIfNeeded()
            _ = await (factionFetch, userV2, factionV2, activity, virusRead)

            guard !Task.isCancelled, self.accountSession.isCurrent(identity) else { return }
            if case .loaded = result { self.referenceCatalog.triggerReferenceDataFetchIfNeeded() }
        }
        return true
    }

    /// `receivedAt` anchors the Mac↔Torn offset and becomes `lastFetchTime`, so the two
    /// never disagree.
    private func publishSnapshot(_ payload: UserSnapshotPayload, receivedAt: Date) {
        let decoded = payload.snapshot
        let currentPlayer = player

        // The skew is re-derived from this snapshot (so it cannot accumulate or latch across a Mac clock
        // correction) and damped against the pinned value, as `CooldownEnds.merged` does for `endsAt`: the
        // raw value wobbles by a second or three per poll and would walk every countdown backwards.
        let derivedClock = ServerClock(anchor: decoded.anchorTimestamp, localNow: receivedAt)
        currentPlayer.serverClock = currentPlayer.serverClock.merged(with: derivedClock)

        notifications.checkNotifications(
            newData: decoded,
            money: payload.money,
            previousTravel: currentPlayer.previousTravel,
            serverClock: currentPlayer.serverClock
        )
        currentPlayer.data = decoded

        if let cooldowns = decoded.cooldowns {
            // Deliberately the raw anchor: a cooldown's `endsAt` only has to agree with the
            // response that produced it, and the plausibility clamp would silently
            // re-anchor cooldowns from a payload whose timestamp is merely unusual.
            let anchor = decoded.anchorTimestamp ?? Int(receivedAt.timeIntervalSince1970)
            let fresh = CooldownEnds.from(cooldowns: cooldowns, anchor: anchor)
            currentPlayer.cooldownEnds = currentPlayer.cooldownEnds?.merged(with: fresh) ?? fresh
        } else {
            currentPlayer.cooldownEnds = nil
        }

        // Travel's alert schedules and cancels local notifications, so it still compares
        // against the previous poll; everything else latches in `notificationCoordinator`.
        currentPlayer.previousTravel = decoded.travel

        currentPlayer.moneyData = payload.money
        currentPlayer.battleStats = payload.battleStats
        if let attacks = payload.recentAttacks { currentPlayer.recentAttacks = attacks }
        if let properties = payload.properties { currentPlayer.propertiesData = properties }
        currentPlayer.stocksData = payload.stocks

        currentPlayer.lastUpdated = time.now
        currentPlayer.lastFetchTime = receivedAt
        polling.errorMsg = nil

        liveNextAction.manageLiveTimer()
        widgets.publishWidgets()
        feedback.checkFeedbackPrompt()
    }

    // MARK: - Slower user sources

    private func fetchActivityData() async {
        guard requester.isDue("user.activity"),
              let payload = await requester.fetchDecodable("user.activity", as: UserActivityPayload.self).value
        else { return }
        if let events = payload.events { player.activityEvents = events }
        if let attacks = payload.recentAttacks { player.recentAttacks = attacks }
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
        player.virus = value
        if liveNextAction.menuBarNextEventEnabled {
            liveNextAction.manageLiveTimer()
        }
        widgets.publishWidgets()
        if let wasProgramming, value == nil || value?.itemID != wasProgramming.itemID,
           notifications.coordinator.shouldFireOnce(AlertKey.virusReady, epoch: "\(wasProgramming.until)") {
            notifications.sendAlert(
                title: "Virus ready 💾",
                body: "\(wasProgramming.name) has finished programming",
                type: .virusReady
            )
        }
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
        defer { widgets.publishWidgets() }
        var scheduleChanged = false
        switch payload.organizedCrime {
        case .unchanged:
            break
        case .replace(let value):
            player.organizedCrime = value
            player.organizedCrimeUnavailableReason = nil
            scheduleChanged = true
            if shouldNotifyOCReady(value), let value {
                notifications.sendAlert(
                    title: "OC Ready! 💼",
                    body: "\(value.name) is ready to execute",
                    type: .ocReady
                )
            }
        case .unavailable(let message):
            player.organizedCrime = nil
            player.organizedCrimeUnavailableReason = message
            scheduleChanged = true
        }
        if case .replace(let value) = payload.refills { player.refills = value }
        if case .replace(let value) = payload.education {
            let previousCourse = player.education?.current
            player.education = value
            scheduleChanged = true
            if shouldNotifyEducationComplete(previous: previousCourse, current: value.current) {
                notifications.sendAlert(
                    title: "Education complete",
                    body: "Your course finished. Enroll in the next one.",
                    type: .educationComplete
                )
            }
        }
        if scheduleChanged && liveNextAction.menuBarNextEventEnabled {
            liveNextAction.manageLiveTimer()
        }
        if case .replace(let value) = payload.bounties {
            let incoming = payload.bountiesTimestamp.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            player.bountiesFetchedAt = time.now
            player.bountiesCacheDelay = payload.bountiesDelay.map(TimeInterval.init)
            if incoming == nil || player.bountiesDataTimestamp == nil || incoming! > player.bountiesDataTimestamp! {
                player.bountiesDataTimestamp = incoming
                player.bountiesOnMe = value
                notifyBountiesOnMe()
            }
        }
        if case .replace(let counts) = payload.notifications {
            player.notificationCounts = counts
            player.unreadMessages = counts.messages
            notifications.checkInboxNotifications(counts)
        }
    }

    func shouldNotifyOCReady(_ oc: OrganizedCrime2?) -> Bool {
        guard let oc, oc.isReady(at: serverNow) else { return false }
        return notifications.coordinator.shouldFireOnce(AlertKey.ocReady, epoch: "\(oc.id)")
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
        return notifications.coordinator.shouldFireOnce(AlertKey.educationComplete, epoch: epoch)
    }

    /// `shouldFireOnce` tests and records, keyed by the bounty id, so each bounty
    /// announces itself once and stays quiet for as long as it hangs there.
    private func notifyBountiesOnMe() {
        let fresh = player.bountiesOnMe.filter {
            notifications.coordinator.shouldFireOnce(AlertKey.bounty($0.id), epoch: $0.id)
        }
        guard let banner = Self.bountyBanner(for: fresh) else { return }
        notifications.sendAlert(title: banner.title, body: banner.body, type: .bountyOnMe)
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
