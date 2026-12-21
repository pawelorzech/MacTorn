import XCTest
@testable import MacTorn

/// Thread-safe controllable `APIKeyStoring` test double that records whether async calls
/// execute off the main thread and lets tests block Keychain reads/writes deterministically.
private final class ControlledAPIKeyStore: APIKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: String?
    private var shouldSucceedOnWrite: Bool
    private let readDelaySeconds: TimeInterval
    private let writeDelaySeconds: TimeInterval
    private var getAsyncOffMainThreadFlags: [Bool] = []
    private var setAsyncOffMainThreadFlags: [Bool] = []
    private var deleteAsyncOffMainThreadFlags: [Bool] = []
    private var syncGetCount = 0
    private var syncSetCount = 0
    private var syncDeleteCount = 0
    private var writeGate: DispatchSemaphore?
    private var writeEntered: DispatchSemaphore?

    init(
        initialValue: String? = nil,
        shouldSucceedOnWrite: Bool = true,
        readDelaySeconds: TimeInterval = 0,
        writeDelaySeconds: TimeInterval = 0
    ) {
        self.storedValue = initialValue
        self.shouldSucceedOnWrite = shouldSucceedOnWrite
        self.readDelaySeconds = readDelaySeconds
        self.writeDelaySeconds = writeDelaySeconds
    }

    func armWriteGate() -> (entered: DispatchSemaphore, release: DispatchSemaphore) {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        lock.withLock {
            writeEntered = entered
            writeGate = release
        }
        return (entered, release)
    }

    var syncCallCounts: (get: Int, set: Int, delete: Int) {
        lock.withLock { (syncGetCount, syncSetCount, syncDeleteCount) }
    }

    var offMainThreadResults: (get: [Bool], set: [Bool], delete: [Bool]) {
        lock.withLock { (getAsyncOffMainThreadFlags, setAsyncOffMainThreadFlags, deleteAsyncOffMainThreadFlags) }
    }

    var currentValue: String? {
        lock.withLock { storedValue }
    }

    func get() -> String? {
        lock.withLock { syncGetCount += 1 }
        if readDelaySeconds > 0 {
            Thread.sleep(forTimeInterval: readDelaySeconds)
        }
        return lock.withLock { storedValue }
    }

    @discardableResult
    func set(_ value: String) -> Bool {
        lock.withLock { syncSetCount += 1 }
        let (entered, gate) = lock.withLock { (writeEntered, writeGate) }
        entered?.signal()
        gate?.wait()
        if writeDelaySeconds > 0 {
            Thread.sleep(forTimeInterval: writeDelaySeconds)
        }
        return lock.withLock {
            guard shouldSucceedOnWrite else { return false }
            storedValue = value.isEmpty ? nil : value
            return true
        }
    }

    @discardableResult
    func delete() -> Bool {
        lock.withLock { syncDeleteCount += 1 }
        if writeDelaySeconds > 0 {
            Thread.sleep(forTimeInterval: writeDelaySeconds)
        }
        return lock.withLock {
            guard shouldSucceedOnWrite else { return false }
            storedValue = nil
            return true
        }
    }

    func getAsync() async -> String? {
        await Task.detached(priority: .userInitiated) {
            let offMain = !Thread.isMainThread
            self.lock.withLock { self.getAsyncOffMainThreadFlags.append(offMain) }
            return self.get()
        }.value
    }

    @discardableResult
    func setAsync(_ value: String) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let offMain = !Thread.isMainThread
            self.lock.withLock { self.setAsyncOffMainThreadFlags.append(offMain) }
            return self.set(value)
        }.value
    }

    @discardableResult
    func deleteAsync() async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let offMain = !Thread.isMainThread
            self.lock.withLock { self.deleteAsyncOffMainThreadFlags.append(offMain) }
            return self.delete()
        }.value
    }
}

private final class HydrationGate: @unchecked Sendable {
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
            self.pendingPayload = payload
            return nil
        }
        cont?.resume(returning: payload)
    }
}

@MainActor
final class StartupHydrationTests: XCTestCase {

    // MARK: - Non-Blocking Launch & Off-Main-Actor Execution

    func testAccountSessionAndAppStateInitDoNotBlockMainActorOnSlowKeychainOrLargeJSON() async throws {
        let defaults = UserDefaults.createMockDefaults()
        try seedAllTwelvePersistedBlobs(into: defaults)

        let slowStore = ControlledAPIKeyStore(
            initialValue: "slow-keychain-key",
            readDelaySeconds: 0.5,
            writeDelaySeconds: 0.25
        )

        let start = ContinuousClock.now
        let accountSession = AccountSessionStore(
            defaults: defaults,
            credentialStore: slowStore,
            hydrateSynchronously: false
        )
        let appState = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            accountSession: accountSession
        )
        let initElapsed = start.duration(to: .now)
        defer { appState.stopPolling() }

        XCTAssertLessThan(
            initElapsed,
            .milliseconds(250),
            "AccountSessionStore.init + AppState.init must not wait on a 500ms Keychain read"
        )
        XCTAssertEqual(slowStore.syncCallCounts.get, 0, "init must not call synchronous Keychain get")
        XCTAssertEqual(slowStore.syncCallCounts.set, 0, "init must not call synchronous Keychain set")
        XCTAssertTrue(accountSession.isHydratingCredentials)

        await appState.hydrateCredentialsIfNeeded()
        await appState.waitForHydration()

        XCTAssertFalse(accountSession.isHydratingCredentials)
        XCTAssertEqual(appState.apiKey, "slow-keychain-key")
        XCTAssertEqual(slowStore.offMainThreadResults.get, [true], "Keychain getAsync must run off the main thread")

        // Async API key update and delete must also execute off the main thread.
        let updated = await appState.updateAPIKey("updated-key-123456")
        XCTAssertTrue(updated)
        XCTAssertEqual(appState.apiKey, "updated-key-123456")
        XCTAssertEqual(slowStore.offMainThreadResults.set, [true], "Keychain setAsync must run off the main thread")

        let cleared = await appState.updateAPIKey("")
        XCTAssertTrue(cleared)
        XCTAssertEqual(appState.apiKey, "")
        XCTAssertEqual(slowStore.offMainThreadResults.delete, [true], "Keychain deleteAsync must run off the main thread")
    }

    // MARK: - Full 12-Key Hydration Parity (Sync vs Async)

    func testAsyncHydrationMatchesSynchronousHydrationAcrossAllTwelveBlobs() async throws {
        let syncDefaults = UserDefaults.createMockDefaults()
        let asyncDefaults = UserDefaults.createMockDefaults()
        try seedAllTwelvePersistedBlobs(into: syncDefaults)
        try seedAllTwelvePersistedBlobs(into: asyncDefaults)

        let syncStore = InMemoryAPIKeyStore()
        let asyncStore = ControlledAPIKeyStore()
        syncDefaults.set("legacy-migrated-key", forKey: "apiKey")
        asyncDefaults.set("legacy-migrated-key", forKey: "apiKey")

        let syncSession = AccountSessionStore(defaults: syncDefaults, credentialStore: syncStore, hydrateSynchronously: true)
        let syncApp = AppState(
            session: MockNetworkSession(),
            defaults: syncDefaults,
            accountSession: syncSession,
            hydratePersistedStateSynchronously: true
        )
        defer { syncApp.stopPolling() }

        let asyncSession = AccountSessionStore(defaults: asyncDefaults, credentialStore: asyncStore, hydrateSynchronously: false)
        let asyncApp = AppState(
            session: MockNetworkSession(),
            defaults: asyncDefaults,
            accountSession: asyncSession,
            hydratePersistedStateSynchronously: false
        )
        defer { asyncApp.stopPolling() }

        await asyncApp.hydrateCredentialsIfNeeded()
        await asyncApp.waitForHydration()

        // 0. Legacy API key migration
        XCTAssertEqual(asyncApp.apiKey, syncApp.apiKey)
        XCTAssertEqual(asyncApp.apiKey, "legacy-migrated-key")
        XCTAssertNil(asyncDefaults.string(forKey: "apiKey"))

        // 1. watchlist
        XCTAssertEqual(asyncApp.watchlist.items.map(\.id), syncApp.watchlist.items.map(\.id))
        XCTAssertEqual(asyncApp.watchlist.items.count, 2)

        // 2. forumWatchedThreads
        XCTAssertEqual(asyncApp.forumWatch.threads.map(\.id), syncApp.forumWatch.threads.map(\.id))
        XCTAssertEqual(asyncApp.forumWatch.threads.count, 1)

        // 3. forumWatchConfig (including clamping invalid pollingIntervalSeconds to default)
        XCTAssertEqual(asyncApp.forumWatch.config.pollingIntervalSeconds, syncApp.forumWatch.config.pollingIntervalSeconds)
        XCTAssertEqual(asyncApp.forumWatch.config.pollingIntervalSeconds, ForumWatchConfig.defaultPollingInterval)
        XCTAssertEqual(asyncApp.forumWatch.config.factionForumAutoMonitor, syncApp.forumWatch.config.factionForumAutoMonitor)
        XCTAssertEqual(asyncApp.forumWatch.config.factionForumCategoryId, syncApp.forumWatch.config.factionForumCategoryId)
        XCTAssertEqual(asyncApp.forumWatch.config.seenFactionThreadIds, syncApp.forumWatch.config.seenFactionThreadIds)
        XCTAssertEqual(asyncApp.forumWatch.config.seenFactionThreadIds.count, 500)

        // 4. stakeoutTargets (including capping to StakeoutConfig.maxTargets)
        XCTAssertEqual(asyncApp.stakeouts.targets.map(\.id), syncApp.stakeouts.targets.map(\.id))
        XCTAssertEqual(asyncApp.stakeouts.targets.count, StakeoutConfig.maxTargets)

        // 5. stakeoutConfig
        XCTAssertEqual(asyncApp.stakeouts.config, syncApp.stakeouts.config)

        // 6. appFeedbackState
        XCTAssertEqual(asyncApp.feedbackState?.dismissCount, syncApp.feedbackState?.dismissCount)
        XCTAssertEqual(asyncApp.feedbackState?.dismissCount, 2)

        // 7. stocksMetadataCache
        XCTAssertEqual(asyncApp.stocksMetadata, syncApp.stocksMetadata)
        XCTAssertEqual(asyncApp.stocksMetadata.count, 30)

        // 8. alertPreferences
        XCTAssertEqual(asyncApp.alertPreferences, syncApp.alertPreferences)
        XCTAssertEqual(asyncApp.alertPreferences.sound, .glass)

        // 9. notificationRules
        XCTAssertEqual(asyncApp.notificationRules, syncApp.notificationRules)
        XCTAssertEqual(asyncApp.notificationRules.first?.threshold, 85)

        // 10. travelNotificationSettings
        XCTAssertEqual(asyncApp.travelNotificationSettings, syncApp.travelNotificationSettings)
        XCTAssertEqual(asyncApp.travelNotificationSettings.first?.secondsBefore, 600)

        // 11. foreignStockWatchRules (including lossy decode skipping corrupt entries)
        XCTAssertEqual(asyncApp.foreignStocks.watchRules, syncApp.foreignStocks.watchRules)
        XCTAssertEqual(asyncApp.foreignStocks.watchRules.count, 1)

        // 12. quickLinks
        XCTAssertEqual(asyncApp.quickLinks, syncApp.quickLinks)
        XCTAssertEqual(asyncApp.quickLinks.count, 1)
    }

    func testAsyncHydrationPreservesCorruptionBackupsAndWriteLocking() async {
        let defaults = UserDefaults.createMockDefaults()
        let corruptWatchlist = Data("{bad watchlist".utf8)
        let corruptThreads = Data("{bad threads".utf8)
        let corruptStakeouts = Data("{bad stakeouts".utf8)
        let corruptForeignRules = Data("{bad foreign rules".utf8)
        let corruptStocks = Data("{bad stocks".utf8)

        defaults.set(corruptWatchlist, forKey: "watchlist")
        defaults.set(corruptThreads, forKey: "forumWatchedThreads")
        defaults.set(corruptStakeouts, forKey: "stakeoutTargets")
        defaults.set(corruptForeignRules, forKey: StoredPreference.foreignStockWatchRules)
        defaults.set(corruptStocks, forKey: "stocksMetadataCache")

        let app = AppState(session: MockNetworkSession(), defaults: defaults)
        defer { app.stopPolling() }
        await app.waitForHydration()

        XCTAssertEqual(defaults.data(forKey: "watchlist.unreadable"), corruptWatchlist)
        XCTAssertEqual(defaults.data(forKey: "forumWatchedThreads.unreadable"), corruptThreads)
        XCTAssertEqual(defaults.data(forKey: "stakeoutTargets.unreadable"), corruptStakeouts)
        XCTAssertEqual(
            defaults.data(forKey: "\(StoredPreference.foreignStockWatchRules).unreadable"),
            corruptForeignRules
        )
        XCTAssertNil(
            defaults.data(forKey: "stocksMetadataCache"),
            "Unreadable stocksMetadataCache must be removed just like synchronous load"
        )
        XCTAssertEqual(app.watchlist.items.count, 0)
        XCTAssertEqual(app.forumWatch.threads.count, 0)
        XCTAssertEqual(app.stakeouts.targets.count, 0)
        XCTAssertEqual(app.foreignStocks.watchRules.count, 0)
    }

    // MARK: - Concurrent Edit & Account Switch Race Guards

    func testConcurrentUserEditsAreNotOverwrittenByLateHydrationPayload() async throws {
        let defaults = UserDefaults.createMockDefaults()
        try seedAllTwelvePersistedBlobs(into: defaults)

        let initialSnapshot = StartupHydrationSnapshot(defaults: defaults)
        let gate = HydrationGate()
        let app = AppState(
            session: MockNetworkSession(),
            defaults: defaults,
            startupHydrationDecoder: { _ in
                await gate.wait()
            }
        )
        defer { app.stopPolling() }

        // Yield once so the hydration task suspends at our continuation.
        await Task.yield()

        // Perform user edits across every hydrated store before background decoding returns.
        app.watchlist.items = [
            WatchlistItem(id: 9999, name: "User Added Item", lowestPrice: 0, lowestPriceQuantity: 0, secondLowestPrice: 0, lastUpdated: nil, error: nil)
        ]
        app.forumWatch.setPollingInterval(300)
        app.stakeouts.setPollingInterval(120)
        app.alertPreferences.sound = .hero
        app.updateNotificationRule(id: "energy_full", enabled: false, threshold: 50)
        app.quickLinks = [
            KeyboardShortcut(id: "user_link", name: "User Link", url: "https://www.torn.com/gym.php", keyEquivalent: "g", modifiers: ["command"])
        ]
        app.feedbackState = AppFeedbackState(firstLaunchDate: Date(timeIntervalSince1970: 100), hasResponded: true, dismissCount: 9, lastDismissedDate: nil)

        // Now deliver the stale snapshot payload from disk.
        let stalePayload = StartupHydrationCoordinator.decodeSynchronously(initialSnapshot)
        gate.resume(returning: stalePayload)
        await app.waitForHydration()

        XCTAssertEqual(app.watchlist.items.map(\.id), [9999], "Watchlist edit must win over stale hydration")
        XCTAssertEqual(app.forumWatch.config.pollingIntervalSeconds, 300, "ForumWatch config edit must win")
        XCTAssertEqual(app.stakeouts.config.pollingIntervalSeconds, 120, "Stakeout config edit must win")
        XCTAssertEqual(app.alertPreferences.sound, .hero, "AlertPreferences edit must win")
        XCTAssertEqual(app.notificationRules.first { $0.id == "energy_full" }?.threshold, 50, "NotificationRule edit must win")
        XCTAssertEqual(app.quickLinks.first?.name, "User Link", "QuickLinks edit must win")
        XCTAssertEqual(app.feedbackState?.dismissCount, 9, "FeedbackState edit must win")
    }

    func testAccountSwitchDuringCredentialHydrationWinsOverStaleKeychainRead() async {
        let defaults = UserDefaults.createMockDefaults()
        let slowStore = ControlledAPIKeyStore(initialValue: "stale-keychain-key", readDelaySeconds: 0.2)
        let session = AccountSessionStore(
            defaults: defaults,
            credentialStore: slowStore,
            hydrateSynchronously: false
        )

        let hydrateTask = Task {
            await session.hydrateCredentials()
        }
        // Let hydrateCredentials start its off-main-actor read.
        try? await Task.sleep(for: .milliseconds(30))

        let saved = await session.updateAPIKey("fresh-user-key-999")
        XCTAssertTrue(saved)

        await hydrateTask.value

        XCTAssertEqual(session.apiKey, "fresh-user-key-999", "Explicit user key save must not be overwritten by late hydration")
        XCTAssertFalse(session.isHydratingCredentials)
    }

    // MARK: - Polling & Settings Gating

    func testPollingIsDeferredUntilCredentialHydrationResolves() async {
        let defaults = UserDefaults.createMockDefaults()
        let store = ControlledAPIKeyStore(initialValue: "hydrated-poll-key", readDelaySeconds: 0.05)
        let session = AccountSessionStore(defaults: defaults, credentialStore: store, hydrateSynchronously: false)
        let mockNetwork = MockNetworkSession()
        let app = AppState(
            session: mockNetwork,
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            accountSession: session
        )
        defer { app.stopPolling() }

        // While hydrating, startPolling() and refreshNow() must not hit the network.
        app.startPolling()
        app.refreshNow()
        XCTAssertTrue(mockNetwork.requestedURLs.isEmpty, "No polling requests may fire while credentials are hydrating")

        // Once hydration completes with a non-empty key, polling starts automatically.
        await app.hydrateCredentialsIfNeeded()
        XCTAssertFalse(session.isHydratingCredentials)
        XCTAssertEqual(app.apiKey, "hydrated-poll-key")
    }

    func testSettingsCoordinatorSaveAndConnectDisablesSaveWhileInFlightAndHandlesFailure() async {
        let defaults = UserDefaults.createMockDefaults()
        let failingStore = ControlledAPIKeyStore(initialValue: "existing-key", shouldSucceedOnWrite: false)
        let session = AccountSessionStore(defaults: defaults, credentialStore: failingStore, hydrateSynchronously: true)
        // A changed key is validated before it is saved, so Torn has to accept it first.
        let network = MockNetworkSession()
        XCTAssertNoThrow(try network.setSuccessResponse(json: SettingsCoordinatorTests.fullAccessKeyInfoJSON()))
        let app = AppState(
            session: network,
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            accountSession: session
        )
        defer { app.stopPolling() }

        let coordinator = SettingsCoordinator(appState: app, preferences: app.preferences)
        coordinator.inputKey = "new-key-abcdef1234"
        XCTAssertTrue(coordinator.canSaveKey)

        let (entered, release) = failingStore.armWriteGate()
        let saveTask = Task {
            await coordinator.saveAndConnect()
        }

        // Wait until the background Keychain write has started.
        let reachedWrite = await Task.detached {
            entered.wait(timeout: .now() + 2.0) == .success
        }.value
        XCTAssertTrue(reachedWrite)

        XCTAssertTrue(app.accountSession.isSavingAPIKey)
        XCTAssertFalse(coordinator.canSaveKey, "Save button must be disabled while Keychain write is in flight")

        release.signal()
        await saveTask.value

        XCTAssertFalse(app.accountSession.isSavingAPIKey)
        XCTAssertEqual(app.apiKey, "existing-key", "Active account must remain unchanged on Keychain save failure")
        XCTAssertNotNil(app.accountSession.persistenceError, "Keychain failure must surface persistenceError")
    }

    // MARK: - Launch Microbenchmark (Sync vs Async @MainActor Cost)

    func testLaunchMicrobenchmarkSyncVsAsyncMainActorDuration() async throws {
        let defaults = UserDefaults.createMockDefaults()
        try seedAllTwelvePersistedBlobs(into: defaults)

        let simulatedKeychainStore = ControlledAPIKeyStore(
            initialValue: "benchmark-key",
            readDelaySeconds: 0.15
        )

        let syncStart = ContinuousClock.now
        let syncSession = AccountSessionStore(
            defaults: defaults,
            credentialStore: simulatedKeychainStore,
            hydrateSynchronously: true
        )
        let syncApp = AppState(
            session: MockNetworkSession(),
            defaults: defaults,
            accountSession: syncSession,
            hydratePersistedStateSynchronously: true
        )
        let syncDuration = syncStart.duration(to: .now)
        syncApp.stopPolling()

        let asyncStart = ContinuousClock.now
        let asyncSession = AccountSessionStore(
            defaults: defaults,
            credentialStore: simulatedKeychainStore,
            hydrateSynchronously: false
        )
        let asyncApp = AppState(
            session: MockNetworkSession(),
            defaults: defaults,
            accountSession: asyncSession,
            hydratePersistedStateSynchronously: false
        )
        let asyncDuration = asyncStart.duration(to: .now)
        defer { asyncApp.stopPolling() }

        await asyncApp.hydrateCredentialsIfNeeded()
        await asyncApp.waitForHydration()

        XCTAssertLessThan(
            asyncDuration,
            syncDuration,
            "Async startup hydration (\(asyncDuration)) must be faster on @MainActor than synchronous startup (\(syncDuration))"
        )
    }

    // MARK: - Fixture Seeding

    private func seedAllTwelvePersistedBlobs(into defaults: UserDefaults) throws {
        let encoder = JSONEncoder()

        let watchlist = [
            WatchlistItem(id: 206, name: "Xanax", lowestPrice: 820_000, lowestPriceQuantity: 10, secondLowestPrice: 825_000, lastUpdated: nil, error: nil, priceThreshold: 800_000),
            WatchlistItem(id: 367, name: "Feathery Hotel Coupon", lowestPrice: 12_500_000, lowestPriceQuantity: 2, secondLowestPrice: 12_600_000, lastUpdated: nil, error: nil, priceThreshold: 12_000_000)
        ]
        defaults.set(try encoder.encode(watchlist), forKey: "watchlist")

        let threads = [
            WatchedThread(id: 16_000_001, title: "Faction War Strategy", notificationsEnabled: true, lastKnownPostCount: 42, lastChecked: Date())
        ]
        defaults.set(try encoder.encode(threads), forKey: "forumWatchedThreads")

        // Intentionally invalid pollingIntervalSeconds (999) to verify clamping to default.
        let forumConfig = ForumWatchConfig(
            factionForumAutoMonitor: true,
            factionForumCategoryId: 1234,
            pollingIntervalSeconds: 999,
            seenFactionThreadIds: Array(1...500),
            seededCategoryId: 1234,
            hasSeededFactionThreads: true
        )
        defaults.set(try encoder.encode(forumConfig), forKey: "forumWatchConfig")

        // Seed more than StakeoutConfig.maxTargets to verify capping parity.
        let targets = (1...(StakeoutConfig.maxTargets + 3)).map { idx in
            StakeoutTarget(id: idx, name: "Target\(idx)")
        }
        defaults.set(try encoder.encode(targets), forKey: "stakeoutTargets")

        let stakeoutConfig = StakeoutConfig(pollingIntervalSeconds: 60, isPaused: true)
        defaults.set(try encoder.encode(stakeoutConfig), forKey: "stakeoutConfig")

        let feedback = AppFeedbackState(
            firstLaunchDate: Date(timeIntervalSince1970: 1_700_000_000),
            hasResponded: false,
            dismissCount: 2,
            lastDismissedDate: Date(timeIntervalSince1970: 1_700_003_600)
        )
        defaults.set(try encoder.encode(feedback), forKey: "appFeedbackState")

        var stocks: [Int: StockMetadata] = [:]
        for stockId in 1...30 {
            stocks[stockId] = StockMetadata(
                id: stockId,
                name: "Stock \(stockId)",
                acronym: "ST\(stockId)",
                currentPrice: Double(stockId) * 12.5
            )
        }
        defaults.set(try encoder.encode(stocks), forKey: "stocksMetadataCache")

        var alertPrefs = AlertPreferences()
        alertPrefs.sound = .glass
        alertPrefs.chainSound = .hero
        defaults.set(try encoder.encode(alertPrefs), forKey: NotificationSettingsStore.alertPreferencesKey)

        let rules = [
            NotificationRule(id: "energy_full", barType: .energy, threshold: 85, enabled: true, soundName: "default")
        ]
        defaults.set(try encoder.encode(rules), forKey: "notificationRules")

        let travelSettings = [
            TravelNotificationSetting(id: "travel_10m", secondsBefore: 600, enabled: true)
        ]
        defaults.set(try encoder.encode(travelSettings), forKey: "travelNotificationSettings")

        // Mixed valid + malformed entry to verify lossy decode parity.
        let validRule = ForeignStockWatchRule(country: .mexico, itemId: 258, itemName: "Jaguar Plushie", minimumQuantity: 5)
        let validRuleJSON = String(data: try encoder.encode(validRule), encoding: .utf8)!
        let mixedRulesJSON = "[\(validRuleJSON), {\"broken\": true}]"
        defaults.set(Data(mixedRulesJSON.utf8), forKey: StoredPreference.foreignStockWatchRules)

        let links = [
            KeyboardShortcut(id: "torn_city", name: "Torn City", url: "https://www.torn.com", keyEquivalent: "t", modifiers: ["command"])
        ]
        defaults.set(try encoder.encode(links), forKey: QuickLinks.storageKey)
    }
}
