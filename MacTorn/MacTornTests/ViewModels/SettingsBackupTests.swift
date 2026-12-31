import XCTest
@testable import MacTorn

@MainActor
final class SettingsBackupTests: XCTestCase {

    private final class MockBackupFilePanel: SettingsBackupFilePanelHandling {
        var exportURL: URL?
        var importURL: URL?
        var lastSuggestedFilename: String?

        func selectExportURL(suggestedFileName: String) -> URL? {
            lastSuggestedFilename = suggestedFileName
            return exportURL
        }

        func selectImportURL() -> URL? {
            importURL
        }
    }

    private final class BackupHydrationGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<StartupHydrationPayload, Never>?
        private var pendingPayload: StartupHydrationPayload?

        func wait() async -> StartupHydrationPayload {
            await withCheckedContinuation { continuation in
                let immediate: StartupHydrationPayload? = lock.withLock {
                    if let pendingPayload {
                        self.pendingPayload = nil
                        return pendingPayload
                    }
                    self.continuation = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        }

        func resume(returning payload: StartupHydrationPayload) {
            let cont: CheckedContinuation<StartupHydrationPayload, Never>? = lock.withLock {
                if let continuation {
                    self.continuation = nil
                    return continuation
                }
                pendingPayload = payload
                return nil
            }
            cont?.resume(returning: payload)
        }
    }

    private final class InterruptibleAPIKeyStore: APIKeyStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        private var shouldFailSet: Bool
        private var pauseAfterSet: Bool
        private var didPersist = false
        private var didPersistContinuation: CheckedContinuation<Void, Never>?
        private var canResumeSet = false
        private var resumeSetContinuation: CheckedContinuation<Void, Never>?

        init(_ value: String? = nil, shouldFailSet: Bool = false, pauseAfterSet: Bool = false) {
            self.value = value
            self.shouldFailSet = shouldFailSet
            self.pauseAfterSet = pauseAfterSet
        }

        func setShouldFail(_ fail: Bool) {
            lock.withLock { shouldFailSet = fail }
        }

        func get() -> String? { lock.withLock { value } }

        @discardableResult
        func set(_ value: String) -> Bool {
            lock.withLock {
                guard !shouldFailSet else { return false }
                self.value = value.isEmpty ? nil : value
                return true
            }
        }

        @discardableResult
        func delete() -> Bool {
            lock.withLock {
                self.value = nil
                return true
            }
        }

        @discardableResult
        func setAsync(_ value: String) async -> Bool {
            let persisted = set(value)
            guard persisted else { return false }

            let shouldPause: Bool = lock.withLock {
                guard pauseAfterSet else { return false }
                didPersist = true
                return true
            }
            if shouldPause {
                let notify: CheckedContinuation<Void, Never>? = lock.withLock {
                    let continuation = didPersistContinuation
                    didPersistContinuation = nil
                    return continuation
                }
                notify?.resume()

                await withCheckedContinuation { continuation in
                    let resumeNow: Bool = lock.withLock {
                        if canResumeSet {
                            canResumeSet = false
                            return true
                        }
                        resumeSetContinuation = continuation
                        return false
                    }
                    if resumeNow {
                        continuation.resume()
                    }
                }
            }
            return true
        }

        func waitUntilPersisted() async {
            await withCheckedContinuation { continuation in
                let alreadyPersisted: Bool = lock.withLock {
                    if didPersist {
                        return true
                    }
                    didPersistContinuation = continuation
                    return false
                }
                if alreadyPersisted {
                    continuation.resume()
                }
            }
        }

        func resumeSet() {
            let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
                if let resumeSetContinuation {
                    self.resumeSetContinuation = nil
                    return resumeSetContinuation
                }
                canResumeSet = true
                return nil
            }
            continuation?.resume()
        }
    }

    private final class FailingPendingBackupStockAlertsStore: PendingBackupStockAlertsStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var data: Data?
        private var shouldFailSave: Bool
        private let shouldFailDelete: Bool

        init(_ data: Data? = nil, shouldFailSave: Bool = false, shouldFailDelete: Bool = false) {
            self.data = data
            self.shouldFailSave = shouldFailSave
            self.shouldFailDelete = shouldFailDelete
        }

        func setShouldFailSave(_ fail: Bool) {
            lock.withLock { shouldFailSave = fail }
        }

        func load() -> Data? {
            lock.withLock { data }
        }

        @discardableResult
        func save(_ data: Data) -> Bool {
            lock.withLock {
                guard !shouldFailSave else { return false }
                self.data = data
                return true
            }
        }

        @discardableResult
        func delete() -> Bool {
            lock.withLock {
                guard !shouldFailDelete else { return false }
                self.data = nil
                return true
            }
        }
    }

    private func pendingRecord(targetFingerprint: String?) throws -> Data {
        try JSONEncoder().encode(PendingBackupStockPriceAlertsRecord(
            rules: [StockPriceAlertRule(stockId: 2, acronym: "TSB", priceFalls: 650.5)],
            targetFingerprint: targetFingerprint
        ))
    }

    func testPendingRecordForAnotherKeyIsDiscardedAndEmptiedWhenDeleteFails() throws {
        let other = CompanionStore.pendingBackupTargetFingerprint(for: "TEST_OTHER_KEY")
        let store = FailingPendingBackupStockAlertsStore(
            try pendingRecord(targetFingerprint: other),
            shouldFailDelete: true
        )
        let (appState, _, _) = makeAppState(
            apiKey: "TEST_ACTIVE_KEY",
            pendingBackupStockAlertsStore: store
        )
        XCTAssertTrue(appState.companion.pendingBackupStockPriceAlerts.isEmpty)
        XCTAssertNil(appState.companion.stockPriceAlertRule(for: 2))
        XCTAssertEqual(store.load(), Data())
    }

    func testRestoreStagedWhileKeyWasUnreadableAppliesOnceAfterHydration() async throws {
        let store = FailingPendingBackupStockAlertsStore(
            try pendingRecord(targetFingerprint: nil),
            shouldFailDelete: true
        )
        let (appState, _, _) = makeAppState(
            apiKey: "TEST_HYDRATED_KEY",
            pendingBackupStockAlertsStore: store,
            hydrateCredentialsSynchronously: false
        )
        defer { appState.stopPolling() }
        XCTAssertNil(appState.companion.stockPriceAlertRule(for: 2))

        await appState.hydrateCredentialsIfNeeded()

        XCTAssertEqual(appState.companion.stockPriceAlertRule(for: 2)?.priceFalls, 650.5)
        XCTAssertTrue(appState.companion.pendingBackupStockPriceAlerts.isEmpty)
        XCTAssertEqual(store.load(), Data())
    }

    func testChangedLandingAlertIsRescheduledWhileTravelIsUnknown() {
        let defaults = UserDefaults.createMockDefaults()
        let start = Date(timeIntervalSince1970: 1_797_955_200)
        let notifier = RecordingNotifier()
        let store = NotificationSettingsStore(
            defaults: defaults,
            notifier: notifier,
            time: MutableTimeSource(start)
        )
        let arrival = start.addingTimeInterval(15 * 60)
        store.syncScheduledTravelNotifications(
            travel: makeTravel(
                destination: "Japan",
                timestamp: Int(arrival.timeIntervalSince1970),
                departed: Int(start.timeIntervalSince1970),
                timeLeft: 15 * 60
            ),
            serverClock: .synchronized
        )
        let setting = TravelNotificationSetting(id: "travel_1min", secondsBefore: 90, enabled: true)

        store.updateTravelNotificationSetting(setting, travel: nil, serverClock: .synchronized)

        XCTAssertEqual(notifier.scheduledEntries.last?.date, arrival.addingTimeInterval(-90))
        XCTAssertTrue(
            defaults.stringArray(forKey: "travelScheduledAlerts")?.contains(setting.notificationIdentifier) == true
        )
    }

    func testEnablingLandingAlertWhileTravelIsUnknownSchedulesAgainstPersistedFlight() {
        let defaults = UserDefaults.createMockDefaults()
        let start = Date(timeIntervalSince1970: 1_797_955_200)
        let notifier = RecordingNotifier()
        let store = NotificationSettingsStore(
            defaults: defaults,
            notifier: notifier,
            time: MutableTimeSource(start)
        )
        let arrival = start.addingTimeInterval(15 * 60)
        store.syncScheduledTravelNotifications(
            travel: makeTravel(
                destination: "Japan",
                timestamp: Int(arrival.timeIntervalSince1970),
                departed: Int(start.timeIntervalSince1970),
                timeLeft: 15 * 60
            ),
            serverClock: .synchronized
        )

        let cancelledBeforeEnable = notifier.cancelled.count
        let scheduledBeforeEnable = notifier.scheduled.count
        let newlyEnabled = TravelNotificationSetting(id: "travel_2min", secondsBefore: 120, enabled: true)

        store.updateTravelNotificationSetting(newlyEnabled, travel: nil, serverClock: .synchronized)

        XCTAssertTrue(
            notifier.cancelled.dropFirst(cancelledBeforeEnable).flatMap { $0 }.isEmpty,
            "Enabling an alert offline must not cancel already-scheduled alerts"
        )
        XCTAssertEqual(
            Array(notifier.scheduled.dropFirst(scheduledBeforeEnable)),
            [newlyEnabled.notificationIdentifier]
        )
        XCTAssertEqual(notifier.scheduledEntries.last?.identifier, newlyEnabled.notificationIdentifier)
        XCTAssertEqual(notifier.scheduledEntries.last?.date, arrival.addingTimeInterval(-120))
        XCTAssertEqual(
            Set(defaults.stringArray(forKey: "travelScheduledAlerts") ?? []),
            Set(["travel_1min_alert", newlyEnabled.notificationIdentifier])
        )
    }

    func testRestoringBackupWithNewlyEnabledLandingAlertsWhileTravelIsUnknownSchedulesAgainstPersistedFlight() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let start = Date(timeIntervalSince1970: 1_797_955_200)
        let clock = MutableTimeSource(start)
        let notifier = RecordingNotifier()
        let (appState, _, _) = makeAppState(
            defaults: defaults,
            notifier: notifier,
            time: clock
        )
        defer { appState.stopPolling() }
        XCTAssertNil(appState.player.data)

        let arrival = start.addingTimeInterval(15 * 60)
        appState.notifications.syncScheduledTravelNotifications(
            travel: makeTravel(
                destination: "Japan",
                timestamp: Int(arrival.timeIntervalSince1970),
                departed: Int(start.timeIntervalSince1970),
                timeLeft: 15 * 60
            ),
            serverClock: .synchronized
        )
        XCTAssertEqual(defaults.stringArray(forKey: "travelScheduledAlerts"), ["travel_1min_alert"])

        var alertPrefs = AlertPreferences()
        alertPrefs.masterEnabled = true
        let restoredSettings = [
            TravelNotificationSetting(id: "travel_1min", secondsBefore: 60, enabled: true),
            TravelNotificationSetting(id: "travel_2min", secondsBefore: 120, enabled: true),
            TravelNotificationSetting(id: "custom_3min", secondsBefore: 180, enabled: true),
        ]
        let backup = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: start,
            appVersion: "2.4.0",
            notifications: NotificationsBackup(
                notificationRules: NotificationRule.defaults,
                travelNotificationSettings: restoredSettings,
                alertPreferences: alertPrefs
            )
        )

        let cancelledBeforeRestore = notifier.cancelled.count
        let scheduledBeforeRestore = notifier.scheduledEntries.count

        try await SettingsBackupService.apply(backup, to: appState)

        XCTAssertTrue(
            notifier.cancelled.dropFirst(cancelledBeforeRestore).flatMap { $0 }.isEmpty,
            "Restoring a backup that only enables/adds alerts must not cancel existing alerts"
        )
        let newlyScheduled = Array(notifier.scheduledEntries.dropFirst(scheduledBeforeRestore))
        XCTAssertEqual(newlyScheduled.count, 2)
        XCTAssertEqual(
            Set(newlyScheduled.map(\.identifier)),
            Set(["travel_2min_alert", "custom_3min_alert"])
        )
        XCTAssertEqual(
            newlyScheduled.first(where: { $0.identifier == "travel_2min_alert" })?.date,
            arrival.addingTimeInterval(-120)
        )
        XCTAssertEqual(
            newlyScheduled.first(where: { $0.identifier == "custom_3min_alert" })?.date,
            arrival.addingTimeInterval(-180)
        )
        XCTAssertEqual(
            Set(defaults.stringArray(forKey: "travelScheduledAlerts") ?? []),
            Set(["travel_1min_alert", "travel_2min_alert", "custom_3min_alert"])
        )
    }

    func testRestoringBackupWithQuietHoursOrSoundChangeReconcilesPrePollLandingAlerts() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let start = Date(timeIntervalSince1970: 1_797_955_200)
        let clock = MutableTimeSource(start)
        let notifier = RecordingNotifier()
        let (appState, _, _) = makeAppState(
            defaults: defaults,
            notifier: notifier,
            time: clock
        )
        defer { appState.stopPolling() }
        XCTAssertNil(appState.player.data)

        let arrival = start.addingTimeInterval(15 * 60)
        let fireDate = arrival.addingTimeInterval(-60)
        appState.notifications.syncScheduledTravelNotifications(
            travel: makeTravel(
                destination: "Japan",
                timestamp: Int(arrival.timeIntervalSince1970),
                departed: Int(start.timeIntervalSince1970),
                timeLeft: 15 * 60
            ),
            serverClock: .synchronized
        )
        XCTAssertEqual(defaults.stringArray(forKey: "travelScheduledAlerts"), ["travel_1min_alert"])

        // 1. Restore a backup enabling Quiet Hours (without critical bypass) over the landing alert fire time.
        let cal = appState.notifications.calendar
        let fireMinute = cal.component(.hour, from: fireDate) * 60 + cal.component(.minute, from: fireDate)
        var quietPrefs = AlertPreferences()
        quietPrefs.masterEnabled = true
        quietPrefs.quietHoursEnabled = true
        quietPrefs.quietHoursStartMinutes = (fireMinute - 30 + 1440) % 1440
        quietPrefs.quietHoursEndMinutes = (fireMinute + 30) % 1440
        quietPrefs.allowCriticalAlertsDuringQuietHours = false

        let quietBackup = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: start,
            appVersion: "2.4.0",
            notifications: NotificationsBackup(
                notificationRules: NotificationRule.defaults,
                travelNotificationSettings: TravelNotificationSetting.defaults,
                alertPreferences: quietPrefs
            )
        )

        let cancelledBeforeQuiet = notifier.cancelled.count
        let scheduledBeforeQuiet = notifier.scheduledEntries.count
        try await SettingsBackupService.apply(quietBackup, to: appState)

        XCTAssertTrue(
            notifier.cancelled.dropFirst(cancelledBeforeQuiet).contains { $0.contains("travel_1min_alert") },
            "Restoring a backup with Quiet Hours must cancel tracked pre-poll landing alerts"
        )
        XCTAssertEqual(notifier.scheduledEntries.count, scheduledBeforeQuiet)
        XCTAssertNil(defaults.stringArray(forKey: "travelScheduledAlerts"))
        XCTAssertNotNil(defaults.data(forKey: "travelScheduledFlight"))

        // 2. Restore a backup disabling Quiet Hours and setting sound to .none -> reschedules silently.
        var silentPrefs = AlertPreferences()
        silentPrefs.masterEnabled = true
        silentPrefs.quietHoursEnabled = false
        silentPrefs.sound = .none

        let silentBackup = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: start,
            appVersion: "2.4.0",
            notifications: NotificationsBackup(
                notificationRules: NotificationRule.defaults,
                travelNotificationSettings: TravelNotificationSetting.defaults,
                alertPreferences: silentPrefs
            )
        )

        let scheduledBeforeSilent = notifier.scheduledEntries.count
        try await SettingsBackupService.apply(silentBackup, to: appState)

        let silentScheduled = Array(notifier.scheduledEntries.dropFirst(scheduledBeforeSilent))
        XCTAssertEqual(silentScheduled.map(\.identifier), ["travel_1min_alert"])
        XCTAssertEqual(silentScheduled.last?.date, fireDate)
        XCTAssertEqual(silentScheduled.last?.sound, NotificationSound.none)
        XCTAssertEqual(defaults.stringArray(forKey: "travelScheduledAlerts"), ["travel_1min_alert"])

        // 3. Restore a backup changing sound from .none to .glass -> cancels and reschedules with .glass.
        var glassPrefs = silentPrefs
        glassPrefs.sound = .glass

        let glassBackup = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: start,
            appVersion: "2.4.0",
            notifications: NotificationsBackup(
                notificationRules: NotificationRule.defaults,
                travelNotificationSettings: TravelNotificationSetting.defaults,
                alertPreferences: glassPrefs
            )
        )

        let cancelledBeforeGlass = notifier.cancelled.count
        let scheduledBeforeGlass = notifier.scheduledEntries.count
        try await SettingsBackupService.apply(glassBackup, to: appState)

        XCTAssertTrue(
            notifier.cancelled.dropFirst(cancelledBeforeGlass).contains { $0.contains("travel_1min_alert") },
            "Restoring a backup that changes alert sound must cancel stale pre-poll landing alerts"
        )
        let glassScheduled = Array(notifier.scheduledEntries.dropFirst(scheduledBeforeGlass))
        XCTAssertEqual(glassScheduled.map(\.identifier), ["travel_1min_alert"])
        XCTAssertEqual(glassScheduled.last?.date, fireDate)
        XCTAssertEqual(glassScheduled.last?.sound, .glass)
    }

    func testEnablingLandingAlertWhileTravelIsUnknownSkipsWhenFlightAbsentOrExpired() {
        let start = Date(timeIntervalSince1970: 1_797_955_200)
        let newlyEnabled = TravelNotificationSetting(id: "travel_2min", secondsBefore: 120, enabled: true)

        // 1. Absent persisted flight: enabling an alert offline must not schedule anything.
        let absentDefaults = UserDefaults.createMockDefaults()
        let absentNotifier = RecordingNotifier()
        let absentStore = NotificationSettingsStore(
            defaults: absentDefaults,
            notifier: absentNotifier,
            time: MutableTimeSource(start)
        )
        absentStore.updateTravelNotificationSetting(newlyEnabled, travel: nil, serverClock: .synchronized)
        XCTAssertTrue(absentNotifier.scheduled.isEmpty)
        XCTAssertNil(absentDefaults.stringArray(forKey: "travelScheduledAlerts"))

        // 2. Expired persisted flight: enabling an alert offline must not schedule anything.
        let expiredDefaults = UserDefaults.createMockDefaults()
        let expiredClock = MutableTimeSource(start)
        let expiredNotifier = RecordingNotifier()
        let expiredStore = NotificationSettingsStore(
            defaults: expiredDefaults,
            notifier: expiredNotifier,
            time: expiredClock
        )
        let arrival = start.addingTimeInterval(15 * 60)
        expiredStore.syncScheduledTravelNotifications(
            travel: makeTravel(
                destination: "Japan",
                timestamp: Int(arrival.timeIntervalSince1970),
                departed: Int(start.timeIntervalSince1970),
                timeLeft: 15 * 60
            ),
            serverClock: .synchronized
        )
        expiredClock.advance(16 * 60)
        let scheduledBeforeEnable = expiredNotifier.scheduled.count

        expiredStore.updateTravelNotificationSetting(newlyEnabled, travel: nil, serverClock: .synchronized)

        XCTAssertEqual(expiredNotifier.scheduled.count, scheduledBeforeEnable)
        XCTAssertEqual(expiredDefaults.stringArray(forKey: "travelScheduledAlerts"), ["travel_1min_alert"])
    }

    /// Lets queued main-actor work run until `condition` holds, failing after a fixed number of turns.
    private func waitUntil(
        _ condition: () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("Condition was never met", file: file, line: line)
    }

    private func makeAppState(
        apiKey: String = "TEST_KEY_DEFAULT",
        defaults: UserDefaults? = nil,
        session: MockNetworkSession? = nil,
        connectivity: ControllableConnectivity? = nil,
        notifier: RecordingNotifier? = nil,
        time: MutableTimeSource? = nil,
        credentialStore: APIKeyStoring? = nil,
        pendingBackupStockAlertsStore: (any PendingBackupStockAlertsStoring)? = nil,
        hydrateCredentialsSynchronously: Bool = true,
        hydratePersistedStateSynchronously: Bool = true,
        startupHydrationDecoder: (@Sendable (StartupHydrationSnapshot) async -> StartupHydrationPayload)? = nil
    ) -> (AppState, UserDefaults, InMemoryAPIKeyStore) {
        let resolvedDefaults = defaults ?? UserDefaults.createMockDefaults()
        let preferences = PreferencesStore(defaults: resolvedDefaults)
        let resolvedSession = session ?? MockNetworkSession()
        let resolvedConnectivity = connectivity ?? ControllableConnectivity(connected: true)
        let resolvedNotifier = notifier ?? RecordingNotifier()
        let resolvedTime = time ?? MutableTimeSource()
        let keyStore = InMemoryAPIKeyStore(apiKey.isEmpty ? nil : apiKey)
        let account = AccountSessionStore(
            defaults: resolvedDefaults,
            credentialStore: credentialStore ?? keyStore,
            hydrateSynchronously: hydrateCredentialsSynchronously
        )
        let appState = AppState(
            session: resolvedSession,
            connectivity: resolvedConnectivity,
            defaults: resolvedDefaults,
            preferences: preferences,
            time: resolvedTime,
            accountSession: account,
            notifier: resolvedNotifier,
            hydratePersistedStateSynchronously: hydratePersistedStateSynchronously,
            startupHydrationDecoder: startupHydrationDecoder,
            pendingBackupStockAlertsStore: pendingBackupStockAlertsStore
        )
        return (appState, resolvedDefaults, keyStore)
    }

    private func waitForCompanion(_ app: AppState) async {
        let tasks = Array(app.companion.featureTasks.values)
        for task in tasks {
            await task.value
        }
    }

    private func populateAllStores(on appState: AppState) {
        // 1. PreferencesStore (all 15 keys)
        appState.preferences.appearanceMode = .dark
        appState.preferences.reduceTransparency = true
        appState.preferences.preferredBrowser = .firefox
        appState.preferences.boosterCooldownTarget = .alcohol
        appState.preferences.menuBarActiveChain = false
        appState.preferences.menuBarNextEvent = true
        appState.preferences.menuBarStyle = .verbose
        appState.preferences.travelFlightMethod = .airstrip
        appState.preferences.sentryEnabled = true
        appState.foreignStocks.setEnabled(true)
        appState.npcLoot.setEnabled(true)
        appState.preferences.travelItemCapacity = 29
        appState.preferences.hiddenStatusIconCategories = [.account, .membership]
        appState.preferences.hiddenNextActionCategories = [.travel, .drug]
        appState.preferences.foreignStockFilters = ForeignStockFilterPreferences(
            itemType: .flower,
            inStockOnly: true,
            watchedOnly: true,
            fitsTimerWindow: true,
            sort: .profitPerTrip
        )

        // 2. NotificationSettingsStore
        appState.notifications.updateNotificationRule(id: "energy_full", enabled: false, threshold: 95)
        appState.notifications.updateTravelNotificationSetting(
            TravelNotificationSetting(id: "travel_2min", secondsBefore: 120, enabled: true),
            travel: nil,
            serverClock: .synchronized
        )
        var alerts = appState.notifications.alertPreferences
        alerts.masterEnabled = true
        alerts.sound = .hero
        alerts.bannerSnoozeDuration = .tenMinutes
        alerts.drugReadyEnabled = false
        alerts.npcLootLevel5Enabled = true
        alerts.npcLootLeadMinutes = 6
        alerts.propertyRentLeadDays = 7
        alerts.refillReminderEnabled = true
        alerts.refillReminderHourTCT = 21
        appState.notifications.alertPreferences = alerts

        // 3. PollingSessionCoordinator
        appState.polling.refreshInterval = 60

        // 4. MarketWatchService
        _ = appState.watchlist.add(itemID: 206, name: "Xanax", priceThreshold: 800_000)
        _ = appState.watchlist.add(itemID: 330, name: "Boxing Gloves", priceThreshold: nil)

        // 5. ForeignStockStore
        _ = appState.foreignStocks.addWatchRule(
            country: .japan,
            itemId: 277,
            itemName: "Cherry Blossom",
            minimumQuantity: 25,
            enabled: true
        )

        // 6. StakeoutService
        _ = appState.stakeouts.add(playerID: 1001, name: "TargetOne")
        appState.stakeouts.toggleAlert(.landed, for: 1001)
        appState.stakeouts.setPollingInterval(60)
        appState.stakeouts.setPaused(true)

        // 7. ForumWatchService
        _ = appState.forumWatch.add(input: "16234567")
        appState.forumWatch.setPollingInterval(300)
        appState.forumWatch.setCategory(42)
        appState.forumWatch.setCategoryMonitoring(true)

        // 8. CompanionStore
        appState.companion.setEnabled(.stocks, true)
        appState.companion.setEnabled(.recruiting, true)
        appState.companion.setAlerts(.stocks, true)
        appState.companion.minimumCPR = 85
        appState.companion.setStockPriceAlert(
            stockId: 2,
            acronym: "TSB",
            name: "Torn & Shanghai Banking",
            priceFalls: 650.5,
            priceReaches: 725.0,
            isEnabled: true,
            isWatched: true
        )

        // 9. Quick Links
        appState.restoreQuickLinks([
            KeyboardShortcut(
                id: "custom_gym",
                name: "My Gym",
                url: "https://www.torn.com/gym.php",
                keyEquivalent: "g",
                modifiers: ["command", "shift"]
            ),
            KeyboardShortcut(
                id: "custom_hub",
                name: "TRI Hub",
                url: "https://hub.tri.ovh",
                keyEquivalent: "",
                modifiers: []
            ),
        ])
    }

    // MARK: - Round-trip & Keychain exclusion

    func testRoundTripAcrossAllStoresAndExcludesAPIKey() async throws {
        let sourceKey = "TEST_SOURCE_KEY"
        let destKey = "TEST_DEST_KEY"
        let (sourceState, _, _) = makeAppState(apiKey: sourceKey)
        populateAllStores(on: sourceState)

        let exportDate = Date(timeIntervalSince1970: 1_797_955_200)
        let snapshot = await SettingsBackupService.captureSnapshot(
            from: sourceState,
            now: exportDate,
            appVersion: "2.4.0"
        )
        let data = try SettingsBackupService.encode(snapshot)
        let jsonText = try XCTUnwrap(String(data: data, encoding: .utf8))

        // Exported JSON is pretty-printed, contains metadata, and NEVER contains the API key.
        XCTAssertTrue(jsonText.contains("\n"))
        XCTAssertTrue(jsonText.contains("\"schemaVersion\" : 1"))
        XCTAssertTrue(jsonText.contains("\"appVersion\" : \"2.4.0\""))
        XCTAssertFalse(jsonText.contains(sourceKey))
        XCTAssertFalse(jsonText.lowercased().contains("apikey"))

        // Validate and apply to a fresh destination AppState with a different Keychain API key.
        let (destState, destDefaults, destKeyStore) = makeAppState(apiKey: destKey)
        let preview = try SettingsBackupService.validateAndDecode(
            data: data,
            fileName: "mactorn-backup-2026-12-22.json"
        )
        XCTAssertEqual(snapshot.preferences.hiddenNextActionCategories, ["drug", "travel"])
        XCTAssertEqual(preview.summary.preferencesCount, 15)
        XCTAssertEqual(preview.summary.watchlistCount, 2)
        XCTAssertEqual(preview.summary.foreignStockRuleCount, 1)
        XCTAssertEqual(preview.summary.stakeoutCount, 1)
        XCTAssertEqual(preview.summary.forumThreadCount, 1)
        XCTAssertEqual(preview.summary.stockPriceAlertCount, 1)
        XCTAssertEqual(preview.summary.quickLinksCount, 2)

        try await SettingsBackupService.apply(preview.snapshot, to: destState)

        // Keychain API key must remain untouched.
        XCTAssertEqual(destState.apiKey, destKey)
        XCTAssertEqual(destKeyStore.get(), destKey)

        // PreferencesStore
        XCTAssertEqual(destState.preferences.appearanceMode, .dark)
        XCTAssertTrue(destState.preferences.reduceTransparency)
        XCTAssertEqual(destState.preferences.preferredBrowser, .firefox)
        XCTAssertEqual(destState.preferences.boosterCooldownTarget, .alcohol)
        XCTAssertFalse(destState.preferences.menuBarActiveChain)
        XCTAssertTrue(destState.preferences.menuBarNextEvent)
        XCTAssertEqual(destState.preferences.menuBarStyle, .verbose)
        XCTAssertEqual(destState.preferences.travelFlightMethod, .airstrip)
        XCTAssertTrue(destState.preferences.sentryEnabled)
        XCTAssertTrue(destState.preferences.liveForeignStocksEnabled)
        XCTAssertTrue(destState.preferences.npcLootTimersEnabled)
        XCTAssertEqual(destState.preferences.travelItemCapacity, 29)
        XCTAssertEqual(destState.preferences.hiddenStatusIconCategories, [.account, .membership])
        XCTAssertEqual(destState.preferences.hiddenNextActionCategories, [.drug, .travel])
        XCTAssertEqual(destState.hiddenNextActionCategories, [.drug, .travel])
        XCTAssertEqual(
            destState.preferences.foreignStockFilters,
            ForeignStockFilterPreferences(
                itemType: .flower,
                inStockOnly: true,
                watchedOnly: true,
                fitsTimerWindow: true,
                sort: .profitPerTrip
            )
        )

        // NotificationSettingsStore
        let restoredEnergyRule = destState.notifications.notificationRules.first { $0.id == "energy_full" }
        XCTAssertEqual(restoredEnergyRule?.enabled, false)
        XCTAssertEqual(restoredEnergyRule?.threshold, 95)
        let restoredTravel = destState.notifications.travelNotificationSettings.first { $0.id == "travel_2min" }
        XCTAssertEqual(restoredTravel?.enabled, true)
        XCTAssertEqual(destState.notifications.alertPreferences.sound, .hero)
        XCTAssertEqual(destState.notifications.alertPreferences.bannerSnoozeDuration, .tenMinutes)
        XCTAssertEqual(destState.notifications.alertPreferences.npcLootLeadMinutes, 6)
        XCTAssertEqual(destState.notifications.alertPreferences.propertyRentLeadDays, 7)
        XCTAssertEqual(destState.notifications.alertPreferences.refillReminderHourTCT, 21)

        // Polling
        XCTAssertEqual(destState.polling.refreshInterval, 60)

        // Watchlist
        XCTAssertEqual(destState.watchlist.items.map(\.id), [206, 330])
        XCTAssertEqual(destState.watchlist.items.first?.priceThreshold, 800_000)

        // Foreign stock rules
        XCTAssertEqual(destState.foreignStocks.watchRules.count, 1)
        XCTAssertEqual(destState.foreignStocks.watchRules.first?.itemId, 277)
        XCTAssertEqual(destState.foreignStocks.watchRules.first?.minimumQuantity, 25)

        // Stakeouts
        XCTAssertEqual(destState.stakeouts.targets.map(\.id), [1001])
        XCTAssertEqual(destState.stakeouts.targets.first?.alertOnLanded, true)
        XCTAssertEqual(destState.stakeouts.config.pollingIntervalSeconds, 60)
        XCTAssertTrue(destState.stakeouts.config.isPaused)

        // Forum watch
        XCTAssertEqual(destState.forumWatch.threads.map(\.id), [16234567])
        XCTAssertEqual(destState.forumWatch.config.pollingIntervalSeconds, 300)
        XCTAssertEqual(destState.forumWatch.config.factionForumCategoryId, 42)
        XCTAssertTrue(destState.forumWatch.config.factionForumAutoMonitor)

        // Companion & account-scoped stock price alerts remapped to destination account
        XCTAssertEqual(destState.companion.enabled, [.stocks, .recruiting])
        XCTAssertEqual(destState.companion.alerts, [.stocks])
        XCTAssertEqual(destState.companion.minimumCPR, 85)
        XCTAssertEqual(destState.companion.stockPriceAlertRule(for: 2)?.priceFalls, 650.5)
        XCTAssertEqual(destState.companion.stockPriceAlertRule(for: 2)?.priceReaches, 725.0)

        // Verify persistence survives reloading a fresh AppState against the same defaults & destKey
        let (reloadedState, _, _) = makeAppState(apiKey: destKey, defaults: destDefaults)
        XCTAssertEqual(reloadedState.preferences.appearanceMode, .dark)
        XCTAssertEqual(reloadedState.preferences.hiddenStatusIconCategories, [.account, .membership])
        XCTAssertEqual(reloadedState.preferences.hiddenNextActionCategories, [.drug, .travel])
        XCTAssertEqual(reloadedState.hiddenNextActionCategories, [.drug, .travel])
        XCTAssertEqual(
            reloadedState.preferences.foreignStockFilters,
            ForeignStockFilterPreferences(
                itemType: .flower,
                inStockOnly: true,
                watchedOnly: true,
                fitsTimerWindow: true,
                sort: .profitPerTrip
            )
        )
        XCTAssertEqual(reloadedState.polling.refreshInterval, 60)
        XCTAssertEqual(reloadedState.watchlist.items.map(\.id), [206, 330])
        XCTAssertEqual(reloadedState.companion.stockPriceAlertRule(for: 2)?.acronym, "TSB")
        XCTAssertEqual(reloadedState.quickLinks.map(\.id), ["custom_gym", "custom_hub"])
    }

    // MARK: - Validation Guards

    func testRejectsOversizedFileAndModifiesZeroDefaults() {
        let (appState, defaults, _) = makeAppState()
        let before = defaults.dictionaryRepresentation().keys.sorted()

        let oversized = Data(repeating: 0x20, count: SettingsBackupSnapshot.maxImportFileBytes + 1)
        XCTAssertThrowsError(try SettingsBackupService.validateAndDecode(data: oversized)) { error in
            guard case SettingsBackupError.fileTooLarge = error else {
                return XCTFail("Expected fileTooLarge, got \(error)")
            }
        }
        XCTAssertEqual(defaults.dictionaryRepresentation().keys.sorted(), before)
        XCTAssertEqual(appState.polling.refreshInterval, 30)
    }

    func testRejectsMalformedJSONAndUnsupportedSchemaVersion() {
        let malformed = Data("{not valid json".utf8)
        XCTAssertThrowsError(try SettingsBackupService.validateAndDecode(data: malformed)) { error in
            XCTAssertEqual(error as? SettingsBackupError, .invalidJSON)
        }

        let missingVersion = Data("{\"appVersion\":\"2.0.0\"}".utf8)
        XCTAssertThrowsError(try SettingsBackupService.validateAndDecode(data: missingVersion)) { error in
            XCTAssertEqual(error as? SettingsBackupError, .missingSchemaVersion)
        }

        // Future schema version with incompatible field shape must still report unsupportedSchemaVersion.
        let futureVersion = Data("{\"schemaVersion\":99,\"preferences\":\"future-format\"}".utf8)
        XCTAssertThrowsError(try SettingsBackupService.validateAndDecode(data: futureVersion)) { error in
            XCTAssertEqual(
                error as? SettingsBackupError,
                .unsupportedSchemaVersion(found: 99, maxSupported: SettingsBackupSnapshot.currentSchemaVersion)
            )
        }

        let invalidUTF8 = Data([0xFF, 0xFE, 0xFD])
        XCTAssertThrowsError(try SettingsBackupService.validateAndDecode(data: invalidUTF8)) { error in
            XCTAssertEqual(error as? SettingsBackupError, .invalidUTF8)
        }
    }

    // MARK: - Bounds Clamping & Partial-Key Forward Compatibility

    func testClampsBoundsAndSanitizesOutOfRangeFields() throws {
        let twentyTargets = (1...20).map { id in
            StakeoutTarget(id: id, name: "Player \(id)")
        }
        let raw = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: Date(),
            appVersion: "2.4.0",
            preferences: PreferencesBackup(
                appearanceMode: "UltraNeon",
                travelItemCapacity: 999,
                hiddenStatusIconCategories: ["health", "bogusCategory", "health", "account"],
                hiddenNextActionCategories: ["travel", "bogusNextAction", "travel", "energy"]
            ),
            polling: PollingBackup(refreshInterval: 7),
            watchlist: [
                WatchlistItem(id: 0, name: "Invalid", lowestPrice: 0, lowestPriceQuantity: 0, secondLowestPrice: 0, lastUpdated: nil, error: nil),
                WatchlistItem(id: 206, name: "Xanax", lowestPrice: -50, lowestPriceQuantity: -1, secondLowestPrice: 0, lastUpdated: nil, error: nil, priceThreshold: -100),
            ],
            stakeouts: StakeoutsBackup(
                targets: twentyTargets,
                config: StakeoutConfig(pollingIntervalSeconds: 999, isPaused: false)
            ),
            forumWatch: ForumWatchBackup(
                threads: [],
                config: ForumWatchConfig(pollingIntervalSeconds: 5)
            ),
            companion: CompanionBackup(
                enabledFeatures: ["stocks", "unknown_module"],
                alertFeatures: ["stocks", "bogus"],
                minimumCPR: 250,
                stockPriceAlerts: []
            ),
            quickLinks: [
                KeyboardShortcut(id: "good", name: "Gym", url: "gym.php", keyEquivalent: "", modifiers: []),
                KeyboardShortcut(id: "bad_js", name: "Evil", url: "javascript:alert(1)", keyEquivalent: "", modifiers: []),
            ]
        )

        let data = try SettingsBackupService.encode(raw)
        let preview = try SettingsBackupService.validateAndDecode(data: data)
        let sanitized = preview.snapshot

        XCTAssertEqual(sanitized.preferences.appearanceMode, AppearanceMode.system.rawValue)
        XCTAssertEqual(sanitized.preferences.travelItemCapacity, ForeignStockLimits.maxCapacity)
        XCTAssertEqual(sanitized.preferences.hiddenStatusIconCategories, ["account", "health"])
        XCTAssertEqual(sanitized.preferences.hiddenNextActionCategories, ["energy", "travel"])
        XCTAssertEqual(sanitized.polling.refreshInterval, 30)
        XCTAssertEqual(sanitized.watchlist.count, 1)
        XCTAssertEqual(sanitized.watchlist.first?.lowestPrice, 0)
        XCTAssertNil(sanitized.watchlist.first?.priceThreshold)
        XCTAssertEqual(sanitized.stakeouts.targets.count, StakeoutConfig.maxTargets)
        XCTAssertEqual(sanitized.stakeouts.config.pollingIntervalSeconds, StakeoutConfig.defaultPollingInterval)
        XCTAssertEqual(sanitized.forumWatch.config.pollingIntervalSeconds, ForumWatchConfig.defaultPollingInterval)
        XCTAssertEqual(sanitized.companion.enabledFeatures, ["stocks"])
        XCTAssertEqual(sanitized.companion.alertFeatures, ["stocks"])
        XCTAssertEqual(sanitized.companion.minimumCPR, 100)
        XCTAssertEqual(sanitized.quickLinks.map(\.id), ["good"])
        XCTAssertEqual(sanitized.quickLinks.first?.url, "https://www.torn.com/gym.php")
    }

    func testPartialKeyForwardCompatibilityIgnoresUnknownKeysAndUsesDefaults() throws {
        let partialJSON = """
        {
          "schemaVersion": 1,
          "unknownTopLevelKey": { "nested": true },
          "preferences": {
            "appearanceMode": "Dark",
            "futureToggle": true
          },
          "polling": {
            "refreshInterval": 120,
            "futureField": "ignored"
          }
        }
        """
        let preview = try SettingsBackupService.validateAndDecode(
            data: Data(partialJSON.utf8),
            fileName: "partial.json"
        )
        XCTAssertEqual(preview.snapshot.preferences.appearanceMode, AppearanceMode.dark.rawValue)
        XCTAssertEqual(preview.snapshot.preferences.travelItemCapacity, ForeignStockLimits.defaultCapacity)
        XCTAssertEqual(preview.snapshot.polling.refreshInterval, 120)
        XCTAssertEqual(preview.snapshot.notifications.notificationRules, NotificationRule.defaults)
        XCTAssertEqual(preview.snapshot.quickLinks, KeyboardShortcut.defaults)
    }

    // MARK: - Missing Sections, Opt-in Preview, Export Guard

    func testFileWithoutAnySectionIsRejectedAndChangesNothing() async throws {
        let (appState, _, _) = makeAppState()
        populateAllStores(on: appState)
        let data = Data("{\"schemaVersion\":1}".utf8)

        XCTAssertThrowsError(try SettingsBackupService.validateAndDecode(data: data)) { error in
            XCTAssertEqual(error as? SettingsBackupError, .noSettingsSections)
        }
        XCTAssertEqual(appState.polling.refreshInterval, 60)
        XCTAssertEqual(appState.watchlist.items.count, 2)
        XCTAssertEqual(appState.quickLinks.map(\.id), ["custom_gym", "custom_hub"])
    }

    func testMissingSectionsKeepCurrentSettings() async throws {
        let (appState, _, _) = makeAppState()
        populateAllStores(on: appState)
        let data = Data("{\"schemaVersion\":1,\"polling\":{\"refreshInterval\":120}}".utf8)

        let preview = try SettingsBackupService.validateAndDecode(data: data)
        XCTAssertEqual(preview.summary.categoriesCount, 1)
        try await SettingsBackupService.apply(preview.snapshot, to: appState)

        XCTAssertEqual(appState.polling.refreshInterval, 120)
        XCTAssertEqual(appState.preferences.appearanceMode, .dark)
        XCTAssertEqual(appState.watchlist.items.count, 2)
        XCTAssertEqual(appState.stakeouts.targets.count, 1)
        XCTAssertEqual(appState.companion.minimumCPR, 85)
        XCTAssertEqual(appState.quickLinks.map(\.id), ["custom_gym", "custom_hub"])
    }

    func testPreviewListsOptInFeaturesTheFileWouldSwitchOn() async throws {
        let (source, _, _) = makeAppState()
        populateAllStores(on: source)
        let snapshot = await SettingsBackupService.captureSnapshot(from: source)

        let (destination, _, _) = makeAppState()
        XCTAssertEqual(
            SettingsBackupService.optInFeaturesSwitchedOn(by: snapshot, in: destination),
            ["Crash reporting", "Live foreign stocks", "NPC loot timers"]
        )
        XCTAssertEqual(SettingsBackupService.optInFeaturesSwitchedOn(by: snapshot, in: source), [])
    }

    func testExportRefusesSettingsThatCarryTheAPIKey() async throws {
        let (appState, _, _) = makeAppState(apiKey: "TEST_LEAKY_KEY")
        appState.restoreQuickLinks([
            KeyboardShortcut(
                id: "leak",
                name: "Leak",
                url: "https://api.torn.com/user/?key=TEST_LEAKY_KEY",
                keyEquivalent: "",
                modifiers: []
            ),
        ])
        let snapshot = await SettingsBackupService.captureSnapshot(from: appState)

        XCTAssertThrowsError(try SettingsBackupService.encode(snapshot, excluding: appState.apiKey)) { error in
            XCTAssertEqual(error as? SettingsBackupError, .containsAPIKey)
        }
    }

    // MARK: - Atomic Rollback on Failure

    func testRollbackRestoresPreImportStateWhenStoreWriteFails() async throws {
        let (appState, _, _) = makeAppState(apiKey: "TEST_KEEP_KEY")
        appState.preferences.appearanceMode = .light
        appState.preferences.travelItemCapacity = 15
        appState.polling.refreshInterval = 30
        _ = appState.watchlist.add(itemID: 100, name: "Original Item", priceThreshold: 500)

        let incoming = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: Date(),
            appVersion: "2.4.0",
            preferences: PreferencesBackup(appearanceMode: AppearanceMode.dark.rawValue, travelItemCapacity: 30),
            polling: PollingBackup(refreshInterval: 120),
            watchlist: [
                WatchlistItem(id: 206, name: "Xanax", lowestPrice: 0, lowestPriceQuantity: 0, secondLowestPrice: 0, lastUpdated: nil, error: nil),
            ]
        )

        var didThrow = false
        do {
            try await SettingsBackupService.apply(incoming, to: appState, writeStepHook: { step in
                if step == .stakeouts {
                    throw SettingsBackupError.persistenceFailed("simulated failure")
                }
            })
        } catch {
            didThrow = true
        }
        XCTAssertTrue(didThrow)

        // Earlier steps (preferences, polling, watchlist) must be completely rolled back.
        XCTAssertEqual(appState.preferences.appearanceMode, .light)
        XCTAssertEqual(appState.preferences.travelItemCapacity, 15)
        XCTAssertEqual(appState.polling.refreshInterval, 30)
        XCTAssertEqual(appState.watchlist.items.map(\.id), [100])
        XCTAssertEqual(appState.apiKey, "TEST_KEEP_KEY")
    }

    func testEarlyApplyFailurePreservesUnreadableStockAlertBlobAndGuard() async throws {
        let apiKey = "TEST_UNREADABLE_EARLY"
        let defaults = UserDefaults.createMockDefaults()
        let stockAlertsKey = CompanionStore.stockPriceAlertsDefaultsKey(for: apiKey)
        let corruptBlob = Data("not-valid-stock-alerts-json".utf8)
        defaults.set(corruptBlob, forKey: stockAlertsKey)

        let (appState, _, _) = makeAppState(apiKey: apiKey, defaults: defaults)
        XCTAssertTrue(appState.companion.stockPriceAlertsUnreadable)
        XCTAssertTrue(appState.companion.stockPriceAlerts.isEmpty)

        let incoming = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: Date(),
            appVersion: "2.4.0",
            preferences: PreferencesBackup(appearanceMode: AppearanceMode.dark.rawValue),
            companion: CompanionBackup(
                enabledFeatures: ["stocks"],
                alertFeatures: ["stocks"],
                minimumCPR: 90,
                stockPriceAlerts: []
            )
        )

        var didThrow = false
        do {
            try await SettingsBackupService.apply(incoming, to: appState, writeStepHook: { step in
                if step == .stakeouts {
                    throw SettingsBackupError.persistenceFailed("early failure before companion")
                }
            })
        } catch {
            didThrow = true
        }
        XCTAssertTrue(didThrow)

        // Companion was never touched; rollback must NOT touch it or erase the unreadable blob.
        XCTAssertEqual(defaults.data(forKey: stockAlertsKey), corruptBlob)
        XCTAssertTrue(appState.companion.stockPriceAlertsUnreadable)
        XCTAssertTrue(appState.companion.stockPriceAlerts.isEmpty)
    }

    func testLateApplyFailureAfterCompanionRestoresUnreadableStockAlertBlobAndGuard() async throws {
        let apiKey = "TEST_UNREADABLE_LATE"
        let defaults = UserDefaults.createMockDefaults()
        let stockAlertsKey = CompanionStore.stockPriceAlertsDefaultsKey(for: apiKey)
        let corruptBlob = Data("corrupt-stock-alert-bytes-v99".utf8)
        defaults.set(corruptBlob, forKey: stockAlertsKey)

        let (appState, _, _) = makeAppState(apiKey: apiKey, defaults: defaults)
        XCTAssertTrue(appState.companion.stockPriceAlertsUnreadable)

        let incoming = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: Date(),
            appVersion: "2.4.0",
            companion: CompanionBackup(
                enabledFeatures: ["stocks"],
                alertFeatures: [],
                minimumCPR: 50,
                stockPriceAlerts: []
            )
        )

        var didThrow = false
        do {
            try await SettingsBackupService.apply(incoming, to: appState, writeStepHook: { step in
                if step == .quickLinks {
                    throw SettingsBackupError.persistenceFailed("late failure after companion")
                }
            })
        } catch {
            didThrow = true
        }
        XCTAssertTrue(didThrow)

        // Even though companion was touched, rollback must restore the exact original bytes and guard.
        XCTAssertEqual(defaults.data(forKey: stockAlertsKey), corruptBlob)
        XCTAssertTrue(appState.companion.stockPriceAlertsUnreadable)
        XCTAssertTrue(appState.companion.stockPriceAlerts.isEmpty)
    }

    func testLateFailedImportPreservesCompanionNotificationBaselines() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let (appState, _, _) = makeAppState(apiKey: "TEST_BASELINE_KEY", defaults: defaults)
        appState.companion.setEnabled(.recruiting, true)
        appState.companion.setAlerts(.recruiting, true)
        appState.companion.setEnabled(.trades, true)
        appState.companion.setAlerts(.trades, true)

        // Seed persistent recruiting and trade notification baselines in NotificationCoordinator.
        XCTAssertEqual(appState.companion.newlyAvailable(["101:P1"], feature: .recruiting), [])
        XCTAssertEqual(appState.companion.newlyAvailable(["101:P1"], feature: .recruiting), [])
        XCTAssertEqual(appState.companion.newlyAvailable(["trade-1"], feature: .trades), [])
        XCTAssertEqual(appState.companion.newlyAvailable(["trade-1"], feature: .trades), [])

        let incoming = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: Date(),
            appVersion: "2.4.0",
            companion: CompanionBackup(
                enabledFeatures: [],
                alertFeatures: [],
                minimumCPR: 50,
                stockPriceAlerts: []
            )
        )

        // Fail at step 9 (.quickLinks) right after step 8 (.companion) has written its settings.
        var didThrow = false
        do {
            try await SettingsBackupService.apply(incoming, to: appState, writeStepHook: { step in
                if step == .quickLinks {
                    throw SettingsBackupError.persistenceFailed("late failure after companion")
                }
            })
        } catch {
            didThrow = true
        }
        XCTAssertTrue(didThrow)

        // Companion toggles are restored and previously seeded NotificationCoordinator epochs remain intact.
        XCTAssertEqual(appState.companion.enabled, [.recruiting, .trades])
        XCTAssertEqual(appState.companion.alerts, [.recruiting, .trades])
        XCTAssertEqual(
            appState.companion.newlyAvailable(["101:P1", "101:P2"], feature: .recruiting),
            ["101:P2"],
            "A rolled-back import must not erase the recruiting alert baseline"
        )
        XCTAssertEqual(
            appState.companion.newlyAvailable(["trade-1", "trade-2"], feature: .trades),
            ["trade-2"],
            "A rolled-back import must not erase the trade alert baseline"
        )

        // When the same import succeeds, deferred invalidation clears the changed feature baselines on commit.
        try await SettingsBackupService.apply(incoming, to: appState)
        XCTAssertEqual(appState.companion.enabled, [])
        XCTAssertEqual(appState.companion.alerts, [])
        XCTAssertEqual(
            appState.companion.newlyAvailable(["101:P1", "101:P2", "101:P3"], feature: .recruiting),
            [],
            "A committed import that changes alert preferences should forget the old baseline so the next read re-seeds"
        )
        XCTAssertEqual(
            appState.companion.newlyAvailable(["trade-1", "trade-2", "trade-3"], feature: .trades),
            [],
            "A committed import that changes trade alert preferences should forget the old baseline so the next read re-seeds"
        )
    }

    func testRollbackFailureIsReportedHonestlyWithoutClaimingSettingsIntact() async throws {
        let (appState, _, _) = makeAppState(apiKey: "TEST_ROLLBACK_ERR")
        appState.preferences.appearanceMode = .light

        let incoming = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: Date(),
            appVersion: "2.4.0",
            preferences: PreferencesBackup(appearanceMode: AppearanceMode.dark.rawValue)
        )
        let data = try SettingsBackupService.encode(incoming)

        let coordinator = SettingsCoordinator(
            appState: appState,
            preferences: appState.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: MockBackupFilePanel()
        )
        coordinator.prepareImport(from: data, fileName: "backup.json")
        XCTAssertNotNil(coordinator.pendingBackupImport)

        await coordinator.confirmPendingBackupImport(
            writeStepHook: { step in
                if step == .watchlist {
                    throw SettingsBackupError.persistenceFailed("watchlist write failed")
                }
            },
            rollbackStepHook: { step in
                if step == .preferences {
                    throw SettingsBackupError.persistenceFailed("preferences rollback failed")
                }
            }
        )

        XCTAssertEqual(coordinator.backupNotice?.kind, .error)
        XCTAssertTrue(coordinator.backupNotice?.message.contains("rollback") == true)
        XCTAssertNotEqual(coordinator.backupNotice?.detail, "Your previous settings remain intact.")
    }

    // MARK: - Startup Hydration Gating

    func testExportAndFailedRestoreDuringStartupHydrationPreservePersistedLists() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let (seedState, _, _) = makeAppState(apiKey: "TEST_HYDRATION_KEY", defaults: defaults)
        populateAllStores(on: seedState)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactorn-hydration-backup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Delayed export during startup hydration must wait and export hydrated lists.
        let exportGate = BackupHydrationGate()
        let exportSnapshotInput = StartupHydrationSnapshot(defaults: defaults)
        let (exportApp, _, _) = makeAppState(
            apiKey: "TEST_HYDRATION_KEY",
            defaults: defaults,
            hydratePersistedStateSynchronously: false,
            startupHydrationDecoder: { _ in
                await exportGate.wait()
            }
        )
        defer { exportApp.stopPolling() }

        let exportFile = tempDir.appendingPathComponent("hydrated-export.json")
        let exportPanel = MockBackupFilePanel()
        exportPanel.exportURL = exportFile
        let exportCoordinator = SettingsCoordinator(
            appState: exportApp,
            preferences: exportApp.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: exportPanel
        )

        XCTAssertTrue(exportApp.isHydratingPersistedState)
        XCTAssertTrue(exportCoordinator.isBackupControlsDisabled)

        let exportTask = Task { @MainActor in
            await exportCoordinator.exportSettings()
        }
        await Task.yield()

        // Release hydration after export was triggered.
        exportGate.resume(returning: StartupHydrationCoordinator.decodeSynchronously(exportSnapshotInput))
        await exportTask.value

        XCTAssertFalse(exportApp.isHydratingPersistedState)
        XCTAssertFalse(exportCoordinator.isBackupControlsDisabled)
        XCTAssertEqual(exportCoordinator.backupNotice?.kind, .success)

        let exportedData = try Data(contentsOf: exportFile)
        let exportedPreview = try SettingsBackupService.validateAndDecode(
            data: exportedData,
            fileName: exportFile.lastPathComponent
        )
        XCTAssertEqual(exportedPreview.snapshot.watchlist.map(\.id), [206, 330])
        XCTAssertEqual(exportedPreview.snapshot.foreignStockWatchRules.map(\.itemId), [277])
        XCTAssertEqual(exportedPreview.snapshot.stakeouts.targets.map(\.id), [1001])
        XCTAssertEqual(exportedPreview.snapshot.forumWatch.threads.map(\.id), [16234567])
        XCTAssertEqual(exportedPreview.snapshot.quickLinks.map(\.id), ["custom_gym", "custom_hub"])

        // 2. Failed restore triggered during startup hydration must wait and preserve hydrated lists.
        let restoreGate = BackupHydrationGate()
        let restoreSnapshotInput = StartupHydrationSnapshot(defaults: defaults)
        let (restoreApp, _, _) = makeAppState(
            apiKey: "TEST_HYDRATION_KEY",
            defaults: defaults,
            hydratePersistedStateSynchronously: false,
            startupHydrationDecoder: { _ in
                await restoreGate.wait()
            }
        )
        defer { restoreApp.stopPolling() }

        let restoreCoordinator = SettingsCoordinator(
            appState: restoreApp,
            preferences: restoreApp.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: MockBackupFilePanel()
        )
        let replacement = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: Date(),
            appVersion: "2.4.0",
            watchlist: [],
            foreignStockWatchRules: [],
            stakeouts: StakeoutsBackup(targets: [], config: StakeoutConfig()),
            forumWatch: ForumWatchBackup(threads: [], config: ForumWatchConfig()),
            quickLinks: []
        )
        let replacementData = try SettingsBackupService.encode(replacement)
        restoreCoordinator.prepareImport(from: replacementData, fileName: "empty.json")
        XCTAssertTrue(restoreCoordinator.isBackupControlsDisabled)

        let restoreTask = Task { @MainActor in
            await restoreCoordinator.confirmPendingBackupImport(writeStepHook: { step in
                if step == .stakeouts {
                    throw SettingsBackupError.persistenceFailed("simulated failure during hydration")
                }
            })
        }
        await Task.yield()

        restoreGate.resume(returning: StartupHydrationCoordinator.decodeSynchronously(restoreSnapshotInput))
        await restoreTask.value

        XCTAssertEqual(restoreCoordinator.backupNotice?.kind, .error)
        XCTAssertEqual(restoreApp.watchlist.items.map(\.id), [206, 330])
        XCTAssertEqual(restoreApp.foreignStocks.watchRules.map(\.itemId), [277])
        XCTAssertEqual(restoreApp.stakeouts.targets.map(\.id), [1001])
        XCTAssertEqual(restoreApp.forumWatch.threads.map(\.id), [16234567])
        XCTAssertEqual(restoreApp.quickLinks.map(\.id), ["custom_gym", "custom_hub"])

        // Persisted defaults must also retain the original hydrated lists after reload.
        let (reloadedAfterFailure, _, _) = makeAppState(apiKey: "TEST_HYDRATION_KEY", defaults: defaults)
        XCTAssertEqual(reloadedAfterFailure.watchlist.items.map(\.id), [206, 330])
        XCTAssertEqual(reloadedAfterFailure.foreignStocks.watchRules.map(\.itemId), [277])
        XCTAssertEqual(reloadedAfterFailure.stakeouts.targets.map(\.id), [1001])
        XCTAssertEqual(reloadedAfterFailure.forumWatch.threads.map(\.id), [16234567])
        XCTAssertEqual(reloadedAfterFailure.quickLinks.map(\.id), ["custom_gym", "custom_hub"])
    }

    // MARK: - SettingsCoordinator Integration

    func testCoordinatorExportImportPreviewConfirmAndCancelFlow() async throws {
        let (appState, _, _) = makeAppState(apiKey: "TEST_COORDINATOR_KEY")
        populateAllStores(on: appState)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactorn-backup-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let exportFile = tempDir.appendingPathComponent("mactorn-backup-2026-12-22.json")
        let panel = MockBackupFilePanel()
        panel.exportURL = exportFile
        panel.importURL = exportFile

        let coordinator = SettingsCoordinator(
            appState: appState,
            preferences: appState.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: panel
        )

        await coordinator.exportSettings()
        XCTAssertEqual(coordinator.backupNotice?.kind, .success)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportFile.path))

        // Mutate state, then import & cancel first
        appState.preferences.appearanceMode = .light
        coordinator.chooseBackupFileForImport()
        XCTAssertNotNil(coordinator.pendingBackupImport)
        coordinator.cancelPendingBackupImport()
        XCTAssertNil(coordinator.pendingBackupImport)
        XCTAssertEqual(appState.preferences.appearanceMode, .light)

        // Import & confirm
        coordinator.chooseBackupFileForImport()
        XCTAssertNotNil(coordinator.pendingBackupImport)
        await coordinator.confirmPendingBackupImport()
        XCTAssertNil(coordinator.pendingBackupImport)
        XCTAssertEqual(coordinator.backupNotice?.kind, .success)
        XCTAssertEqual(appState.preferences.appearanceMode, .dark)
        XCTAssertEqual(appState.apiKey, "TEST_COORDINATOR_KEY")
    }

    // MARK: - Legacy v1 Preference Compatibility & Filter Rollback

    func testLegacyV1BackupOmittingFilterFieldsPreservesLocalValues() async throws {
        let (appState, _, _) = makeAppState(apiKey: "TEST_LEGACY_V1")
        let localHidden: Set<StatusIconCategory> = [.health, .financial]
        let localHiddenNextActions: Set<NextActionCategory> = [.drug, .education]
        let localFilters = ForeignStockFilterPreferences(
            itemType: .plushie,
            inStockOnly: true,
            watchedOnly: false,
            fitsTimerWindow: true,
            sort: .quantity
        )
        appState.preferences.appearanceMode = .light
        appState.preferences.hiddenStatusIconCategories = localHidden
        appState.preferences.hiddenNextActionCategories = localHiddenNextActions
        appState.preferences.foreignStockFilters = localFilters

        let legacyJSON = """
        {
          "schemaVersion": 1,
          "appVersion": "2.2.0",
          "preferences": {
            "appearanceMode": "Dark",
            "travelItemCapacity": 24
          }
        }
        """
        let preview = try SettingsBackupService.validateAndDecode(
            data: Data(legacyJSON.utf8),
            fileName: "legacy-v1.json"
        )
        XCTAssertNil(preview.snapshot.preferences.hiddenStatusIconCategories)
        XCTAssertNil(preview.snapshot.preferences.hiddenNextActionCategories)
        XCTAssertNil(preview.snapshot.preferences.foreignStockFilters)

        try await SettingsBackupService.apply(preview.snapshot, to: appState)

        XCTAssertEqual(appState.preferences.appearanceMode, .dark)
        XCTAssertEqual(appState.preferences.travelItemCapacity, 24)
        XCTAssertEqual(appState.preferences.hiddenStatusIconCategories, localHidden)
        XCTAssertEqual(appState.preferences.hiddenNextActionCategories, localHiddenNextActions)
        XCTAssertEqual(appState.hiddenNextActionCategories, localHiddenNextActions)
        XCTAssertEqual(appState.preferences.foreignStockFilters, localFilters)
    }

    func testForeignStockFiltersTolerantDecodingDefaultsUnknownValues() throws {
        let json = """
        {
          "schemaVersion": 1,
          "preferences": {
            "hiddenStatusIconCategories": ["membership", "unknown_cat", "membership"],
            "hiddenNextActionCategories": ["travel", "unknown_next_action", "travel"],
            "foreignStockFilters": {
              "itemType": "UnknownType",
              "inStockOnly": true,
              "sort": "BogusSort"
            }
          }
        }
        """
        let preview = try SettingsBackupService.validateAndDecode(data: Data(json.utf8))
        XCTAssertEqual(preview.snapshot.preferences.hiddenStatusIconCategories, ["membership"])
        XCTAssertEqual(preview.snapshot.preferences.hiddenNextActionCategories, ["travel"])
        XCTAssertEqual(
            preview.snapshot.preferences.foreignStockFilters,
            ForeignStockFilterPreferences(
                itemType: .all,
                inStockOnly: true,
                watchedOnly: false,
                fitsTimerWindow: false,
                sort: .profitPerHour
            )
        )
    }

    func testRollbackRestoresFilterPreferencesAndRawDefaultsEntries() async throws {
        let (appState, defaults, _) = makeAppState(apiKey: "TEST_FILTER_ROLLBACK")
        // Start with absent UserDefaults entries for all filter preference keys.
        XCTAssertNil(defaults.object(forKey: StoredPreference.hiddenStatusIconCategories))
        XCTAssertNil(defaults.object(forKey: StoredPreference.hiddenNextActionCategories))
        XCTAssertNil(defaults.object(forKey: StoredPreference.foreignStockFilterPreferences))

        let incoming = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: Date(),
            appVersion: "2.4.0",
            preferences: PreferencesBackup(
                hiddenStatusIconCategories: ["health", "other"],
                hiddenNextActionCategories: ["travel", "energy"],
                foreignStockFilters: ForeignStockFilterPreferences(
                    itemType: .drug,
                    inStockOnly: true,
                    watchedOnly: true,
                    fitsTimerWindow: false,
                    sort: .updateAge
                )
            )
        )

        var didThrow = false
        do {
            try await SettingsBackupService.apply(incoming, to: appState, writeStepHook: { step in
                if step == .watchlist {
                    throw SettingsBackupError.persistenceFailed("simulated failure after preferences")
                }
            })
        } catch {
            didThrow = true
        }
        XCTAssertTrue(didThrow)

        XCTAssertTrue(appState.preferences.hiddenStatusIconCategories.isEmpty)
        XCTAssertTrue(appState.preferences.hiddenNextActionCategories.isEmpty)
        XCTAssertTrue(appState.hiddenNextActionCategories.isEmpty)
        XCTAssertEqual(appState.preferences.foreignStockFilters, ForeignStockFilterPreferences())
        XCTAssertNil(defaults.object(forKey: StoredPreference.hiddenStatusIconCategories))
        XCTAssertNil(defaults.object(forKey: StoredPreference.hiddenNextActionCategories))
        XCTAssertNil(defaults.object(forKey: StoredPreference.foreignStockFilterPreferences))

        // Now populate all filter keys before import and verify rollback restores exact prior values.
        let priorHidden: Set<StatusIconCategory> = [.activities]
        let priorHiddenNextActions: Set<NextActionCategory> = [.drug, .education]
        let priorFilters = ForeignStockFilterPreferences(
            itemType: .flower,
            inStockOnly: false,
            watchedOnly: true,
            fitsTimerWindow: true,
            sort: .profitPerTrip
        )
        appState.preferences.hiddenStatusIconCategories = priorHidden
        appState.preferences.hiddenNextActionCategories = priorHiddenNextActions
        appState.preferences.foreignStockFilters = priorFilters
        let priorFiltersRaw = defaults.data(forKey: StoredPreference.foreignStockFilterPreferences)

        didThrow = false
        do {
            try await SettingsBackupService.apply(incoming, to: appState, writeStepHook: { step in
                if step == .watchlist {
                    throw SettingsBackupError.persistenceFailed("simulated failure after preferences")
                }
            })
        } catch {
            didThrow = true
        }
        XCTAssertTrue(didThrow)

        XCTAssertEqual(appState.preferences.hiddenStatusIconCategories, priorHidden)
        XCTAssertEqual(appState.preferences.hiddenNextActionCategories, priorHiddenNextActions)
        XCTAssertEqual(appState.hiddenNextActionCategories, priorHiddenNextActions)
        XCTAssertEqual(appState.preferences.foreignStockFilters, priorFilters)
        XCTAssertEqual(
            defaults.stringArray(forKey: StoredPreference.hiddenStatusIconCategories),
            ["activities"]
        )
        XCTAssertEqual(
            defaults.stringArray(forKey: StoredPreference.hiddenNextActionCategories),
            ["drug", "education"]
        )
        XCTAssertEqual(
            defaults.data(forKey: StoredPreference.foreignStockFilterPreferences),
            priorFiltersRaw
        )
    }

    func testRestoringBackupUpdatesHiddenNextActionVersionMenuBarAndWidgets() async throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_797_955_200))
        let (appState, _, _) = makeAppState(time: clock)
        defer { appState.liveTimer.stop() }
        appState.preferences.menuBarNextEvent = true
        appState.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":50,"maximum":150,"fulltime":600},"nerve":{"current":150,"maximum":150},"life":{"current":150,"maximum":150},"happy":{"current":150,"maximum":150}}"#.utf8)
        )
        appState.player.lastFetchTime = clock.now
        appState.manageLiveTimer()

        XCTAssertEqual(appState.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 600))
        let initialWidget = try XCTUnwrap(appState.makeWidgetSnapshot())
        XCTAssertTrue(initialWidget.events.contains { $0.id == NextActionCategory.energy.rawValue })
        let initialVersion = appState.liveNextAction.hiddenNextActionCategoriesVersion

        let incoming = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: clock.now,
            appVersion: "2.4.0",
            preferences: PreferencesBackup(
                menuBarNextEvent: true,
                hiddenNextActionCategories: ["energy"]
            )
        )

        try await SettingsBackupService.apply(incoming, to: appState)

        XCTAssertEqual(appState.preferences.hiddenNextActionCategories, [.energy])
        XCTAssertEqual(appState.hiddenNextActionCategories, [.energy])
        XCTAssertGreaterThan(appState.liveNextAction.hiddenNextActionCategoriesVersion, initialVersion)
        XCTAssertEqual(appState.player.menuBarDisplay, .fallbackIcon)
        XCTAssertFalse(appState.liveTimer.isRunning)
        let updatedWidget = try XCTUnwrap(appState.makeWidgetSnapshot())
        XCTAssertFalse(updatedWidget.events.contains { $0.id == NextActionCategory.energy.rawValue })
    }

    // MARK: - Companion Resync on Restore & Rollback

    func testApplyStartsEnabledCompanionModulesImmediatelyWhenTornAccessAvailable() async throws {
        let recruitingPayload = Data(
            #"{"organizedcrimes":[{"id":1,"name":"Test crime","status":"Recruiting","slots":[{"position":"Muscle","position_info":{"id":"P1","label":"Muscle #1"},"checkpoint_pass_rate":90,"user":null}]}]}"#.utf8
        )
        let onlineSession = MockNetworkSession(mockData: recruitingPayload)
        let (onlineState, _, _) = makeAppState(apiKey: "TEST_COMPANION_ONLINE", session: onlineSession)

        let snapshot = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: Date(),
            appVersion: "2.4.0",
            companion: CompanionBackup(
                enabledFeatures: [CompanionStore.Feature.recruiting.rawValue],
                alertFeatures: [],
                minimumCPR: 80,
                stockPriceAlerts: []
            )
        )

        try await SettingsBackupService.apply(snapshot, to: onlineState)
        await waitForCompanion(onlineState)

        XCTAssertEqual(onlineState.companion.enabled, [.recruiting])
        XCTAssertEqual(onlineState.companion.recruiting.map(\.id), [1])
        XCTAssertTrue(
            onlineSession.seenURLs.contains { $0.path == "/v2/user/organizedcrimes" },
            "Restore should start newly enabled companion module immediately"
        )

        // Signed-out state must NOT trigger companion network requests.
        let signedOutSession = MockNetworkSession(mockData: recruitingPayload)
        let (signedOutState, _, _) = makeAppState(apiKey: "", session: signedOutSession)
        try await SettingsBackupService.apply(snapshot, to: signedOutState)
        await waitForCompanion(signedOutState)
        XCTAssertEqual(signedOutState.companion.enabled, [.recruiting])
        XCTAssertTrue(signedOutSession.seenURLs.isEmpty)

        // Offline state must NOT trigger companion network requests.
        let offlineSession = MockNetworkSession(mockData: recruitingPayload)
        let (offlineState, _, _) = makeAppState(
            apiKey: "TEST_COMPANION_OFFLINE",
            session: offlineSession,
            connectivity: ControllableConnectivity(connected: false)
        )
        try await SettingsBackupService.apply(snapshot, to: offlineState)
        await waitForCompanion(offlineState)
        XCTAssertEqual(offlineState.companion.enabled, [.recruiting])
        XCTAssertTrue(offlineSession.seenURLs.isEmpty)
    }

    func testRollbackRestartsPreviouslyEnabledCompanionModules() async throws {
        let session = MockNetworkSession(mockData: Data(#"{"trades":[]}"#.utf8))
        let (appState, _, _) = makeAppState(apiKey: "TEST_COMPANION_ROLLBACK", session: session)
        appState.companion.setEnabled(.trades, true)
        XCTAssertTrue(session.seenURLs.isEmpty)

        let incoming = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: Date(),
            appVersion: "2.4.0",
            companion: CompanionBackup(
                enabledFeatures: [],
                alertFeatures: [],
                minimumCPR: 0,
                stockPriceAlerts: []
            )
        )

        var didThrow = false
        do {
            try await SettingsBackupService.apply(incoming, to: appState, writeStepHook: { step in
                if step == .quickLinks {
                    throw SettingsBackupError.persistenceFailed("simulated failure after companion")
                }
            })
        } catch {
            didThrow = true
        }
        XCTAssertTrue(didThrow)

        await waitForCompanion(appState)
        XCTAssertEqual(appState.companion.enabled, [.trades])
        XCTAssertTrue(
            session.seenURLs.contains { $0.path == "/v2/user/trades" },
            "Rollback resync should restart previously enabled companion modules"
        )
    }

    // MARK: - Tracked Custom Travel Alert Cancellation

    func testImportedCustomTravelAlertsAreCancelledOnMuteLandingReplaceAndSignOut() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let start = Date(timeIntervalSince1970: 1_797_955_200)
        let clock = MutableTimeSource(start)
        let notifier = RecordingNotifier()
        let (appState, _, _) = makeAppState(
            apiKey: "TEST_CUSTOM_TRAVEL",
            defaults: defaults,
            notifier: notifier,
            time: clock
        )

        let customSetting = TravelNotificationSetting(
            id: "travel_custom_90s",
            secondsBefore: 90,
            enabled: true
        )
        let customID = customSetting.notificationIdentifier
        var alertPrefs = AlertPreferences()
        alertPrefs.masterEnabled = true
        alertPrefs.allowCriticalAlertsDuringQuietHours = false
        let incoming = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: start,
            appVersion: "2.4.0",
            notifications: NotificationsBackup(
                notificationRules: NotificationRule.defaults,
                travelNotificationSettings: [customSetting],
                alertPreferences: alertPrefs
            )
        )
        try await SettingsBackupService.apply(incoming, to: appState)

        let arrivalUnix = Int(start.addingTimeInterval(15 * 60).timeIntervalSince1970)
        let activeTravel = makeTravel(
            destination: "Japan",
            timestamp: arrivalUnix,
            departed: Int(start.timeIntervalSince1970),
            timeLeft: 15 * 60
        )

        // 1. Scheduling persists the custom identifier in UserDefaults.
        appState.notifications.scheduleTravelNotifications(for: activeTravel, serverClock: .synchronized)
        XCTAssertTrue(notifier.scheduled.contains(customID))
        XCTAssertEqual(defaults.stringArray(forKey: "travelScheduledAlerts"), [customID])

        // 2. Muting alerts cancels the custom identifier and clears the persisted registry.
        appState.notifications.onTravelNotificationSettingsChanged = { [weak notifications = appState.notifications] in
            notifications?.syncScheduledTravelNotifications(travel: activeTravel, serverClock: .synchronized)
        }
        let cancelledBeforeMute = notifier.cancelled.count
        appState.muteAlerts(for: .thirtyMinutes)
        let muteCancelled = notifier.cancelled.dropFirst(cancelledBeforeMute).flatMap { $0 }
        XCTAssertTrue(muteCancelled.contains(customID), "Muting must cancel custom imported travel alerts")
        XCTAssertNil(defaults.stringArray(forKey: "travelScheduledAlerts"))

        // 3. Resume & re-schedule, then landing cancels the custom identifier.
        appState.resumeAlerts()
        XCTAssertEqual(defaults.stringArray(forKey: "travelScheduledAlerts"), [customID])
        let cancelledBeforeLand = notifier.cancelled.count
        appState.notifications.syncScheduledTravelNotifications(
            travel: makeTravel(destination: "Torn", timestamp: 0, departed: 0, timeLeft: 0),
            serverClock: .synchronized
        )
        let landCancelled = notifier.cancelled.dropFirst(cancelledBeforeLand).flatMap { $0 }
        XCTAssertTrue(landCancelled.contains(customID), "Landing must cancel custom imported travel alerts")
        XCTAssertNil(defaults.stringArray(forKey: "travelScheduledAlerts"))

        // 4. Re-schedule custom alert, then simulate relaunch + sign-out (resetForAccountChange).
        appState.notifications.scheduleTravelNotifications(for: activeTravel, serverClock: .synchronized)
        XCTAssertEqual(defaults.stringArray(forKey: "travelScheduledAlerts"), [customID])

        let relaunchedNotifier = RecordingNotifier()
        let relaunchedStore = NotificationSettingsStore(
            defaults: defaults,
            notifier: relaunchedNotifier,
            time: clock
        )
        // Even if settings are replaced with defaults before sign-out, persisted registry keeps customID cancellable.
        relaunchedStore.travelNotificationSettings = TravelNotificationSetting.defaults
        relaunchedStore.resetForAccountChange()
        XCTAssertTrue(
            relaunchedNotifier.cancelled.flatMap { $0 }.contains(customID),
            "Sign-out after relaunch must cancel persisted custom travel alerts"
        )
        XCTAssertNil(defaults.stringArray(forKey: "travelScheduledAlerts"))
    }

    func testLegacyCustomTravelAlertWithAbsentRegistryIsCancelledOnImmediateReplaceAndPreservedAcrossRollback() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let start = Date(timeIntervalSince1970: 1_797_955_200)
        let clock = MutableTimeSource(start)

        // Simulate first upgraded launch: persisted custom travel setting exists,
        // but the new "travelScheduledAlerts" registry key is absent.
        let legacyCustom = TravelNotificationSetting(
            id: "legacy_custom_45s",
            secondsBefore: 45,
            enabled: true
        )
        let legacyID = legacyCustom.notificationIdentifier
        let encodedLegacy = try JSONEncoder().encode([legacyCustom])
        defaults.set(encodedLegacy, forKey: "travelNotificationSettings")
        XCTAssertNil(defaults.object(forKey: "travelScheduledAlerts"))

        let notifier = RecordingNotifier()
        let (appState, _, _) = makeAppState(
            apiKey: "TEST_LEGACY_TRAVEL",
            defaults: defaults,
            notifier: notifier,
            time: clock
        )
        XCTAssertEqual(appState.notifications.travelNotificationSettings, [legacyCustom])
        XCTAssertNil(defaults.object(forKey: "travelScheduledAlerts"))

        var alertPrefs = AlertPreferences()
        alertPrefs.masterEnabled = true
        let replacementBackup = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: start,
            appVersion: "2.4.0",
            notifications: NotificationsBackup(
                notificationRules: NotificationRule.defaults,
                travelNotificationSettings: TravelNotificationSetting.defaults,
                alertPreferences: alertPrefs
            )
        )

        // 1. Failed backup replace rolls back travel settings while preserving the seeded legacy ID
        //    and without cancelling the still-active legacy alert.
        var didThrow = false
        do {
            try await SettingsBackupService.apply(
                replacementBackup,
                to: appState,
                writeStepHook: { step in
                    if step == .quickLinks {
                        throw SettingsBackupError.persistenceFailed("simulated failure after notifications")
                    }
                }
            )
        } catch {
            didThrow = true
        }
        XCTAssertTrue(didThrow)
        XCTAssertEqual(appState.notifications.travelNotificationSettings, [legacyCustom])
        XCTAssertEqual(defaults.stringArray(forKey: "travelScheduledAlerts"), [legacyID])
        XCTAssertFalse(
            notifier.cancelled.flatMap { $0 }.contains(legacyID),
            "Rollback must not cancel a still-active legacy custom travel alert"
        )

        // 2. Remove registry again to test first upgraded launch -> immediate successful replace
        //    with absent registry (even before any travel poll populates appState.data).
        defaults.removeObject(forKey: "travelScheduledAlerts")
        XCTAssertNil(defaults.object(forKey: "travelScheduledAlerts"))

        let cancelledBeforeReplace = notifier.cancelled.count
        try await SettingsBackupService.apply(replacementBackup, to: appState)
        let replaceCancelled = notifier.cancelled.dropFirst(cancelledBeforeReplace).flatMap { $0 }
        XCTAssertEqual(appState.notifications.travelNotificationSettings, TravelNotificationSetting.defaults)
        XCTAssertTrue(
            replaceCancelled.contains(legacyID),
            "Immediate backup replace with an absent registry must cancel legacy custom pending alerts"
        )
        XCTAssertNil(defaults.stringArray(forKey: "travelScheduledAlerts"))

        // 3. Direct applyPreEncodedSettings with absent registry seeds legacy ID so subsequent mute/sign-out cancels it.
        let directDefaults = UserDefaults.createMockDefaults()
        directDefaults.set(encodedLegacy, forKey: "travelNotificationSettings")
        XCTAssertNil(directDefaults.object(forKey: "travelScheduledAlerts"))
        let directNotifier = RecordingNotifier()
        let directStore = NotificationSettingsStore(
            defaults: directDefaults,
            notifier: directNotifier,
            time: clock
        )
        let encoder = JSONEncoder()
        let encodedRules = try encoder.encode(NotificationRule.defaults)
        let encodedTravel = try encoder.encode(TravelNotificationSetting.defaults)
        let encodedAlertPrefs = try encoder.encode(alertPrefs)
        XCTAssertTrue(
            directStore.applyPreEncodedSettings(
                rules: NotificationRule.defaults,
                rulesData: encodedRules,
                travelSettings: TravelNotificationSetting.defaults,
                travelData: encodedTravel,
                alertPreferences: alertPrefs,
                alertPreferencesData: encodedAlertPrefs
            )
        )
        XCTAssertEqual(directDefaults.stringArray(forKey: "travelScheduledAlerts"), [legacyID])
        directStore.resetForAccountChange()
        XCTAssertTrue(
            directNotifier.cancelled.flatMap { $0 }.contains(legacyID),
            "Sign-out after replacing legacy custom travel settings must cancel the seeded legacy alert"
        )
        XCTAssertNil(directDefaults.stringArray(forKey: "travelScheduledAlerts"))
    }

    func testLegacySameIDPendingAlertWithAbsentTrackerAndNilTravelIsCancelledOnDirectDisableAndLeadTimeChange() throws {
        let defaults = UserDefaults.createMockDefaults()
        let start = Date(timeIntervalSince1970: 1_797_955_200)
        let clock = MutableTimeSource(start)

        // Simulate first upgraded launch: persisted default and custom enabled travel slots exist,
        // no travelScheduledAlerts tracker exists, and travel snapshot is nil.
        let legacyDefault = TravelNotificationSetting(id: "travel_1min", secondsBefore: 60, enabled: true)
        let legacyCustom = TravelNotificationSetting(id: "legacy_custom_45s", secondsBefore: 45, enabled: true)
        let encoded = try JSONEncoder().encode([legacyDefault, legacyCustom])
        defaults.set(encoded, forKey: "travelNotificationSettings")
        XCTAssertNil(defaults.object(forKey: "travelScheduledAlerts"))

        let notifier = RecordingNotifier()
        let store = NotificationSettingsStore(
            defaults: defaults,
            notifier: notifier,
            time: clock
        )
        XCTAssertEqual(store.travelNotificationSettings, [legacyDefault, legacyCustom])
        XCTAssertNil(defaults.object(forKey: "travelScheduledAlerts"))

        // 1. Direct disable of same default ID with nil travel cancels immediately and does not reschedule.
        let cancelledBeforeDefaultDisable = notifier.cancelled.count
        store.updateTravelNotificationSetting(
            TravelNotificationSetting(id: "travel_1min", secondsBefore: 60, enabled: false),
            travel: nil,
            serverClock: .synchronized
        )
        let defaultDisableCancelled = notifier.cancelled.dropFirst(cancelledBeforeDefaultDisable).flatMap { $0 }
        XCTAssertEqual(defaultDisableCancelled, [legacyDefault.notificationIdentifier])
        XCTAssertTrue(notifier.scheduled.isEmpty, "Must not reschedule when travel snapshot is nil")
        XCTAssertNil(defaults.stringArray(forKey: "travelScheduledAlerts"))

        // 2. Direct secondsBefore change of same custom ID with nil travel cancels obsolete trigger
        //    immediately and waits for an authoritative travel snapshot before rescheduling.
        let cancelledBeforeLeadChange = notifier.cancelled.count
        store.updateTravelNotificationSetting(
            TravelNotificationSetting(id: "legacy_custom_45s", secondsBefore: 90, enabled: true),
            travel: nil,
            serverClock: .synchronized
        )
        let leadChangeCancelled = notifier.cancelled.dropFirst(cancelledBeforeLeadChange).flatMap { $0 }
        XCTAssertEqual(leadChangeCancelled, [legacyCustom.notificationIdentifier])
        XCTAssertTrue(notifier.scheduled.isEmpty, "Must not reschedule lead-time change without travel snapshot")
        XCTAssertNil(defaults.stringArray(forKey: "travelScheduledAlerts"))

        // 3. Authoritative travel snapshot reschedules only the enabled slot at its new lead time (90s).
        let arrivalDate = start.addingTimeInterval(15 * 60)
        let activeTravel = makeTravel(
            destination: "Japan",
            timestamp: Int(arrivalDate.timeIntervalSince1970),
            departed: Int(start.timeIntervalSince1970),
            timeLeft: 15 * 60
        )
        store.syncScheduledTravelNotifications(travel: activeTravel, serverClock: .synchronized)
        XCTAssertEqual(notifier.scheduled, [legacyCustom.notificationIdentifier])
        XCTAssertEqual(
            notifier.scheduledEntries.last?.date,
            arrivalDate.addingTimeInterval(-90)
        )
        XCTAssertEqual(defaults.stringArray(forKey: "travelScheduledAlerts"), [legacyCustom.notificationIdentifier])

        // 4. Direct disable of same custom ID with absent tracker and nil travel cancels immediately.
        defaults.removeObject(forKey: "travelScheduledAlerts")
        let cancelledBeforeCustomDisable = notifier.cancelled.count
        let scheduledBeforeCustomDisable = notifier.scheduled.count
        store.updateTravelNotificationSetting(
            TravelNotificationSetting(id: "legacy_custom_45s", secondsBefore: 90, enabled: false),
            travel: nil,
            serverClock: .synchronized
        )
        let customDisableCancelled = notifier.cancelled.dropFirst(cancelledBeforeCustomDisable).flatMap { $0 }
        XCTAssertEqual(customDisableCancelled, [legacyCustom.notificationIdentifier])
        XCTAssertEqual(notifier.scheduled.count, scheduledBeforeCustomDisable)
        XCTAssertNil(defaults.stringArray(forKey: "travelScheduledAlerts"))
    }

    func testLegacySameIDPendingAlertWithAbsentTrackerAndNilTravelIsCancelledOnBackupReplacement() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let start = Date(timeIntervalSince1970: 1_797_955_200)
        let clock = MutableTimeSource(start)

        // Simulate first upgraded launch: persisted enabled slots (default + custom),
        // absent tracker, and nil travel snapshot (no poll yet).
        let legacyDefault = TravelNotificationSetting(id: "travel_1min", secondsBefore: 60, enabled: true)
        let legacyCustom = TravelNotificationSetting(id: "legacy_custom_45s", secondsBefore: 45, enabled: true)
        let legacyRescheduled = TravelNotificationSetting(id: "legacy_custom_120s", secondsBefore: 120, enabled: true)
        let initialSettings = [legacyDefault, legacyCustom, legacyRescheduled]
        defaults.set(try JSONEncoder().encode(initialSettings), forKey: "travelNotificationSettings")
        XCTAssertNil(defaults.object(forKey: "travelScheduledAlerts"))

        let notifier = RecordingNotifier()
        let (appState, _, _) = makeAppState(
            apiKey: "TEST_LEGACY_SAME_ID",
            defaults: defaults,
            notifier: notifier,
            time: clock
        )
        XCTAssertNil(appState.player.data)
        XCTAssertEqual(appState.notifications.travelNotificationSettings, initialSettings)
        XCTAssertNil(defaults.object(forKey: "travelScheduledAlerts"))

        var alertPrefs = AlertPreferences()
        alertPrefs.masterEnabled = true
        let replacementSettings = [
            TravelNotificationSetting(id: "travel_1min", secondsBefore: 60, enabled: false),
            TravelNotificationSetting(id: "legacy_custom_45s", secondsBefore: 45, enabled: false),
            TravelNotificationSetting(id: "legacy_custom_120s", secondsBefore: 180, enabled: true),
        ]
        let replacementBackup = SettingsBackupSnapshot(
            schemaVersion: 1,
            exportedAt: start,
            appVersion: "2.4.0",
            notifications: NotificationsBackup(
                notificationRules: NotificationRule.defaults,
                travelNotificationSettings: replacementSettings,
                alertPreferences: alertPrefs
            )
        )

        // 1. Failed backup replacement rolls back without cancelling still-active alerts.
        var didThrow = false
        do {
            try await SettingsBackupService.apply(
                replacementBackup,
                to: appState,
                writeStepHook: { step in
                    if step == .quickLinks {
                        throw SettingsBackupError.persistenceFailed("simulated failure after notifications")
                    }
                }
            )
        } catch {
            didThrow = true
        }
        XCTAssertTrue(didThrow)
        XCTAssertEqual(appState.notifications.travelNotificationSettings, initialSettings)
        XCTAssertTrue(
            notifier.cancelled.flatMap { $0 }.isEmpty,
            "Rollback must not cancel still-active same-ID travel alerts"
        )

        // 2. Clear tracker again to test absent tracker + nil travel on successful backup replace.
        defaults.removeObject(forKey: "travelScheduledAlerts")
        XCTAssertNil(defaults.object(forKey: "travelScheduledAlerts"))

        let cancelledBeforeReplace = notifier.cancelled.count
        try await SettingsBackupService.apply(replacementBackup, to: appState)
        let replaceCancelled = Set(notifier.cancelled.dropFirst(cancelledBeforeReplace).flatMap { $0 })

        XCTAssertEqual(appState.notifications.travelNotificationSettings, replacementSettings)
        XCTAssertEqual(
            replaceCancelled,
            Set([
                legacyDefault.notificationIdentifier,
                legacyCustom.notificationIdentifier,
                legacyRescheduled.notificationIdentifier,
            ]),
            "Backup replace with nil travel must immediately cancel disabled and lead-time-changed same-ID slots (including defaults)"
        )
        XCTAssertTrue(notifier.scheduled.isEmpty, "Must not reschedule without an authoritative travel snapshot")
        XCTAssertNil(defaults.stringArray(forKey: "travelScheduledAlerts"))

        // 3. Authoritative travel snapshot schedules only the remaining enabled slot at its updated 180s lead time.
        let arrivalDate = start.addingTimeInterval(15 * 60)
        let activeTravel = makeTravel(
            destination: "Japan",
            timestamp: Int(arrivalDate.timeIntervalSince1970),
            departed: Int(start.timeIntervalSince1970),
            timeLeft: 15 * 60
        )
        appState.notifications.syncScheduledTravelNotifications(travel: activeTravel, serverClock: .synchronized)
        XCTAssertEqual(notifier.scheduled, [legacyRescheduled.notificationIdentifier])
        XCTAssertEqual(
            notifier.scheduledEntries.last?.date,
            arrivalDate.addingTimeInterval(-180)
        )
        XCTAssertEqual(
            defaults.stringArray(forKey: "travelScheduledAlerts"),
            [legacyRescheduled.notificationIdentifier]
        )
    }

    func testFirstRunRestoreSucceedsWithEmptyAPIKeyAndLeavesKeychainEmpty() async throws {
        let (sourceState, _, _) = makeAppState(apiKey: "TEST_SOURCE_KEY")
        populateAllStores(on: sourceState)

        let snapshot = await SettingsBackupService.captureSnapshot(from: sourceState, appVersion: "2.4.0")
        let data = try SettingsBackupService.encode(snapshot, excluding: sourceState.apiKey)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactorn-pending-firstrun-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pendingFileURL = tempDir.appendingPathComponent("pending-backup-stock-alerts.json")
        let pendingStore = FilePendingBackupStockAlertsStore(fileURL: pendingFileURL)

        let (firstRunState, firstRunDefaults, firstRunKeyStore) = makeAppState(
            apiKey: "",
            pendingBackupStockAlertsStore: pendingStore
        )
        XCTAssertTrue(firstRunState.apiKey.isEmpty)
        XCTAssertNil(firstRunKeyStore.get())

        let coordinator = SettingsCoordinator(
            appState: firstRunState,
            preferences: firstRunState.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: MockBackupFilePanel()
        )

        coordinator.prepareImport(from: data, fileName: "migration-backup.json")
        XCTAssertNotNil(coordinator.pendingBackupImport)

        await coordinator.confirmPendingBackupImport()

        XCTAssertNil(coordinator.pendingBackupImport)
        XCTAssertNil(coordinator.activeBackupOperation)
        XCTAssertFalse(coordinator.isBackupOperationInFlight)
        XCTAssertEqual(coordinator.backupNotice?.kind, .success)
        XCTAssertEqual(
            coordinator.backupNotice?.detail,
            "Your Torn API key in Keychain was preserved. 1 stock price alert rule will apply after you save your API key."
        )

        // API key remains empty and untouched in Keychain.
        XCTAssertTrue(firstRunState.apiKey.isEmpty)
        XCTAssertNil(firstRunKeyStore.get())

        // Account-scoped stock price alerts are durably staged on disk instead of written to the empty-key default namespace.
        XCTAssertTrue(firstRunState.companion.stockPriceAlerts.isEmpty)
        XCTAssertNil(firstRunDefaults.data(forKey: CompanionStore.stockPriceAlertsDefaultsKey(for: "")))
        XCTAssertEqual(firstRunState.companion.pendingBackupStockPriceAlerts[2]?.acronym, "TSB")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingFileURL.path))
        let persistedRecord = try JSONDecoder().decode(
            PendingBackupStockPriceAlertsRecord.self,
            from: Data(contentsOf: pendingFileURL)
        )
        XCTAssertEqual(persistedRecord.rules.map(\.stockId), [2])
        XCTAssertNil(persistedRecord.targetFingerprint)

        // Restored local preference domains are applied and persisted.
        XCTAssertEqual(firstRunState.preferences.appearanceMode, .dark)
        XCTAssertEqual(firstRunState.polling.refreshInterval, 60)
        XCTAssertEqual(firstRunState.watchlist.items.map(\.id), [206, 330])
        XCTAssertEqual(firstRunState.foreignStocks.watchRules.map(\.itemId), [277])
        XCTAssertEqual(firstRunState.stakeouts.targets.map(\.id), [1001])
        XCTAssertEqual(firstRunState.forumWatch.threads.map(\.id), [16234567])
        XCTAssertEqual(firstRunState.quickLinks.map(\.id), ["custom_gym", "custom_hub"])

        let (reloadedState, _, _) = makeAppState(
            apiKey: "",
            defaults: firstRunDefaults,
            pendingBackupStockAlertsStore: FilePendingBackupStockAlertsStore(fileURL: pendingFileURL)
        )
        XCTAssertEqual(reloadedState.preferences.appearanceMode, .dark)
        XCTAssertEqual(reloadedState.polling.refreshInterval, 60)
        XCTAssertEqual(reloadedState.watchlist.items.map(\.id), [206, 330])
        XCTAssertEqual(reloadedState.quickLinks.map(\.id), ["custom_gym", "custom_hub"])
        XCTAssertTrue(reloadedState.companion.stockPriceAlerts.isEmpty)
        XCTAssertEqual(reloadedState.companion.pendingBackupStockPriceAlerts[2]?.acronym, "TSB")
    }

    func testFirstRunImportThenSetKeyPersistsStockPriceAlertsWithoutCrossAccountLeak() async throws {
        let (sourceState, _, _) = makeAppState(apiKey: "TEST_SOURCE_KEY")
        populateAllStores(on: sourceState)

        let snapshot = await SettingsBackupService.captureSnapshot(from: sourceState, appVersion: "2.4.0")
        let data = try SettingsBackupService.encode(snapshot, excluding: sourceState.apiKey)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactorn-pending-flow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pendingFileURL = tempDir.appendingPathComponent("pending-backup-stock-alerts.json")

        // 1. First-run import before any API key is saved.
        let (firstRunState, sharedDefaults, _) = makeAppState(
            apiKey: "",
            pendingBackupStockAlertsStore: FilePendingBackupStockAlertsStore(fileURL: pendingFileURL)
        )
        let coordinator = SettingsCoordinator(
            appState: firstRunState,
            preferences: firstRunState.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: MockBackupFilePanel()
        )
        coordinator.prepareImport(from: data, fileName: "first-run-backup.json")
        await coordinator.confirmPendingBackupImport()

        XCTAssertEqual(coordinator.backupNotice?.kind, .success)
        XCTAssertTrue(firstRunState.companion.stockPriceAlerts.isEmpty)
        XCTAssertNil(sharedDefaults.data(forKey: CompanionStore.stockPriceAlertsDefaultsKey(for: "")))
        XCTAssertEqual(firstRunState.companion.pendingBackupStockPriceAlerts[2]?.priceFalls, 650.5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingFileURL.path))

        // 2. Simulate app relaunch before entering a key: deferred rules reload from disk and default namespace stays empty.
        let (relaunchedState, _, _) = makeAppState(
            apiKey: "",
            defaults: sharedDefaults,
            pendingBackupStockAlertsStore: FilePendingBackupStockAlertsStore(fileURL: pendingFileURL)
        )
        XCTAssertTrue(relaunchedState.companion.stockPriceAlerts.isEmpty)
        XCTAssertEqual(relaunchedState.companion.pendingBackupStockPriceAlerts[2]?.acronym, "TSB")

        // 3. Explicitly save Key A: deferred rules are applied to Key A's namespace and durable staging file is deleted.
        let keyA = "TEST_FIRST_RUN_KEY_A"
        let savedA = await relaunchedState.updateAPIKey(keyA)
        XCTAssertTrue(savedA)
        XCTAssertEqual(relaunchedState.companion.stockPriceAlertRule(for: 2)?.acronym, "TSB")
        XCTAssertEqual(relaunchedState.companion.stockPriceAlertRule(for: 2)?.priceFalls, 650.5)
        XCTAssertEqual(relaunchedState.companion.stockPriceAlertRule(for: 2)?.priceReaches, 725.0)
        XCTAssertTrue(relaunchedState.companion.pendingBackupStockPriceAlerts.isEmpty)
        XCTAssertNil(relaunchedState.companion.pendingBackupStockPriceAlertsTargetFingerprint)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingFileURL.path))
        XCTAssertNil(sharedDefaults.data(forKey: CompanionStore.stockPriceAlertsDefaultsKey(for: "")))

        // 4. Reloading with Key A preserves the imported rules.
        let (reloadedKeyA, _, _) = makeAppState(
            apiKey: keyA,
            defaults: sharedDefaults,
            pendingBackupStockAlertsStore: FilePendingBackupStockAlertsStore(fileURL: pendingFileURL)
        )
        XCTAssertEqual(reloadedKeyA.companion.stockPriceAlertRule(for: 2)?.acronym, "TSB")
        XCTAssertEqual(reloadedKeyA.companion.stockPriceAlertRule(for: 2)?.priceFalls, 650.5)

        // 5. Switching to Key B must NOT leak Key A's imported rules.
        let keyB = "TEST_SECOND_ACCOUNT_KEY_B"
        let savedB = await relaunchedState.updateAPIKey(keyB)
        XCTAssertTrue(savedB)
        XCTAssertTrue(relaunchedState.companion.stockPriceAlerts.isEmpty)
        XCTAssertNil(sharedDefaults.data(forKey: CompanionStore.stockPriceAlertsDefaultsKey(for: keyB)))

        // 6. Clearing Key B and setting Key C must also NOT leak Key A's imported rules.
        let clearedB = await relaunchedState.updateAPIKey("")
        XCTAssertTrue(clearedB)
        XCTAssertTrue(relaunchedState.companion.stockPriceAlerts.isEmpty)

        let keyC = "TEST_THIRD_ACCOUNT_KEY_C"
        let savedC = await relaunchedState.updateAPIKey(keyC)
        XCTAssertTrue(savedC)
        XCTAssertTrue(relaunchedState.companion.stockPriceAlerts.isEmpty)
        XCTAssertNil(sharedDefaults.data(forKey: CompanionStore.stockPriceAlertsDefaultsKey(for: keyC)))

        // 7. Switching back to Key A restores Key A's persisted rules.
        let restoredA = await relaunchedState.updateAPIKey(keyA)
        XCTAssertTrue(restoredA)
        XCTAssertEqual(relaunchedState.companion.stockPriceAlertRule(for: 2)?.acronym, "TSB")
        XCTAssertEqual(relaunchedState.companion.stockPriceAlertRule(for: 2)?.priceReaches, 725.0)
    }

    func testFirstRunLateRollbackClearsStagedPendingStockPriceAlerts() async throws {
        let (sourceState, _, _) = makeAppState(apiKey: "TEST_SOURCE_ROLLBACK_KEY")
        populateAllStores(on: sourceState)
        let snapshot = await SettingsBackupService.captureSnapshot(from: sourceState, appVersion: "2.4.0")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactorn-pending-rollback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pendingFileURL = tempDir.appendingPathComponent("pending-backup-stock-alerts.json")

        let (firstRunState, defaults, _) = makeAppState(
            apiKey: "",
            pendingBackupStockAlertsStore: FilePendingBackupStockAlertsStore(fileURL: pendingFileURL)
        )
        var didThrow = false
        do {
            try await SettingsBackupService.apply(snapshot, to: firstRunState, writeStepHook: { step in
                if step == .quickLinks {
                    throw SettingsBackupError.persistenceFailed("late failure after companion")
                }
            })
        } catch {
            didThrow = true
        }
        XCTAssertTrue(didThrow)
        XCTAssertTrue(firstRunState.companion.pendingBackupStockPriceAlerts.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingFileURL.path))
        XCTAssertNil(defaults.data(forKey: CompanionStore.stockPriceAlertsDefaultsKey(for: "")))

        // Saving a key after a rolled-back first-run import must not apply any rules from the failed import.
        let saved = await firstRunState.updateAPIKey("TEST_POST_ROLLBACK_KEY")
        XCTAssertTrue(saved)
        XCTAssertTrue(firstRunState.companion.stockPriceAlerts.isEmpty)
    }

    func testInterruptedKeyPersistenceRecoversMatchingAccountAndBlocksCrossAccountSwitch() async throws {
        let (sourceState, _, _) = makeAppState(apiKey: "TEST_SOURCE_INTERRUPT_KEY")
        populateAllStores(on: sourceState)
        let snapshot = await SettingsBackupService.captureSnapshot(from: sourceState, appVersion: "2.4.0")
        let data = try SettingsBackupService.encode(snapshot, excluding: sourceState.apiKey)

        let keyA = "TEST_INTERRUPTED_ACCOUNT_A"
        let keyB = "TEST_SWITCHED_ACCOUNT_B"
        let fingerprintA = CompanionStore.pendingBackupTargetFingerprint(for: keyA)
        XCTAssertNotNil(fingerprintA)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactorn-pending-interrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Crash/quit right after Key A is durably persisted to Keychain, before AppState consumes pending backup.
        let pendingFileURL1 = tempDir.appendingPathComponent("pending-1.json")
        let sharedDefaults = UserDefaults.createMockDefaults()
        let interruptibleStore = InterruptibleAPIKeyStore(nil, pauseAfterSet: true)
        let (firstRunState, _, _) = makeAppState(
            apiKey: "",
            defaults: sharedDefaults,
            credentialStore: interruptibleStore,
            pendingBackupStockAlertsStore: FilePendingBackupStockAlertsStore(fileURL: pendingFileURL1)
        )
        let panel = MockBackupFilePanel()
        let secondImportFile = tempDir.appendingPathComponent("second-import.json")
        try data.write(to: secondImportFile)
        panel.importURL = secondImportFile
        let coordinator = SettingsCoordinator(
            appState: firstRunState,
            preferences: firstRunState.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: panel
        )
        coordinator.prepareImport(from: data, fileName: "interrupted-backup.json")
        await coordinator.confirmPendingBackupImport()
        XCTAssertNil(firstRunState.companion.pendingBackupStockPriceAlertsTargetFingerprint)

        let interruptedSaveTask = Task { @MainActor in
            await firstRunState.updateAPIKey(keyA)
        }
        await interruptibleStore.waitUntilPersisted()

        // Key A is already persisted in Keychain, target fingerprint was durably flushed to disk BEFORE Keychain write,
        // and AppState has NOT yet consumed the pending backup into Key A's namespace.
        XCTAssertEqual(interruptibleStore.get(), keyA)
        let onDiskBoundRecord1 = try JSONDecoder().decode(
            PendingBackupStockPriceAlertsRecord.self,
            from: Data(contentsOf: pendingFileURL1)
        )
        XCTAssertEqual(onDiskBoundRecord1.targetFingerprint, fingerprintA)
        XCTAssertNil(sharedDefaults.data(forKey: CompanionStore.stockPriceAlertsDefaultsKey(for: keyA)))

        // While the async key save is in flight, backup import controls and SettingsBackupService.apply must be blocked
        // so a fresh import cannot reset the durable target binding mid-write.
        XCTAssertTrue(firstRunState.isAPIKeySaveInFlight)
        XCTAssertTrue(coordinator.isBackupControlsDisabled)
        let boundGenerationBeforeBlockedImport = firstRunState.companion.pendingBackupGeneration
        coordinator.chooseBackupFileForImport()
        XCTAssertNil(coordinator.pendingBackupImport)
        coordinator.prepareImport(from: data, fileName: "fresh-import-during-save.json")
        await coordinator.confirmPendingBackupImport()
        XCTAssertNotNil(coordinator.pendingBackupImport)
        XCTAssertEqual(firstRunState.companion.pendingBackupStockPriceAlertsTargetFingerprint, fingerprintA)
        XCTAssertEqual(firstRunState.companion.pendingBackupGeneration, boundGenerationBeforeBlockedImport)

        var directApplyBlocked = false
        do {
            try await SettingsBackupService.apply(snapshot, to: firstRunState)
        } catch {
            directApplyBlocked = true
        }
        XCTAssertTrue(directApplyBlocked)
        XCTAssertEqual(firstRunState.companion.pendingBackupStockPriceAlertsTargetFingerprint, fingerprintA)

        // Simulate relaunch with async credential hydration (production startup path) reading the real file from disk.
        let (relaunchedA, _, _) = makeAppState(
            apiKey: keyA,
            defaults: sharedDefaults,
            pendingBackupStockAlertsStore: FilePendingBackupStockAlertsStore(fileURL: pendingFileURL1),
            hydrateCredentialsSynchronously: false
        )
        defer { relaunchedA.stopPolling() }
        XCTAssertTrue(relaunchedA.apiKey.isEmpty)
        XCTAssertTrue(relaunchedA.companion.stockPriceAlerts.isEmpty)
        XCTAssertEqual(relaunchedA.companion.pendingBackupStockPriceAlertsTargetFingerprint, fingerprintA)

        await relaunchedA.hydrateCredentialsIfNeeded()

        // Hydration recovers the bound import strictly for matching Account A and deletes the durable pending file.
        XCTAssertEqual(relaunchedA.apiKey, keyA)
        XCTAssertEqual(relaunchedA.companion.stockPriceAlertRule(for: 2)?.acronym, "TSB")
        XCTAssertEqual(relaunchedA.companion.stockPriceAlertRule(for: 2)?.priceFalls, 650.5)
        XCTAssertTrue(relaunchedA.companion.pendingBackupStockPriceAlerts.isEmpty)
        XCTAssertNil(relaunchedA.companion.pendingBackupStockPriceAlertsTargetFingerprint)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingFileURL1.path))

        // Sign out Account A and enter Account B: B must NOT receive A-intended rules, and A keeps its rules.
        let signedOutA = await relaunchedA.updateAPIKey("")
        XCTAssertTrue(signedOutA)
        let savedB = await relaunchedA.updateAPIKey(keyB)
        XCTAssertTrue(savedB)
        XCTAssertTrue(relaunchedA.companion.stockPriceAlerts.isEmpty)
        XCTAssertNil(sharedDefaults.data(forKey: CompanionStore.stockPriceAlertsDefaultsKey(for: keyB)))
        XCTAssertNotNil(sharedDefaults.data(forKey: CompanionStore.stockPriceAlertsDefaultsKey(for: keyA)))

        // Unblock the paused first-run task cleanly now that relaunch assertions are complete.
        interruptibleStore.resumeSet()
        _ = await interruptedSaveTask.value

        // 2. Interrupted persistence for A followed by relaunch with empty Keychain (no A recovery) then entering B:
        // A-bound durable pending import must NOT be rebound or applied to Account B.
        let pendingFileURL2 = tempDir.appendingPathComponent("pending-2.json")
        let unrecoveredDefaults = UserDefaults.createMockDefaults()
        let interruptibleStore2 = InterruptibleAPIKeyStore(nil, pauseAfterSet: true)
        let (firstRunState2, _, _) = makeAppState(
            apiKey: "",
            defaults: unrecoveredDefaults,
            credentialStore: interruptibleStore2,
            pendingBackupStockAlertsStore: FilePendingBackupStockAlertsStore(fileURL: pendingFileURL2)
        )
        let coordinator2 = SettingsCoordinator(
            appState: firstRunState2,
            preferences: firstRunState2.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: MockBackupFilePanel()
        )
        coordinator2.prepareImport(from: data, fileName: "interrupted-unrecovered.json")
        await coordinator2.confirmPendingBackupImport()

        let interruptedSaveTask2 = Task { @MainActor in
            await firstRunState2.updateAPIKey(keyA)
        }
        await interruptibleStore2.waitUntilPersisted()
        let onDiskBoundRecord2 = try JSONDecoder().decode(
            PendingBackupStockPriceAlertsRecord.self,
            from: Data(contentsOf: pendingFileURL2)
        )
        XCTAssertEqual(onDiskBoundRecord2.targetFingerprint, fingerprintA)

        let (relaunchedEmpty, _, _) = makeAppState(
            apiKey: "",
            defaults: unrecoveredDefaults,
            pendingBackupStockAlertsStore: FilePendingBackupStockAlertsStore(fileURL: pendingFileURL2)
        )
        XCTAssertEqual(relaunchedEmpty.companion.pendingBackupStockPriceAlertsTargetFingerprint, fingerprintA)
        let enteredB = await relaunchedEmpty.updateAPIKey(keyB)
        XCTAssertTrue(enteredB)
        XCTAssertTrue(relaunchedEmpty.companion.stockPriceAlerts.isEmpty)
        XCTAssertNil(unrecoveredDefaults.data(forKey: CompanionStore.stockPriceAlertsDefaultsKey(for: keyB)))
        XCTAssertNil(relaunchedEmpty.companion.pendingBackupStockPriceAlertsTargetFingerprint)
        XCTAssertTrue(relaunchedEmpty.companion.pendingBackupStockPriceAlerts.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingFileURL2.path))

        interruptibleStore2.resumeSet()
        _ = await interruptedSaveTask2.value

        // 3. Keychain save failure rolls back the durable target binding so retry succeeds cleanly.
        let pendingFileURL3 = tempDir.appendingPathComponent("pending-3.json")
        let retryDefaults = UserDefaults.createMockDefaults()
        let failingStore = InterruptibleAPIKeyStore(nil, shouldFailSet: true)
        let (retryState, _, _) = makeAppState(
            apiKey: "",
            defaults: retryDefaults,
            credentialStore: failingStore,
            pendingBackupStockAlertsStore: FilePendingBackupStockAlertsStore(fileURL: pendingFileURL3)
        )
        let retryCoordinator = SettingsCoordinator(
            appState: retryState,
            preferences: retryState.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: MockBackupFilePanel()
        )
        retryCoordinator.prepareImport(from: data, fileName: "retry-backup.json")
        await retryCoordinator.confirmPendingBackupImport()

        let failedSave = await retryState.updateAPIKey(keyA)
        XCTAssertFalse(failedSave)
        XCTAssertNil(retryState.companion.pendingBackupStockPriceAlertsTargetFingerprint)
        let rolledBackRecord = try JSONDecoder().decode(
            PendingBackupStockPriceAlertsRecord.self,
            from: Data(contentsOf: pendingFileURL3)
        )
        XCTAssertNil(rolledBackRecord.targetFingerprint)
        XCTAssertEqual(retryState.companion.pendingBackupStockPriceAlerts[2]?.acronym, "TSB")

        failingStore.setShouldFail(false)
        let retriedSave = await retryState.updateAPIKey(keyA)
        XCTAssertTrue(retriedSave)
        XCTAssertEqual(retryState.companion.stockPriceAlertRule(for: 2)?.acronym, "TSB")
        XCTAssertTrue(retryState.companion.pendingBackupStockPriceAlerts.isEmpty)
        XCTAssertNil(retryState.companion.pendingBackupStockPriceAlertsTargetFingerprint)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingFileURL3.path))

        // 4. Durable binding failure aborts BEFORE Keychain persistence so Keychain never commits with an unbound record.
        let failingPendingStore = FailingPendingBackupStockAlertsStore()
        let guardedKeyStore = InMemoryAPIKeyStore(nil)
        let (bindFailState, _, _) = makeAppState(
            apiKey: "",
            credentialStore: guardedKeyStore,
            pendingBackupStockAlertsStore: failingPendingStore
        )
        let bindFailCoordinator = SettingsCoordinator(
            appState: bindFailState,
            preferences: bindFailState.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: MockBackupFilePanel()
        )
        bindFailCoordinator.prepareImport(from: data, fileName: "bind-fail-backup.json")
        await bindFailCoordinator.confirmPendingBackupImport()
        XCTAssertEqual(bindFailState.companion.pendingBackupStockPriceAlerts[2]?.acronym, "TSB")

        failingPendingStore.setShouldFailSave(true)
        let abortedSave = await bindFailState.updateAPIKey(keyA)
        XCTAssertFalse(abortedSave)
        XCTAssertNil(guardedKeyStore.get())
        XCTAssertTrue(bindFailState.apiKey.isEmpty)
        XCTAssertNotNil(bindFailState.accountSession.persistenceError)
        XCTAssertNil(bindFailState.companion.pendingBackupStockPriceAlertsTargetFingerprint)
        XCTAssertEqual(bindFailState.companion.pendingBackupStockPriceAlerts[2]?.acronym, "TSB")

        failingPendingStore.setShouldFailSave(false)
        let recoveredSave = await bindFailState.updateAPIKey(keyA)
        XCTAssertTrue(recoveredSave)
        XCTAssertEqual(guardedKeyStore.get(), keyA)
        XCTAssertEqual(bindFailState.companion.stockPriceAlertRule(for: 2)?.acronym, "TSB")
        XCTAssertTrue(bindFailState.companion.pendingBackupStockPriceAlerts.isEmpty)
    }

    func testActiveBackupOperationTransitionsAndCancelGuardWhileRestoring() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let (seedState, _, _) = makeAppState(apiKey: "TEST_OP_KEY", defaults: defaults)
        populateAllStores(on: seedState)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactorn-active-op-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Export transitions: nil -> .exporting -> nil
        let exportGate = BackupHydrationGate()
        let exportSnapshotInput = StartupHydrationSnapshot(defaults: defaults)
        let (exportApp, _, _) = makeAppState(
            apiKey: "TEST_OP_KEY",
            defaults: defaults,
            hydratePersistedStateSynchronously: false,
            startupHydrationDecoder: { _ in
                await exportGate.wait()
            }
        )
        defer { exportApp.stopPolling() }

        let exportFile = tempDir.appendingPathComponent("op-export.json")
        let exportPanel = MockBackupFilePanel()
        exportPanel.exportURL = exportFile
        let exportCoordinator = SettingsCoordinator(
            appState: exportApp,
            preferences: exportApp.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: exportPanel
        )

        XCTAssertNil(exportCoordinator.activeBackupOperation)
        XCTAssertFalse(exportCoordinator.isBackupOperationInFlight)

        let exportTask = Task { @MainActor in
            await exportCoordinator.exportSettings()
        }
        await waitUntil { exportCoordinator.activeBackupOperation != nil }

        XCTAssertEqual(exportCoordinator.activeBackupOperation, .exporting)
        XCTAssertTrue(exportCoordinator.isBackupOperationInFlight)

        exportGate.resume(returning: StartupHydrationCoordinator.decodeSynchronously(exportSnapshotInput))
        await exportTask.value

        XCTAssertNil(exportCoordinator.activeBackupOperation)
        XCTAssertFalse(exportCoordinator.isBackupOperationInFlight)
        XCTAssertEqual(exportCoordinator.backupNotice?.kind, .success)

        // 2. Restore transitions: nil -> .restoring -> nil, and cancelPendingBackupImport() is guarded in flight.
        let restoreDefaults = UserDefaults.createMockDefaults()
        // With nothing persisted, hydration finishes at once and the gate would hold nothing.
        restoreDefaults.set(Data("[]".utf8), forKey: "watchlist")
        let restoreGate = BackupHydrationGate()
        let restoreSnapshotInput = StartupHydrationSnapshot(defaults: restoreDefaults)
        let (restoreApp, _, _) = makeAppState(
            apiKey: "",
            defaults: restoreDefaults,
            hydratePersistedStateSynchronously: false,
            startupHydrationDecoder: { _ in
                await restoreGate.wait()
            }
        )
        defer { restoreApp.stopPolling() }
        XCTAssertTrue(restoreApp.isHydratingPersistedState)

        let restoreCoordinator = SettingsCoordinator(
            appState: restoreApp,
            preferences: restoreApp.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: MockBackupFilePanel()
        )
        let exportedData = try Data(contentsOf: exportFile)
        restoreCoordinator.prepareImport(from: exportedData, fileName: exportFile.lastPathComponent)
        XCTAssertNotNil(restoreCoordinator.pendingBackupImport)
        XCTAssertNil(restoreCoordinator.activeBackupOperation)

        let restoreTask = Task { @MainActor in
            await restoreCoordinator.confirmPendingBackupImport()
        }
        await waitUntil { restoreCoordinator.activeBackupOperation != nil }

        XCTAssertEqual(restoreCoordinator.activeBackupOperation, .restoring)
        XCTAssertTrue(restoreCoordinator.isBackupOperationInFlight)

        // Attempting to cancel while restore is in flight must be ignored.
        restoreCoordinator.cancelPendingBackupImport()
        XCTAssertNotNil(restoreCoordinator.pendingBackupImport)
        XCTAssertEqual(restoreCoordinator.activeBackupOperation, .restoring)

        restoreGate.resume(returning: StartupHydrationCoordinator.decodeSynchronously(restoreSnapshotInput))
        await restoreTask.value

        XCTAssertNil(restoreCoordinator.activeBackupOperation)
        XCTAssertFalse(restoreCoordinator.isBackupOperationInFlight)
        XCTAssertNil(restoreCoordinator.pendingBackupImport)
        XCTAssertEqual(restoreCoordinator.backupNotice?.kind, .success)
        XCTAssertEqual(restoreApp.preferences.appearanceMode, .dark)
        XCTAssertEqual(restoreApp.polling.refreshInterval, 60)
    }

    func testBackupRoundTripAndSanitizationForWLTAndBusinessClass() async throws {
        for method in [TornDestination.FlightMethod.wlt, .businessClass] {
            let (sourceState, _, _) = makeAppState(apiKey: "TEST_SOURCE_KEY")
            sourceState.preferences.travelFlightMethod = method

            let snapshot = await SettingsBackupService.captureSnapshot(
                from: sourceState,
                now: Date(timeIntervalSince1970: 1_797_955_200),
                appVersion: "2.4.0"
            )
            XCTAssertEqual(snapshot.preferences.travelFlightMethod, method.rawValue)

            let data = try SettingsBackupService.encode(snapshot)
            let preview = try SettingsBackupService.validateAndDecode(
                data: data,
                fileName: "mactorn-backup.json"
            )
            XCTAssertEqual(preview.snapshot.preferences.travelFlightMethod, method.rawValue)

            let (destState, _, _) = makeAppState(apiKey: "TEST_DEST_KEY")
            try await SettingsBackupService.apply(preview.snapshot, to: destState)
            XCTAssertEqual(destState.preferences.travelFlightMethod, method)
        }

        XCTAssertEqual(
            PreferencesBackup(travelFlightMethod: TornDestination.FlightMethod.wlt.rawValue).sanitized().travelFlightMethod,
            TornDestination.FlightMethod.wlt.rawValue
        )
        XCTAssertEqual(
            PreferencesBackup(travelFlightMethod: TornDestination.FlightMethod.businessClass.rawValue).sanitized().travelFlightMethod,
            TornDestination.FlightMethod.businessClass.rawValue
        )
        XCTAssertEqual(
            PreferencesBackup(travelFlightMethod: "Teleport").sanitized().travelFlightMethod,
            TornDestination.FlightMethod.standard.rawValue
        )
    }

    @MainActor
    func testBackupIgnoresUnknownPropertiesCompanionFeatureAndPreservesPropertyRentAlerts() async throws {
        let companion = CompanionBackup(
            enabledFeatures: ["stocks", "properties"],
            alertFeatures: ["stocks", "properties"],
            minimumCPR: 0,
            stockPriceAlerts: []
        ).sanitized()
        XCTAssertEqual(companion.enabledFeatures, ["stocks"])
        XCTAssertEqual(companion.alertFeatures, ["stocks"])

        let (sourceState, _, _) = makeAppState(apiKey: "TEST_SOURCE_KEY")
        sourceState.notifications.alertPreferences.propertyRentExpiringEnabled = false
        sourceState.notifications.alertPreferences.propertyRentLeadDays = 7
        sourceState.notifications.alertPreferences.propertyRentIncludeTenants = true

        var snapshot = await SettingsBackupService.captureSnapshot(from: sourceState)
        snapshot.companion = CompanionBackup(
            enabledFeatures: ["stocks", "properties"],
            alertFeatures: ["stocks", "properties"],
            minimumCPR: snapshot.companion.minimumCPR,
            stockPriceAlerts: snapshot.companion.stockPriceAlerts
        )

        let data = try SettingsBackupService.encode(snapshot)
        let preview = try SettingsBackupService.validateAndDecode(
            data: data,
            fileName: "mactorn-backup.json"
        )

        let (destState, _, _) = makeAppState(apiKey: "TEST_DEST_KEY")
        try await SettingsBackupService.apply(preview.snapshot, to: destState)
        XCTAssertEqual(destState.companion.enabled, [.stocks])
        XCTAssertEqual(destState.companion.alerts, [.stocks])
        XCTAssertFalse(destState.notifications.alertPreferences.propertyRentExpiringEnabled)
        XCTAssertEqual(destState.notifications.alertPreferences.propertyRentLeadDays, 7)
        XCTAssertTrue(destState.notifications.alertPreferences.propertyRentIncludeTenants)
    }
}
