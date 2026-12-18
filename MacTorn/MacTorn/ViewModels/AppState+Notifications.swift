import Foundation

extension AppState {
    /// Evaluates every per-poll alert against the *persistent* latches in `notificationCoordinator`
    /// rather than in-memory `previous*` snapshots. Those start `nil` on each launch, so an edge that
    /// fell across a restart (a cooldown ending, a bar filling or a hospital stay expiring while
    /// MacTorn was closed) would never announce. The persistent latches also remember the *cleared*
    /// state, so the first observation of a key seeds silently instead of producing a banner storm on a
    /// fresh install, and they remember *when* they were written, so a pre-quit state older than the
    /// coordinator's staleness window seeds too.
    func checkNotifications(newData: TornResponse) {
        // ~9 latch predicates are evaluated below; the batch collapses their persistence into one
        // UserDefaults write instead of one per predicate.
        notificationCoordinator.batched {
            evaluateNotifications(newData: newData)
        }
    }

    private func evaluateNotifications(newData: TornResponse) {
        if let current = newData.bars {
            checkBarNotifications(bar: current.energy, barType: .energy)
            checkBarNotifications(bar: current.nerve, barType: .nerve)
            checkBarNotifications(bar: current.happy, barType: .happy)
            checkBarNotifications(bar: current.life, barType: .life)
        }

        if let currentCD = newData.cooldowns {
            if shouldFireCooldownReady(.drug, seconds: currentCD.drug),
               alertPreferences.drugReadyEnabled {
                sendAlert(title: "Drug Ready! 💊", body: "Drug cooldown has ended", type: .drugReady)
            }
            if shouldFireCooldownReady(.medical, seconds: currentCD.medical),
               alertPreferences.medicalReadyEnabled {
                sendAlert(title: "Medical Ready! 🏥", body: "Medical cooldown has ended", type: .medicalReady)
            }
            if shouldFireCooldownReady(.booster, seconds: currentCD.booster),
               alertPreferences.boosterReadyEnabled {
                sendAlert(title: "Booster Ready! 🚀", body: "Booster cooldown has ended", type: .boosterReady)
            }
        }

        if let prevTravel = player.previousTravel, let currentTravel = newData.travel {
            if prevTravel.isTraveling && !currentTravel.isTraveling {
                if alertPreferences.landedEnabled {
                    sendAlert(title: "Landed!", body: "You have arrived in \(currentTravel.destination ?? "destination")", type: .landed)
                }
                cancelLandingAlerts()
            }
            if !prevTravel.isTraveling && currentTravel.isTraveling {
                scheduleTravelNotifications(for: currentTravel)
            }
        } else if let currentTravel = newData.travel, currentTravel.isTraveling, player.previousTravel == nil {
            // First data fetch while traveling
            scheduleTravelNotifications(for: currentTravel)
        }

        // The chain check does NOT live here: chain data arrives on the faction endpoint, not in this
        // user snapshot. It fires from `checkChainNotification()` when the faction payload lands.

        if shouldFireReleased(newData.status), alertPreferences.releasedEnabled {
            sendAlert(title: "Released! 🎉", body: "You are now free", type: .released)
        }
    }

    // MARK: - Persistent alert predicates
    //
    // Each is a pure function of (persisted latch, this poll's value), which keeps notification
    // behaviour provable without delivering anything.

    /// Whether the "<kind> Ready!" alert should fire for a cooldown now at `seconds`.
    /// Rising edge on running→ready, re-armed when the cooldown restarts. The first ever
    /// observation of the kind seeds silently, so launching into three ready cooldowns is
    /// not three banners.
    func shouldFireCooldownReady(_ kind: CooldownKind, seconds: Int) -> Bool {
        notificationCoordinator.shouldFireOnEdge(
            AlertKey.cooldownReady(kind),
            active: seconds <= 0,
            seedOnFirstSight: true
        )
    }

    /// Whether `rule` should fire for a bar now at `percentage`. Rising edge on crossing
    /// the rule's threshold (`>=` for normal bars, `<=` for falling rules like `life_low`),
    /// re-armed when the bar moves back across it. Latched per rule, so two rules on the
    /// same bar (80% and 100%) announce independently, and a rule added while its threshold
    /// is already met seeds instead of firing at once.
    func shouldFireBarThreshold(_ rule: NotificationRule, percentage: Double) -> Bool {
        guard rule.enabled else { return false }
        let active = rule.isFallingThreshold
            ? percentage <= Double(rule.threshold)
            : percentage >= Double(rule.threshold)
        return notificationCoordinator.shouldFireOnEdge(
            AlertKey.bar(rule),
            active: active,
            seedOnFirstSight: true
        )
    }

    /// Whether the "Released!" alert should fire for this status. Rising edge on
    /// confinement→okay. A `nil` status is a gap in the data, not a release: it neither
    /// fires nor touches the latch, so a poll that fails mid-hospital-stay does not
    /// destroy the pending edge. States that are neither okay nor confinement (travelling,
    /// abroad) are likewise inert — landing back home is not a jail release.
    func shouldFireReleased(_ status: Status?) -> Bool {
        guard let status else { return false }
        let confined = status.isInHospital || status.isInJail
        guard status.isOkay || confined else { return false }
        return notificationCoordinator.shouldFireOnEdge(
            AlertKey.released,
            active: status.isOkay,
            seedOnFirstSight: true
        )
    }

    /// Evaluates stepped chain-expiring thresholds against `serverNow`. Called both from
    /// `fetchFactionData()` (`fromPoll: true`) and every second from `tick()` (`fromPoll: false`).
    ///
    /// Steady-state `tick()` calls check the in-memory `chainThresholdDangerState` map first so
    /// `notificationCoordinator.shouldFireOnEdge` (and its `UserDefaults` flush) is only invoked
    /// when a threshold enters or leaves danger, or during a faction poll.
    func checkChainNotification(fromPoll: Bool = true) {
        guard alertPreferences.chainExpiringEnabled else { return }
        let thresholds = alertPreferences.enabledChainThresholds
        guard !thresholds.isEmpty else { return }
        let chain = liveChain
        let remaining = chain?.timeoutRemaining(at: serverNow) ?? 0
        let isActive = chain?.isActive == true

        let needsCoordinatorUpdate = fromPoll || thresholds.contains { setting in
            let inDanger = isActive && remaining > 0 && remaining <= setting.secondsRemaining
            let previous = chainThresholdDangerState[setting.secondsRemaining]
            if previous == inDanger {
                return false
            }
            if previous == nil && !inDanger {
                chainThresholdDangerState[setting.secondsRemaining] = false
                return false
            }
            return true
        }
        guard needsCoordinatorUpdate else { return }

        var firedThresholds: [Int] = []
        notificationCoordinator.batched {
            for setting in thresholds {
                if chainExpiringShouldFire(chain, threshold: setting.secondsRemaining, fromPoll: fromPoll) {
                    firedThresholds.append(setting.secondsRemaining)
                }
            }
        }

        // Coalesce simultaneous threshold crossings (e.g. on launch or wake from sleep)
        // into a single alert for the most urgent crossed threshold, using a stable banner
        // identifier so macOS replaces any prior chain warning banner in place.
        guard firedThresholds.min() != nil else { return }
        let soundOverride = alertPreferences.effectiveChainSound
        sendAlert(
            title: "Chain Expiring! ⚠️",
            body: "Chain timeout in \(remaining) seconds!",
            type: .chainExpiring,
            sound: soundOverride,
            identifier: "chainExpiring"
        )
    }

    /// Decides whether the "Chain Expiring!" alert should fire for `threshold` seconds remaining.
    /// Fires once when the chain enters the danger window (`0 < remaining <= threshold`) and re-arms
    /// once the chain leaves it (a hit raises the timeout, or the chain ends or drops). Persisted per
    /// threshold via `AlertKey.chainExpiring(seconds:)` so relaunches mid-window stay silent.
    /// `internal` for `@testable` coverage.
    func chainExpiringShouldFire(
        _ chain: Chain?,
        threshold: Int = AppState.chainWarningThreshold,
        fromPoll: Bool = true
    ) -> Bool {
        let remaining = chain?.timeoutRemaining(at: serverNow) ?? 0
        let inDanger = (chain?.isActive == true)
            && remaining > 0
            && remaining <= threshold

        let previous = chainThresholdDangerState[threshold]
        if !fromPoll {
            if previous == inDanger {
                return false
            }
            if previous == nil && !inDanger {
                chainThresholdDangerState[threshold] = false
                return false
            }
        }

        chainThresholdDangerState[threshold] = inDanger
        return notificationCoordinator.shouldFireOnEdge(
            AlertKey.chainExpiring(seconds: threshold),
            active: inDanger
        )
    }

    private func checkBarNotifications(bar: Bar, barType: NotificationRule.BarType) {
        for rule in notificationRules where rule.barType == barType {
            guard shouldFireBarThreshold(rule, percentage: bar.percentage) else { continue }

            let title: String
            let notificationType: NotificationType
            switch barType {
            case .energy:
                title = "Energy \(rule.threshold)%! ⚡️"
                notificationType = .energy
            case .nerve:
                title = "Nerve \(rule.threshold)%! 💪"
                notificationType = .nerve
            case .happy:
                title = "Happy \(rule.threshold)%! 😊"
                notificationType = .happy
            case .life:
                title = rule.isFallingThreshold
                    ? "Life low (\(rule.threshold)%)! ❤️"
                    : "Life \(rule.threshold)%! ❤️"
                notificationType = .life
            }
            sendAlert(title: title, body: "\(barType.rawValue) is now at \(bar.current)/\(bar.maximum)", type: notificationType,
                      sound: rule.soundOverride)
        }
    }

    /// Single delivery seam for immediate alerts: honours the master mute switch, the per-alert toggles for OC / virus / education / bounty, and applies
    /// the shared alert sound (or a per-rule `sound` override) without duplicating `NSSound` playback.
    func sendAlert(
        title: String,
        body: String,
        type: NotificationType,
        url: URL? = nil,
        sound: NotificationSound? = nil,
        identifier: String? = nil
    ) {
        guard alertPreferences.masterEnabled else { return }
        switch type {
        case .ocReady: guard alertPreferences.ocReadyEnabled else { return }
        case .virusReady: guard alertPreferences.virusReadyEnabled else { return }
        case .educationComplete: guard alertPreferences.educationCompleteEnabled else { return }
        case .bountyOnMe: guard alertPreferences.bountyOnMeEnabled else { return }
        case .foreignStockRestock: guard alertPreferences.foreignStockRestockEnabled else { return }
        default: break
        }
        notifier.send(
            title: title,
            body: body,
            type: type,
            url: url,
            sound: sound ?? alertPreferences.sound,
            identifier: identifier
        )
    }
}

extension AppState {
    private static var notificationRulesKey: String { "notificationRules" }
    private static var travelSettingsKey: String { "travelNotificationSettings" }
    static var alertPreferencesKey: String { "alertPreferences" }

    func saveAlertPreferences() {
        defaults.setEncoded(alertPreferences, forKey: Self.alertPreferencesKey)
    }

    func updateChainThreshold(id: String, enabled: Bool) {
        guard let index = alertPreferences.chainThresholds.firstIndex(where: { $0.id == id }) else { return }
        alertPreferences.chainThresholds[index].enabled = enabled
    }

    func updateNotificationRule(id: String, enabled: Bool? = nil, threshold: Int? = nil) {
        guard let index = notificationRules.firstIndex(where: { $0.id == id }) else { return }
        if let enabled {
            notificationRules[index].enabled = enabled
        }
        if let threshold {
            notificationRules[index].threshold = min(100, max(1, threshold))
        }
        saveNotificationRules()
    }

    func syncScheduledTravelNotifications() {
        if let travel = player.data?.travel, travel.isTraveling {
            scheduleTravelNotifications(for: travel)
        } else if !alertPreferences.masterEnabled {
            cancelLandingAlerts()
        }
    }

    func loadNotificationRules() {
        if let rules = defaults.decoded([NotificationRule].self, forKey: Self.notificationRulesKey) {
            notificationRules = rules
        } else {
            notificationRules = NotificationRule.defaults
            saveNotificationRules()
        }
    }

    func saveNotificationRules() {
        defaults.setEncoded(notificationRules, forKey: Self.notificationRulesKey)
    }

    func loadTravelNotificationSettings() {
        if let settings = defaults.decoded([TravelNotificationSetting].self, forKey: Self.travelSettingsKey) {
            travelNotificationSettings = settings
        } else {
            travelNotificationSettings = TravelNotificationSetting.defaults
            saveTravelNotificationSettings()
        }
    }

    func saveTravelNotificationSettings() {
        defaults.setEncoded(travelNotificationSettings, forKey: Self.travelSettingsKey)
    }

    func updateTravelNotificationSetting(_ setting: TravelNotificationSetting) {
        if let index = travelNotificationSettings.firstIndex(where: { $0.id == setting.id }) {
            travelNotificationSettings[index] = setting
            saveTravelNotificationSettings()
            if let travel = player.data?.travel, travel.isTraveling {
                scheduleTravelNotifications(for: travel)
            }
        }
    }

    func cancelLandingAlerts() {
        notifier.cancelPending(identifiers: TravelNotificationSetting.defaults.map(\.notificationIdentifier))
    }

    func scheduleTravelNotifications(for travel: Travel) {
        cancelLandingAlerts()
        guard alertPreferences.masterEnabled else { return }

        // `travel.timestamp` is an absolute *server* timestamp, but a scheduled local notification fires
        // on the *Mac's* clock, so convert back through the skew.
        guard travel.isTraveling, let arrival = travel.timestamp, arrival > 0 else { return }
        let arrivalDate = player.serverClock.localDate(forServerTimestamp: arrival)

        for setting in travelNotificationSettings where setting.enabled {
            let notificationDate = arrivalDate.addingTimeInterval(-Double(setting.secondsBefore))

            if notificationDate > time.now {
                let identifier = setting.notificationIdentifier
                let timeText: String
                if setting.secondsBefore >= 60 {
                    timeText = "\(setting.secondsBefore / 60) minute\(setting.secondsBefore >= 120 ? "s" : "")"
                } else {
                    timeText = "\(setting.secondsBefore) seconds"
                }

                notifier.schedule(
                    title: "Landing Soon!",
                    body: "You will arrive in \(travel.destination ?? "your destination") in \(timeText)",
                    type: .travelApproaching,
                    at: notificationDate,
                    identifier: identifier,
                    sound: alertPreferences.sound
                )
            }
        }
    }

    // MARK: - Foreign stock restock alerts & background polling

    static let foreignStockPollInterval: TimeInterval = 300

    var isForeignStockBackgroundPollingEligible: Bool {
        foreignStocks.isEnabled
            && foreignStocks.hasActiveWatchRules
            && alertPreferences.masterEnabled
            && alertPreferences.foreignStockRestockEnabled
    }

    /// Background foreign stock polling runs only while app polling is active, live foreign
    /// stocks are opted in, at least one watch rule is enabled, and restock alerts are enabled.
    /// Turning any of these off stops the timer and cancels any in-flight fetch immediately.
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
            foreignStocks.cancel()
        }
    }

    func refreshForeignStocksInBackground() {
        guard isForeignStockBackgroundPollingEligible else {
            stopForeignStockPolling(cancelInFlight: true)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await self.foreignStocks.refreshIfDue(isConnected: self.connectivity.isConnected)
        }
    }

    /// Seeds a watch rule's rising-edge latch against the currently displayed snapshot (if any)
    /// without posting a banner, so adding or adjusting a rule while stock is below threshold
    /// fires cleanly on the next restock and adding while already in stock stays silent.
    func seedForeignStockRestockLatch(for rule: ForeignStockWatchRule) {
        guard rule.enabled, let snapshot = foreignStocks.snapshot else { return }
        let entry = snapshot.entries.first { $0.id == rule.id }
        guard snapshot.countryUpdatedAt[rule.country] != nil || entry != nil else { return }
        let isAboveThreshold = (entry?.quantity ?? 0) >= rule.minimumQuantity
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
                let entry = entriesByID[rule.id]
                guard snapshot.countryUpdatedAt[rule.country] != nil || entry != nil else {
                    continue
                }
                let quantity = entry?.quantity ?? 0
                let isAboveThreshold = quantity >= rule.minimumQuantity
                let shouldFire = notificationCoordinator.shouldFireOnEdge(
                    AlertKey.foreignStockRestock(country: rule.country, itemId: rule.itemId),
                    active: isAboveThreshold,
                    seedOnFirstSight: true
                )
                if shouldFire, let entry {
                    triggered.append(ForeignStockRestockAlert(rule: rule, entry: entry))
                }
            }
        }

        postForeignStockRestockAlerts(triggered)
    }

    /// One banner for a single restock, a summary banner for two or more in the same poll.
    func postForeignStockRestockAlerts(_ alerts: [ForeignStockRestockAlert]) {
        guard let first = alerts.first else { return }
        if alerts.count == 1 {
            let entry = first.entry
            sendAlert(
                title: "Restock Alert: \(entry.name)",
                body: "\(entry.country.rawValue) has \(TornFormatter.formatNumber(entry.quantity)) in stock (Buy \(TornFormatter.formatMoney(entry.buyPrice)))",
                type: .foreignStockRestock
            )
            return
        }
        let preview = alerts.prefix(3).map { "\($0.entry.name) (\($0.entry.country.rawValue))" }.joined(separator: ", ")
        let extra = alerts.count > 3 ? " +\(alerts.count - 3) more" : ""
        sendAlert(
            title: "\(alerts.count) foreign stock restocks",
            body: "\(preview)\(extra)",
            type: .foreignStockRestock
        )
    }
}
