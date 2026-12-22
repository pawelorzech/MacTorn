import Observation
import XCTest
@testable import MacTorn

/// The menu bar shows the soonest Next Action event only when the user opted in and nothing
/// higher in the priority list (travel, hospital, jail, cooldown) is active.
final class MenuBarNextEventTests: XCTestCase {

    @MainActor
    private func makeApp(optedIn: Bool, clock: MutableTimeSource) throws -> AppState {
        let defaults = UserDefaults.createMockDefaults()
        defaults.set(optedIn, forKey: StoredPreference.menuBarNextEvent)
        let app = AppState(defaults: defaults, time: clock)
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":50,"maximum":150,"fulltime":600},"nerve":{"current":150,"maximum":150},"life":{"current":150,"maximum":150},"happy":{"current":150,"maximum":150}}"#.utf8))
        app.player.lastFetchTime = clock.now
        return app
    }

    @MainActor
    func testOffByDefaultKeepsTheIcon() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = try makeApp(optedIn: false, clock: clock)
        app.tick()
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
    }

    @MainActor
    func testOptedInShowsTheSoonestEventAndCountsDown() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = try makeApp(optedIn: true, clock: clock)
        app.tick()
        guard case .nextEvent(let category, let seconds) = app.player.menuBarDisplay else {
            return XCTFail("expected .nextEvent, got \(app.player.menuBarDisplay)")
        }
        XCTAssertEqual(category, .energy)
        XCTAssertEqual(seconds, 600)
        clock.advance(60)
        app.tick()
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 540))
        app.liveTimer.stop()
    }

    @MainActor
    func testAnActiveCooldownOutranksTheNextEvent() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = try makeApp(optedIn: true, clock: clock)
        app.player.cooldownEnds = CooldownEnds(drugEndsAt: 1100, boosterEndsAt: 0, medicalEndsAt: 0)
        app.tick()
        XCTAssertEqual(app.player.menuBarDisplay, .cooldown(kind: .drug, seconds: 100))
        app.liveTimer.stop()
    }

    @MainActor
    func testPropertyRentStaysInNextUpButOutOfMenuBarAndWidgets() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = try makeApp(optedIn: true, clock: clock)
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":150,"maximum":150},"nerve":{"current":150,"maximum":150},"life":{"current":150,"maximum":150},"happy":{"current":150,"maximum":150}}"#.utf8))
        app.player.propertiesData = [
            PropertyInfo(id: 1, propertyType: "Private Island", status: "Rented from Alice", rented: true, rentDaysLeft: 1)
        ]
        app.tick()

        XCTAssertTrue(app.nextEvents(now: clock.now).contains { $0.category == .propertyRent })
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        let widget = try XCTUnwrap(app.makeWidgetSnapshot())
        XCTAssertFalse(widget.events.contains { $0.title.hasPrefix("Property rent") })
        app.liveTimer.stop()
    }

    @MainActor
    func testHiddenCategoriesAreNotShown() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = try makeApp(optedIn: true, clock: clock)
        app.hiddenNextActionCategories = [.energy]
        app.tick()
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
    }

    @MainActor
    func testDistantNextEventQuantizesToWholeMinutesAndFormatsCoarsely() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let defaults = UserDefaults.createMockDefaults()
        defaults.set(true, forKey: StoredPreference.menuBarNextEvent)
        let app = AppState(defaults: defaults, time: clock)
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":50,"maximum":150,"fulltime":8159},"nerve":{"current":150,"maximum":150},"life":{"current":150,"maximum":150},"happy":{"current":150,"maximum":150}}"#.utf8)
        )
        app.player.lastFetchTime = clock.now

        app.tick()
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 8100))
        XCTAssertEqual(MenuBarLabel.formatNextEventTime(8100), "2h 15m")
        XCTAssertEqual(MenuBarLabel.formatNextEventTime(183_600), "2d 3h")
        XCTAssertEqual(MenuBarLabel.formatNextEventTime(3599), "59:59")
        XCTAssertEqual(MenuBarLabel.formatNextEventTime(0), "0:00")
        XCTAssertEqual(
            app.player.menuBarDisplay.accessibilityDescription,
            "Energy full in 2 hours 15 minutes"
        )

        // Intermediate seconds inside the same minute bucket must not mutate menuBarDisplay.
        for _ in 1...59 {
            clock.advance(1)
            app.tick()
            XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 8100))
        }

        // Crossing into the next minute bucket updates to 2h 14m (8040s).
        clock.advance(1)
        app.tick()
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 8040))
    }

    @MainActor
    func testSteadyStateTicksPerformZeroUserDefaultsReadsAndZeroScheduleRebuilds() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let defaults = CountingUserDefaults(suiteName: "com.mactorn.tests.\(UUID().uuidString)")!
        defaults.set(true, forKey: StoredPreference.menuBarNextEvent)
        let app = AppState(defaults: defaults, time: clock)
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":50,"maximum":150,"fulltime":7200},"nerve":{"current":150,"maximum":150},"life":{"current":150,"maximum":150},"happy":{"current":150,"maximum":150}}"#.utf8)
        )
        app.player.lastFetchTime = clock.now

        // First call populates the cached schedule once.
        app.manageLiveTimer()
        XCTAssertEqual(app.nextActionScheduleBuildCount, 1)
        XCTAssertEqual(app.liveTimer.interval, AppState.coarseLiveTimerInterval)

        defaults.readCount = 0

        for _ in 0..<60 {
            clock.advance(1)
            app.tick()
        }
        app.manageLiveTimer()

        XCTAssertEqual(defaults.readCount, 0, "steady-state ticks must perform zero UserDefaults reads")
        XCTAssertEqual(app.nextActionScheduleBuildCount, 1, "steady-state ticks must reuse cached sorted deadlines")
        app.liveTimer.stop()
    }

    @MainActor
    func testPreferenceAndScheduleMutationsInvalidateCacheAndUpdateMenuBarImmediately() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = try makeApp(optedIn: false, clock: clock)
        app.tick()
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        XCTAssertFalse(app.liveTimer.isRunning)

        // Enabling menuBarNextEventEnabled immediately updates display and starts the timer.
        app.menuBarNextEventEnabled = true
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 600))
        XCTAssertTrue(app.liveTimer.isRunning)
        XCTAssertEqual(app.nextActionScheduleBuildCount, 1)

        // Hiding the active category invalidates the schedule cache and updates the menu bar immediately.
        app.hiddenNextActionCategories = [.energy]
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        XCTAssertFalse(app.liveTimer.isRunning)
        XCTAssertEqual(app.nextActionScheduleBuildCount, 2)

        // Unhiding restores the event immediately.
        app.hiddenNextActionCategories = []
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 600))
        XCTAssertTrue(app.liveTimer.isRunning)
        XCTAssertEqual(app.nextActionScheduleBuildCount, 3)

        // Changing serverClock invalidates cached deadlines.
        app.player.serverClock = ServerClock(offset: 120)
        app.tick()
        XCTAssertEqual(app.nextActionScheduleBuildCount, 4)

        // Updating chain thresholds keeps cachedEnabledChainThresholds in sync.
        app.updateChainThreshold(id: "chain_120s", enabled: true)
        app.updateChainThreshold(id: "chain_60s", enabled: false)
        XCTAssertEqual(app.cachedEnabledChainThresholds.map(\.secondsRemaining), [120])

        // Toggling menuBarNextEventEnabled off immediately clears the display and stops the timer.
        app.menuBarNextEventEnabled = false
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        XCTAssertFalse(app.liveTimer.isRunning)
    }

    @MainActor
    func testUnreadBadgeFormattingAndVoiceOverAccessibilityText() {
        XCTAssertNil(MenuBarLabel.formatUnreadBadge(messages: 0, events: 0))
        XCTAssertNil(MenuBarLabel.formatUnreadBadge(messages: -2, events: -1))
        XCTAssertEqual(MenuBarLabel.formatUnreadBadge(messages: 1, events: 0), "•1")
        XCTAssertEqual(MenuBarLabel.formatUnreadBadge(messages: 1, events: 2), "•3")
        XCTAssertEqual(MenuBarLabel.formatUnreadBadge(messages: 60, events: 50), "•99+")
        XCTAssertEqual(MenuBarLabel.formatUnreadBadge(messages: Int.max, events: 1), "•99+")

        let base = "Drug cooldown, 14 minutes remaining"
        XCTAssertEqual(
            MenuBarLabel.accessibilityText(base: base, unreadMessages: 0, unreadEvents: 0, showBadge: true),
            base
        )
        XCTAssertEqual(
            MenuBarLabel.accessibilityText(base: base, unreadMessages: 2, unreadEvents: 3, showBadge: false),
            base
        )
        XCTAssertEqual(
            MenuBarLabel.accessibilityText(base: base, unreadMessages: 1, unreadEvents: 0, showBadge: true),
            "\(base), 1 unread message"
        )
        XCTAssertEqual(
            MenuBarLabel.accessibilityText(base: base, unreadMessages: 0, unreadEvents: 3, showBadge: true),
            "\(base), 3 unread events"
        )
        XCTAssertEqual(
            MenuBarLabel.accessibilityText(base: base, unreadMessages: 2, unreadEvents: 1, showBadge: true),
            "\(base), 2 unread messages, 1 unread event"
        )
    }

    @MainActor
    func testIdenticalConsecutivePollsProduceZeroVersionBumpsAndZeroScheduleRebuilds() async throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let session = PollBatchRoutingSession()
        session.factionJSON = [
            "name": "Steady Faction",
            "ID": 42,
            "respect": 5000,
            "chain": ["current": 15, "max": 100, "timeout": 120, "cooldown": 0, "end": 1_700_000_120]
        ]

        let defaults = UserDefaults.createMockDefaults()
        defaults.set(false, forKey: StoredPreference.menuBarActiveChain)
        defaults.set(true, forKey: StoredPreference.menuBarNextEvent)
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock
        )
        defer { app.stopPolling(); app.liveTimer.stop() }
        app.apiKey = "valid_key"
        app.requester.testKeyInfo = TornKeyInfo.testFixture()

        func makePayload(serverTime: Int) -> UserSnapshotPayload {
            UserSnapshotPayload(
                snapshot: TornResponse(
                    name: "SteadyPlayer",
                    playerId: 123,
                    energy: Bar(current: 150, maximum: 150, fulltime: 0),
                    nerve: Bar(current: 50, maximum: 50, fulltime: 0),
                    life: Bar(current: 5000, maximum: 5000, fulltime: 0),
                    happy: Bar(current: 5000, maximum: 5000, fulltime: 0),
                    cooldowns: Cooldowns(drug: 0, medical: 0, booster: 0),
                    travel: Travel(destination: "Torn", timestamp: 0, departed: 0, timeLeft: 0),
                    status: Status(description: "Okay", details: nil, state: "Okay", until: 0),
                    events: nil,
                    serverTimestamp: serverTime,
                    legacyTimestamp: nil
                ),
                money: MoneyData(cash: 1_000_000, vault: 500_000, points: 25, tokens: 0, cayman: 0, cityBankAmount: 0, cityBankTimeLeft: nil),
                battleStats: BattleStats(strength: 1000, defense: 1000, speed: 1000, dexterity: 1000),
                recentAttacks: [
                    AttackResult(
                        code: nil, timestampStarted: 1_699_999_000, timestampEnded: 1_699_999_010,
                        attackerId: 123, attackerName: "SteadyPlayer", defenderId: 456, defenderName: "Target",
                        result: "Attacked", respect: 2.1
                    )
                ],
                properties: [PropertyInfo(id: 1, propertyType: "Private Island", status: "Owned by you", cost: 500_000_000, marketprice: 450_000_000, happy: 5025, rented: false, rentDaysLeft: nil)],
                stocks: [StockHolding(stockId: 1, totalShares: 1000, transactions: [StockTransaction(shares: 1000, boughtPrice: 500, timeBought: 1_699_000_000)])]
            )
        }

        let v2Payload = UserV2Payload(
            organizedCrime: .replace(OrganizedCrime2(id: 7, name: "Vault Job", readyAt: 1_700_003_600)),
            refills: .replace(Refills(energy: true, nerve: true, token: true)),
            education: .replace(EducationStatus(complete: [1, 2], current: CurrentEducation(id: 3, until: 1_700_007_200))),
            bounties: .replace([]),
            bountiesTimestamp: 1_700_000_000,
            bountiesDelay: 60,
            notifications: .replace(TornNotifications(messages: 0, events: 0, awards: 0, competition: 0)),
            malformedSelections: []
        )

        // Poll 1 populates all stores and builds the schedule.
        app.publishSnapshot(makePayload(serverTime: 1_700_000_000), receivedAt: clock.now)
        app.applyUserV2Payload(v2Payload)
        await app.fetchFactionData()

        let playerVersionAfterPoll1 = app.player.nextActionInputsVersion
        let factionVersionAfterPoll1 = app.faction.chainInputsVersion
        let buildCountAfterPoll1 = app.nextActionScheduleBuildCount
        XCTAssertGreaterThan(buildCountAfterPoll1, 0)

        // Advance time by 30s; per-poll timestamps advance while all player/v2/faction values stay identical.
        clock.advance(30)
        session.factionJSON = [
            "name": "Steady Faction",
            "ID": 42,
            "respect": 5000,
            "chain": ["current": 15, "max": 100, "timeout": 90, "cooldown": 0, "end": 1_700_000_120]
        ]

        let unchangedFieldMutated = LockedFlag()
        withObservationTracking {
            _ = app.player.data
            _ = app.player.moneyData
            _ = app.player.battleStats
            _ = app.player.recentAttacks
            _ = app.player.propertiesData
            _ = app.player.stocksData
            _ = app.player.organizedCrime
            _ = app.player.education
            _ = app.player.refills
            _ = app.player.notificationCounts
            _ = app.player.unreadMessages
            _ = app.faction.basic
        } onChange: {
            unchangedFieldMutated.set()
        }

        // Poll 2 runs the identical state through all three poll handlers.
        app.publishSnapshot(makePayload(serverTime: 1_700_000_030), receivedAt: clock.now)
        app.applyUserV2Payload(v2Payload)
        await app.fetchFactionData()

        XCTAssertFalse(unchangedFieldMutated.value, "identical consecutive polls must not mutate unchanged observable store properties")
        XCTAssertEqual(app.player.nextActionInputsVersion, playerVersionAfterPoll1, "unchanged poll must not bump nextActionInputsVersion")
        XCTAssertEqual(app.faction.chainInputsVersion, factionVersionAfterPoll1, "unchanged poll must not bump chainInputsVersion")
        XCTAssertEqual(app.nextActionScheduleBuildCount, buildCountAfterPoll1, "unchanged poll must trigger zero schedule rebuilds")
        XCTAssertEqual(app.player.lastFetchTime, clock.now, "lastFetchTime must still update for staleness and widgets")
        XCTAssertEqual(app.player.lastUpdated, clock.now, "lastUpdated must still update for footer display")
    }

    @MainActor
    func testBatchedFetchDataCoalescesUserV2AndFactionChangesIntoSingleScheduleRebuild() async throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let session = PollBatchRoutingSession()
        session.userFastJSON = [
            "name": "BatchPlayer",
            "player_id": 123,
            "server_time": 1_700_000_000,
            "energy": ["current": 100, "maximum": 150, "fulltime": 3600],
            "nerve": ["current": 50, "maximum": 50, "fulltime": 0],
            "life": ["current": 5000, "maximum": 5000, "fulltime": 0],
            "happy": ["current": 5000, "maximum": 5000, "fulltime": 0],
            "cooldowns": ["drug": 0, "medical": 0, "booster": 0],
            "travel": ["destination": "Torn", "timestamp": 0, "departed": 0, "time_left": 0],
            "status": ["description": "Okay", "state": "Okay", "until": 0]
        ]
        session.userV2JSON = [
            "organizedCrime": ["id": 1, "name": "Job A", "ready_at": 1_700_005_000],
            "refills": ["energy": true, "nerve": true, "token": true],
            "education": ["complete": [1], "current": ["id": 2, "until": 1_700_006_000]],
            "bounties": [],
            "notifications": ["messages": 0, "events": 0, "awards": 0, "competition": 0]
        ]
        session.factionJSON = [
            "name": "Batch Faction",
            "ID": 42,
            "respect": 5000,
            "chain": ["current": 10, "max": 100, "timeout": 200, "cooldown": 0, "end": 1_700_000_200]
        ]

        let defaults = UserDefaults.createMockDefaults()
        defaults.set(false, forKey: StoredPreference.menuBarActiveChain)
        defaults.set(true, forKey: StoredPreference.menuBarNextEvent)
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock
        )
        defer { app.stopPolling(); app.liveTimer.stop() }
        app.apiKey = "valid_key"
        app.requester.testKeyInfo = TornKeyInfo.testFixture()

        // One fetchData() cycle rebuilds twice: once right away for the snapshot, so the menu bar does not wait
        // for slower reads, and once for all the secondary reads (v2, faction, ...) together.
        XCTAssertTrue(app.fetchData())
        let poll1Done = await eventually {
            app.player.data != nil
                && app.player.organizedCrime?.id == 1
                && app.faction.basic?.chain.current == 10
                && app.nextActionScheduleBuildCount >= 2
        }
        XCTAssertTrue(poll1Done)
        XCTAssertEqual(app.nextActionScheduleBuildCount, 2, "first cycle: one rebuild for the snapshot, one shared by the secondary reads")

        // Poll 2: user, v2, and faction schedule inputs ALL change together -> the same two rebuilds.
        clock.advance(30)
        session.userFastJSON["server_time"] = 1_700_000_030
        session.userFastJSON["energy"] = ["current": 110, "maximum": 150, "fulltime": 3000]
        session.userV2JSON["organizedCrime"] = ["id": 2, "name": "Job B", "ready_at": 1_700_008_000]
        session.userV2JSON["education"] = ["complete": [1, 2], "current": ["id": 3, "until": 1_700_009_000]]
        session.factionJSON["chain"] = ["current": 11, "max": 100, "timeout": 290, "cooldown": 0, "end": 1_700_000_320]

        XCTAssertTrue(app.fetchData())
        let poll2Done = await eventually {
            app.player.organizedCrime?.id == 2
                && app.faction.basic?.chain.current == 11
                && app.nextActionScheduleBuildCount >= 4
        }
        XCTAssertTrue(poll2Done)
        XCTAssertEqual(app.nextActionScheduleBuildCount, 4, "changed cycle: one rebuild for the snapshot, one shared by the secondary reads")

        // Standalone applyUserV2Payload outside fetchData() still updates immediately.
        let standaloneV2 = UserV2Payload(
            organizedCrime: .replace(OrganizedCrime2(id: 3, name: "Job C", readyAt: 1_700_009_500)),
            refills: .unchanged,
            education: .unchanged,
            bounties: .unchanged,
            bountiesTimestamp: nil,
            bountiesDelay: nil,
            notifications: .unchanged,
            malformedSelections: []
        )
        app.applyUserV2Payload(standaloneV2)
        XCTAssertEqual(app.nextActionScheduleBuildCount, 5, "standalone handler calls outside fetchData() must update immediately")
    }

    @MainActor
    func testEqualityGuardsSuppressDuplicateWritesWhileRealScheduleMutationsStillRebuild() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let app = try makeApp(optedIn: true, clock: clock)
        app.menuBarActiveChainEnabled = false
        defer { app.liveTimer.stop() }
        app.manageLiveTimer()

        let initialPlayerVersion = app.player.nextActionInputsVersion
        let initialFactionVersion = app.faction.chainInputsVersion
        let initialBuildCount = app.nextActionScheduleBuildCount

        // Re-assigning identical values directly on stores must not bump versions or rebuild.
        let existingData = app.player.data
        app.player.data = existingData
        let oc = OrganizedCrime2(id: 9, name: "Heist", readyAt: 1_700_001_000)
        app.player.organizedCrime = oc
        let versionAfterOC = app.player.nextActionInputsVersion
        XCTAssertEqual(versionAfterOC, initialPlayerVersion &+ 1)

        // Writing the exact same OC again is suppressed by the didSet equality guard.
        app.player.organizedCrime = oc
        XCTAssertEqual(app.player.nextActionInputsVersion, versionAfterOC)

        let chainFaction = FactionData(
            name: "Guild",
            factionId: 42,
            respect: 1000,
            chain: FactionChain(current: 5, max: 100, timeout: 1_700_000_300, cooldown: 0, end: 1_700_000_300)
        )
        app.faction.basic = chainFaction
        XCTAssertEqual(app.faction.chainInputsVersion, initialFactionVersion &+ 1)

        // Writing identical faction or respect-only change without chain change must not bump chainInputsVersion.
        app.faction.basic = chainFaction
        XCTAssertEqual(app.faction.chainInputsVersion, initialFactionVersion &+ 1)

        app.manageLiveTimer()
        XCTAssertEqual(app.nextActionScheduleBuildCount, initialBuildCount + 1)

        // Changing the chain timeout DOES bump chainInputsVersion and triggers a rebuild.
        app.faction.basic = FactionData(
            name: "Guild",
            factionId: 42,
            respect: 1000,
            chain: FactionChain(current: 6, max: 100, timeout: 1_700_000_360, cooldown: 0, end: 1_700_000_360)
        )
        XCTAssertEqual(app.faction.chainInputsVersion, initialFactionVersion &+ 2)
        app.manageLiveTimer()
        XCTAssertEqual(app.nextActionScheduleBuildCount, initialBuildCount + 2)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() {
        lock.withLock { flag = true }
    }

    var value: Bool {
        lock.withLock { flag }
    }
}

private final class PollBatchRoutingSession: NetworkSession, @unchecked Sendable {
    private let lock = NSLock()
    var userFastJSON: [String: Any] = [:]
    var userV2JSON: [String: Any] = [:]
    var factionJSON: [String: Any] = [:]

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://api.torn.com")!
        let payload: [String: Any] = lock.withLock {
            if url.path == "/user", (url.query ?? "").contains("bars") {
                return userFastJSON
            }
            if url.path == "/v2/user" {
                return userV2JSON
            }
            if url.path == "/faction" {
                return factionJSON
            }
            return [:]
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (data, response)
    }
}

private final class CountingUserDefaults: UserDefaults {
    var readCount = 0

    override func object(forKey defaultName: String) -> Any? {
        readCount += 1
        return super.object(forKey: defaultName)
    }

    override func bool(forKey defaultName: String) -> Bool {
        readCount += 1
        return super.bool(forKey: defaultName)
    }

    override func stringArray(forKey defaultName: String) -> [String]? {
        readCount += 1
        return super.stringArray(forKey: defaultName)
    }

    override func data(forKey defaultName: String) -> Data? {
        readCount += 1
        return super.data(forKey: defaultName)
    }
}
