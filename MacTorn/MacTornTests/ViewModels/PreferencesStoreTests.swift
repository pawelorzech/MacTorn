import XCTest
@testable import MacTorn

@MainActor
final class PreferencesStoreTests: XCTestCase {

    func testDefaultsOnFreshSuite() {
        let defaults = UserDefaults.createMockDefaults()
        let store = PreferencesStore(defaults: defaults)

        XCTAssertEqual(store.appearanceMode, .system)
        XCTAssertFalse(store.reduceTransparency)
        XCTAssertEqual(store.preferredBrowser, .system)
        XCTAssertEqual(store.boosterCooldownTarget, .boosters)
        XCTAssertTrue(store.menuBarActiveChain)
        XCTAssertFalse(store.menuBarNextEvent)
        XCTAssertEqual(store.menuBarStyle, .compact)
        XCTAssertEqual(store.travelFlightMethod, .standard)
        XCTAssertFalse(store.sentryEnabled)
        XCTAssertFalse(store.liveForeignStocksEnabled)
        XCTAssertFalse(store.npcLootTimersEnabled)
        XCTAssertEqual(store.travelItemCapacity, ForeignStockLimits.defaultCapacity)
        XCTAssertTrue(store.hiddenStatusIconCategories.isEmpty)
        XCTAssertTrue(store.hiddenNextActionCategories.isEmpty)
        XCTAssertEqual(store.foreignStockFilters, ForeignStockFilterPreferences())
    }

    func testRoundTripPersistenceAcrossInstancesForAllManagedKeys() {
        let defaults = UserDefaults.createMockDefaults()
        let store = PreferencesStore(defaults: defaults)

        store.appearanceMode = .dark
        store.reduceTransparency = true
        store.preferredBrowser = .firefox
        store.boosterCooldownTarget = .alcohol
        store.menuBarActiveChain = false
        store.menuBarNextEvent = true
        store.menuBarStyle = .verbose
        store.travelFlightMethod = .airstrip
        store.sentryEnabled = true
        store.liveForeignStocksEnabled = true
        store.npcLootTimersEnabled = true
        store.travelItemCapacity = 25
        store.hiddenStatusIconCategories = [.account, .membership]
        store.hiddenNextActionCategories = [.travel, .energy]
        store.foreignStockFilters = ForeignStockFilterPreferences(
            itemType: .plushiesAndFlowers,
            inStockOnly: true,
            watchedOnly: true,
            fitsTimerWindow: true,
            sort: .profitPerTrip
        )

        let reloaded = PreferencesStore(defaults: defaults)
        XCTAssertEqual(reloaded.appearanceMode, .dark)
        XCTAssertTrue(reloaded.reduceTransparency)
        XCTAssertEqual(reloaded.preferredBrowser, .firefox)
        XCTAssertEqual(reloaded.boosterCooldownTarget, .alcohol)
        XCTAssertFalse(reloaded.menuBarActiveChain)
        XCTAssertTrue(reloaded.menuBarNextEvent)
        XCTAssertEqual(reloaded.menuBarStyle, .verbose)
        XCTAssertEqual(reloaded.travelFlightMethod, .airstrip)
        XCTAssertTrue(reloaded.sentryEnabled)
        XCTAssertTrue(reloaded.liveForeignStocksEnabled)
        XCTAssertTrue(reloaded.npcLootTimersEnabled)
        XCTAssertEqual(reloaded.travelItemCapacity, 25)
        XCTAssertEqual(reloaded.hiddenStatusIconCategories, [.account, .membership])
        XCTAssertEqual(reloaded.hiddenNextActionCategories, [.energy, .travel])
        XCTAssertEqual(
            defaults.stringArray(forKey: StoredPreference.hiddenNextActionCategories),
            ["energy", "travel"]
        )
        XCTAssertEqual(
            reloaded.foreignStockFilters,
            ForeignStockFilterPreferences(
                itemType: .plushiesAndFlowers,
                inStockOnly: true,
                watchedOnly: true,
                fitsTimerWindow: true,
                sort: .profitPerTrip
            )
        )
    }

    func testInvalidStoredRawValuesFallBackToDefaults() {
        let defaults = UserDefaults.createMockDefaults()
        defaults.set("neon-pink", forKey: StoredPreference.appearanceMode)
        defaults.set("Unknown Browser", forKey: StoredPreference.preferredBrowser)
        defaults.set("candy", forKey: StoredPreference.boosterCooldownTarget)
        defaults.set("extra-verbose", forKey: StoredPreference.menuBarStyle)
        defaults.set("Teleport", forKey: StoredPreference.travelFlightMethod)
        defaults.set(["account", "bogusCategory"], forKey: StoredPreference.hiddenStatusIconCategories)
        defaults.set(["energy", "bogusNextAction"], forKey: StoredPreference.hiddenNextActionCategories)

        let store = PreferencesStore(defaults: defaults)
        XCTAssertEqual(store.appearanceMode, .system)
        XCTAssertEqual(store.preferredBrowser, .system)
        XCTAssertEqual(store.boosterCooldownTarget, .boosters)
        XCTAssertEqual(store.menuBarStyle, .compact)
        XCTAssertEqual(store.travelFlightMethod, .standard)
        XCTAssertEqual(store.hiddenStatusIconCategories, [.account])
        XCTAssertEqual(store.hiddenNextActionCategories, [.energy])
    }

    func testTravelFlightMethodPersistsWLTAndBusinessClass() {
        let defaults = UserDefaults.createMockDefaults()
        let store = PreferencesStore(defaults: defaults)

        store.travelFlightMethod = .wlt
        XCTAssertEqual(defaults.string(forKey: StoredPreference.travelFlightMethod), "WLT Private Jet")
        XCTAssertEqual(PreferencesStore(defaults: defaults).travelFlightMethod, .wlt)

        store.travelFlightMethod = .businessClass
        XCTAssertEqual(defaults.string(forKey: StoredPreference.travelFlightMethod), "Business Class")
        XCTAssertEqual(PreferencesStore(defaults: defaults).travelFlightMethod, .businessClass)
    }

    func testTravelItemCapacityClampsOnInitAndMutation() {
        let lowDefaults = UserDefaults.createMockDefaults()
        lowDefaults.set(0, forKey: StoredPreference.travelItemCapacity)
        let lowStore = PreferencesStore(defaults: lowDefaults)
        XCTAssertEqual(lowStore.travelItemCapacity, ForeignStockLimits.minCapacity)

        let highDefaults = UserDefaults.createMockDefaults()
        highDefaults.set(999, forKey: StoredPreference.travelItemCapacity)
        let highStore = PreferencesStore(defaults: highDefaults)
        XCTAssertEqual(highStore.travelItemCapacity, ForeignStockLimits.maxCapacity)

        highStore.travelItemCapacity = -5
        XCTAssertEqual(highStore.travelItemCapacity, ForeignStockLimits.minCapacity)
        XCTAssertEqual(
            highDefaults.integer(forKey: StoredPreference.travelItemCapacity),
            ForeignStockLimits.minCapacity
        )

        highStore.travelItemCapacity = 500
        XCTAssertEqual(highStore.travelItemCapacity, ForeignStockLimits.maxCapacity)
        XCTAssertEqual(
            highDefaults.integer(forKey: StoredPreference.travelItemCapacity),
            ForeignStockLimits.maxCapacity
        )
    }

    func testIsolatedSuitesDoNotLeakAcrossStores() {
        let suiteA = UserDefaults.createMockDefaults()
        let suiteB = UserDefaults.createMockDefaults()

        let storeA = PreferencesStore(defaults: suiteA)
        storeA.appearanceMode = .light
        storeA.travelFlightMethod = .airstrip
        storeA.liveForeignStocksEnabled = true
        storeA.npcLootTimersEnabled = true
        storeA.travelItemCapacity = 24
        storeA.hiddenStatusIconCategories = [.other]
        storeA.hiddenNextActionCategories = [.travel]
        storeA.foreignStockFilters = ForeignStockFilterPreferences(
            itemType: .plushiesAndFlowers,
            inStockOnly: true,
            fitsTimerWindow: true,
            sort: .profitPerTrip
        )

        let storeB = PreferencesStore(defaults: suiteB)
        XCTAssertEqual(storeB.appearanceMode, .system)
        XCTAssertEqual(storeB.travelFlightMethod, .standard)
        XCTAssertFalse(storeB.liveForeignStocksEnabled)
        XCTAssertFalse(storeB.npcLootTimersEnabled)
        XCTAssertEqual(storeB.travelItemCapacity, ForeignStockLimits.defaultCapacity)
        XCTAssertTrue(storeB.hiddenStatusIconCategories.isEmpty)
        XCTAssertTrue(storeB.hiddenNextActionCategories.isEmpty)
        XCTAssertEqual(storeB.foreignStockFilters, ForeignStockFilterPreferences())
    }

    func testMenuBarNextEventToggleWritesOnceAndUpdatesAppStateLiveTimer() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let defaults = WriteCountingUserDefaults(suiteName: "com.mactorn.tests.\(UUID().uuidString)")!
        let preferences = PreferencesStore(defaults: defaults)
        let app = AppState(defaults: defaults, preferences: preferences, time: clock)
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":50,"maximum":150,"fulltime":600},"nerve":{"current":150,"maximum":150},"life":{"current":150,"maximum":150},"happy":{"current":150,"maximum":150}}"#.utf8)
        )
        app.player.lastFetchTime = clock.now
        app.tick()
        XCTAssertFalse(app.liveTimer.isRunning)

        defaults.writeCounts.removeAll()

        // Mutating via PreferencesStore writes UserDefaults once and starts the live timer.
        preferences.menuBarNextEvent = true
        XCTAssertEqual(defaults.writeCounts[StoredPreference.menuBarNextEvent], 1)
        XCTAssertTrue(app.menuBarNextEventEnabled)
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 600))
        XCTAssertTrue(app.liveTimer.isRunning)

        // Setting the same value again performs zero additional writes.
        preferences.menuBarNextEvent = true
        XCTAssertEqual(defaults.writeCounts[StoredPreference.menuBarNextEvent], 1)

        // Mutating via AppState pass-through also writes once and stops the live timer.
        app.menuBarNextEventEnabled = false
        XCTAssertEqual(defaults.writeCounts[StoredPreference.menuBarNextEvent], 2)
        XCTAssertFalse(preferences.menuBarNextEvent)
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        XCTAssertFalse(app.liveTimer.isRunning)
    }

    func testMenuBarActiveChainToggleWritesOnceAndUpdatesAppStateLiveTimer() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let defaults = WriteCountingUserDefaults(suiteName: "com.mactorn.tests.\(UUID().uuidString)")!
        let preferences = PreferencesStore(defaults: defaults)
        let app = AppState(defaults: defaults, preferences: preferences, time: clock)
        defer { app.liveTimer.stop() }
        app.alertPreferences.chainExpiringEnabled = false
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        app.faction.basic = FactionData(
            chain: FactionChain(current: 42, max: 100, timeout: 1120, cooldown: 0)
        )
        app.manageLiveTimer()
        XCTAssertEqual(app.player.menuBarDisplay, .activeChain(current: 42, maximum: 100, seconds: 120))
        XCTAssertTrue(app.liveTimer.isRunning)

        defaults.writeCounts.removeAll()

        // Mutating via PreferencesStore writes UserDefaults once and stops the live timer.
        preferences.menuBarActiveChain = false
        XCTAssertEqual(defaults.writeCounts[StoredPreference.menuBarActiveChain], 1)
        XCTAssertFalse(app.menuBarActiveChainEnabled)
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        XCTAssertFalse(app.liveTimer.isRunning)

        // Setting the same value again performs zero additional writes.
        preferences.menuBarActiveChain = false
        XCTAssertEqual(defaults.writeCounts[StoredPreference.menuBarActiveChain], 1)

        // Mutating via AppState pass-through also writes once and restarts the live timer.
        app.menuBarActiveChainEnabled = true
        XCTAssertEqual(defaults.writeCounts[StoredPreference.menuBarActiveChain], 2)
        XCTAssertTrue(preferences.menuBarActiveChain)
        XCTAssertEqual(app.player.menuBarDisplay, .activeChain(current: 42, maximum: 100, seconds: 120))
        XCTAssertTrue(app.liveTimer.isRunning)
    }

    func testHiddenNextActionCategoriesWritesOnceAndUpdatesLiveTimerAndVersion() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let defaults = WriteCountingUserDefaults(suiteName: "com.mactorn.tests.\(UUID().uuidString)")!
        let preferences = PreferencesStore(defaults: defaults)
        preferences.menuBarNextEvent = true
        let app = AppState(defaults: defaults, preferences: preferences, time: clock)
        defer { app.liveTimer.stop() }
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":50,"maximum":150,"fulltime":600},"nerve":{"current":150,"maximum":150},"life":{"current":150,"maximum":150},"happy":{"current":150,"maximum":150}}"#.utf8)
        )
        app.player.lastFetchTime = clock.now
        app.manageLiveTimer()
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 600))
        XCTAssertTrue(app.liveTimer.isRunning)

        let initialVersion = app.liveNextAction.hiddenNextActionCategoriesVersion
        defaults.writeCounts.removeAll()

        // Mutating via PreferencesStore writes sorted raw values once, bumps version, and updates the live timer.
        preferences.hiddenNextActionCategories = [.travel, .energy]
        XCTAssertEqual(defaults.writeCounts[StoredPreference.hiddenNextActionCategories], 1)
        XCTAssertEqual(
            defaults.stringArray(forKey: StoredPreference.hiddenNextActionCategories),
            ["energy", "travel"]
        )
        XCTAssertEqual(app.hiddenNextActionCategories, [.energy, .travel])
        XCTAssertEqual(app.liveNextAction.hiddenNextActionCategoriesVersion, initialVersion &+ 1)
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        XCTAssertFalse(app.liveTimer.isRunning)

        // Setting the same value again performs zero additional writes or version bumps.
        preferences.hiddenNextActionCategories = [.energy, .travel]
        XCTAssertEqual(defaults.writeCounts[StoredPreference.hiddenNextActionCategories], 1)
        XCTAssertEqual(app.liveNextAction.hiddenNextActionCategoriesVersion, initialVersion &+ 1)

        // Mutating via AppState pass-through also writes once, bumps version, and restarts the live timer.
        app.hiddenNextActionCategories = []
        XCTAssertEqual(defaults.writeCounts[StoredPreference.hiddenNextActionCategories], 2)
        XCTAssertTrue(preferences.hiddenNextActionCategories.isEmpty)
        XCTAssertEqual(app.liveNextAction.hiddenNextActionCategoriesVersion, initialVersion &+ 2)
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 600))
        XCTAssertTrue(app.liveTimer.isRunning)
    }

    func testBrowserManagerAndSentryManagerRespectInjectedDefaults() {
        let defaults = UserDefaults.createMockDefaults()
        let preferences = PreferencesStore(defaults: defaults)
        let browserManager = BrowserManager(defaults: defaults)

        XCTAssertEqual(browserManager.preferredBrowser(), .system)
        preferences.preferredBrowser = .safari
        XCTAssertEqual(browserManager.preferredBrowser(), .safari)

        XCTAssertFalse(SentryManager.isEnabled(in: defaults))
        preferences.sentryEnabled = true
        XCTAssertTrue(SentryManager.isEnabled(in: defaults))

        XCTAssertFalse(SentryManager.hasRecordedPromptDecision(in: defaults))
        SentryManager.recordPromptDecision(in: defaults)
        XCTAssertTrue(defaults.bool(forKey: SentryManager.promptDecisionRecordedKey))
        XCTAssertTrue(SentryManager.hasRecordedPromptDecision(in: defaults))
    }

    func testSentryLegacyPromptVersionMigratesToLastingDecision() {
        let defaults = UserDefaults.createMockDefaults()
        defaults.set("1.0.0", forKey: SentryManager.legacyPromptShownVersionKey)

        XCTAssertFalse(defaults.bool(forKey: SentryManager.promptDecisionRecordedKey))
        XCTAssertTrue(SentryManager.hasRecordedPromptDecision(in: defaults))
        XCTAssertTrue(defaults.bool(forKey: SentryManager.promptDecisionRecordedKey))
        XCTAssertFalse(SentryManager.shouldShowPrompt(
            isEnabled: false,
            hasRecordedDecision: SentryManager.hasRecordedPromptDecision(in: defaults),
            isIsolated: false,
            hasLoadedLiveData: true,
            isDeferringForOnboarding: false
        ))

        let blankDefaults = UserDefaults.createMockDefaults()
        blankDefaults.set("", forKey: SentryManager.legacyPromptShownVersionKey)
        XCTAssertFalse(SentryManager.hasRecordedPromptDecision(in: blankDefaults))
        XCTAssertFalse(blankDefaults.bool(forKey: SentryManager.promptDecisionRecordedKey))
    }

    func testSettingsCoordinatorSentryOptOutSuppressesFuturePrompts() {
        let defaults = UserDefaults.createMockDefaults()
        let preferences = PreferencesStore(defaults: defaults)
        let appState = AppState(defaults: defaults, preferences: preferences, time: MutableTimeSource())
        let coordinator = SettingsCoordinator(appState: appState, preferences: preferences)

        XCTAssertFalse(SentryManager.hasRecordedPromptDecision(in: defaults))

        coordinator.sentryEnabled = true
        XCTAssertTrue(preferences.sentryEnabled)
        XCTAssertTrue(SentryManager.hasRecordedPromptDecision(in: defaults))

        coordinator.sentryEnabled = false
        XCTAssertFalse(preferences.sentryEnabled)
        XCTAssertTrue(SentryManager.hasRecordedPromptDecision(in: defaults))
        XCTAssertFalse(SentryManager.shouldShowPrompt(
            isEnabled: SentryManager.isEnabled(in: defaults),
            hasRecordedDecision: SentryManager.hasRecordedPromptDecision(in: defaults),
            isIsolated: false,
            hasLoadedLiveData: true,
            isDeferringForOnboarding: false
        ))

        // Direct opt-out also records a lasting decision even when crash reporting is already off.
        let directDefaults = UserDefaults.createMockDefaults()
        let directPreferences = PreferencesStore(defaults: directDefaults)
        let directAppState = AppState(defaults: directDefaults, preferences: directPreferences, time: MutableTimeSource())
        let directCoordinator = SettingsCoordinator(appState: directAppState, preferences: directPreferences)
        directCoordinator.sentryEnabled = false
        XCTAssertTrue(SentryManager.hasRecordedPromptDecision(in: directDefaults))
        XCTAssertFalse(SentryManager.shouldShowPrompt(
            isEnabled: SentryManager.isEnabled(in: directDefaults),
            hasRecordedDecision: SentryManager.hasRecordedPromptDecision(in: directDefaults),
            isIsolated: false,
            hasLoadedLiveData: true,
            isDeferringForOnboarding: false
        ))
    }

    func testTransparencyPolicyEffectiveCombinations() {
        XCTAssertFalse(TransparencyPolicy.effective(system: false, userOverride: false))
        XCTAssertTrue(TransparencyPolicy.effective(system: true, userOverride: false))
        XCTAssertTrue(TransparencyPolicy.effective(system: false, userOverride: true))
        XCTAssertTrue(TransparencyPolicy.effective(system: true, userOverride: true))
    }

    func testAlertPreferencesCooldownAndReleaseLeadTimeDefaultsValidationAndDecoding() throws {
        let fresh = AlertPreferences()
        XCTAssertEqual(fresh.drugReadyLeadSeconds, 0)
        XCTAssertEqual(fresh.medicalReadyLeadSeconds, 0)
        XCTAssertEqual(fresh.boosterReadyLeadSeconds, 0)
        XCTAssertEqual(fresh.releasedLeadSeconds, 0)
        XCTAssertFalse(fresh.hasAnyCooldownOrReleaseAdvanceAlertEnabled)

        // Legacy persisted blobs without the new fields decode safely to 0 (off).
        let legacy = Data(#"{"masterEnabled":true,"drugReadyEnabled":false,"releasedEnabled":true}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(AlertPreferences.self, from: legacy)
        XCTAssertFalse(decodedLegacy.drugReadyEnabled)
        XCTAssertTrue(decodedLegacy.releasedEnabled)
        XCTAssertEqual(decodedLegacy.drugReadyLeadSeconds, 0)
        XCTAssertEqual(decodedLegacy.medicalReadyLeadSeconds, 0)
        XCTAssertEqual(decodedLegacy.boosterReadyLeadSeconds, 0)
        XCTAssertEqual(decodedLegacy.releasedLeadSeconds, 0)

        // Unknown or out-of-range persisted values fall back to 0 (off).
        let invalid = Data(
            #"{"drugReadyLeadSeconds":45,"medicalReadyLeadSeconds":-60,"boosterReadyLeadSeconds":999,"releasedLeadSeconds":600}"#.utf8
        )
        let decodedInvalid = try JSONDecoder().decode(AlertPreferences.self, from: invalid)
        XCTAssertEqual(decodedInvalid.drugReadyLeadSeconds, 0)
        XCTAssertEqual(decodedInvalid.medicalReadyLeadSeconds, 0)
        XCTAssertEqual(decodedInvalid.boosterReadyLeadSeconds, 0)
        XCTAssertEqual(decodedInvalid.releasedLeadSeconds, 0)

        // Valid presets round-trip cleanly.
        var configured = AlertPreferences()
        configured.drugReadyLeadSeconds = 120
        configured.medicalReadyLeadSeconds = 60
        configured.boosterReadyLeadSeconds = 600
        configured.releasedLeadSeconds = 30
        XCTAssertTrue(configured.hasAnyCooldownOrReleaseAdvanceAlertEnabled)

        let encoded = try JSONEncoder().encode(configured)
        let roundTripped = try JSONDecoder().decode(AlertPreferences.self, from: encoded)
        XCTAssertEqual(roundTripped.drugReadyLeadSeconds, 120)
        XCTAssertEqual(roundTripped.medicalReadyLeadSeconds, 60)
        XCTAssertEqual(roundTripped.boosterReadyLeadSeconds, 600)
        XCTAssertEqual(roundTripped.releasedLeadSeconds, 30)

        // In-memory invalid assignments also validate through effective accessors.
        configured.drugReadyLeadSeconds = 180
        configured.releasedLeadSeconds = 90
        XCTAssertEqual(configured.effectiveDrugReadyLeadSeconds, 0)
        XCTAssertEqual(configured.effectiveReleasedLeadSeconds, 0)

        XCTAssertEqual(AlertPreferences.leadTimeShortLabel(0), "Off")
        XCTAssertEqual(AlertPreferences.leadTimeShortLabel(30), "30s")
        XCTAssertEqual(AlertPreferences.leadTimeShortLabel(60), "1m")
        XCTAssertEqual(AlertPreferences.leadTimeShortLabel(600), "10m")
        XCTAssertEqual(AlertPreferences.leadTimeSpokenLabel(30), "30 seconds")
        XCTAssertEqual(AlertPreferences.leadTimeSpokenLabel(60), "1 minute")
        XCTAssertEqual(AlertPreferences.leadTimeSpokenLabel(120), "2 minutes")
    }

    func testForeignStockFilterPreferencesTolerantDecodingFallsBackCleanly() throws {
        let empty = try JSONDecoder().decode(ForeignStockFilterPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, ForeignStockFilterPreferences())

        let partial = try JSONDecoder().decode(
            ForeignStockFilterPreferences.self,
            from: Data(#"{"inStockOnly":true,"sort":"Profit / trip"}"#.utf8)
        )
        XCTAssertEqual(partial.itemType, .all)
        XCTAssertTrue(partial.inStockOnly)
        XCTAssertFalse(partial.watchedOnly)
        XCTAssertFalse(partial.fitsTimerWindow)
        XCTAssertEqual(partial.sort, .profitPerTrip)

        let unknownEnums = try JSONDecoder().decode(
            ForeignStockFilterPreferences.self,
            from: Data(#"{"itemType":"FutureCategory","inStockOnly":true,"watchedOnly":true,"fitsTimerWindow":true,"sort":"UnknownSort"}"#.utf8)
        )
        XCTAssertEqual(unknownEnums.itemType, .all)
        XCTAssertTrue(unknownEnums.inStockOnly)
        XCTAssertTrue(unknownEnums.watchedOnly)
        XCTAssertTrue(unknownEnums.fitsTimerWindow)
        XCTAssertEqual(unknownEnums.sort, .profitPerHour)

        let wrongTypes = try JSONDecoder().decode(
            ForeignStockFilterPreferences.self,
            from: Data(#"{"itemType":42,"inStockOnly":"yes","watchedOnly":true,"fitsTimerWindow":1,"sort":false}"#.utf8)
        )
        XCTAssertEqual(wrongTypes.itemType, .all)
        XCTAssertFalse(wrongTypes.inStockOnly)
        XCTAssertTrue(wrongTypes.watchedOnly)
        XCTAssertFalse(wrongTypes.fitsTimerWindow)
        XCTAssertEqual(wrongTypes.sort, .profitPerHour)

        let corruptDefaults = UserDefaults.createMockDefaults()
        corruptDefaults.set(Data("not-valid-json".utf8), forKey: StoredPreference.foreignStockFilterPreferences)
        let store = PreferencesStore(defaults: corruptDefaults)
        XCTAssertEqual(store.foreignStockFilters, ForeignStockFilterPreferences())
    }

    func testForeignStockFiltersWritesOncePerChangeAndSkipsNoOpWrites() {
        let defaults = WriteCountingUserDefaults(suiteName: "com.mactorn.tests.\(UUID().uuidString)")!
        let store = PreferencesStore(defaults: defaults)
        defaults.writeCounts.removeAll()

        let updated = ForeignStockFilterPreferences(
            itemType: .plushiesAndFlowers,
            inStockOnly: true,
            watchedOnly: false,
            fitsTimerWindow: true,
            sort: .profitPerTrip
        )
        store.foreignStockFilters = updated
        XCTAssertEqual(defaults.writeCounts[StoredPreference.foreignStockFilterPreferences], 1)

        // Assigning the same value performs zero additional UserDefaults writes.
        store.foreignStockFilters = updated
        XCTAssertEqual(defaults.writeCounts[StoredPreference.foreignStockFilterPreferences], 1)
    }
}

private final class WriteCountingUserDefaults: UserDefaults {
    var writeCounts: [String: Int] = [:]

    override func set(_ value: Any?, forKey defaultName: String) {
        writeCounts[defaultName, default: 0] += 1
        super.set(value, forKey: defaultName)
    }
}
