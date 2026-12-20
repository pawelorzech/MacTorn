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
        app.liveNextAction.tick()
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
    }

    @MainActor
    func testOptedInShowsTheSoonestEventAndCountsDown() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = try makeApp(optedIn: true, clock: clock)
        app.liveNextAction.tick()
        guard case .nextEvent(let category, let seconds) = app.player.menuBarDisplay else {
            return XCTFail("expected .nextEvent, got \(app.player.menuBarDisplay)")
        }
        XCTAssertEqual(category, .energy)
        XCTAssertEqual(seconds, 600)
        clock.advance(60)
        app.liveNextAction.tick()
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 540))
        app.liveNextAction.liveTimer.stop()
    }

    @MainActor
    func testAnActiveCooldownOutranksTheNextEvent() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = try makeApp(optedIn: true, clock: clock)
        app.player.cooldownEnds = CooldownEnds(drugEndsAt: 1100, boosterEndsAt: 0, medicalEndsAt: 0)
        app.liveNextAction.tick()
        XCTAssertEqual(app.player.menuBarDisplay, .cooldown(kind: .drug, seconds: 100))
        app.liveNextAction.liveTimer.stop()
    }

    @MainActor
    func testHiddenCategoriesAreNotShown() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = try makeApp(optedIn: true, clock: clock)
        app.liveNextAction.hiddenNextActionCategories = [.energy]
        app.liveNextAction.tick()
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

        app.liveNextAction.tick()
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
            app.liveNextAction.tick()
            XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 8100))
        }

        // Crossing into the next minute bucket updates to 2h 14m (8040s).
        clock.advance(1)
        app.liveNextAction.tick()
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
        app.liveNextAction.manageLiveTimer()
        XCTAssertEqual(app.liveNextAction.nextActionScheduleBuildCount, 1)
        XCTAssertEqual(app.liveNextAction.liveTimer.interval, LiveNextActionStore.coarseLiveTimerInterval)

        defaults.readCount = 0

        for _ in 0..<60 {
            clock.advance(1)
            app.liveNextAction.tick()
        }
        app.liveNextAction.manageLiveTimer()

        XCTAssertEqual(defaults.readCount, 0, "steady-state ticks must perform zero UserDefaults reads")
        XCTAssertEqual(app.liveNextAction.nextActionScheduleBuildCount, 1, "steady-state ticks must reuse cached sorted deadlines")
        app.liveNextAction.liveTimer.stop()
    }

    @MainActor
    func testPreferenceAndScheduleMutationsInvalidateCacheAndUpdateMenuBarImmediately() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = try makeApp(optedIn: false, clock: clock)
        app.liveNextAction.tick()
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        XCTAssertFalse(app.liveNextAction.liveTimer.isRunning)

        // Enabling menuBarNextEventEnabled immediately updates display and starts the timer.
        app.liveNextAction.menuBarNextEventEnabled = true
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 600))
        XCTAssertTrue(app.liveNextAction.liveTimer.isRunning)
        XCTAssertEqual(app.liveNextAction.nextActionScheduleBuildCount, 1)

        // Hiding the active category invalidates the schedule cache and updates the menu bar immediately.
        app.liveNextAction.hiddenNextActionCategories = [.energy]
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        XCTAssertFalse(app.liveNextAction.liveTimer.isRunning)
        XCTAssertEqual(app.liveNextAction.nextActionScheduleBuildCount, 2)

        // Unhiding restores the event immediately.
        app.liveNextAction.hiddenNextActionCategories = []
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 600))
        XCTAssertTrue(app.liveNextAction.liveTimer.isRunning)
        XCTAssertEqual(app.liveNextAction.nextActionScheduleBuildCount, 3)

        // Changing serverClock invalidates cached deadlines.
        app.player.serverClock = ServerClock(offset: 120)
        app.liveNextAction.tick()
        XCTAssertEqual(app.liveNextAction.nextActionScheduleBuildCount, 4)

        // Updating chain thresholds keeps cachedEnabledChainThresholds in sync.
        app.notifications.updateChainThreshold(id: "chain_120s", enabled: true)
        app.notifications.updateChainThreshold(id: "chain_60s", enabled: false)
        XCTAssertEqual(app.notifications.cachedEnabledChainThresholds.map(\.secondsRemaining), [120])

        // Toggling menuBarNextEventEnabled off immediately clears the display and stops the timer.
        app.liveNextAction.menuBarNextEventEnabled = false
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        XCTAssertFalse(app.liveNextAction.liveTimer.isRunning)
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
