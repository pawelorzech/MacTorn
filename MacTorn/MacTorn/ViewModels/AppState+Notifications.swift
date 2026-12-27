import Foundation

extension AppState {
    func checkNotifications(newData: TornResponse, money: MoneyData? = nil, properties: [PropertyInfo]? = nil) {
        notifications.checkNotifications(
            newData: newData,
            money: money,
            properties: properties,
            cooldownEnds: player.cooldownEnds,
            previousTravel: player.previousTravel,
            serverClock: player.serverClock
        )
    }

    func shouldFireCooldownReady(_ kind: CooldownKind, seconds: Int) -> Bool {
        notifications.shouldFireCooldownReady(kind, seconds: seconds)
    }

    func shouldFireBarThreshold(_ rule: NotificationRule, percentage: Double) -> Bool {
        notifications.shouldFireBarThreshold(rule, percentage: percentage)
    }

    func shouldFireReleased(_ status: Status?) -> Bool {
        notifications.shouldFireReleased(status)
    }

    func shouldFireCityBankReady(_ money: MoneyData?) -> Bool {
        notifications.shouldFireCityBankReady(money)
    }

    func checkChainNotification(fromPoll: Bool = true) {
        let chain = liveChain
        let isActive = chain?.isActive == true
        let remaining = isActive ? (chain?.timeoutRemaining(at: serverNow) ?? 0) : 0
        notifications.checkChainNotification(fromPoll: fromPoll, remaining: remaining, isActive: isActive)
    }

    func chainExpiringShouldFire(
        _ chain: Chain?,
        threshold: Int = AppState.chainWarningThreshold,
        fromPoll: Bool = true
    ) -> Bool {
        notifications.chainExpiringShouldFire(chain, at: serverNow, threshold: threshold, fromPoll: fromPoll)
    }

    func sendAlert(
        title: String,
        body: String,
        type: NotificationType,
        url: URL? = nil,
        sound: NotificationSound? = nil,
        identifier: String? = nil
    ) {
        notifications.sendAlert(
            title: title,
            body: body,
            type: type,
            url: url,
            sound: sound,
            identifier: identifier
        )
    }

    func checkInboxNotifications(_ counts: TornNotifications) {
        notifications.checkInboxNotifications(counts)
    }

    func checkRefillReminder(_ refills: Refills) {
        notifications.checkRefillReminder(refills, at: serverNow)
    }

    func checkMissionNotifications(_ missions: UserMissions) {
        notifications.checkMissionNotifications(missions, at: serverNow)
    }

    /// Maximum age (in seconds) of cached `company.employees` / `company.stock` responses
    /// eligible to trigger pre-reset alerts (2x their 300-second refresh interval).
    static let companyPreResetDataMaxAge: TimeInterval = 600

    private func isCompanyEndpointFresh(_ endpointID: String, at now: Date) -> Bool {
        guard companion.errors[endpointID] == nil,
              companion.notAvailable[endpointID] == nil,
              let checked = companion.fetchedAt[endpointID] else {
            return false
        }
        return now.timeIntervalSince(checked) < Self.companyPreResetDataMaxAge
    }

    private func hasFreshCompanyAlertData(at now: Date) -> Bool {
        let needsEmployees = alertPreferences.companyAddictionAlertEnabled
            || alertPreferences.companyInactiveEmployeesAlertEnabled
        let needsStock = alertPreferences.companyLowStockAlertEnabled
        return (needsEmployees && isCompanyEndpointFresh("company.employees", at: now))
            || (needsStock && isCompanyEndpointFresh("company.stock", at: now))
    }

    /// Evaluates the director-only pre-reset company rules (employee addiction, inactive
    /// employees, low stock) against the latest fresh company state when the Company module
    /// is enabled.
    func checkCompanyPreResetAlerts() {
        guard companion.enabled.contains(.company) else { return }
        let hasCompanyAccess = requester.keyInfo?.access.company == true
            && requester.keyInfo?.user.companyId != nil
        let localNow = time.now
        let freshEmployees = isCompanyEndpointFresh("company.employees", at: localNow) ? companion.companyEmployees : []
        let freshStock = isCompanyEndpointFresh("company.stock", at: localNow) ? companion.companyStock : []
        guard !freshEmployees.isEmpty || !freshStock.isEmpty else { return }
        notifications.checkCompanyPreResetAlerts(
            employees: freshEmployees,
            stock: freshStock,
            hasCompanyAccess: hasCompanyAccess,
            at: serverNow
        )
    }

    func cancelCompanyPreResetAlertSchedule() {
        companyPreResetTask?.cancel()
        companyPreResetTask = nil
    }

    /// Evaluates company pre-reset alerts immediately and schedules a timer for the next
    /// pre-reset window entry so fresh cached director data can alert as soon as the window
    /// opens without waiting for the 300-second company refresh interval.
    func syncCompanyPreResetAlertSchedule() {
        cancelCompanyPreResetAlertSchedule()
        checkCompanyPreResetAlerts()

        let hasCompanyAccess = requester.keyInfo?.access.company == true
            && requester.keyInfo?.user.companyId != nil
        guard companion.enabled.contains(.company),
              alertPreferences.masterEnabled,
              alertPreferences.hasAnyCompanyAlertEnabled,
              hasCompanyAccess,
              hasFreshCompanyAlertData(at: time.now) else {
            return
        }

        let now = serverNow
        let leadSeconds = TimeInterval(alertPreferences.effectiveCompanyResetLeadMinutes * 60)
        let nextReset = CompanyResetSchedule.nextResetDate(after: now)
        var targetWindowStart = nextReset.addingTimeInterval(-leadSeconds)
        if targetWindowStart <= now {
            let followingReset = CompanyResetSchedule.nextResetDate(after: nextReset)
            targetWindowStart = followingReset.addingTimeInterval(-leadSeconds)
        }

        let delay = targetWindowStart.timeIntervalSince(now)
        guard delay > 0 else { return }

        let sleep = companyPreResetSleep
        companyPreResetTask = Task { [weak self] in
            try? await sleep(delay)
            guard !Task.isCancelled else { return }
            self?.syncCompanyPreResetAlertSchedule()
        }
    }

    func updateChainThreshold(id: String, enabled: Bool) {
        notifications.updateChainThreshold(id: id, enabled: enabled)
    }

    func updateNotificationRule(id: String, enabled: Bool? = nil, threshold: Int? = nil) {
        notifications.updateNotificationRule(id: id, enabled: enabled, threshold: threshold)
    }

    var alertSuppressionState: AlertSuppressionState {
        notifications.suppressionState()
    }

    func muteAlerts(for preset: QuickMutePreset) {
        notifications.muteAlerts(for: preset)
    }

    func resumeAlerts() {
        notifications.resumeAlerts()
    }

    func expireAlertMuteIfNeeded() {
        notifications.expireMuteIfNeeded()
    }

    func syncScheduledTravelNotifications() {
        notifications.syncScheduledTravelNotifications(
            travel: player.data?.travel,
            serverClock: player.serverClock
        )
    }

    func syncScheduledCooldownAndReleaseNotifications() {
        notifications.syncScheduledCooldownAndReleaseNotifications(
            cooldownEnds: player.cooldownEnds,
            status: player.data?.status,
            serverClock: player.serverClock
        )
    }

    func syncScheduledCalendarNotifications() {
        notifications.syncScheduledCalendarNotifications(
            entries: companion.loadedCalendarEntries,
            serverClock: player.serverClock
        )
    }

    func loadNotificationRules() {
        notifications.loadNotificationRules()
    }

    func saveNotificationRules() {
        notifications.saveNotificationRules()
    }

    func updateTravelNotificationSetting(_ setting: TravelNotificationSetting) {
        notifications.updateTravelNotificationSetting(
            setting,
            travel: player.data?.travel,
            serverClock: player.serverClock
        )
    }

    // MARK: - Foreign stock restock alerts & background polling

    static let foreignStockPollInterval: TimeInterval = 300

    var foreignStockAlertDeliveryState: ForeignStockAlertDeliveryState {
        notifications.foreignStockAlertDeliveryState
    }

    var isForeignStockBackgroundPollingEligible: Bool {
        foreignStocks.isEnabled
            && foreignStocks.hasActiveWatchRules
            && alertPreferences.masterEnabled
            && alertPreferences.foreignStockRestockEnabled
    }

    /// Background foreign stock polling runs only while app polling is active, live foreign
    /// stocks are opted in, at least one watch rule is enabled, and restock alerts are enabled.
    /// Turning any of these off stops the timer and cancels any in-flight polling-owned fetch
    /// without interrupting an open panel's initial load or manual refresh.
    func syncForeignStockPolling() {
        guard pollTimer.isRunning, isForeignStockBackgroundPollingEligible else {
            let shouldCancel = !isForeignStockBackgroundPollingEligible
            stopForeignStockPolling(cancelInFlight: shouldCancel)
            return
        }
        guard !foreignStockTimer.isRunning else { return }
        foreignStockTimer.start(every: Self.foreignStockPollInterval) { [weak self] in
            self?.refreshForeignStocksInBackground()
        }
    }

    func stopForeignStockPolling(cancelInFlight: Bool = false) {
        foreignStockTimer.stop()
        if cancelInFlight {
            foreignStocks.cancelBackgroundPollingFetch()
        }
    }

    func refreshForeignStocksInBackground() {
        guard isForeignStockBackgroundPollingEligible else {
            stopForeignStockPolling(cancelInFlight: true)
            return
        }
        Task { [weak self] in
            guard let self, self.isForeignStockBackgroundPollingEligible else { return }
            await self.foreignStocks.refreshIfDue(
                isConnected: self.connectivity.isConnected,
                origin: .backgroundPolling
            )
        }
    }

    /// Seeds a watch rule's rising-edge latch against the currently displayed snapshot (if any)
    /// without posting a banner, so adding or adjusting a rule while stock is below threshold
    /// fires cleanly on the next restock and adding while already in stock stays silent.
    func seedForeignStockRestockLatch(for rule: ForeignStockWatchRule) {
        guard rule.enabled,
              let entry = foreignStocks.snapshot?.entries.first(where: { $0.id == rule.id }) else { return }
        let isAboveThreshold = entry.quantity >= rule.minimumQuantity
        _ = notificationCoordinator.shouldFireOnEdge(
            AlertKey.foreignStockRestock(country: rule.country, itemId: rule.itemId),
            active: isAboveThreshold,
            seedOnFirstSight: true
        )
    }

    /// Evaluates an updated foreign stock snapshot against all enabled watch rules using
    /// rising-edge latches (`seedOnFirstSight: true`), collapsing multiple restocks from the
    /// same snapshot into one summary notification.
    func evaluateForeignStockRestockAlerts(for snapshot: ForeignStockSnapshot) {
        let enabledRules = foreignStocks.watchRules.filter(\.enabled)
        guard !enabledRules.isEmpty else { return }

        let entriesByID = Dictionary(
            snapshot.entries.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )

        var triggered: [ForeignStockRestockAlert] = []
        notificationCoordinator.batched {
            for rule in enabledRules {
                // A missing row can mean a partial or fallback feed, not an observed zero.
                guard let entry = entriesByID[rule.id] else { continue }
                let isAboveThreshold = entry.quantity >= rule.minimumQuantity
                let shouldFire = notificationCoordinator.shouldFireOnEdge(
                    AlertKey.foreignStockRestock(country: rule.country, itemId: rule.itemId),
                    active: isAboveThreshold,
                    seedOnFirstSight: true
                )
                if shouldFire {
                    triggered.append(ForeignStockRestockAlert(rule: rule, entry: entry))
                }
            }
        }

        postForeignStockRestockAlerts(triggered)
    }

    /// Posts a single detailed banner for one alert, or a summary banner listing up to three
    /// items (with a `" +N more"` suffix when additional alerts were coalesced) for a batch.
    func postBatchAlert<Alert>(
        _ alerts: [Alert],
        type: NotificationType,
        single: (Alert) -> (title: String, body: String),
        batchTitle: (Int) -> String,
        summaryLabel: (Alert) -> String
    ) {
        guard let first = alerts.first else { return }
        if alerts.count == 1 {
            let content = single(first)
            sendAlert(title: content.title, body: content.body, type: type)
            return
        }
        let preview = alerts.prefix(3).map(summaryLabel).joined(separator: ", ")
        let extra = alerts.count > 3 ? " +\(alerts.count - 3) more" : ""
        sendAlert(title: batchTitle(alerts.count), body: "\(preview)\(extra)", type: type)
    }

    /// One banner for a single restock, a summary banner for two or more in the same poll.
    func postForeignStockRestockAlerts(_ alerts: [ForeignStockRestockAlert]) {
        postBatchAlert(
            alerts,
            type: .foreignStockRestock,
            single: { alert in
                let entry = alert.entry
                return (
                    title: "Restock Alert: \(entry.name)",
                    body: "\(entry.country.rawValue) has \(TornFormatter.formatNumber(entry.quantity)) in stock (Buy \(TornFormatter.formatMoney(entry.buyPrice)))"
                )
            },
            batchTitle: { "\($0) foreign stock restocks" },
            summaryLabel: { "\($0.entry.name) (\($0.entry.country.rawValue))" }
        )
    }

    // MARK: - NPC loot advance alerts & background polling

    static let npcLootPollInterval: TimeInterval = 300

    var isNPCLootBackgroundPollingEligible: Bool {
        npcLoot.isEnabled
            && alertPreferences.masterEnabled
            && alertPreferences.hasAnyNPCLootAlertEnabled
    }

    func syncScheduledNPCLootNotifications() {
        guard npcLoot.isEnabled else {
            notifications.cancelNPCLootAlerts()
            return
        }
        notifications.syncScheduledNPCLootNotifications(
            snapshot: npcLoot.snapshot,
            serverClock: player.serverClock
        )
    }

    func syncScheduledRankedWarNotifications() {
        notifications.syncScheduledRankedWarNotifications(
            wars: faction.wars,
            myFactionId: faction.basic?.factionId,
            serverClock: player.serverClock
        )
    }

    /// Background NPC loot polling runs only while app polling is active, NPC loot timers
    /// are opted in, and at least one NPC loot or Loot Rangers alert is enabled. Turning
    /// any of these off stops the timer and cancels any in-flight background fetch without
    /// disturbing an open Attacks tab refresh.
    func syncNPCLootPolling() {
        guard pollTimer.isRunning, isNPCLootBackgroundPollingEligible else {
            let shouldCancel = !isNPCLootBackgroundPollingEligible
            stopNPCLootPolling(cancelInFlight: shouldCancel)
            return
        }
        guard !npcLootTimer.isRunning else { return }
        npcLootTimer.start(every: Self.npcLootPollInterval) { [weak self] in
            self?.refreshNPCLootInBackground()
        }
    }

    func stopNPCLootPolling(cancelInFlight: Bool = false) {
        npcLootTimer.stop()
        if cancelInFlight {
            npcLoot.cancelBackgroundPollingFetch()
        }
    }

    func refreshNPCLootInBackground() {
        guard isNPCLootBackgroundPollingEligible else {
            stopNPCLootPolling(cancelInFlight: true)
            return
        }
        Task { [weak self] in
            guard let self, self.isNPCLootBackgroundPollingEligible else { return }
            await self.npcLoot.refreshIfDue(
                isConnected: self.connectivity.isConnected,
                origin: .backgroundPolling
            )
        }
    }
}
