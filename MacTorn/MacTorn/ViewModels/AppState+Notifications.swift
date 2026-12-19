import Foundation

extension AppState {
    static var alertPreferencesKey: String { NotificationSettingsStore.alertPreferencesKey }

    func checkNotifications(newData: TornResponse, money: MoneyData? = nil) {
        notifications.checkNotifications(
            newData: newData,
            money: money,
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

    var hasLatchedChainDanger: Bool {
        notifications.hasLatchedChainDanger
    }

    func checkChainNotification(fromPoll: Bool = true) {
        let chain = liveChain
        let isActive = chain?.isActive == true
        let remaining = isActive ? (chain?.timeoutRemaining(at: serverNow) ?? 0) : 0
        notifications.checkChainNotification(fromPoll: fromPoll, remaining: remaining, isActive: isActive)
    }

    func checkChainNotification(
        fromPoll: Bool,
        remaining: Int,
        isActive: Bool
    ) {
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

    func saveAlertPreferences() {
        notifications.saveAlertPreferences()
    }

    func updateChainThreshold(id: String, enabled: Bool) {
        notifications.updateChainThreshold(id: id, enabled: enabled)
    }

    func updateNotificationRule(id: String, enabled: Bool? = nil, threshold: Int? = nil) {
        notifications.updateNotificationRule(id: id, enabled: enabled, threshold: threshold)
    }

    func syncScheduledTravelNotifications() {
        notifications.syncScheduledTravelNotifications(
            travel: player.data?.travel,
            serverClock: player.serverClock
        )
    }

    func loadNotificationRules() {
        notifications.loadNotificationRules()
    }

    func saveNotificationRules() {
        notifications.saveNotificationRules()
    }

    func loadTravelNotificationSettings() {
        notifications.loadTravelNotificationSettings()
    }

    func saveTravelNotificationSettings() {
        notifications.saveTravelNotificationSettings()
    }

    func updateTravelNotificationSetting(_ setting: TravelNotificationSetting) {
        notifications.updateTravelNotificationSetting(
            setting,
            travel: player.data?.travel,
            serverClock: player.serverClock
        )
    }

    func cancelLandingAlerts() {
        notifications.cancelLandingAlerts()
    }

    func scheduleTravelNotifications(for travel: Travel) {
        notifications.scheduleTravelNotifications(for: travel, serverClock: player.serverClock)
    }
}
