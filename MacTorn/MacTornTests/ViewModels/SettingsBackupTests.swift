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

    private func makeAppState(
        apiKey: String = "TEST_KEY_DEFAULT",
        defaults: UserDefaults? = nil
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
            hydratePersistedStateSynchronously: true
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
        appState.preferences.travelFlightMethod = .privateJet
        appState.preferences.sentryEnabled = true
        appState.foreignStocks.setEnabled(true)
        appState.npcLoot.setEnabled(true)
        appState.preferences.travelItemCapacity = 29

        // 2. NotificationSettingsStore
        appState.notifications.updateNotificationRule(id: "energy_full", enabled: false, threshold: 95)
        appState.notifications.updateTravelNotificationSetting(
            TravelNotificationSetting(id: "travel_2min", secondsBefore: 120, enabled: true),
            travel: nil,
            serverClock: ServerClock()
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

    func testRoundTripAcrossAllStoresAndExcludesAPIKey() throws {
        let sourceKey = "TEST_SOURCE_KEY"
        let destKey = "TEST_DEST_KEY"
        let (sourceState, _, _) = makeAppState(apiKey: sourceKey)
        populateAllStores(on: sourceState)

        let exportDate = Date(timeIntervalSince1970: 1_797_955_200)
        let snapshot = SettingsBackupService.captureSnapshot(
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

        try SettingsBackupService.apply(preview.snapshot, to: destState)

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
        XCTAssertEqual(destState.preferences.travelFlightMethod, .privateJet)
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

    // MARK: - Atomic Rollback on Failure

    func testRollbackRestoresPreImportStateWhenStoreWriteFails() throws {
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

        XCTAssertThrowsError(
            try SettingsBackupService.apply(incoming, to: appState) { step in
                if step == .stakeouts {
                    throw SettingsBackupError.persistenceFailed("simulated failure")
                }
            }
        )

        // Earlier steps (preferences, polling, watchlist) must be completely rolled back.
        XCTAssertEqual(appState.preferences.appearanceMode, .light)
        XCTAssertEqual(appState.preferences.travelItemCapacity, 15)
        XCTAssertEqual(appState.polling.refreshInterval, 30)
        XCTAssertEqual(appState.watchlist.items.map(\.id), [100])
        XCTAssertEqual(appState.apiKey, "TEST_KEEP_KEY")
    }

    // MARK: - SettingsCoordinator Integration

    func testCoordinatorExportImportPreviewConfirmAndCancelFlow() throws {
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

        coordinator.exportSettings()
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
        coordinator.confirmPendingBackupImport()
        XCTAssertNil(coordinator.pendingBackupImport)
        XCTAssertEqual(coordinator.backupNotice?.kind, .success)
        XCTAssertEqual(appState.preferences.appearanceMode, .dark)
        XCTAssertEqual(appState.apiKey, "TEST_COORDINATOR_KEY")
    }
}
