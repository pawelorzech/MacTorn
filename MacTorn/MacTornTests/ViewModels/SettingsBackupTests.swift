import XCTest
@testable import MacTorn

@MainActor
final class SettingsBackupTests: XCTestCase {

    private final class MockBackupFilePanel: SettingsBackupFilePanelHandling {
        var exportURL: URL?
        var importURL: URL?
        var lastSuggestedFilename: String?
        var importSelectCount = 0

        func selectExportURL(suggestedFileName: String) -> URL? {
            lastSuggestedFilename = suggestedFileName
            return exportURL
        }

        func selectImportURL() -> URL? {
            importSelectCount += 1
            return importURL
        }
    }

    private final class LockedProbe<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value

        init(_ initialValue: Value) {
            self.storage = initialValue
        }

        var value: Value {
            get { lock.withLock { storage } }
            set { lock.withLock { storage = newValue } }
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

    private func makeAppState(
        apiKey: String = "TEST_KEY_DEFAULT",
        defaults: UserDefaults? = nil,
        hydratePersistedStateSynchronously: Bool = true,
        startupHydrationDecoder: (@Sendable (StartupHydrationSnapshot) async -> StartupHydrationPayload)? = nil
    ) -> (AppState, UserDefaults, InMemoryAPIKeyStore) {
        let resolvedDefaults = defaults ?? UserDefaults.createMockDefaults()
        let preferences = PreferencesStore(defaults: resolvedDefaults)
        let session = MockNetworkSession()
        let connectivity = ControllableConnectivity(connected: true)
        let notifier = RecordingNotifier()
        let keyStore = InMemoryAPIKeyStore(apiKey.isEmpty ? nil : apiKey)
        let account = AccountSessionStore(
            defaults: resolvedDefaults,
            credentialStore: keyStore,
            hydrateSynchronously: true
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
            startupHydrationDecoder: startupHydrationDecoder
        )
        return (appState, resolvedDefaults, keyStore)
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
        await coordinator.chooseBackupFileForImport()
        XCTAssertNotNil(coordinator.pendingBackupImport)
        coordinator.cancelPendingBackupImport()
        XCTAssertNil(coordinator.pendingBackupImport)
        XCTAssertEqual(appState.preferences.appearanceMode, .light)

        // Import & confirm
        await coordinator.chooseBackupFileForImport()
        XCTAssertNotNil(coordinator.pendingBackupImport)
        await coordinator.confirmPendingBackupImport()
        XCTAssertNil(coordinator.pendingBackupImport)
        XCTAssertEqual(coordinator.backupNotice?.kind, .success)
        XCTAssertEqual(appState.preferences.appearanceMode, .dark)
        XCTAssertEqual(appState.apiKey, "TEST_COORDINATOR_KEY")
    }

    // MARK: - Single-Pass Validation, Byte Scan & Off-MainActor Execution

    func testRejectsEmptyNonObjectBooleanFloatNullZeroSchemaAndInvalidUTF8() {
        XCTAssertThrowsError(try SettingsBackupService.validateAndDecode(data: Data())) { error in
            XCTAssertEqual(error as? SettingsBackupError, .emptyFile)
        }

        let nonObject = Data("[1, 2, 3]".utf8)
        XCTAssertThrowsError(try SettingsBackupService.validateAndDecode(data: nonObject)) { error in
            XCTAssertEqual(error as? SettingsBackupError, .invalidJSON)
        }

        for invalidVersionPayload in [
            "{\"schemaVersion\":true,\"polling\":{\"refreshInterval\":30}}",
            "{\"schemaVersion\":false,\"polling\":{\"refreshInterval\":30}}",
            "{\"schemaVersion\":1.5,\"polling\":{\"refreshInterval\":30}}",
            "{\"schemaVersion\":\"1\",\"polling\":{\"refreshInterval\":30}}",
            "{\"schemaVersion\":null,\"polling\":{\"refreshInterval\":30}}",
        ] {
            XCTAssertThrowsError(
                try SettingsBackupService.validateAndDecode(data: Data(invalidVersionPayload.utf8)),
                "Expected missingSchemaVersion for \(invalidVersionPayload)"
            ) { error in
                XCTAssertEqual(error as? SettingsBackupError, .missingSchemaVersion)
            }
        }

        let zeroVersion = Data("{\"schemaVersion\":0,\"polling\":{\"refreshInterval\":30}}".utf8)
        XCTAssertThrowsError(try SettingsBackupService.validateAndDecode(data: zeroVersion)) { error in
            XCTAssertEqual(
                error as? SettingsBackupError,
                .unsupportedSchemaVersion(found: 0, maxSupported: SettingsBackupSnapshot.currentSchemaVersion)
            )
        }

        let negativeVersion = Data("{\"schemaVersion\":-2,\"preferences\":\"bad-shape\"}".utf8)
        XCTAssertThrowsError(try SettingsBackupService.validateAndDecode(data: negativeVersion)) { error in
            XCTAssertEqual(
                error as? SettingsBackupError,
                .unsupportedSchemaVersion(found: -2, maxSupported: SettingsBackupSnapshot.currentSchemaVersion)
            )
        }

        // Truncated 2-byte sequence and overlong UTF-8 encoding must fail in-place validation.
        for badUTF8 in [Data([0xC2]), Data([0xC0, 0xAF]), Data([0xED, 0xA0, 0x80])] {
            XCTAssertThrowsError(try SettingsBackupService.validateAndDecode(data: badUTF8)) { error in
                XCTAssertEqual(error as? SettingsBackupError, .invalidUTF8)
            }
        }
    }

    func testExportByteScanDetectsTrimmedAPIKeyAndAllowsWhitespaceOnlyKey() async throws {
        let (appState, _, _) = makeAppState(apiKey: "TEST_TRIM_KEY")
        appState.restoreQuickLinks([
            KeyboardShortcut(
                id: "trimmed_leak",
                name: "Trimmed Leak",
                url: "https://api.torn.com/user/?key=TEST_TRIM_KEY",
                keyEquivalent: "",
                modifiers: []
            ),
        ])
        let snapshot = await SettingsBackupService.captureSnapshot(from: appState)

        XCTAssertThrowsError(try SettingsBackupService.encode(snapshot, excluding: "  TEST_TRIM_KEY\n ")) { error in
            XCTAssertEqual(error as? SettingsBackupError, .containsAPIKey)
        }

        let encoded = try SettingsBackupService.encode(snapshot, excluding: "   \n\t ")
        XCTAssertFalse(encoded.isEmpty)
    }

    func testExportImportAndRestoreRunHeavyWorkOffMainActor() async throws {
        let (sourceState, _, _) = makeAppState(apiKey: "TEST_OFFLOAD_KEY")
        populateAllStores(on: sourceState)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactorn-offload-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let backupFile = tempDir.appendingPathComponent("offload-backup.json")
        let panel = MockBackupFilePanel()
        panel.exportURL = backupFile
        panel.importURL = backupFile

        let exportOffMainThread = LockedProbe<Bool?>(nil)
        let importOffMainThread = LockedProbe<Bool?>(nil)
        let prepareOffMainThread = LockedProbe<Bool?>(nil)
        let writeStepsOnMainThread = LockedProbe<Bool>(true)

        let coordinator = SettingsCoordinator(
            appState: sourceState,
            preferences: sourceState.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: panel,
            backupExportWriter: { snapshot, apiKey, destinationURL in
                exportOffMainThread.value = !Thread.isMainThread
                let data = try SettingsBackupService.encode(snapshot, excluding: apiKey)
                try SettingsBackupService.writeBackupData(data, to: destinationURL)
            },
            backupImportReader: { sourceURL in
                importOffMainThread.value = !Thread.isMainThread
                let data = try SettingsBackupService.readBackupData(from: sourceURL)
                return try SettingsBackupService.validateAndDecode(
                    data: data,
                    fileName: sourceURL.lastPathComponent
                )
            }
        )

        await coordinator.exportSettings()
        XCTAssertEqual(exportOffMainThread.value, true)
        XCTAssertEqual(coordinator.backupNotice?.kind, .success)

        sourceState.preferences.appearanceMode = .light
        await coordinator.chooseBackupFileForImport()
        XCTAssertEqual(importOffMainThread.value, true)
        XCTAssertNotNil(coordinator.pendingBackupImport)

        await coordinator.confirmPendingBackupImport(
            writeStepHook: { _ in
                if !Thread.isMainThread {
                    writeStepsOnMainThread.value = false
                }
            },
            prepareWritesHook: {
                prepareOffMainThread.value = !Thread.isMainThread
            }
        )
        XCTAssertEqual(prepareOffMainThread.value, true)
        XCTAssertTrue(writeStepsOnMainThread.value)
        XCTAssertEqual(coordinator.backupNotice?.kind, .success)
        XCTAssertEqual(sourceState.preferences.appearanceMode, .dark)
    }

    func testChooseBackupFileForImportGuardsOverlappingOperations() async throws {
        let (appState, _, _) = makeAppState(apiKey: "TEST_GUARD_KEY")
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactorn-guard-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let backupFile = tempDir.appendingPathComponent("guard-backup.json")
        let snapshot = await SettingsBackupService.captureSnapshot(from: appState)
        let data = try SettingsBackupService.encode(snapshot)
        try SettingsBackupService.writeBackupData(data, to: backupFile)

        let panel = MockBackupFilePanel()
        panel.importURL = backupFile

        let readerStarted = DispatchSemaphore(value: 0)
        let releaseReader = DispatchSemaphore(value: 0)
        defer { releaseReader.signal() }

        let coordinator = SettingsCoordinator(
            appState: appState,
            preferences: appState.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: panel,
            backupImportReader: { sourceURL in
                XCTAssertFalse(Thread.isMainThread)
                readerStarted.signal()
                releaseReader.wait()
                let fileData = try SettingsBackupService.readBackupData(from: sourceURL)
                return try SettingsBackupService.validateAndDecode(
                    data: fileData,
                    fileName: sourceURL.lastPathComponent
                )
            }
        )

        let firstImport = Task { @MainActor in
            await coordinator.chooseBackupFileForImport()
        }
        await Task.detached {
            readerStarted.wait()
        }.value

        XCTAssertTrue(coordinator.isBackupOperationInFlight)
        XCTAssertTrue(coordinator.isBackupControlsDisabled)

        // Overlapping import attempt while first read/validation is in flight must be ignored.
        await coordinator.chooseBackupFileForImport()
        XCTAssertEqual(panel.importSelectCount, 1)

        releaseReader.signal()
        await firstImport.value

        XCTAssertFalse(coordinator.isBackupOperationInFlight)
        XCTAssertNotNil(coordinator.pendingBackupImport)
    }

    func testLargeBackupOffloadsWorkAndMinimizesMainActorBlocking() async throws {
        let (sourceState, _, _) = makeAppState(apiKey: "TEST_BENCH_KEY")
        let (destState, _, _) = makeAppState(apiKey: "TEST_BENCH_DEST_KEY")

        // Build a valid multi-megabyte (~3 MiB) snapshot safely under the 5 MiB import cap.
        let paddedSuffix = String(repeating: "x", count: 36)
        let largeWatchlist = (1...12_000).map { id in
            WatchlistItem(
                id: id,
                name: "Benchmark Item \(id) \(paddedSuffix)",
                lowestPrice: 1_000_000 + id,
                lowestPriceQuantity: 10,
                secondLowestPrice: 1_050_000 + id,
                lastUpdated: nil,
                error: nil,
                priceThreshold: 900_000
            )
        }
        let largeSnapshot = SettingsBackupSnapshot(
            schemaVersion: SettingsBackupSnapshot.currentSchemaVersion,
            exportedAt: Date(timeIntervalSince1970: 1_797_955_200),
            appVersion: "2.4.0",
            watchlist: largeWatchlist
        )
        try await SettingsBackupService.apply(largeSnapshot, to: sourceState)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactorn-bench-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let baselineFile = tempDir.appendingPathComponent("baseline-large.json")
        let offloadedFile = tempDir.appendingPathComponent("offloaded-large.json")

        // Baseline synchronous import path (disk read + UTF-8 check + decode + sanitize on caller thread).
        let encodedBaseline = try SettingsBackupService.encode(largeSnapshot, excluding: "TEST_BENCH_KEY")
        XCTAssertGreaterThanOrEqual(encodedBaseline.count, 2 * 1024 * 1024)
        XCTAssertLessThanOrEqual(encodedBaseline.count, SettingsBackupSnapshot.maxImportFileBytes)
        try SettingsBackupService.writeBackupData(encodedBaseline, to: baselineFile)

        let syncImportStart = ContinuousClock.now
        let syncReadData = try SettingsBackupService.readBackupData(from: baselineFile)
        _ = try SettingsBackupService.validateAndDecode(
            data: syncReadData,
            fileName: baselineFile.lastPathComponent
        )
        let syncImportDuration = ContinuousClock.now - syncImportStart

        // Offloaded async path via SettingsCoordinator.
        let panel = MockBackupFilePanel()
        panel.exportURL = offloadedFile
        panel.importURL = offloadedFile

        let detachedExportDuration = LockedProbe<Duration>(.zero)
        let detachedImportDuration = LockedProbe<Duration>(.zero)
        let detachedPrepareDuration = LockedProbe<Duration>(.zero)
        let allHeavyPhasesOffMainThread = LockedProbe<Bool>(true)

        let exportCoordinator = SettingsCoordinator(
            appState: sourceState,
            preferences: sourceState.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: panel,
            backupExportWriter: { snapshot, apiKey, destinationURL in
                if Thread.isMainThread { allHeavyPhasesOffMainThread.value = false }
                let start = ContinuousClock.now
                let data = try SettingsBackupService.encode(snapshot, excluding: apiKey)
                try SettingsBackupService.writeBackupData(data, to: destinationURL)
                detachedExportDuration.value = ContinuousClock.now - start
            }
        )
        await exportCoordinator.exportSettings()
        XCTAssertEqual(exportCoordinator.backupNotice?.kind, .success)

        let importCoordinator = SettingsCoordinator(
            appState: destState,
            preferences: destState.preferences,
            availableBrowsersLoader: { [.system] },
            backupFilePanel: panel,
            backupImportReader: { sourceURL in
                if Thread.isMainThread { allHeavyPhasesOffMainThread.value = false }
                let start = ContinuousClock.now
                let fileData = try SettingsBackupService.readBackupData(from: sourceURL)
                let preview = try SettingsBackupService.validateAndDecode(
                    data: fileData,
                    fileName: sourceURL.lastPathComponent
                )
                detachedImportDuration.value = ContinuousClock.now - start
                return preview
            }
        )

        let asyncImportStart = ContinuousClock.now
        await importCoordinator.chooseBackupFileForImport()
        let asyncImportTotalDuration = ContinuousClock.now - asyncImportStart
        XCTAssertNotNil(importCoordinator.pendingBackupImport)

        await importCoordinator.confirmPendingBackupImport(
            prepareWritesHook: {
                if Thread.isMainThread { allHeavyPhasesOffMainThread.value = false }
                detachedPrepareDuration.value = .nanoseconds(1)
            }
        )
        XCTAssertEqual(importCoordinator.backupNotice?.kind, .success)
        XCTAssertEqual(destState.watchlist.items.count, largeWatchlist.count)

        XCTAssertTrue(allHeavyPhasesOffMainThread.value)
        XCTAssertGreaterThan(detachedExportDuration.value, .zero)
        XCTAssertGreaterThan(detachedImportDuration.value, .zero)
        XCTAssertGreaterThan(detachedPrepareDuration.value, .zero)

        let mainActorImportSlice = max(.zero, asyncImportTotalDuration - detachedImportDuration.value)
        XCTAssertLessThan(
            mainActorImportSlice,
            syncImportDuration,
            "Offloaded import main-actor slice (\(mainActorImportSlice)) should be smaller than synchronous import (\(syncImportDuration))"
        )
    }
}
