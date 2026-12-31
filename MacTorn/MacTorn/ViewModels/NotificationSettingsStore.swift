import Foundation
import Observation

/// Narrow alert delivery and persistent deduplication seam shared by `AppState` and
/// `CompanionStore`, backed by `NotificationCoordinator`.
@MainActor
protocol AlertDispatching: AnyObject {
    func sendAlert(
        title: String,
        body: String,
        type: NotificationType,
        url: URL?,
        sound: NotificationSound?,
        identifier: String?
    )
    @discardableResult
    func newlyAvailable(_ values: Set<String>, forKey key: String) -> Set<String>
    @discardableResult
    func hasSnapshotChanged(_ snapshot: String, forKey key: String) -> Bool
    func forgetBaseline(forKey key: String)
}

extension AlertDispatching {
    func sendAlert(
        title: String,
        body: String,
        type: NotificationType,
        url: URL? = nil,
        sound: NotificationSound? = nil,
        identifier: String? = nil
    ) {
        sendAlert(title: title, body: body, type: type, url: url, sound: sound, identifier: identifier)
    }
}

/// Describes whether foreign stock restock alerts will be delivered or are muted by settings.
enum ForeignStockAlertDeliveryState: Equatable, Sendable {
    case active
    case masterNotificationsDisabled
    case restockAlertsDisabled

    var isMuted: Bool {
        self != .active
    }
}

/// One alert held back by mute or quiet hours, waiting for the digest.
struct SuppressedAlert: Codable, Equatable, Sendable {
    /// The notification identifier, or type and title; a repeat replaces the earlier entry.
    let key: String
    let type: String
    let title: String
}

/// Owns alert preferences, bar/travel notification rules, persistent alert deduplication
/// (`NotificationCoordinator`), scheduled landing notifications, and chain danger latches.
@MainActor
@Observable
final class NotificationSettingsStore: AlertDispatching, AccountResettable {
    private static var notificationRulesKey: String { "notificationRules" }
    private static var travelSettingsKey: String { "travelNotificationSettings" }
    nonisolated static let alertPreferencesKey = "alertPreferences"
    static let chainWarningThreshold = 60
    nonisolated static let suppressedAlertsKey = "suppressedAlertDigestQueue"
    nonisolated static let suppressedDigestIdentifier = "suppressedAlertDigest"
    static let suppressedAlertsLimit = 50

    var notificationRules: [NotificationRule] = NotificationRule.defaults {
        didSet {
            if !isApplyingHydration {
                notificationRulesHydrationGeneration &+= 1
            }
        }
    }
    var travelNotificationSettings: [TravelNotificationSetting] = TravelNotificationSetting.defaults {
        didSet {
            if !isApplyingHydration {
                travelSettingsHydrationGeneration &+= 1
                preserveInvalidatedTravelAlertIdentifiers(
                    from: oldValue,
                    replacingWith: travelNotificationSettings
                )
            }
        }
    }
    var alertPreferences: AlertPreferences = AlertPreferences() {
        didSet {
            if !isApplyingHydration {
                alertPreferencesHydrationGeneration &+= 1
            }
            guard alertPreferences != oldValue else { return }
            if alertPreferences.chainThresholds != oldValue.chainThresholds {
                cachedEnabledChainThresholds = alertPreferences.enabledChainThresholds
            }
            if !isApplyingHydration {
                saveAlertPreferences()
            }
            let suppressionChanged = alertPreferences.mutedUntil != oldValue.mutedUntil
                || alertPreferences.quietHoursEnabled != oldValue.quietHoursEnabled
                || alertPreferences.quietHoursStartMinutes != oldValue.quietHoursStartMinutes
                || alertPreferences.quietHoursEndMinutes != oldValue.quietHoursEndMinutes
                || alertPreferences.allowCriticalAlertsDuringQuietHours != oldValue.allowCriticalAlertsDuringQuietHours
            let travelSoundOrSuppressionChanged = alertPreferences.sound != oldValue.sound
                || suppressionChanged
            if travelSoundOrSuppressionChanged {
                invalidatedTravelAlertIdentifiers.formUnion(scheduledTravelAlertIdentifiers)
            }
            if alertPreferences.masterEnabled != oldValue.masterEnabled
                || travelSoundOrSuppressionChanged {
                onTravelNotificationSettingsChanged?()
            }
            if alertPreferences.masterEnabled != oldValue.masterEnabled
                || alertPreferences.chainExpiringEnabled != oldValue.chainExpiringEnabled
                || alertPreferences.chainThresholds != oldValue.chainThresholds {
                onChainAlertPreferencesChanged?()
            }
            if alertPreferences.masterEnabled != oldValue.masterEnabled
                || alertPreferences.sound != oldValue.sound
                || alertPreferences.rankedWarAlertsEnabled != oldValue.rankedWarAlertsEnabled
                || alertPreferences.rankedWarLeadMinutes != oldValue.rankedWarLeadMinutes
                || alertPreferences.rankedWarStartAlertEnabled != oldValue.rankedWarStartAlertEnabled
                || alertPreferences.rankedWarSound != oldValue.rankedWarSound
                || suppressionChanged {
                onRankedWarAlertPreferencesChanged?()
            }
            if alertPreferences.masterEnabled != oldValue.masterEnabled
                || alertPreferences.foreignStockRestockEnabled != oldValue.foreignStockRestockEnabled {
                onForeignStockAlertPreferencesChanged?()
            }
            if alertPreferences.masterEnabled != oldValue.masterEnabled
                || alertPreferences.sound != oldValue.sound
                || alertPreferences.npcLootLevel4Enabled != oldValue.npcLootLevel4Enabled
                || alertPreferences.npcLootLevel5Enabled != oldValue.npcLootLevel5Enabled
                || alertPreferences.lootRangersEnabled != oldValue.lootRangersEnabled
                || alertPreferences.npcLootLeadMinutes != oldValue.npcLootLeadMinutes
                || suppressionChanged {
                onNPCLootAlertPreferencesChanged?()
            }
            if alertPreferences.propertyRentLeadDays != oldValue.propertyRentLeadDays
                || alertPreferences.propertyRentIncludeTenants != oldValue.propertyRentIncludeTenants {
                onPropertyRentAlertPreferencesChanged?()
            }
            if alertPreferences.masterEnabled != oldValue.masterEnabled
                || alertPreferences.sound != oldValue.sound
                || alertPreferences.drugReadyEnabled != oldValue.drugReadyEnabled
                || alertPreferences.drugReadyLeadSeconds != oldValue.drugReadyLeadSeconds
                || alertPreferences.medicalReadyEnabled != oldValue.medicalReadyEnabled
                || alertPreferences.medicalReadyLeadSeconds != oldValue.medicalReadyLeadSeconds
                || alertPreferences.boosterReadyEnabled != oldValue.boosterReadyEnabled
                || alertPreferences.boosterReadyLeadSeconds != oldValue.boosterReadyLeadSeconds
                || alertPreferences.releasedEnabled != oldValue.releasedEnabled
                || alertPreferences.releasedLeadSeconds != oldValue.releasedLeadSeconds
                || suppressionChanged {
                onCooldownReleaseAlertPreferencesChanged?()
            }
            if alertPreferences.masterEnabled != oldValue.masterEnabled
                || alertPreferences.sound != oldValue.sound
                || alertPreferences.calendarEventEnabled != oldValue.calendarEventEnabled
                || alertPreferences.calendarEventLeadMinutes != oldValue.calendarEventLeadMinutes
                || suppressionChanged {
                onCalendarAlertPreferencesChanged?()
            }
            if alertPreferences.masterEnabled != oldValue.masterEnabled
                || alertPreferences.companyAddictionAlertEnabled != oldValue.companyAddictionAlertEnabled
                || alertPreferences.companyAddictionThreshold != oldValue.companyAddictionThreshold
                || alertPreferences.companyInactiveEmployeesAlertEnabled != oldValue.companyInactiveEmployeesAlertEnabled
                || alertPreferences.companyInactiveDaysThreshold != oldValue.companyInactiveDaysThreshold
                || alertPreferences.companyLowStockAlertEnabled != oldValue.companyLowStockAlertEnabled
                || alertPreferences.companyLowStockDaysThreshold != oldValue.companyLowStockDaysThreshold
                || alertPreferences.companyResetLeadMinutes != oldValue.companyResetLeadMinutes {
                onCompanyAlertPreferencesChanged?()
            }
            if !isApplyingHydration {
                notifier.updateAlertPreferences(alertPreferences)
                if alertPreferences.bannerSnoozeDuration != oldValue.bannerSnoozeDuration {
                    notifier.updateBannerSnoozeDuration(alertPreferences.bannerSnoozeDuration)
                }
                if alertPreferences.masterEnabled != oldValue.masterEnabled || suppressionChanged {
                    notifier.reconcilePendingSnoozes(
                        preferences: alertPreferences,
                        now: time.now,
                        calendar: calendar
                    )
                    // Turning alerts off altogether discards what mute or quiet hours held back.
                    if !alertPreferences.masterEnabled {
                        clearSuppressedAlerts()
                    }
                    deliverSuppressedDigestIfNeeded()
                    scheduleSuppressionEndTimer()
                }
            }
        }
    }

    @ObservationIgnored private(set) var alertPreferencesHydrationGeneration: UInt = 0
    @ObservationIgnored private(set) var notificationRulesHydrationGeneration: UInt = 0
    @ObservationIgnored private(set) var travelSettingsHydrationGeneration: UInt = 0
    @ObservationIgnored private var isApplyingHydration = false

    /// Pre-sorted enabled chain alert thresholds cached in memory so `tick()` and
    /// `checkChainNotification` never re-filter or re-sort `alertPreferences.chainThresholds`.
    @ObservationIgnored var cachedEnabledChainThresholds: [ChainAlertSetting] = AlertPreferences().enabledChainThresholds

    var foreignStockAlertDeliveryState: ForeignStockAlertDeliveryState {
        if !alertPreferences.masterEnabled {
            return .masterNotificationsDisabled
        }
        if !alertPreferences.foreignStockRestockEnabled {
            return .restockAlertsDisabled
        }
        return .active
    }
    /// In-memory mirror of each chain threshold's last danger state (`thresholdSeconds -> inDanger`).
    @ObservationIgnored var chainThresholdDangerState: [Int: Bool] = [:]

    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let notifier: Notifying
    @ObservationIgnored let coordinator: NotificationCoordinator
    @ObservationIgnored let time: TimeSource
    @ObservationIgnored let calendar: Calendar
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored nonisolated(unsafe) private var timeZoneObserver: NSObjectProtocol?
    @ObservationIgnored private var suppressionEndTask: Task<Void, Never>?

    @ObservationIgnored var onTravelNotificationSettingsChanged: (() -> Void)?
    @ObservationIgnored var onChainAlertPreferencesChanged: (() -> Void)?
    @ObservationIgnored var onRankedWarAlertPreferencesChanged: (() -> Void)?
    @ObservationIgnored var onForeignStockAlertPreferencesChanged: (() -> Void)?
    @ObservationIgnored var onNPCLootAlertPreferencesChanged: (() -> Void)?
    @ObservationIgnored var onPropertyRentAlertPreferencesChanged: (() -> Void)?
    @ObservationIgnored var onCooldownReleaseAlertPreferencesChanged: (() -> Void)?
    @ObservationIgnored var onCalendarAlertPreferencesChanged: (() -> Void)?
    @ObservationIgnored var externalAlertTypeEnabledProvider: ((NotificationType) -> Bool)?
    @ObservationIgnored var isSuppressedDigestDeliveryDeferredProvider: (() -> Bool)?
    @ObservationIgnored var onCompanyAlertPreferencesChanged: (() -> Void)?
    @ObservationIgnored private var invalidatedTravelAlertIdentifiers: Set<String> = []
    private static var scheduledTravelKey: String { "travelScheduledAlerts" }
    /// Pending landing alert identifiers. Persisted because the system keeps pending
    /// notifications across relaunches and custom/imported travel settings must stay cancellable.
    private var scheduledTravelAlertIdentifiers: [String] {
        get { defaults.stringArray(forKey: Self.scheduledTravelKey) ?? [] }
        set {
            let normalized = Array(Set(newValue)).sorted()
            if normalized.isEmpty {
                defaults.removeObject(forKey: Self.scheduledTravelKey)
            } else if normalized != scheduledTravelAlertIdentifiers {
                defaults.set(normalized, forKey: Self.scheduledTravelKey)
            }
        }
    }
    /// Arrival of the flight the pending landing alerts belong to, so an edited alert can be
    /// rescheduled while no travel snapshot is available.
    private struct ScheduledFlight: Codable {
        let arrival: Date
        let destination: String?
    }
    private static var scheduledFlightKey: String { "travelScheduledFlight" }
    private static var scheduledNPCLootKey: String { "npcLootScheduledAlerts" }
    /// Pending NPC loot requests (identifier to dedup key). Persisted because the system keeps
    /// pending notifications across relaunches and they must stay cancellable.
    private var scheduledNPCLootAlerts: [String: String] {
        get { defaults.dictionary(forKey: Self.scheduledNPCLootKey) as? [String: String] ?? [:] }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Self.scheduledNPCLootKey)
            } else if newValue != scheduledNPCLootAlerts {
                defaults.set(newValue, forKey: Self.scheduledNPCLootKey)
            }
        }
    }
    private static var scheduledCooldownReleaseKey: String { "cooldownReleaseScheduledAlerts" }
    /// Pending advance cooldown and release requests (identifier to dedup key). Persisted so
    /// pending notifications remain cancellable across relaunches and early release/revive.
    private var scheduledCooldownReleaseAlerts: [String: String] {
        get { defaults.dictionary(forKey: Self.scheduledCooldownReleaseKey) as? [String: String] ?? [:] }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Self.scheduledCooldownReleaseKey)
            } else if newValue != scheduledCooldownReleaseAlerts {
                defaults.set(newValue, forKey: Self.scheduledCooldownReleaseKey)
            }
        }
    }
    private struct ScheduledRankedWarAlert: Codable, Equatable {
        let alertKey: String
        let fireAtUnix: Int
        let soundRawValue: String?
    }
    private static var scheduledRankedWarKey: String { "rankedWarScheduledAlerts" }
    /// Pending Ranked War pre-start and kickoff notifications (identifier to dedup key and
    /// scheduled local fire timestamp). Persisted so pending requests remain cancellable
    /// across relaunches without forgetting epochs of alerts that already fired.
    private var scheduledRankedWarAlerts: [String: ScheduledRankedWarAlert] {
        get { defaults.decoded([String: ScheduledRankedWarAlert].self, forKey: Self.scheduledRankedWarKey) ?? [:] }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Self.scheduledRankedWarKey)
            } else if newValue != scheduledRankedWarAlerts {
                defaults.setEncoded(newValue, forKey: Self.scheduledRankedWarKey)
            }
        }
    }
    private struct ScheduledCalendarAlert: Codable, Equatable {
        let alertKey: String
        let fireAtUnix: Int
        let soundRawValue: String?
    }
    private static var scheduledCalendarKey: String { "calendarScheduledAlerts" }
    /// Pending calendar event requests (identifier to dedup key, scheduled local fire timestamp,
    /// and sound). Persisted so pending notifications remain cancellable and reconcilable across
    /// relaunches, clock corrections, and preference edits without forgetting epochs of alerts
    /// that already fired.
    private var scheduledCalendarAlerts: [String: ScheduledCalendarAlert] {
        get { defaults.decoded([String: ScheduledCalendarAlert].self, forKey: Self.scheduledCalendarKey) ?? [:] }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Self.scheduledCalendarKey)
            } else if newValue != scheduledCalendarAlerts {
                defaults.setEncoded(newValue, forKey: Self.scheduledCalendarKey)
            }
        }
    }

    init(
        defaults: UserDefaults,
        notifier: Notifying,
        time: TimeSource,
        refreshInterval: TimeInterval = 30,
        loadPersistedState: Bool = true,
        calendar: Calendar = .autoupdatingCurrent,
        notificationCenter: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.notifier = notifier
        self.time = time
        self.calendar = calendar
        self.notificationCenter = notificationCenter
        self.coordinator = NotificationCoordinator(defaults: defaults, time: time)
        self.coordinator.refreshInterval = refreshInterval

        if loadPersistedState {
            if var storedAlerts = defaults.decoded(AlertPreferences.self, forKey: Self.alertPreferencesKey) {
                if let mutedUntil = storedAlerts.mutedUntil, mutedUntil <= time.now {
                    storedAlerts.mutedUntil = nil
                }
                self.alertPreferences = storedAlerts
            }
            notifier.updateAlertPreferences(self.alertPreferences)
            notifier.updateBannerSnoozeDuration(self.alertPreferences.bannerSnoozeDuration)
            notifier.reconcilePendingSnoozes(
                preferences: self.alertPreferences,
                now: time.now,
                calendar: calendar
            )
            self.cachedEnabledChainThresholds = self.alertPreferences.enabledChainThresholds
            loadNotificationRules()
            loadTravelNotificationSettings()
            deliverSuppressedDigestIfNeeded()
            scheduleSuppressionEndTimer()
        } else {
            notifier.updateAlertPreferences(self.alertPreferences)
            self.cachedEnabledChainThresholds = self.alertPreferences.enabledChainThresholds
        }

        timeZoneObserver = notificationCenter.addObserver(
            forName: .NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSystemTimeZoneDidChange()
            }
        }
    }

    deinit {
        if let timeZoneObserver {
            notificationCenter.removeObserver(timeZoneObserver)
        }
    }

    func applyHydratedAlertPreferences(
        _ result: PersistedValueDecodeResult<AlertPreferences>,
        expectedGeneration: UInt
    ) {
        guard alertPreferencesHydrationGeneration == expectedGeneration else { return }
        guard case .decoded(var storedAlerts) = result else { return }
        if let mutedUntil = storedAlerts.mutedUntil, mutedUntil <= time.now {
            storedAlerts.mutedUntil = nil
        }
        isApplyingHydration = true
        defer { isApplyingHydration = false }
        alertPreferences = storedAlerts
        cachedEnabledChainThresholds = alertPreferences.enabledChainThresholds
        notifier.updateAlertPreferences(alertPreferences)
        notifier.updateBannerSnoozeDuration(alertPreferences.bannerSnoozeDuration)
        notifier.reconcilePendingSnoozes(
            preferences: alertPreferences,
            now: time.now,
            calendar: calendar
        )
        deliverSuppressedDigestIfNeeded()
        scheduleSuppressionEndTimer()
    }

    func applyHydratedNotificationRules(
        _ result: PersistedValueDecodeResult<[NotificationRule]>,
        expectedGeneration: UInt
    ) {
        guard notificationRulesHydrationGeneration == expectedGeneration else { return }
        isApplyingHydration = true
        defer { isApplyingHydration = false }
        switch result {
        case .decoded(let rules):
            notificationRules = rules
        case .missing:
            notificationRules = NotificationRule.defaults
        case .unreadable:
            notificationRules = NotificationRule.defaults
            saveNotificationRules()
        }
    }

    func applyHydratedTravelNotificationSettings(
        _ result: PersistedValueDecodeResult<[TravelNotificationSetting]>,
        expectedGeneration: UInt
    ) {
        guard travelSettingsHydrationGeneration == expectedGeneration else { return }
        isApplyingHydration = true
        defer { isApplyingHydration = false }
        switch result {
        case .decoded(let settings):
            travelNotificationSettings = settings
        case .missing:
            travelNotificationSettings = TravelNotificationSetting.defaults
        case .unreadable:
            travelNotificationSettings = TravelNotificationSetting.defaults
            saveTravelNotificationSettings()
        }
    }

    /// Clears session-scoped notification state (pending landing alerts and in-memory chain
    /// danger mirrors). Deliberately preserves `coordinator` dedup latches because this also
    /// runs on a transient permanent-key error; real API key switches call `resetDeduplicationForAPIKeyChange()`.
    func resetForAccountChange() {
        cancelLandingAlerts()
        cancelNPCLootAlerts()
        cancelCooldownAndReleaseAdvanceAlerts()
        cancelRankedWarAlerts()
        cancelCalendarEventAlerts()
        chainThresholdDangerState.removeAll()
    }

    // MARK: - Quick Mute & Quiet Hours

    func suppressionState(at date: Date? = nil) -> AlertSuppressionState {
        AlertSuppressionEvaluator.suppressionState(
            preferences: alertPreferences,
            at: date ?? time.now,
            calendar: calendar
        )
    }

    func muteAlerts(for preset: QuickMutePreset) {
        alertPreferences.mutedUntil = preset.targetDate(from: time.now, calendar: calendar)
    }

    func resumeAlerts() {
        alertPreferences.mutedUntil = nil
    }

    /// Clears an expired temporary mute timestamp so persistence and scheduled travel/NPC
    /// notifications resync automatically once the mute window ends.
    func expireMuteIfNeeded(at date: Date? = nil) {
        let now = date ?? time.now
        guard let mutedUntil = alertPreferences.mutedUntil, mutedUntil <= now else { return }
        alertPreferences.mutedUntil = nil
    }

    /// Reconciles scheduled travel, NPC loot, and pending snooze notifications whenever the
    /// system time zone changes so local-time quiet hours and calendar triggers stay accurate.
    func handleSystemTimeZoneDidChange() {
        expireMuteIfNeeded()
        invalidatedTravelAlertIdentifiers.formUnion(scheduledTravelAlertIdentifiers)
        onTravelNotificationSettingsChanged?()
        if let resyncNPCLoot = onNPCLootAlertPreferencesChanged {
            cancelNPCLootAlerts()
            resyncNPCLoot()
        }
        if let resyncAdvanceAlerts = onCooldownReleaseAlertPreferencesChanged {
            cancelCooldownAndReleaseAdvanceAlerts()
            resyncAdvanceAlerts()
        }
        if let resyncRankedWar = onRankedWarAlertPreferencesChanged {
            cancelRankedWarAlerts()
            resyncRankedWar()
        }
        if let resyncCalendar = onCalendarAlertPreferencesChanged {
            cancelCalendarEventAlerts()
            resyncCalendar()
        }
        notifier.reconcilePendingSnoozes(
            preferences: alertPreferences,
            now: time.now,
            calendar: calendar
        )
        deliverSuppressedDigestIfNeeded()
        scheduleSuppressionEndTimer()
    }

    /// One timer for the next end of a suppression window: the temporary mute, or quiet hours
    /// while alerts are waiting for their digest.
    private func scheduleSuppressionEndTimer() {
        suppressionEndTask?.cancel()
        suppressionEndTask = nil
        let now = time.now
        var ends: [Date] = []
        if let mutedUntil = alertPreferences.mutedUntil, mutedUntil > now {
            ends.append(mutedUntil)
        }
        if !suppressedAlerts.isEmpty,
           let quietEnd = AlertSuppressionEvaluator.quietHoursEndDate(
               for: alertPreferences,
               at: now,
               calendar: calendar
           ) {
            ends.append(quietEnd)
        }
        guard let end = ends.min() else { return }
        let delay = end.timeIntervalSince(now)
        suppressionEndTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.handleSuppressionWindowEnd()
        }
    }

    func handleSuppressionWindowEnd() {
        expireMuteIfNeeded()
        deliverSuppressedDigestIfNeeded()
        scheduleSuppressionEndTimer()
    }

    // MARK: - Suppressed alert digest

    /// Enabled alerts held back by mute or quiet hours. Persisted because their once-only latches
    /// are already spent, so this queue is the only remaining record of them.
    private(set) var suppressedAlerts: [SuppressedAlert] {
        get { defaults.decoded([SuppressedAlert].self, forKey: Self.suppressedAlertsKey) ?? [] }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Self.suppressedAlertsKey)
            } else {
                defaults.setEncoded(newValue, forKey: Self.suppressedAlertsKey)
            }
        }
    }

    private func enqueueSuppressedAlert(_ alert: SuppressedAlert) {
        var queue = suppressedAlerts.filter { $0.key != alert.key }
        queue.append(alert)
        suppressedAlerts = Array(queue.suffix(Self.suppressedAlertsLimit))
    }

    private func removeSuppressedAlert(key: String) {
        let queue = suppressedAlerts
        guard queue.contains(where: { $0.key == key }) else { return }
        suppressedAlerts = queue.filter { $0.key != key }
    }

    private func clearSuppressedAlerts() {
        suppressedAlerts = []
    }

    /// Posts everything held back as one banner, once neither mute nor quiet hours apply.
    func deliverSuppressedDigestIfNeeded() {
        guard isSuppressedDigestDeliveryDeferredProvider?() != true else { return }
        guard suppressionState() == .active else { return }
        let queue = suppressedAlerts
        guard !queue.isEmpty else { return }
        clearSuppressedAlerts()

        let pending = queue.filter { alert in
            guard let type = NotificationType(rawValue: alert.type) else { return false }
            return isAlertTypeEnabled(type)
        }
        guard let latest = pending.last,
              let type = NotificationType(rawValue: latest.type) else { return }
        let preview = pending.suffix(3).reversed().map(\.title).joined(separator: ", ")
        let extra = pending.count > 3 ? " +\(pending.count - 3) more" : ""
        notifier.send(
            title: pending.count == 1 ? "1 alert while muted" : "\(pending.count) alerts while muted",
            body: "\(preview)\(extra)",
            type: type,
            url: nil,
            sound: alertPreferences.sound,
            identifier: Self.suppressedDigestIdentifier
        )
    }

    /// Clears persisted dedup latches and epochs. Called ONLY on a genuine API key change.
    func resetDeduplicationForAPIKeyChange() {
        coordinator.reset()
        clearSuppressedAlerts()
    }

    func updateRefreshInterval(_ interval: Int) {
        coordinator.refreshInterval = TimeInterval(interval)
    }

    // MARK: - AlertDispatching

    func sendAlert(
        title: String,
        body: String,
        type: NotificationType,
        url: URL? = nil,
        sound: NotificationSound? = nil,
        identifier: String? = nil
    ) {
        guard alertPreferences.masterEnabled, isAlertTypeEnabled(type) else { return }
        let now = time.now
        let isSuppressed = AlertSuppressionEvaluator.shouldSuppress(
            type,
            preferences: alertPreferences,
            at: now,
            calendar: calendar
        )
        let key = identifier ?? "\(type.rawValue)|\(title)"
        // Removed before an expired mute is cleared, so the digest never repeats this alert.
        if !isSuppressed {
            removeSuppressedAlert(key: key)
        }
        expireMuteIfNeeded(at: now)
        if isSuppressed {
            enqueueSuppressedAlert(SuppressedAlert(key: key, type: type.rawValue, title: title))
            scheduleSuppressionEndTimer()
            return
        }
        deliverSuppressedDigestIfNeeded()
        notifier.send(
            title: title,
            body: body,
            type: type,
            url: url,
            sound: sound ?? alertPreferences.sound,
            identifier: identifier
        )
    }

    private func isAlertTypeEnabled(_ type: NotificationType) -> Bool {
        switch type {
        case .drugReady: return alertPreferences.drugReadyEnabled
        case .medicalReady: return alertPreferences.medicalReadyEnabled
        case .boosterReady: return alertPreferences.boosterReadyEnabled
        case .landed: return alertPreferences.landedEnabled
        case .chainExpiring:
            return alertPreferences.chainExpiringEnabled && !cachedEnabledChainThresholds.isEmpty
        case .rankedWarStarting:
            return alertPreferences.rankedWarAlertsEnabled && !alertPreferences.effectiveRankedWarLeadMinutes.isEmpty
        case .rankedWarStarted:
            return alertPreferences.rankedWarAlertsEnabled && alertPreferences.rankedWarStartAlertEnabled
        case .released: return alertPreferences.releasedEnabled
        case .energy: return hasEnabledNotificationRule(for: .energy)
        case .nerve: return hasEnabledNotificationRule(for: .nerve)
        case .happy: return hasEnabledNotificationRule(for: .happy)
        case .life: return hasEnabledNotificationRule(for: .life)
        case .travelApproaching: return travelNotificationSettings.contains { $0.enabled }
        case .priceAlert,
             .forumNewPosts,
             .factionNewThread,
             .ocOpportunity,
             .stockBonus,
             .stockPriceAlert,
             .tradeChanged,
             .listingSold:
            return externalAlertTypeEnabledProvider?(type) ?? true
        case .ocReady: return alertPreferences.ocReadyEnabled
        case .ocMissingItem: return alertPreferences.ocMissingItemEnabled
        case .ocIdle: return alertPreferences.ocIdleEnabled
        case .virusReady: return alertPreferences.virusReadyEnabled
        case .educationComplete: return alertPreferences.educationCompleteEnabled
        case .raceFinished: return alertPreferences.raceFinishedEnabled
        case .racingIdle: return alertPreferences.racingIdleEnabled
        case .bountyOnMe: return alertPreferences.bountyOnMeEnabled
        case .cityBankReady: return alertPreferences.cityBankReadyEnabled
        case .foreignStockRestock: return alertPreferences.foreignStockRestockEnabled
        case .stakeout: return alertPreferences.stakeoutEnabled
        case .npcLoot: return alertPreferences.npcLootLevel4Enabled || alertPreferences.npcLootLevel5Enabled
        case .lootRangers: return alertPreferences.lootRangersEnabled
        case .newMessage: return alertPreferences.newMessagesEnabled
        case .newEvent: return alertPreferences.newEventsEnabled
        case .refillReminder: return alertPreferences.refillReminderEnabled
        case .companyAddiction: return alertPreferences.companyAddictionAlertEnabled
        case .companyInactiveEmployees: return alertPreferences.companyInactiveEmployeesAlertEnabled
        case .companyLowStock: return alertPreferences.companyLowStockAlertEnabled
        case .propertyRentExpiring: return alertPreferences.propertyRentExpiringEnabled
        case .missionExpiring:
            return alertPreferences.missionExpiringEnabled
                && !alertPreferences.effectiveMissionExpiringLeadHours.isEmpty
        case .missionContractLimit: return alertPreferences.missionContractLimitEnabled
        case .missionRewardExpiring: return alertPreferences.missionRewardExpiringEnabled
        case .calendarEvent: return alertPreferences.calendarEventEnabled
        }
    }

    private func hasEnabledNotificationRule(for barType: NotificationRule.BarType) -> Bool {
        notificationRules.contains { $0.barType == barType && $0.enabled }
    }

    @discardableResult
    func newlyAvailable(_ values: Set<String>, forKey key: String) -> Set<String> {
        coordinator.newlyAvailable(forKey: key, values: values)
    }

    @discardableResult
    func hasSnapshotChanged(_ snapshot: String, forKey key: String) -> Bool {
        coordinator.hasSnapshotChanged(forKey: key, snapshot: snapshot)
    }

    func forgetBaseline(forKey key: String) {
        coordinator.forgetEpoch(forKey: key)
    }

    // MARK: - Evaluation

    func checkNotifications(
        newData: TornResponse,
        money: MoneyData? = nil,
        properties: [PropertyInfo]? = nil,
        cooldownEnds: CooldownEnds? = nil,
        previousTravel: Travel?,
        serverClock: ServerClock
    ) {
        coordinator.batched {
            evaluateNotifications(
                newData: newData,
                money: money,
                properties: properties,
                cooldownEnds: cooldownEnds,
                previousTravel: previousTravel,
                serverClock: serverClock
            )
        }
    }

    private func evaluateNotifications(
        newData: TornResponse,
        money: MoneyData?,
        properties: [PropertyInfo]?,
        cooldownEnds: CooldownEnds?,
        previousTravel: Travel?,
        serverClock: ServerClock
    ) {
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

        if let prevTravel = previousTravel, let currentTravel = newData.travel {
            if prevTravel.isTraveling && !currentTravel.isTraveling {
                if alertPreferences.landedEnabled {
                    sendAlert(title: "Landed!", body: "You have arrived in \(currentTravel.destination ?? "destination")", type: .landed)
                }
                cancelLandingAlerts()
            }
            if !prevTravel.isTraveling && currentTravel.isTraveling {
                scheduleTravelNotifications(for: currentTravel, serverClock: serverClock)
            }
        } else if let currentTravel = newData.travel, currentTravel.isTraveling, previousTravel == nil {
            scheduleTravelNotifications(for: currentTravel, serverClock: serverClock)
        }

        if shouldFireReleased(newData.status), alertPreferences.releasedEnabled {
            sendAlert(title: "Released! 🎉", body: "You are now free", type: .released)
        }

        if let money, shouldFireCityBankReady(money), alertPreferences.cityBankReadyEnabled {
            sendAlert(
                title: "City Bank Ready!",
                body: "\(TornFormatter.formatMoney(money.cityBankAmount)) investment matured. Click to open Bank.",
                type: .cityBankReady
            )
        }

        if let properties {
            checkPropertyRentNotifications(properties)
        }

        syncScheduledCooldownAndReleaseNotifications(
            cooldownEnds: cooldownEnds,
            status: newData.status,
            serverClock: serverClock
        )
    }

    // MARK: - Property rent expiry

    /// Evaluates expiring property leases against the configured lead-time threshold and tenant
    /// opt-in, firing once per `(property.id, rentDaysLeft)` via `shouldFireOnce`. Clears the
    /// remembered epoch once a lease leaves the warning window (e.g. renewed above threshold) so
    /// the next lease cycle alerts cleanly.
    func checkPropertyRentNotifications(_ properties: [PropertyInfo]) {
        guard alertPreferences.masterEnabled, alertPreferences.propertyRentExpiringEnabled else { return }
        let leadDays = alertPreferences.effectivePropertyRentLeadDays
        let includeTenants = alertPreferences.propertyRentIncludeTenants

        coordinator.batched {
            for property in properties {
                let alertKey = AlertKey.propertyRentExpiring(property.id)
                guard property.isEligibleForRentAlert(leadDays: leadDays, includeTenants: includeTenants),
                      let daysLeft = property.rentDaysLeft else {
                    coordinator.forgetEpoch(forKey: alertKey)
                    continue
                }
                guard coordinator.shouldFireOnce(alertKey, epoch: "\(daysLeft)") else { continue }
                let banner = Self.propertyRentBanner(for: property, daysLeft: daysLeft)
                sendAlert(
                    title: banner.title,
                    body: banner.body,
                    type: .propertyRentExpiring,
                    identifier: "propertyRent.\(property.id)"
                )
            }
        }
    }

    static func propertyRentBanner(for property: PropertyInfo, daysLeft: Int) -> (title: String, body: String) {
        let dayText = daysLeft == 1 ? "1 day" : "\(daysLeft) days"
        if property.leaseRole == .rentedToTenant {
            return (
                title: "Tenant lease expiring",
                body: "\(property.displayPropertyType) tenant lease ends in \(dayText). Click to open Properties."
            )
        }
        return (
            title: "Property rent expiring",
            body: "\(property.displayPropertyType) rent ends in \(dayText). Click to open Properties."
        )
    }

    // MARK: - Missions (v2 /user/missions)

    /// Evaluates accepted mission expiry checkpoints (24h / 6h / 1h), per-giver contract limits
    /// (3 open contracts), and Mission Rewards expiring within 24 hours. Deduplicates via
    /// `NotificationCoordinator` so repeated polls never re-fire the same contract checkpoint,
    /// daily contract-limit notice, or expiring reward offer.
    func checkMissionNotifications(_ missions: UserMissions, at serverNow: Date) {
        guard alertPreferences.masterEnabled else { return }
        let nowUnix = Int(serverNow.timeIntervalSince1970)
        let utcDateKey = Self.utcDateKey(for: serverNow)

        coordinator.batched {
            if alertPreferences.missionExpiringEnabled {
                let checkpoints = alertPreferences.effectiveMissionExpiringLeadHours
                if !checkpoints.isEmpty {
                    for entry in missions.acceptedContracts(at: nowUnix) {
                        let remaining = entry.expiresAt - nowUnix
                        // Emit only the tightest crossed checkpoint so a poll that skips past
                        // multiple thresholds posts a single banner.
                        guard let crossedHours = checkpoints
                            .filter({ remaining <= $0 * 3_600 })
                            .min() else {
                            continue
                        }
                        let alertKey = AlertKey.missionExpiring(giverID: entry.giver.id, title: entry.contract.title)
                        let epoch = "\(entry.expiresAt):\(crossedHours)h"
                        guard coordinator.shouldFireOnce(alertKey, epoch: epoch) else { continue }
                        let banner = Self.missionExpiringBanner(
                            giverName: entry.giver.name,
                            contractTitle: entry.contract.title,
                            remainingSeconds: remaining
                        )
                        sendAlert(
                            title: banner.title,
                            body: banner.body,
                            type: .missionExpiring,
                            identifier: "mission.expiring.\(entry.giver.id).\(entry.expiresAt)"
                        )
                    }
                }
            }

            if alertPreferences.missionContractLimitEnabled {
                for giver in missions.givers {
                    let alertKey = AlertKey.missionContractLimit(giverID: giver.id)
                    guard giver.isAtContractLimit else {
                        coordinator.forgetEpoch(forKey: alertKey)
                        continue
                    }
                    guard let utcDateKey,
                          coordinator.shouldFireOnce(alertKey, epoch: utcDateKey) else {
                        continue
                    }
                    let banner = Self.missionContractLimitBanner(giver: giver)
                    sendAlert(
                        title: banner.title,
                        body: banner.body,
                        type: .missionContractLimit,
                        identifier: "mission.contractLimit.\(giver.id)"
                    )
                }
            }

            if alertPreferences.missionRewardExpiringEnabled {
                for entry in missions.expiringRewards(at: nowUnix) {
                    let alertKey = AlertKey.missionRewardExpiring(entry.reward.dedupID)
                    guard coordinator.shouldFireOnce(alertKey, epoch: "\(entry.expiresAt)") else { continue }
                    let remaining = max(0, entry.expiresAt - nowUnix)
                    let banner = Self.missionRewardExpiringBanner(
                        reward: entry.reward,
                        remainingSeconds: remaining
                    )
                    sendAlert(
                        title: banner.title,
                        body: banner.body,
                        type: .missionRewardExpiring,
                        identifier: "mission.rewardExpiring.\(entry.reward.dedupID)"
                    )
                }
            }
        }
    }

    private static func utcDateKey(for date: Date) -> String? {
        let components = utcCalendar.dateComponents([.year, .month, .day], from: date)
        guard let year = components.year,
              let month = components.month,
              let day = components.day else {
            return nil
        }
        let monthPart = month < 10 ? "0\(month)" : "\(month)"
        let dayPart = day < 10 ? "0\(day)" : "\(day)"
        return "\(year)-\(monthPart)-\(dayPart)"
    }

    static func missionExpiringBanner(
        giverName: String,
        contractTitle: String,
        remainingSeconds: Int
    ) -> (title: String, body: String) {
        let title = contractTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Mission expiring"
            : "Mission expiring: \(contractTitle)"
        let giverPrefix = giverName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Contract"
            : "\(giverName) contract"
        return (
            title: title,
            body: "\(giverPrefix) expires in \(TornFormatter.spokenDuration(remainingSeconds)). Click to open Missions."
        )
    }

    static func missionContractLimitBanner(giver: MissionGiver) -> (title: String, body: String) {
        let name = giver.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Mission giver"
            : giver.name
        return (
            title: "\(name) contract limit reached",
            body: "You have \(giver.openContracts.count) open contracts with \(name). Complete or decline one to receive new daily contracts."
        )
    }

    static func missionRewardExpiringBanner(
        reward: MissionReward,
        remainingSeconds: Int
    ) -> (title: String, body: String) {
        (
            title: "Mission Reward expiring",
            body: "\(reward.displayName) expires in \(TornFormatter.spokenDuration(remainingSeconds)). Click to open Missions."
        )
    }

    // MARK: - Unread messages & events (v2 /user?selections=notifications)

    /// Evaluates unread message and event counts against persisted baselines, firing a single
    /// coalesced banner per category whenever its count increases. Baselines are always updated
    /// (even when muted) so reading items re-arms alerts and unmuting later never triggers stale
    /// banners.
    func checkInboxNotifications(_ counts: TornNotifications) {
        let messageCount = max(0, counts.messages)
        let eventCount = max(0, counts.events)
        let (messageDelta, eventDelta) = coordinator.batched {
            (
                coordinator.countIncrease(
                    for: AlertKey.unreadMessages,
                    current: messageCount,
                    seedOnFirstSight: true
                ),
                coordinator.countIncrease(
                    for: AlertKey.unreadEvents,
                    current: eventCount,
                    seedOnFirstSight: true
                )
            )
        }

        if let delta = messageDelta {
            let banner = Self.inboxMessageBanner(delta: delta, total: messageCount)
            sendAlert(
                title: banner.title,
                body: banner.body,
                type: .newMessage,
                identifier: NotificationType.newMessage.rawValue
            )
        }

        if let delta = eventDelta {
            let banner = Self.inboxEventBanner(delta: delta, total: eventCount)
            sendAlert(
                title: banner.title,
                body: banner.body,
                type: .newEvent,
                identifier: NotificationType.newEvent.rawValue
            )
        }
    }

    static func inboxMessageBanner(delta: Int, total: Int) -> (title: String, body: String) {
        let title = delta == 1 ? "1 new message" : "\(delta) new messages"
        let body = total == 1
            ? "You have 1 unread message in Torn. Click to open Messages."
            : "You have \(total) unread messages in Torn. Click to open Messages."
        return (title, body)
    }

    static func inboxEventBanner(delta: Int, total: Int) -> (title: String, body: String) {
        let title = delta == 1 ? "1 new event" : "\(delta) new events"
        let body = total == 1
            ? "You have 1 unread event in Torn. Click to open Events."
            : "You have \(total) unread events in Torn. Click to open Events."
        return (title, body)
    }

    // MARK: - Daily refills (v2 /user?selections=refills)

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    /// Evaluates unclaimed daily refills against the user's TCT cutoff hour and selected refill
    /// types, firing at most once per UTC/TCT calendar day. Returns early before touching the
    /// coordinator whenever alerts are disabled, no selected refills are unclaimed, or `serverNow`
    /// is still before the cutoff hour so enabling reminders later that evening still fires.
    func checkRefillReminder(_ refills: Refills, at serverNow: Date) {
        guard alertPreferences.masterEnabled, alertPreferences.refillReminderEnabled else { return }

        var unclaimed: [String] = []
        if alertPreferences.refillEnergyEnabled && !refills.energy {
            unclaimed.append("Energy")
        }
        if alertPreferences.refillNerveEnabled && !refills.nerve {
            unclaimed.append("Nerve")
        }
        if alertPreferences.refillTokenEnabled && !refills.token {
            unclaimed.append("Token")
        }
        guard !unclaimed.isEmpty else { return }

        let components = Self.utcCalendar.dateComponents([.year, .month, .day, .hour], from: serverNow)
        guard let year = components.year,
              let month = components.month,
              let day = components.day,
              let hour = components.hour else {
            return
        }
        guard hour >= alertPreferences.clampedRefillReminderHourTCT else { return }

        let monthPart = month < 10 ? "0\(month)" : "\(month)"
        let dayPart = day < 10 ? "0\(day)" : "\(day)"
        let utcDateKey = "\(year)-\(monthPart)-\(dayPart)"

        guard coordinator.shouldFireOnce(AlertKey.refillReminder, epoch: utcDateKey) else { return }

        let banner = Self.refillReminderBanner(unclaimed: unclaimed)
        sendAlert(
            title: banner.title,
            body: banner.body,
            type: .refillReminder,
            identifier: NotificationType.refillReminder.rawValue
        )
    }

    // MARK: - Company pre-reset alerts (18:00 TCT daily tick)

    /// Evaluates enabled pre-reset company rules (employee addiction penalty, inactive
    /// employees, and low company stock) within the configured pre-reset window before
    /// 18:00 TCT. Director-only. Each rule fires at most once per daily cycle.
    func checkCompanyPreResetAlerts(
        employees: [CompanyEmployee],
        stock: [CompanyStockItem],
        hasCompanyAccess: Bool,
        at serverNow: Date
    ) {
        // Director-only: every rule needs data that only a company-access key can read.
        guard alertPreferences.masterEnabled, hasCompanyAccess else { return }
        let leadMinutes = alertPreferences.effectiveCompanyResetLeadMinutes
        guard CompanyResetSchedule.isWithinPreResetWindow(at: serverNow, leadMinutes: leadMinutes) else {
            return
        }

        let cycleKey = CompanyResetSchedule.cycleKey(for: serverNow)

        coordinator.batched {
            // 1. Employee addiction warning
            if alertPreferences.companyAddictionAlertEnabled {
                let threshold = alertPreferences.clampedCompanyAddictionThreshold
                let addicted = employees
                    .filter { $0.addictionMagnitude >= threshold }
                    .sorted { $0.addictionMagnitude > $1.addictionMagnitude }
                if !addicted.isEmpty,
                   coordinator.shouldFireOnce(AlertKey.companyAddiction, epoch: cycleKey) {
                    let preview = addicted.prefix(3)
                        .map { "\($0.name) (-\($0.addictionMagnitude))" }
                        .joined(separator: ", ")
                    let extra = addicted.count > 3 ? " +\(addicted.count - 3) more" : ""
                    sendAlert(
                        title: addicted.count == 1
                            ? "Employee Addiction Penalty"
                            : "\(addicted.count) Staff Addiction Warnings",
                        body: "\(preview)\(extra) before 18:00 TCT reset.",
                        type: .companyAddiction,
                        url: TornLink.company,
                        identifier: NotificationType.companyAddiction.rawValue
                    )
                }
            }

            // 2. Inactive employees warning
            if alertPreferences.companyInactiveEmployeesAlertEnabled {
                let minDays = alertPreferences.clampedCompanyInactiveDaysThreshold
                let inactive = employees
                    .map { (employee: $0, days: $0.inactiveDays(at: serverNow)) }
                    .filter { $0.days >= minDays }
                    .sorted { $0.days > $1.days }
                if !inactive.isEmpty,
                   coordinator.shouldFireOnce(AlertKey.companyInactiveEmployees, epoch: cycleKey) {
                    let preview = inactive.prefix(3)
                        .map { "\($0.employee.name) (\($0.days)d)" }
                        .joined(separator: ", ")
                    let extra = inactive.count > 3 ? " +\(inactive.count - 3) more" : ""
                    sendAlert(
                        title: inactive.count == 1
                            ? "Inactive Company Employee"
                            : "\(inactive.count) Inactive Company Employees",
                        body: "\(preview)\(extra) inactive before 18:00 TCT reset.",
                        type: .companyInactiveEmployees,
                        url: TornLink.company,
                        identifier: NotificationType.companyInactiveEmployees.rawValue
                    )
                }
            }

            // 3. Low company stock warning
            if alertPreferences.companyLowStockAlertEnabled {
                let minDays = alertPreferences.clampedCompanyLowStockDaysThreshold
                let lowItems = stock.filter { $0.isLow(minimumDays: minDays) }
                if !lowItems.isEmpty,
                   coordinator.shouldFireOnce(AlertKey.companyLowStock, epoch: cycleKey) {
                    let preview = lowItems.prefix(3).map { item -> String in
                        if let days = item.daysRemaining {
                            return String(format: "%@ (%.1fd)", item.name, days)
                        }
                        return "\(item.name) (empty)"
                    }.joined(separator: ", ")
                    let extra = lowItems.count > 3 ? " +\(lowItems.count - 3) more" : ""
                    sendAlert(
                        title: lowItems.count == 1
                            ? "Low Company Stock"
                            : "\(lowItems.count) Low Company Stock Items",
                        body: "\(preview)\(extra) before 18:00 TCT reset.",
                        type: .companyLowStock,
                        url: TornLink.company,
                        identifier: NotificationType.companyLowStock.rawValue
                    )
                }
            }
        }
    }

    static func refillReminderBanner(unclaimed: [String]) -> (title: String, body: String) {
        switch unclaimed.count {
        case 0:
            return ("Daily refills unclaimed", "Daily refills reset at 00:00 TCT. Click to open Points Building.")
        case 1:
            return (
                "Daily refill unclaimed",
                "\(unclaimed[0]) refill resets at 00:00 TCT. Click to open Points Building."
            )
        case 2:
            return (
                "Daily refills unclaimed",
                "\(unclaimed[0]) and \(unclaimed[1]) refills reset at 00:00 TCT. Click to open Points Building."
            )
        default:
            let head = unclaimed.dropLast().joined(separator: ", ")
            let last = unclaimed[unclaimed.count - 1]
            return (
                "Daily refills unclaimed",
                "\(head), and \(last) refills reset at 00:00 TCT. Click to open Points Building."
            )
        }
    }

    func shouldFireCooldownReady(_ kind: CooldownKind, seconds: Int) -> Bool {
        coordinator.shouldFireOnEdge(
            AlertKey.cooldownReady(kind),
            active: seconds <= 0,
            seedOnFirstSight: true
        )
    }

    func shouldFireBarThreshold(_ rule: NotificationRule, percentage: Double) -> Bool {
        guard rule.enabled else { return false }
        let active = rule.isFallingThreshold
            ? percentage <= Double(rule.threshold)
            : percentage >= Double(rule.threshold)
        return coordinator.shouldFireOnEdge(
            AlertKey.bar(rule),
            active: active,
            seedOnFirstSight: true
        )
    }

    func shouldFireReleased(_ status: Status?) -> Bool {
        guard let status else { return false }
        let confined = status.isInHospital || status.isInJail
        guard status.isOkay || confined else { return false }
        return coordinator.shouldFireOnEdge(
            AlertKey.released,
            active: status.isOkay,
            seedOnFirstSight: true
        )
    }

    func shouldFireCityBankReady(_ money: MoneyData?) -> Bool {
        guard let money else { return false }
        let active: Bool
        if money.cityBankAmount <= 0 {
            active = false
        } else if let timeLeft = money.cityBankTimeLeft {
            active = timeLeft <= 0
        } else {
            return false
        }
        return coordinator.shouldFireOnEdge(
            AlertKey.cityBankReady,
            active: active,
            seedOnFirstSight: true
        )
    }

    var hasLatchedChainDanger: Bool {
        !chainThresholdDangerState.isEmpty && chainThresholdDangerState.values.contains(true)
    }

    func checkChainNotification(
        fromPoll: Bool,
        remaining: Int,
        isActive: Bool
    ) {
        guard alertPreferences.chainExpiringEnabled else { return }
        let thresholds = cachedEnabledChainThresholds
        guard !thresholds.isEmpty else { return }
        if !fromPoll && !isActive && !hasLatchedChainDanger { return }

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
        coordinator.batched {
            for setting in thresholds {
                if chainExpiringShouldFire(
                    remaining: remaining,
                    isActive: isActive,
                    threshold: setting.secondsRemaining,
                    fromPoll: fromPoll
                ) {
                    firedThresholds.append(setting.secondsRemaining)
                }
            }
        }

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

    func chainExpiringShouldFire(
        _ chain: Chain?,
        at serverNow: Date,
        threshold: Int = NotificationSettingsStore.chainWarningThreshold,
        fromPoll: Bool = true
    ) -> Bool {
        let isActive = chain?.isActive == true
        let remaining = isActive ? (chain?.timeoutRemaining(at: serverNow) ?? 0) : 0
        return chainExpiringShouldFire(
            remaining: remaining,
            isActive: isActive,
            threshold: threshold,
            fromPoll: fromPoll
        )
    }

    private func chainExpiringShouldFire(
        remaining: Int,
        isActive: Bool,
        threshold: Int,
        fromPoll: Bool
    ) -> Bool {
        let inDanger = isActive && remaining > 0 && remaining <= threshold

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
        return coordinator.shouldFireOnEdge(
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
            sendAlert(
                title: title,
                body: "\(barType.rawValue) is now at \(bar.current)/\(bar.maximum)",
                type: notificationType,
                sound: rule.soundOverride
            )
        }
    }

    // MARK: - Persistence & Travel Scheduling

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

    func syncScheduledTravelNotifications(travel: Travel?, serverClock: ServerClock) {
        if let travel, travel.isTraveling {
            scheduleTravelNotifications(for: travel, serverClock: serverClock)
        } else if travel != nil || !alertPreferences.masterEnabled {
            cancelLandingAlerts()
        } else {
            cancelOrphanedLandingAlerts()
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
        isApplyingHydration = true
        defer { isApplyingHydration = false }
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

    struct BackupState {
        let notificationRules: [NotificationRule]
        let travelNotificationSettings: [TravelNotificationSetting]
        let alertPreferences: AlertPreferences
        let cachedEnabledChainThresholds: [ChainAlertSetting]
        let invalidatedTravelAlertIdentifiers: Set<String>
        let rulesEntry: UserDefaultsBackupEntry
        let travelEntry: UserDefaultsBackupEntry
        let alertsEntry: UserDefaultsBackupEntry
    }

    func captureBackupState() -> BackupState {
        BackupState(
            notificationRules: notificationRules,
            travelNotificationSettings: travelNotificationSettings,
            alertPreferences: alertPreferences,
            cachedEnabledChainThresholds: cachedEnabledChainThresholds,
            invalidatedTravelAlertIdentifiers: invalidatedTravelAlertIdentifiers,
            rulesEntry: defaults.captureBackupEntry(forKey: Self.notificationRulesKey),
            travelEntry: defaults.captureBackupEntry(forKey: Self.travelSettingsKey),
            alertsEntry: defaults.captureBackupEntry(forKey: Self.alertPreferencesKey)
        )
    }

    @discardableResult
    func applyPreEncodedSettings(
        rules: [NotificationRule],
        rulesData: Data,
        travelSettings: [TravelNotificationSetting],
        travelData: Data,
        alertPreferences newAlertPreferences: AlertPreferences,
        alertPreferencesData: Data
    ) -> Bool {
        let previousTravelSettings = travelNotificationSettings
        isApplyingHydration = true
        notificationRules = rules
        travelNotificationSettings = travelSettings
        alertPreferences = newAlertPreferences
        cachedEnabledChainThresholds = newAlertPreferences.enabledChainThresholds
        isApplyingHydration = false
        notificationRulesHydrationGeneration &+= 1
        travelSettingsHydrationGeneration &+= 1
        alertPreferencesHydrationGeneration &+= 1
        defaults.set(rulesData, forKey: Self.notificationRulesKey)
        defaults.set(travelData, forKey: Self.travelSettingsKey)
        defaults.set(alertPreferencesData, forKey: Self.alertPreferencesKey)
        preserveInvalidatedTravelAlertIdentifiers(
            from: previousTravelSettings,
            replacingWith: travelSettings
        )
        notifier.updateBannerSnoozeDuration(newAlertPreferences.bannerSnoozeDuration)
        return UserDefaults.backupValuesEqual(defaults.object(forKey: Self.notificationRulesKey), rulesData)
            && UserDefaults.backupValuesEqual(defaults.object(forKey: Self.travelSettingsKey), travelData)
            && UserDefaults.backupValuesEqual(defaults.object(forKey: Self.alertPreferencesKey), alertPreferencesData)
    }

    @discardableResult
    func restoreBackupState(_ state: BackupState) -> Bool {
        isApplyingHydration = true
        notificationRules = state.notificationRules
        travelNotificationSettings = state.travelNotificationSettings
        alertPreferences = state.alertPreferences
        cachedEnabledChainThresholds = state.cachedEnabledChainThresholds
        invalidatedTravelAlertIdentifiers = state.invalidatedTravelAlertIdentifiers
        isApplyingHydration = false
        notifier.updateBannerSnoozeDuration(state.alertPreferences.bannerSnoozeDuration)
        let restoredRules = defaults.restoreBackupEntry(state.rulesEntry)
        let restoredTravel = defaults.restoreBackupEntry(state.travelEntry)
        let restoredAlerts = defaults.restoreBackupEntry(state.alertsEntry)
        return restoredRules && restoredTravel && restoredAlerts
    }

    /// Brings the notifier, pending snoozes and suppression timer up to date after a backup
    /// restore or its rollback, both of which bypass the `alertPreferences` side effects.
    func resyncAfterSettingsReplaced() {
        expireMuteIfNeeded()
        notifier.updateAlertPreferences(alertPreferences)
        notifier.reconcilePendingSnoozes(
            preferences: alertPreferences,
            now: time.now,
            calendar: calendar
        )
        if !alertPreferences.masterEnabled {
            clearSuppressedAlerts()
        }
        deliverSuppressedDigestIfNeeded()
        scheduleSuppressionEndTimer()
        onCompanyAlertPreferencesChanged?()
    }

    func updateTravelNotificationSetting(_ setting: TravelNotificationSetting, travel: Travel?, serverClock: ServerClock) {
        guard let index = travelNotificationSettings.firstIndex(where: { $0.id == setting.id }) else { return }
        let previous = travelNotificationSettings[index]
        travelNotificationSettings[index] = setting
        saveTravelNotificationSettings()
        if !setting.enabled || previous.secondsBefore != setting.secondsBefore {
            invalidatedTravelAlertIdentifiers.insert(setting.notificationIdentifier)
        }
        syncScheduledTravelNotifications(travel: travel, serverClock: serverClock)
    }

    func cancelLandingAlerts() {
        var identifiers = Set(scheduledTravelAlertIdentifiers)
        identifiers.formUnion(invalidatedTravelAlertIdentifiers)
        identifiers.formUnion(travelNotificationSettings.map(\.notificationIdentifier))
        identifiers.formUnion(TravelNotificationSetting.defaults.map(\.notificationIdentifier))
        notifier.cancelPending(identifiers: identifiers.sorted())
        scheduledTravelAlertIdentifiers = []
        invalidatedTravelAlertIdentifiers.removeAll()
        defaults.removeObject(forKey: Self.scheduledFlightKey)
    }

    private func preserveInvalidatedTravelAlertIdentifiers(
        from previousSettings: [TravelNotificationSetting],
        replacingWith newSettings: [TravelNotificationSetting]
    ) {
        let replacementsByIdentifier = Dictionary(
            newSettings.map { ($0.notificationIdentifier, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let defaultIdentifiers = Set(TravelNotificationSetting.defaults.map(\.notificationIdentifier))
        var invalidatedIdentifiers: [String] = []

        for previous in previousSettings {
            let identifier = previous.notificationIdentifier
            if let replacement = replacementsByIdentifier[identifier] {
                if previous.enabled && (!replacement.enabled || previous.secondsBefore != replacement.secondsBefore) {
                    invalidatedIdentifiers.append(identifier)
                }
            } else if previous.enabled || !defaultIdentifiers.contains(identifier) {
                invalidatedIdentifiers.append(identifier)
            }
        }

        guard !invalidatedIdentifiers.isEmpty else { return }
        scheduledTravelAlertIdentifiers = scheduledTravelAlertIdentifiers + invalidatedIdentifiers
        invalidatedTravelAlertIdentifiers.formUnion(invalidatedIdentifiers)
    }

    private func cancelOrphanedLandingAlerts() {
        let activeIdentifiers = Set(
            travelNotificationSettings
                .filter(\.enabled)
                .map(\.notificationIdentifier)
        )
        let tracked = scheduledTravelAlertIdentifiers
        let orphaned = Set(tracked)
            .subtracting(activeIdentifiers)
            .union(invalidatedTravelAlertIdentifiers)
        if !orphaned.isEmpty {
            notifier.cancelPending(identifiers: orphaned.sorted())
            scheduledTravelAlertIdentifiers = tracked.filter { !orphaned.contains($0) }
        }
        invalidatedTravelAlertIdentifiers.removeAll()
        let missingIdentifiers = activeIdentifiers.subtracting(scheduledTravelAlertIdentifiers)
        rescheduleLandingAlerts(missingIdentifiers)
    }

    private func rescheduleLandingAlerts(_ identifiers: Set<String>) {
        guard !identifiers.isEmpty,
              alertPreferences.masterEnabled,
              let flight = defaults.decoded(ScheduledFlight.self, forKey: Self.scheduledFlightKey),
              flight.arrival > time.now else { return }
        let settings = travelNotificationSettings.filter { identifiers.contains($0.notificationIdentifier) }
        scheduledTravelAlertIdentifiers = scheduledTravelAlertIdentifiers
            + scheduleLandingAlerts(settings, flight: flight)
    }

    // MARK: - NPC Loot Advance Scheduling

    static func npcLootNotificationIdentifier(npcID: Int, level: NPCLootLevel) -> String {
        "npcLoot.\(npcID).\(level.rawValue)"
    }

    static let lootRangersNotificationIdentifier = "lootRangers"

    /// Cancels pending NPC loot requests and forgets their epochs, so the next snapshot can
    /// schedule them again.
    func cancelNPCLootAlerts() {
        let scheduled = scheduledNPCLootAlerts
        guard !scheduled.isEmpty else { return }
        notifier.cancelPending(identifiers: Array(scheduled.keys))
        coordinator.batched {
            for key in scheduled.values {
                coordinator.forgetEpoch(forKey: key)
            }
        }
        scheduledNPCLootAlerts = [:]
    }

    /// Reconciles scheduled advance local notifications for NPC Loot Levels IV/V and Loot Rangers
    /// against the latest community feed snapshot and user alert preferences.
    func syncScheduledNPCLootNotifications(snapshot: NPCLootSnapshot?, serverClock: ServerClock) {
        guard alertPreferences.masterEnabled, alertPreferences.hasAnyNPCLootAlertEnabled else {
            cancelNPCLootAlerts()
            return
        }
        guard let snapshot else {
            if !isApplyingHydration {
                cancelNPCLootAlerts()
            }
            return
        }

        let leadMinutes = alertPreferences.effectiveNPCLootLeadMinutes
        let leadSeconds = TimeInterval(leadMinutes * 60)
        let now = time.now
        let sound = alertPreferences.sound

        var enabledLevels: [NPCLootLevel] = []
        if alertPreferences.npcLootLevel4Enabled { enabledLevels.append(.level4) }
        if alertPreferences.npcLootLevel5Enabled { enabledLevels.append(.level5) }

        let previouslyScheduled = scheduledNPCLootAlerts
        var desiredIdentifiers: Set<String> = []
        var desiredAlertKeys: [String: String] = [:]

        coordinator.batched {
            for npc in snapshot.npcs {
                for level in enabledLevels {
                    let targetUnix = npc.levelTimestamp(level)
                    guard targetUnix > 0 else { continue }
                    let fireDate = serverClock.localDate(forServerTimestamp: targetUnix)
                        .addingTimeInterval(-leadSeconds)
                    guard fireDate > now else { continue }
                    guard !AlertSuppressionEvaluator.shouldSuppress(
                        .npcLoot,
                        preferences: alertPreferences,
                        at: fireDate,
                        calendar: calendar
                    ) else { continue }

                    let identifier = Self.npcLootNotificationIdentifier(npcID: npc.id, level: level)
                    let alertKey = AlertKey.npcLoot(npcID: npc.id, level: level.rawValue)
                    let epoch = "\(targetUnix):\(leadMinutes):\(sound.rawValue)"
                    desiredIdentifiers.insert(identifier)
                    desiredAlertKeys[identifier] = alertKey

                    if coordinator.shouldFireOnce(alertKey, epoch: epoch) {
                        notifier.schedule(
                            title: "\(npc.name) · \(level.displayName) in \(leadMinutes)m",
                            body: "\(npc.name) reaches \(level.displayName) in \(leadMinutes) minutes. Click to open attack page.",
                            type: .npcLoot,
                            at: fireDate,
                            identifier: identifier,
                            url: TornLink.attack(npc.id),
                            sound: sound
                        )
                    }
                }
            }

            if alertPreferences.lootRangersEnabled,
               let schedule = snapshot.lootRangers,
               schedule.attackAt > 0,
               !schedule.order.isEmpty {
                let fireDate = serverClock.localDate(forServerTimestamp: schedule.attackAt)
                    .addingTimeInterval(-leadSeconds)
                if fireDate > now,
                   !AlertSuppressionEvaluator.shouldSuppress(
                       .lootRangers,
                       preferences: alertPreferences,
                       at: fireDate,
                       calendar: calendar
                   ) {
                    let identifier = Self.lootRangersNotificationIdentifier
                    let alertKey = AlertKey.lootRangers
                    let ordered = snapshot.orderedLootRangersNPCs()
                    let firstTargetID = ordered.first?.id ?? schedule.order.first
                    let orderKey = schedule.order.map(String.init).joined(separator: ",")
                    let epoch = "\(schedule.attackAt):\(orderKey):\(leadMinutes):\(sound.rawValue)"
                    desiredIdentifiers.insert(identifier)
                    desiredAlertKeys[identifier] = alertKey

                    if coordinator.shouldFireOnce(alertKey, epoch: epoch) {
                        let preview = ordered.prefix(3).map(\.name).joined(separator: " → ")
                        let body = preview.isEmpty
                            ? "Scheduled Loot Rangers attack starts in \(leadMinutes) minutes. Click to open attack page."
                            : "Order: \(preview). Starts in \(leadMinutes) minutes."
                        notifier.schedule(
                            title: "Loot Rangers Attack in \(leadMinutes)m",
                            body: body,
                            type: .lootRangers,
                            at: fireDate,
                            identifier: identifier,
                            url: firstTargetID.map(TornLink.attack),
                            sound: sound
                        )
                    }
                }
            }

            let staleIdentifiers = Set(previouslyScheduled.keys).subtracting(desiredIdentifiers)
            if !staleIdentifiers.isEmpty {
                notifier.cancelPending(identifiers: Array(staleIdentifiers))
                for staleID in staleIdentifiers {
                    if let key = previouslyScheduled[staleID] {
                        coordinator.forgetEpoch(forKey: key)
                    }
                }
            }
        }

        scheduledNPCLootAlerts = desiredAlertKeys
    }

    // MARK: - Cooldown & Release Advance Scheduling

    static func cooldownAdvanceNotificationIdentifier(_ kind: CooldownKind) -> String {
        "cooldown.advance.\(kind.displayName.lowercased())"
    }

    static let releaseAdvanceNotificationIdentifier = "status.releaseAdvance"

    private static func notificationType(for kind: CooldownKind) -> NotificationType {
        switch kind {
        case .drug:    return .drugReady
        case .medical: return .medicalReady
        case .booster: return .boosterReady
        }
    }

    /// Cancels pending advance cooldown and release requests and forgets their epochs,
    /// so the next snapshot or preference change can schedule them cleanly.
    func cancelCooldownAndReleaseAdvanceAlerts() {
        let scheduled = scheduledCooldownReleaseAlerts
        guard !scheduled.isEmpty else { return }
        notifier.cancelPending(identifiers: Array(scheduled.keys))
        coordinator.batched {
            for key in scheduled.values {
                coordinator.forgetEpoch(forKey: key)
            }
        }
        scheduledCooldownReleaseAlerts = [:]
    }

    /// Reconciles scheduled advance local notifications for drug, medical, and booster cooldowns
    /// and hospital/jail release against jitter-stabilized timestamps and user alert preferences.
    func syncScheduledCooldownAndReleaseNotifications(
        cooldownEnds: CooldownEnds?,
        status: Status?,
        serverClock: ServerClock
    ) {
        guard alertPreferences.masterEnabled,
              alertPreferences.hasAnyCooldownOrReleaseAdvanceAlertEnabled else {
            cancelCooldownAndReleaseAdvanceAlerts()
            return
        }
        guard cooldownEnds != nil || status != nil else {
            // Without live data we cannot re-evaluate suppression, toggles, lead time, or sound,
            // so fail closed on non-hydration syncs and let the next poll reschedule eligible alerts.
            if !isApplyingHydration {
                cancelCooldownAndReleaseAdvanceAlerts()
            }
            return
        }

        let now = time.now
        let sound = alertPreferences.sound
        let previouslyScheduled = scheduledCooldownReleaseAlerts
        var desiredIdentifiers: Set<String> = []
        var desiredAlertKeys: [String: String] = [:]

        coordinator.batched {
            if let cooldownEnds {
                for kind in CooldownKind.allCases {
                    guard alertPreferences.isCooldownAlertEnabled(for: kind) else { continue }
                    let leadSeconds = alertPreferences.effectiveCooldownLeadSeconds(for: kind)
                    guard leadSeconds > 0 else { continue }
                    let endsAt = cooldownEnds.endsAt(kind)
                    guard endsAt > 0 else { continue }

                    let fireDate = serverClock.localDate(forServerTimestamp: endsAt)
                        .addingTimeInterval(-TimeInterval(leadSeconds))
                    guard fireDate > now else { continue }
                    guard !AlertSuppressionEvaluator.shouldSuppress(
                        Self.notificationType(for: kind),
                        preferences: alertPreferences,
                        at: fireDate,
                        calendar: calendar
                    ) else { continue }

                    let identifier = Self.cooldownAdvanceNotificationIdentifier(kind)
                    let alertKey = AlertKey.cooldownAdvance(kind)
                    let epoch = "\(endsAt):\(leadSeconds):\(sound.rawValue)"
                    desiredIdentifiers.insert(identifier)
                    desiredAlertKeys[identifier] = alertKey

                    if coordinator.shouldFireOnce(alertKey, epoch: epoch) {
                        let shortLead = AlertPreferences.leadTimeShortLabel(leadSeconds)
                        let spokenLead = AlertPreferences.leadTimeSpokenLabel(leadSeconds)
                        notifier.schedule(
                            title: "\(kind.displayName) Ready in \(shortLead)",
                            body: "\(kind.displayName) cooldown ends in \(spokenLead).",
                            type: Self.notificationType(for: kind),
                            at: fireDate,
                            identifier: identifier,
                            sound: sound
                        )
                    }
                }
            }

            if alertPreferences.releasedEnabled,
               let status,
               status.isInHospital || status.isInJail,
               let until = status.until,
               until > 0 {
                let leadSeconds = alertPreferences.effectiveReleasedLeadSeconds
                if leadSeconds > 0 {
                    let fireDate = serverClock.localDate(forServerTimestamp: until)
                        .addingTimeInterval(-TimeInterval(leadSeconds))
                    if fireDate > now,
                       !AlertSuppressionEvaluator.shouldSuppress(
                           .released,
                           preferences: alertPreferences,
                           at: fireDate,
                           calendar: calendar
                       ) {
                        let identifier = Self.releaseAdvanceNotificationIdentifier
                        let alertKey = AlertKey.releaseAdvance
                        let stateName = status.isInHospital ? "hospital" : "jail"
                        let epoch = "\(stateName):\(until):\(leadSeconds):\(sound.rawValue)"
                        desiredIdentifiers.insert(identifier)
                        desiredAlertKeys[identifier] = alertKey

                        if coordinator.shouldFireOnce(alertKey, epoch: epoch) {
                            let shortLead = AlertPreferences.leadTimeShortLabel(leadSeconds)
                            let spokenLead = AlertPreferences.leadTimeSpokenLabel(leadSeconds)
                            notifier.schedule(
                                title: "Released in \(shortLead)",
                                body: "You leave \(stateName) in \(spokenLead).",
                                type: .released,
                                at: fireDate,
                                identifier: identifier,
                                sound: sound
                            )
                        }
                    }
                }
            }

            let staleIdentifiers = Set(previouslyScheduled.keys).subtracting(desiredIdentifiers)
            if !staleIdentifiers.isEmpty {
                notifier.cancelPending(identifiers: Array(staleIdentifiers))
                for staleID in staleIdentifiers {
                    if let key = previouslyScheduled[staleID] {
                        coordinator.forgetEpoch(forKey: key)
                    }
                }
            }
        }

        scheduledCooldownReleaseAlerts = desiredAlertKeys
    }

    // MARK: - Ranked War Pre-Start & Kickoff Scheduling

    static func rankedWarStartingNotificationIdentifier(warID: Int, leadMinutes: Int) -> String {
        "rankedWar.starting.\(warID).\(leadMinutes)m"
    }

    static func rankedWarStartedNotificationIdentifier(warID: Int) -> String {
        "rankedWar.started.\(warID)"
    }

    /// Cancels pending Ranked War pre-start and kickoff notifications and forgets epochs
    /// only for alerts whose scheduled fire time is still in the future.
    func cancelRankedWarAlerts() {
        let scheduled = scheduledRankedWarAlerts
        guard !scheduled.isEmpty else { return }
        let nowUnix = Int(time.now.timeIntervalSince1970)
        notifier.cancelPending(identifiers: Array(scheduled.keys))
        coordinator.batched {
            for entry in scheduled.values where entry.fireAtUnix > nowUnix {
                coordinator.forgetEpoch(forKey: entry.alertKey)
            }
        }
        scheduledRankedWarAlerts = [:]
    }

    /// Reconciles scheduled local notifications for upcoming Ranked Wars against the latest
    /// `faction.rankedwars` data and user alert preferences.
    func syncScheduledRankedWarNotifications(
        wars: [RankedWar],
        myFactionId: Int?,
        serverClock: ServerClock
    ) {
        guard alertPreferences.masterEnabled,
              alertPreferences.rankedWarAlertsEnabled,
              alertPreferences.hasAnyRankedWarAlertSelected else {
            cancelRankedWarAlerts()
            return
        }
        // Startup hydration runs before the first war fetch: keep persisted requests pending.
        if wars.isEmpty && isApplyingHydration { return }

        let now = time.now
        let nowUnix = Int(now.timeIntervalSince1970)
        let serverNowUnix = serverClock.serverUnix(now)
        let sound = alertPreferences.effectiveRankedWarSound ?? alertPreferences.sound
        let leadMinutesList = alertPreferences.effectiveRankedWarLeadMinutes
        let startAlertEnabled = alertPreferences.rankedWarStartAlertEnabled
        let previouslyScheduled = scheduledRankedWarAlerts

        var desiredIdentifiers: Set<String> = []
        var desiredAlerts: [String: ScheduledRankedWarAlert] = [:]

        coordinator.batched {
            for war in wars where war.phase(atServerUnix: serverNowUnix) == .upcoming {
                let opponentName = myFactionId.flatMap { war.opponent(of: $0)?.name }
                let matchupNames = war.factions.map(\.name).filter { !$0.isEmpty }
                let matchup = matchupNames.count >= 2
                    ? "\(matchupNames[0]) vs \(matchupNames[1])"
                    : matchupNames.first

                for leadMinutes in leadMinutesList {
                    let fireDate = serverClock.localDate(forServerTimestamp: war.start)
                        .addingTimeInterval(-TimeInterval(leadMinutes * 60))
                    guard fireDate > now else { continue }
                    guard !AlertSuppressionEvaluator.shouldSuppress(
                        .rankedWarStarting,
                        preferences: alertPreferences,
                        at: fireDate,
                        calendar: calendar
                    ) else { continue }

                    let identifier = Self.rankedWarStartingNotificationIdentifier(
                        warID: war.id,
                        leadMinutes: leadMinutes
                    )
                    let alertKey = AlertKey.rankedWarStarting(warID: war.id, leadMinutes: leadMinutes)
                    let fireAtUnix = Int(fireDate.timeIntervalSince1970)
                    let epoch = "\(war.start):\(leadMinutes)"

                    let shouldSchedule: Bool
                    if coordinator.shouldFireOnce(alertKey, epoch: epoch) {
                        shouldSchedule = true
                    } else if let previous = previouslyScheduled[identifier], previous.fireAtUnix > nowUnix {
                        // Still pending: reconcile if corrected serverClock shifted the projected
                        // local fire time or the resolved alert sound changed.
                        shouldSchedule = previous.fireAtUnix != fireAtUnix
                            || previous.soundRawValue != sound.rawValue
                    } else {
                        // Already fired: never refire even if a later serverClock correction moves
                        // the projected fireDate back into the future.
                        continue
                    }

                    desiredIdentifiers.insert(identifier)
                    desiredAlerts[identifier] = ScheduledRankedWarAlert(
                        alertKey: alertKey,
                        fireAtUnix: fireAtUnix,
                        soundRawValue: sound.rawValue
                    )

                    if shouldSchedule {
                        let shortLead = AlertPreferences.rankedWarLeadShortLabel(leadMinutes)
                        let spokenLead = AlertPreferences.rankedWarLeadSpokenLabel(leadMinutes)
                        let body: String
                        if let opponentName, !opponentName.isEmpty {
                            body = "Ranked War against \(opponentName) starts in \(spokenLead)."
                        } else if let matchup, !matchup.isEmpty {
                            body = "Ranked War (\(matchup)) starts in \(spokenLead)."
                        } else {
                            body = "Scheduled Ranked War starts in \(spokenLead)."
                        }
                        notifier.schedule(
                            title: "Ranked War in \(shortLead)",
                            body: body,
                            type: .rankedWarStarting,
                            at: fireDate,
                            identifier: identifier,
                            url: TornLink.factionWars,
                            sound: sound
                        )
                    }
                }

                if startAlertEnabled {
                    let fireDate = serverClock.localDate(forServerTimestamp: war.start)
                    if fireDate > now,
                       !AlertSuppressionEvaluator.shouldSuppress(
                           .rankedWarStarted,
                           preferences: alertPreferences,
                           at: fireDate,
                           calendar: calendar
                       ) {
                        let identifier = Self.rankedWarStartedNotificationIdentifier(warID: war.id)
                        let alertKey = AlertKey.rankedWarStarted(warID: war.id)
                        let fireAtUnix = Int(fireDate.timeIntervalSince1970)
                        let epoch = "\(war.start):start"

                        let shouldSchedule: Bool?
                        if coordinator.shouldFireOnce(alertKey, epoch: epoch) {
                            shouldSchedule = true
                        } else if let previous = previouslyScheduled[identifier], previous.fireAtUnix > nowUnix {
                            shouldSchedule = previous.fireAtUnix != fireAtUnix
                                || previous.soundRawValue != sound.rawValue
                        } else {
                            shouldSchedule = nil
                        }

                        if let shouldSchedule {
                            desiredIdentifiers.insert(identifier)
                            desiredAlerts[identifier] = ScheduledRankedWarAlert(
                                alertKey: alertKey,
                                fireAtUnix: fireAtUnix,
                                soundRawValue: sound.rawValue
                            )

                            if shouldSchedule {
                                let body: String
                                if let opponentName, !opponentName.isEmpty {
                                    body = "Ranked War against \(opponentName) has started."
                                } else if let matchup, !matchup.isEmpty {
                                    body = "Ranked War (\(matchup)) has started."
                                } else {
                                    body = "Your Ranked War has started."
                                }
                                notifier.schedule(
                                    title: "Ranked War Started",
                                    body: body,
                                    type: .rankedWarStarted,
                                    at: fireDate,
                                    identifier: identifier,
                                    url: TornLink.factionWars,
                                    sound: sound
                                )
                            }
                        }
                    }
                }
            }

            let staleIdentifiers = Set(previouslyScheduled.keys).subtracting(desiredIdentifiers)
            if !staleIdentifiers.isEmpty {
                let pendingStale = staleIdentifiers.filter {
                    (previouslyScheduled[$0]?.fireAtUnix ?? 0) > nowUnix
                }
                if !pendingStale.isEmpty {
                    notifier.cancelPending(identifiers: Array(pendingStale))
                }
                for staleID in staleIdentifiers {
                    if let entry = previouslyScheduled[staleID], entry.fireAtUnix > nowUnix {
                        coordinator.forgetEpoch(forKey: entry.alertKey)
                    }
                }
            }
        }

        scheduledRankedWarAlerts = desiredAlerts
    }

    func scheduleTravelNotifications(for travel: Travel, serverClock: ServerClock) {
        cancelLandingAlerts()
        guard alertPreferences.masterEnabled else { return }

        guard travel.isTraveling, let arrival = travel.timestamp, arrival > 0 else { return }
        let flight = ScheduledFlight(
            arrival: serverClock.localDate(forServerTimestamp: arrival),
            destination: travel.destination
        )
        defaults.setEncoded(flight, forKey: Self.scheduledFlightKey)
        scheduledTravelAlertIdentifiers = scheduleLandingAlerts(travelNotificationSettings, flight: flight)
    }

    /// Schedules the enabled alerts that are still ahead and returns their identifiers.
    private func scheduleLandingAlerts(
        _ settings: [TravelNotificationSetting],
        flight: ScheduledFlight
    ) -> [String] {
        let arrivalDate = flight.arrival
        var scheduledIdentifiers: [String] = []
        for setting in settings where setting.enabled {
            let notificationDate = arrivalDate.addingTimeInterval(-Double(setting.secondsBefore))

            if notificationDate > time.now,
               !AlertSuppressionEvaluator.shouldSuppress(
                   .travelApproaching,
                   preferences: alertPreferences,
                   at: notificationDate,
                   calendar: calendar
               ) {
                let identifier = setting.notificationIdentifier
                let timeText: String
                if setting.secondsBefore >= 60 {
                    timeText = "\(setting.secondsBefore / 60) minute\(setting.secondsBefore >= 120 ? "s" : "")"
                } else {
                    timeText = "\(setting.secondsBefore) seconds"
                }

                notifier.schedule(
                    title: "Landing Soon!",
                    body: "You will arrive in \(flight.destination ?? "your destination") in \(timeText)",
                    type: .travelApproaching,
                    at: notificationDate,
                    identifier: identifier,
                    sound: alertPreferences.sound
                )
                scheduledIdentifiers.append(identifier)
            }
        }
        return scheduledIdentifiers
    }

    // MARK: - Calendar Event Scheduling

    private static let maxScheduledCalendarEvents = 16

    static func calendarEventNotificationIdentifier(for entry: CalendarEntry, leadMinutes: Int) -> String {
        "calendar.event.\(entry.stableIdentifierKey).\(leadMinutes)m"
    }

    /// Cancels pending Torn calendar notifications and forgets epochs only for alerts
    /// whose scheduled fire time is still in the future.
    func cancelCalendarEventAlerts() {
        let scheduled = scheduledCalendarAlerts
        guard !scheduled.isEmpty else { return }
        let nowUnix = Int(time.now.timeIntervalSince1970)
        notifier.cancelPending(identifiers: Array(scheduled.keys))
        coordinator.batched {
            for entry in scheduled.values where entry.fireAtUnix > nowUnix {
                coordinator.forgetEpoch(forKey: entry.alertKey)
            }
        }
        scheduledCalendarAlerts = [:]
    }

    /// Reconciles scheduled `UNCalendarNotificationTrigger` notifications for upcoming Torn
    /// calendar events against user preferences, lead time, quiet hours, and temporary mutes.
    func syncScheduledCalendarNotifications(
        entries: [CalendarEntry]?,
        serverClock: ServerClock = .synchronized
    ) {
        guard alertPreferences.masterEnabled, alertPreferences.calendarEventEnabled else {
            cancelCalendarEventAlerts()
            return
        }
        guard let entries else {
            // Without live calendar data we cannot re-evaluate suppression, lead time, sound,
            // or removed events, so fail closed on non-hydration syncs and let the next
            // calendar fetch reschedule eligible alerts.
            if !isApplyingHydration {
                cancelCalendarEventAlerts()
            }
            return
        }

        let leadMinutes = alertPreferences.effectiveCalendarEventLeadMinutes
        let leadSeconds = TimeInterval(leadMinutes * 60)
        let now = time.now
        let nowUnix = Int(now.timeIntervalSince1970)
        let serverNow = serverClock.serverNow(now)
        let sound = alertPreferences.sound
        let previouslyScheduled = scheduledCalendarAlerts
        var desiredIdentifiers: Set<String> = []
        var desiredAlerts: [String: ScheduledCalendarAlert] = [:]

        let upcoming = entries
            .filter { $0.start > serverNow }
            .sorted { $0.start < $1.start }
            .prefix(Self.maxScheduledCalendarEvents)

        coordinator.batched {
            for entry in upcoming {
                let startUnix = Int(entry.start.timeIntervalSince1970)
                let fireDate = serverClock.localDate(forServerTimestamp: startUnix)
                    .addingTimeInterval(-leadSeconds)
                guard fireDate > now else { continue }
                guard !AlertSuppressionEvaluator.shouldSuppress(
                    .calendarEvent,
                    preferences: alertPreferences,
                    at: fireDate,
                    calendar: calendar
                ) else { continue }

                let identifier = Self.calendarEventNotificationIdentifier(for: entry, leadMinutes: leadMinutes)
                let alertKey = AlertKey.calendarEvent(entry.stableIdentifierKey)
                let fireAtUnix = Int(fireDate.timeIntervalSince1970)
                let epoch = "\(startUnix):\(Int(entry.end.timeIntervalSince1970)):\(leadMinutes)"

                let shouldSchedule: Bool
                if coordinator.shouldFireOnce(alertKey, epoch: epoch) {
                    shouldSchedule = true
                } else if let previous = previouslyScheduled[identifier], previous.fireAtUnix > nowUnix {
                    // Still pending: reconcile if corrected serverClock shifted the projected
                    // local fire time or the alert sound changed.
                    shouldSchedule = previous.fireAtUnix != fireAtUnix
                        || previous.soundRawValue != sound.rawValue
                } else {
                    // Already fired: never refire even if a later serverClock correction moves
                    // the projected fireDate back into the future.
                    continue
                }

                desiredIdentifiers.insert(identifier)
                desiredAlerts[identifier] = ScheduledCalendarAlert(
                    alertKey: alertKey,
                    fireAtUnix: fireAtUnix,
                    soundRawValue: sound.rawValue
                )

                if shouldSchedule {
                    let title = leadMinutes == 0
                        ? "\(entry.title) has started"
                        : "\(entry.title) starts in \(AlertPreferences.calendarEventLeadShortLabel(leadMinutes))"
                    let desc = entry.trimmedDescription
                    let endClause = "Ends \(entry.personalTCTEndLabel)"
                    let body = desc.isEmpty ? endClause : "\(desc) · \(endClause)"

                    notifier.schedule(
                        title: title,
                        body: body,
                        type: .calendarEvent,
                        at: fireDate,
                        identifier: identifier,
                        url: TornLink.calendar,
                        sound: sound
                    )
                }
            }

            let staleIdentifiers = Set(previouslyScheduled.keys).subtracting(desiredIdentifiers)
            if !staleIdentifiers.isEmpty {
                let pendingStale = staleIdentifiers.filter {
                    (previouslyScheduled[$0]?.fireAtUnix ?? 0) > nowUnix
                }
                if !pendingStale.isEmpty {
                    notifier.cancelPending(identifiers: Array(pendingStale))
                }
                let activeAlertKeys = Set(desiredAlerts.values.map(\.alertKey))
                for staleID in staleIdentifiers {
                    if let entry = previouslyScheduled[staleID],
                       entry.fireAtUnix > nowUnix,
                       !activeAlertKeys.contains(entry.alertKey) {
                        coordinator.forgetEpoch(forKey: entry.alertKey)
                    }
                }
            }
        }

        scheduledCalendarAlerts = desiredAlerts
    }
}
