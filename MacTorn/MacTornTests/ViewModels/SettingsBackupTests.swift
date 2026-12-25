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

        init(_ data: Data? = nil, shouldFailSave: Bool = false) {
            self.data = data
            self.shouldFailSave = shouldFailSave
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
                self.data = nil
                return true
            }
        }
    }

    private func makeAppState(
        apiKey: String = "TEST_KEY_DEFAULT",
        defaults: UserDefaults? = nil,
        credentialStore: APIKeyStoring? = nil,
        pendingBackupStockAlertsStore: (any PendingBackupStockAlertsStoring)? = nil,
        hydrateCredentialsSynchronously: Bool = true,
        hydratePersistedStateSynchronously: Bool = true,
        startupHydrationDecoder: (@Sendable (StartupHydrationSnapshot) async -> StartupHydrationPayload)? = nil
    ) -> (AppState, UserDefaults, InMemoryAPIKeyStore) {
        let resolvedDefaults = defaults ?? UserDefaults.createMockDefaults()
        let preferences = PreferencesStore(defaults: resolvedDefaults)
        let session = MockNetworkSession()
        let connectivity = ControllableConnectivity(connected: true)
        let notifier = RecordingNotifier()
        let fallbackKeyStore = InMemoryAPIKeyStore(apiKey.isEmpty ? nil : apiKey)
        let resolvedCredentialStore = credentialStore ?? fallbackKeyStore
        let account = AccountSessionStore(
            defaults: resolvedDefaults,
            credentialStore: resolvedCredentialStore,
            hydrateSynchronously: hydrateCredentialsSynchronously
        )
        let appState = AppState(
            session: session,
            connectivity: connectivity,
            defaults: resolvedDefaults,
            preferences: preferences,
            time: MutableTimeSource(),
            accountSession: account,
            notifier: notifier,
            hydratePersistedStateSynchronously: hydratePersistedStateSynchronously,
            startupHydrationDecoder: startupHydrationDecoder,
            pendingBackupStockAlertsStore: pendingBackupStockAlertsStore
        )
        return (appState, resolvedDefaults, fallbackKeyStore)
    }

    private func populateAllStores(on appState: AppState) {
        // 1. PreferencesStore (all 12 keys)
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
        XCTAssertEqual(preview.summary.preferencesCount, 12)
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
                travelItemCapacity: 999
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
        XCTAssertEqual(relaunchedEmpty.companion.pendingBackupStockPriceAlertsTargetFingerprint, fingerprintA)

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
        await Task.yield()

        XCTAssertEqual(exportCoordinator.activeBackupOperation, .exporting)
        XCTAssertTrue(exportCoordinator.isBackupOperationInFlight)

        exportGate.resume(returning: StartupHydrationCoordinator.decodeSynchronously(exportSnapshotInput))
        await exportTask.value

        XCTAssertNil(exportCoordinator.activeBackupOperation)
        XCTAssertFalse(exportCoordinator.isBackupOperationInFlight)
        XCTAssertEqual(exportCoordinator.backupNotice?.kind, .success)

        // 2. Restore transitions: nil -> .restoring -> nil, and cancelPendingBackupImport() is guarded in flight.
        let restoreDefaults = UserDefaults.createMockDefaults()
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
        await Task.yield()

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
}
