import XCTest
@testable import MacTorn

@MainActor
final class SettingsCoordinatorTests: XCTestCase {

    private func makeHarness(
        apiKey: String = "",
        credentialStore: APIKeyStoring? = nil,
        availableBrowsers: [PreferredBrowser] = [.system, .safari, .firefox]
    ) -> (AppState, PreferencesStore, SettingsCoordinator, MockNetworkSession, RecordingNotifier) {
        let defaults = UserDefaults.createMockDefaults()
        let preferences = PreferencesStore(defaults: defaults)
        let session = MockNetworkSession()
        let connectivity = ControllableConnectivity(connected: true)
        let notifier = RecordingNotifier()
        let store = credentialStore ?? InMemoryAPIKeyStore(apiKey.isEmpty ? nil : apiKey)
        let account = AccountSessionStore(defaults: defaults, credentialStore: store, hydrateSynchronously: true)
        let appState = AppState(
            session: session,
            connectivity: connectivity,
            defaults: defaults,
            preferences: preferences,
            time: MutableTimeSource(),
            accountSession: account,
            notifier: notifier
        )
        let coordinator = SettingsCoordinator(
            appState: appState,
            preferences: preferences,
            availableBrowsersLoader: { availableBrowsers }
        )
        return (appState, preferences, coordinator, session, notifier)
    }

    func testTrimmedInputKeyAndCanSaveKeyGuards() {
        let (appState, _, coordinator, _, _) = makeHarness(apiKey: "EXISTING_KEY")

        coordinator.inputKey = "   \n\t  "
        XCTAssertEqual(coordinator.trimmedInputKey, "")
        XCTAssertFalse(coordinator.canSaveKey)

        // Same key while idle is saveable.
        coordinator.inputKey = "  EXISTING_KEY \n"
        XCTAssertEqual(coordinator.trimmedInputKey, "EXISTING_KEY")
        XCTAssertTrue(coordinator.canSaveKey)

        // Repeated save for the same key is blocked while a refresh is in flight.
        appState.isLoading = true
        XCTAssertFalse(coordinator.canSaveKey)

        // Switching to a different account key remains allowed while an old request is in flight.
        coordinator.inputKey = "  NEW_ACCOUNT_KEY  "
        XCTAssertTrue(coordinator.canSaveKey)
    }

    func testEditingInputKeyClearsStaleKeyValidation() {
        let (appState, _, coordinator, _, _) = makeHarness(apiKey: "KEY_A")
        appState.keyValidation = .failure("Invalid key")

        coordinator.inputKey = "KEY_B"
        XCTAssertEqual(appState.keyValidation, .idle)
    }

    static func fullAccessKeyInfoJSON(factionID: Int? = 6789, factionAccess: Bool = true) -> [String: Any] {
        var granted: [String: [String]] = [:]
        for category in TornKeyInfo.Category.allCases {
            granted[category.rawValue] = []
        }
        for endpoint in TornEndpointRegistry.all {
            let category = endpoint.keyCategory.rawValue
            var names = granted[category] ?? []
            for selection in endpoint.selections where !names.contains(selection) {
                names.append(selection)
            }
            granted[category] = names
        }
        granted["key"] = ["info"]
        return [
            "info": [
                "access": ["level": 4, "type": "Full Access", "faction": factionAccess, "company": false,
                           "log": ["custom_permissions": false, "available": []]],
                "user": ["id": 12345, "faction_id": factionID.map { $0 as Any } ?? NSNull(), "company_id": NSNull()],
                "selections": granted,
            ],
        ]
    }

    private func limitedAccessKeyInfoJSON(factionID: Int? = 6789) -> [String: Any] {
        [
            "info": [
                "access": ["level": 2, "type": "Minimal Access", "faction": false, "company": false,
                           "log": ["custom_permissions": false, "available": []]],
                "user": ["id": 12345, "faction_id": factionID.map { $0 as Any } ?? NSNull(), "company_id": NSNull()],
                "selections": [
                    "user": ["basic", "bars", "cooldowns", "travel", "profile"],
                    "faction": [],
                    "market": [],
                    "property": [],
                    "torn": [],
                    "racing": [],
                    "forum": [],
                    "key": ["info"],
                    "company": [],
                ],
            ],
        ]
    }

    func testSaveAndConnectTrimsPersistsAndStartsRefresh() async throws {
        let (appState, _, coordinator, session, notifier) = makeHarness()
        try session.setSuccessResponse(json: Self.fullAccessKeyInfoJSON())

        coordinator.inputKey = "  valid_key  \n"
        await coordinator.saveAndConnect()
        await appState.backgroundServicesTask?.value

        XCTAssertEqual(appState.apiKey, "valid_key")
        XCTAssertNil(appState.accountSession.persistenceError)
        XCTAssertNotNil(appState.polling.firstFetchTask)
        XCTAssertTrue(appState.pollTimer.isRunning)
        XCTAssertEqual(notifier.permissionRequestCount, 1)
        XCTAssertTrue(appState.isDeferringSentryPromptForOnboarding)
        XCTAssertNil(coordinator.pendingLimitedKey)

        appState.stopPolling()
        appState.stopForumPolling()
        appState.stopStakeoutPolling()
        appState.polling.firstFetchTask?.cancel()
    }

    func testSaveAndConnectSuppressesRefreshWhenPersistenceFails() async throws {
        let (appState, _, coordinator, session, notifier) = makeHarness(
            credentialStore: FailingAPIKeyStore()
        )
        try session.setSuccessResponse(json: Self.fullAccessKeyInfoJSON())

        coordinator.inputKey = "  valid_key  "
        await coordinator.saveAndConnect()

        XCTAssertEqual(session.requests(to: "/v2/key/info"), 1)
        XCTAssertNotNil(appState.accountSession.persistenceError)
        XCTAssertEqual(appState.apiKey, "")
        XCTAssertNil(appState.polling.firstFetchTask)
        XCTAssertEqual(session.userPollCount, 0)
        XCTAssertEqual(notifier.permissionRequestCount, 0)
    }

    func testSaveAndConnectRejectsInvalidKeyWithoutSavingOrStartingServices() async throws {
        let (appState, _, coordinator, session, notifier) = makeHarness()
        try session.setTornAPIError(code: 2, message: "Incorrect key")

        coordinator.inputKey = "  invalid_key  "
        await coordinator.saveAndConnect()

        XCTAssertEqual(appState.apiKey, "")
        XCTAssertNil(coordinator.pendingLimitedKey)
        XCTAssertFalse(appState.pollTimer.isRunning)
        XCTAssertNil(appState.polling.firstFetchTask)
        XCTAssertEqual(notifier.permissionRequestCount, 0)
        guard case .failure = appState.keyValidation else {
            return XCTFail("Expected inline validation failure, got \(appState.keyValidation)")
        }
    }

    func testSaveAndConnectOnHaltedStoredKeyRecoversWithoutValidating() async {
        let (appState, _, coordinator, _, _) = makeHarness(apiKey: "stored_key")
        appState.accountSession.isHalted = true

        coordinator.inputKey = "stored_key"
        await coordinator.saveAndConnect()

        XCTAssertFalse(appState.accountSession.isHalted)
        XCTAssertNil(coordinator.pendingLimitedKey)

        appState.stopPolling()
        appState.stopForumPolling()
        appState.stopStakeoutPolling()
        appState.polling.firstFetchTask?.cancel()
    }

    func testSaveAndConnectPausesForLimitedKeyAndConnectsAfterConfirmation() async throws {
        let (appState, _, coordinator, session, notifier) = makeHarness()
        try session.setSuccessResponse(json: limitedAccessKeyInfoJSON())

        coordinator.inputKey = "  limited_key  "
        await coordinator.saveAndConnect()

        // Limited key validates inline and pauses before persisting.
        XCTAssertEqual(appState.apiKey, "")
        XCTAssertEqual(coordinator.pendingLimitedKey, "limited_key")
        XCTAssertTrue(coordinator.isAwaitingLimitedKeyConfirmation)
        XCTAssertFalse(appState.pollTimer.isRunning)
        XCTAssertEqual(notifier.permissionRequestCount, 0)
        guard case .success(let result) = appState.keyValidation else {
            return XCTFail("Expected validation success with limited scopes, got \(appState.keyValidation)")
        }
        XCTAssertTrue(result.availability.contains { !$0.available })

        // Explicit confirmation persists, starts background services, and refreshes.
        await coordinator.confirmLimitedKeyAndConnect()
        await appState.backgroundServicesTask?.value

        XCTAssertEqual(appState.apiKey, "limited_key")
        XCTAssertNil(coordinator.pendingLimitedKey)
        XCTAssertFalse(coordinator.isAwaitingLimitedKeyConfirmation)
        XCTAssertTrue(appState.pollTimer.isRunning)
        XCTAssertNotNil(appState.polling.firstFetchTask)
        XCTAssertEqual(notifier.permissionRequestCount, 1)
        XCTAssertTrue(appState.isDeferringSentryPromptForOnboarding)

        appState.stopPolling()
        appState.stopForumPolling()
        appState.stopStakeoutPolling()
        appState.polling.firstFetchTask?.cancel()
    }

    func testEditingInputKeyClearsPendingLimitedKeyConfirmation() async throws {
        let (appState, _, coordinator, session, _) = makeHarness()
        try session.setSuccessResponse(json: limitedAccessKeyInfoJSON())

        coordinator.inputKey = "limited_key"
        await coordinator.saveAndConnect()
        XCTAssertTrue(coordinator.isAwaitingLimitedKeyConfirmation)

        coordinator.inputKey = "other_key"
        XCTAssertNil(coordinator.pendingLimitedKey)
        XCTAssertFalse(coordinator.isAwaitingLimitedKeyConfirmation)
        XCTAssertEqual(appState.keyValidation, .idle)
    }

    func testSaveAndConnectAllowsFactionlessFullAccessKeyWithoutConfirmation() async throws {
        let (appState, _, coordinator, session, _) = makeHarness()
        try session.setSuccessResponse(json: Self.fullAccessKeyInfoJSON(factionID: nil, factionAccess: false))

        coordinator.inputKey = "factionless_full_key"
        await coordinator.saveAndConnect()
        await appState.backgroundServicesTask?.value

        XCTAssertEqual(appState.apiKey, "factionless_full_key")
        XCTAssertNil(coordinator.pendingLimitedKey)
        XCTAssertFalse(coordinator.isAwaitingLimitedKeyConfirmation)

        appState.stopPolling()
        appState.stopForumPolling()
        appState.stopStakeoutPolling()
        appState.polling.firstFetchTask?.cancel()

        // Updating apiKey resets keyValidation on first-run connect, so re-test to inspect validation copy.
        await coordinator.testConnection()
        guard case .success(let result) = appState.keyValidation else {
            return XCTFail("Expected validation success, got \(appState.keyValidation)")
        }
        XCTAssertTrue(result.keyLimitedEndpoints.isEmpty)
        XCTAssertFalse(result.factionUnavailableEndpoints.isEmpty)
        let presentation = KeyValidationPresentation(result: result)
        XCTAssertEqual(presentation.tone, .ready)
        XCTAssertFalse(presentation.hasKeyLimits)
        XCTAssertTrue(presentation.detail.contains("You are not in a faction"))
    }

    func testSaveAndConnectPausesForFactionlessLimitedKeyWithoutBlamingFactionEndpoints() async throws {
        let (appState, _, coordinator, session, _) = makeHarness()
        try session.setSuccessResponse(json: limitedAccessKeyInfoJSON(factionID: nil))

        coordinator.inputKey = "factionless_limited_key"
        await coordinator.saveAndConnect()

        XCTAssertEqual(appState.apiKey, "")
        XCTAssertEqual(coordinator.pendingLimitedKey, "factionless_limited_key")
        XCTAssertTrue(coordinator.isAwaitingLimitedKeyConfirmation)
        guard case .success(let result) = appState.keyValidation else {
            return XCTFail("Expected validation success, got \(appState.keyValidation)")
        }
        XCTAssertFalse(result.keyLimitedEndpoints.isEmpty)
        XCTAssertFalse(result.factionUnavailableEndpoints.isEmpty)
        let presentation = KeyValidationPresentation(result: result)
        XCTAssertEqual(presentation.tone, .counting)
        XCTAssertTrue(presentation.hasKeyLimits)
        XCTAssertTrue(presentation.detail.contains("Limited by your key."))
        XCTAssertTrue(presentation.detail.contains("You are not in a faction, so faction features are skipped."))
    }

    func testSaveAndConnectPausesForInFactionKeyWithDisabledFactionAPIAccess() async throws {
        let (appState, _, coordinator, session, _) = makeHarness()
        try session.setSuccessResponse(json: Self.fullAccessKeyInfoJSON(factionID: 6789, factionAccess: false))

        coordinator.inputKey = "no_faction_api_key"
        await coordinator.saveAndConnect()

        XCTAssertEqual(appState.apiKey, "")
        XCTAssertEqual(coordinator.pendingLimitedKey, "no_faction_api_key")
        XCTAssertTrue(coordinator.isAwaitingLimitedKeyConfirmation)
        guard case .success(let result) = appState.keyValidation else {
            return XCTFail("Expected validation success, got \(appState.keyValidation)")
        }
        XCTAssertEqual(result.keyLimitedEndpoints.map(\.endpointID), ["faction.news"])
        XCTAssertTrue(result.factionUnavailableEndpoints.isEmpty)
        let presentation = KeyValidationPresentation(result: result)
        XCTAssertEqual(presentation.tone, .counting)
        XCTAssertTrue(presentation.hasKeyLimits)
        XCTAssertTrue(presentation.detail.contains("Faction API access is disabled for this key."))
        XCTAssertFalse(presentation.detail.contains("Use a key with higher access"))
    }

    func testLoadGeneralSystemStateIfNeededPreservesInstalledBrowser() async {
        let defaults = UserDefaults.createMockDefaults()
        let preferences = PreferencesStore(defaults: defaults)
        preferences.preferredBrowser = .firefox

        let launchAtLogin = LaunchAtLoginManager(
            statusReader: { .notRegistered },
            register: {},
            unregister: {}
        )
        let appState = AppState(defaults: defaults, preferences: preferences, time: MutableTimeSource())
        let coordinator = SettingsCoordinator(
            appState: appState,
            preferences: preferences,
            launchAtLogin: launchAtLogin,
            availableBrowsersLoader: { [.system, .safari, .firefox] }
        )

        // Seeded without synchronous IPC.
        XCTAssertEqual(coordinator.availableBrowsers, [.system, .firefox])

        // Still installed: preference is preserved in memory and UserDefaults.
        await coordinator.loadGeneralSystemStateIfNeeded()
        XCTAssertEqual(coordinator.availableBrowsers, [.system, .safari, .firefox])
        XCTAssertEqual(preferences.preferredBrowser, .firefox)
        XCTAssertEqual(
            defaults.string(forKey: StoredPreference.preferredBrowser),
            PreferredBrowser.firefox.rawValue
        )
    }

    func testLoadGeneralSystemStateIfNeededFallsBackToSystemWhenUninstalled() async {
        let defaults = UserDefaults.createMockDefaults()
        let preferences = PreferencesStore(defaults: defaults)
        preferences.preferredBrowser = .firefox

        let launchAtLogin = LaunchAtLoginManager(
            statusReader: { .notRegistered },
            register: {},
            unregister: {}
        )
        let appState = AppState(defaults: defaults, preferences: preferences, time: MutableTimeSource())
        let coordinator = SettingsCoordinator(
            appState: appState,
            preferences: preferences,
            launchAtLogin: launchAtLogin,
            availableBrowsersLoader: { [.system, .safari] }
        )

        // Seeded without synchronous IPC.
        XCTAssertEqual(coordinator.availableBrowsers, [.system, .firefox])

        // Uninstalled: falls back to .system and persists the fallback in UserDefaults.
        await coordinator.loadGeneralSystemStateIfNeeded()
        XCTAssertEqual(coordinator.availableBrowsers, [.system, .safari])
        XCTAssertEqual(preferences.preferredBrowser, .system)
        XCTAssertEqual(
            defaults.string(forKey: StoredPreference.preferredBrowser),
            PreferredBrowser.system.rawValue
        )
    }

    func testLoadGeneralSystemStateIfNeededRefreshesOnce() async {
        let defaults = UserDefaults.createMockDefaults()
        let preferences = PreferencesStore(defaults: defaults)
        preferences.preferredBrowser = .firefox

        var scanCount = 0
        let launchAtLogin = LaunchAtLoginManager(
            statusReader: { .enabled },
            register: {},
            unregister: {}
        )
        let appState = AppState(defaults: defaults, preferences: preferences, time: MutableTimeSource())
        let coordinator = SettingsCoordinator(
            appState: appState,
            preferences: preferences,
            launchAtLogin: launchAtLogin,
            availableBrowsersLoader: {
                scanCount += 1
                return [.system, .safari]
            }
        )

        XCTAssertEqual(scanCount, 0)
        XCTAssertFalse(coordinator.launchAtLogin.isEnabled)

        await coordinator.loadGeneralSystemStateIfNeeded()
        XCTAssertEqual(scanCount, 1)
        XCTAssertTrue(coordinator.launchAtLogin.isEnabled)
        XCTAssertEqual(coordinator.availableBrowsers, [.system, .safari])
        XCTAssertEqual(preferences.preferredBrowser, .system)

        // Subsequent calls are no-ops once loaded.
        await coordinator.loadGeneralSystemStateIfNeeded()
        XCTAssertEqual(scanCount, 1)
    }

    func testRefreshIntervalUpdatesAppStateAndStartsPolling() {
        let (appState, _, coordinator, _, _) = makeHarness(apiKey: "POLL_KEY")
        XCTAssertFalse(appState.pollTimer.isRunning)

        coordinator.refreshInterval = 60

        XCTAssertEqual(appState.refreshInterval, 60)
        XCTAssertTrue(appState.pollTimer.isRunning)
        XCTAssertEqual(appState.pollTimer.interval, 60)

        // Updating cadence again while running reinstalls timer at the new interval.
        coordinator.refreshInterval = 120
        XCTAssertEqual(appState.refreshInterval, 120)
        XCTAssertEqual(appState.pollTimer.interval, 120)

        appState.stopPolling()
    }

    func testRefreshNotificationAuthStatusReadsFromNotifier() async {
        let (_, _, coordinator, _, notifier) = makeHarness()
        notifier.authorizationStatus = "denied"

        await coordinator.refreshNotificationAuthStatus()
        XCTAssertEqual(coordinator.notificationAuthStatus, "denied")

        notifier.authorizationStatus = "authorized"
        await coordinator.requestNotificationPermission()
        XCTAssertEqual(coordinator.notificationAuthStatus, "authorized")
    }

    func testStakeoutPollingAdaptersUpdateStakeoutService() {
        let (appState, _, coordinator, _, _) = makeHarness()
        XCTAssertEqual(coordinator.stakeoutPollingInterval, StakeoutConfig.defaultPollingInterval)
        XCTAssertFalse(coordinator.stakeoutPollingPaused)

        coordinator.stakeoutPollingInterval = 60
        XCTAssertEqual(appState.stakeouts.config.pollingIntervalSeconds, 60)
        XCTAssertEqual(coordinator.stakeoutPollingInterval, 60)

        coordinator.stakeoutPollingPaused = true
        XCTAssertTrue(appState.stakeouts.config.isPaused)
        XCTAssertTrue(coordinator.stakeoutPollingPaused)
    }

    func testBarRuleThresholdPresetsMatchRisingAndFallingRules() {
        let risingRules = NotificationRule.defaults.filter { !$0.isFallingThreshold }
        let fallingRules = NotificationRule.defaults.filter(\.isFallingThreshold)

        XCTAssertEqual(risingRules.count, 4)
        for rule in risingRules {
            XCTAssertEqual(rule.thresholdPresets, [80, 90, 95, 100])
        }

        XCTAssertEqual(fallingRules.map(\.id), ["life_low"])
        for rule in fallingRules {
            XCTAssertEqual(rule.thresholdPresets, [10, 20, 40, 60])
        }
    }

    func testInlineAlertModuleActivationOptInDefaultsAndEnablesInPlace() {
        let (appState, preferences, coordinator, _, _) = makeHarness(apiKey: "valid_key")

        // External feeds and optional modules stay opt-in by default.
        XCTAssertFalse(coordinator.npcLootTimersEnabled)
        XCTAssertFalse(coordinator.liveForeignStocksEnabled)
        XCTAssertFalse(preferences.npcLootTimersEnabled)
        XCTAssertFalse(preferences.liveForeignStocksEnabled)
        XCTAssertFalse(appState.companion.enabled.contains(.trades))

        // Enabling inline from Alerts activates and persists each backing module.
        coordinator.npcLootTimersEnabled = true
        XCTAssertTrue(appState.npcLoot.isEnabled)
        XCTAssertTrue(preferences.npcLootTimersEnabled)

        coordinator.liveForeignStocksEnabled = true
        XCTAssertTrue(appState.foreignStocks.isEnabled)
        XCTAssertTrue(preferences.liveForeignStocksEnabled)

        appState.companion.setEnabled(.trades, true)
        appState.companion.start()
        XCTAssertTrue(appState.companion.enabled.contains(.trades))
        XCTAssertFalse(appState.companion.alerts.contains(.trades))

        // Updating a bar rule via preset persists cleanly while keeping 1...100 clamping.
        appState.updateNotificationRule(id: "life_low", threshold: 40)
        appState.updateNotificationRule(id: "life_low", enabled: true)
        let lifeRule = appState.notificationRules.first { $0.id == "life_low" }
        XCTAssertEqual(lifeRule?.threshold, 40)
        XCTAssertEqual(lifeRule?.enabled, true)

        appState.npcLoot.setEnabled(false)
        appState.foreignStocks.setEnabled(false)
        appState.companion.setEnabled(.trades, false)
    }

    func testGeneralSettingsCollapsedSummaries() {
        let totalCountdowns = NextActionCategory.allCases.count
        XCTAssertEqual(GeneralSettingsSection.nextActionSummary(hidden: []), "All \(totalCountdowns) shown")
        XCTAssertEqual(
            GeneralSettingsSection.nextActionSummary(hidden: [.energy, .drug]),
            "\(totalCountdowns - 2) of \(totalCountdowns) shown"
        )
        XCTAssertEqual(
            GeneralSettingsSection.nextActionSummary(hidden: Set(NextActionCategory.allCases)),
            "None shown"
        )

        let totalIcons = StatusIconCategory.allCases.count
        XCTAssertEqual(GeneralSettingsSection.statusIconsSummary(hidden: []), "All \(totalIcons) shown")
        XCTAssertEqual(
            GeneralSettingsSection.statusIconsSummary(hidden: [.health, .other]),
            "\(totalIcons - 2) of \(totalIcons) shown"
        )
        XCTAssertEqual(
            GeneralSettingsSection.statusIconsSummary(hidden: Set(StatusIconCategory.allCases)),
            "None shown"
        )
    }
}

private struct FailingAPIKeyStore: APIKeyStoring {
    func get() -> String? { nil }
    func set(_ value: String) -> Bool { false }
}
