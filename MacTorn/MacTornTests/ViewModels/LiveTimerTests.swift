import XCTest
@testable import MacTorn

/// The 1 s live countdown runs only while something is counting down.
final class LiveTimerTests: XCTestCase {

    @MainActor
    func testLiveTimerStopsAtDeadlineAndRestartsForNewCooldown() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        app.player.cooldownEnds = CooldownEnds(drugEndsAt: 1010, boosterEndsAt: 0, medicalEndsAt: 0)
        app.manageLiveTimer()
        XCTAssertTrue(app.liveTimer.isRunning)
        clock.advance(10)
        app.tick()
        XCTAssertFalse(app.liveTimer.isRunning)
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        app.player.cooldownEnds = CooldownEnds(drugEndsAt: 1030, boosterEndsAt: 0, medicalEndsAt: 0)
        app.manageLiveTimer()
        XCTAssertTrue(app.liveTimer.isRunning)
        app.resetAccountScopedState()
    }

    @MainActor
    func testExpiredTravelStopsTimerWithoutConfirmingArrival() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data(#"{"travel":{"destination":"Japan","time_left":10,"timestamp":1010}}"#.utf8))
        app.manageLiveTimer()
        XCTAssertTrue(app.liveTimer.isRunning)
        clock.advance(10)
        app.tick()
        XCTAssertFalse(app.liveTimer.isRunning)
        XCTAssertEqual(app.player.menuBarDisplay, .traveling(destination: "Japan", seconds: 0))
        XCTAssertEqual(app.player.data?.travel?.isTraveling, true)
    }

    @MainActor
    func testLiveTimerRunsForActiveWatchedChainAndStopsWhenExpiredOrDisabled() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        app.faction.basic = FactionData(
            chain: FactionChain(current: 15, max: 100, timeout: 1125, cooldown: 0)
        )

        app.manageLiveTimer()
        XCTAssertTrue(app.liveTimer.isRunning, "active watched chain must start the 1s live timer")

        app.alertPreferences.chainExpiringEnabled = false
        XCTAssertFalse(app.liveTimer.isRunning, "disabling chain expiring must stop the live timer")

        app.alertPreferences.chainExpiringEnabled = true
        XCTAssertTrue(app.liveTimer.isRunning, "re-enabling chain expiring must restart the live timer")

        app.alertPreferences.masterEnabled = false
        XCTAssertFalse(app.liveTimer.isRunning, "muting master alerts must stop the chain live timer")

        app.alertPreferences.masterEnabled = true
        XCTAssertTrue(app.liveTimer.isRunning)

        // Disable all thresholds -> timer stops.
        for setting in app.alertPreferences.chainThresholds {
            app.updateChainThreshold(id: setting.id, enabled: false)
        }
        XCTAssertFalse(app.liveTimer.isRunning, "disabling all chain thresholds must stop the live timer")

        // Re-enable 60s and advance past expiry -> timer stops on tick.
        app.updateChainThreshold(id: "chain_60s", enabled: true)
        XCTAssertTrue(app.liveTimer.isRunning)
        clock.advance(125)
        app.tick()
        XCTAssertFalse(app.liveTimer.isRunning, "expired chain must stop the live timer")
    }

    @MainActor
    func testDistantNextEventRunsCoarseCadenceAndSwitchesToOneSecondBelowOneHour() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let defaults = UserDefaults.createMockDefaults()
        defaults.set(true, forKey: StoredPreference.menuBarNextEvent)
        let app = AppState(defaults: defaults, time: clock)
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":50,"maximum":150,"fulltime":3650},"nerve":{"current":150,"maximum":150},"life":{"current":150,"maximum":150},"happy":{"current":150,"maximum":150}}"#.utf8)
        )
        app.player.lastFetchTime = clock.now

        app.manageLiveTimer()
        XCTAssertTrue(app.liveTimer.isRunning)
        XCTAssertEqual(app.liveTimer.interval, AppState.coarseLiveTimerInterval)
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 3600))

        // Intermediate seconds inside the >= 1h window stay quantized and keep coarse cadence.
        clock.advance(49)
        app.tick()
        XCTAssertEqual(app.liveTimer.interval, AppState.coarseLiveTimerInterval)
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 3600))

        // Crossing below 3600s automatically promotes the timer back to 1.0s cadence.
        clock.advance(2)
        app.tick()
        XCTAssertTrue(app.liveTimer.isRunning)
        XCTAssertEqual(app.liveTimer.interval, AppState.fastLiveTimerInterval)
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 3599))

        // Reaching expiry stops the timer cleanly.
        clock.advance(3599)
        app.tick()
        XCTAssertFalse(app.liveTimer.isRunning)
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
    }

    @MainActor
    func testCoarseCadencePromotesForHigherPriorityTimerOrWatchedChainAndStepsBackDown() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let defaults = UserDefaults.createMockDefaults()
        defaults.set(true, forKey: StoredPreference.menuBarNextEvent)
        let app = AppState(defaults: defaults, time: clock)
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":50,"maximum":150,"fulltime":7200},"nerve":{"current":150,"maximum":150},"life":{"current":150,"maximum":150},"happy":{"current":150,"maximum":150}}"#.utf8)
        )
        app.player.lastFetchTime = clock.now

        app.manageLiveTimer()
        XCTAssertEqual(app.liveTimer.interval, AppState.coarseLiveTimerInterval)

        // Higher-priority cooldown promotes cadence to 1.0s.
        app.player.cooldownEnds = CooldownEnds(drugEndsAt: 1030, boosterEndsAt: 0, medicalEndsAt: 0)
        app.manageLiveTimer()
        XCTAssertEqual(app.liveTimer.interval, AppState.fastLiveTimerInterval)
        XCTAssertEqual(app.player.menuBarDisplay, .cooldown(kind: .drug, seconds: 30))

        // When the cooldown ends and only the distant next event remains, cadence steps back down to 60.0s.
        clock.advance(30)
        app.tick()
        XCTAssertTrue(app.liveTimer.isRunning)
        XCTAssertEqual(app.liveTimer.interval, AppState.coarseLiveTimerInterval)
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 7140))

        // An active watched chain promotes cadence back to 1.0s.
        app.faction.basic = FactionData(
            chain: FactionChain(current: 15, max: 100, timeout: 1150, cooldown: 0)
        )
        app.manageLiveTimer()
        XCTAssertEqual(app.liveTimer.interval, AppState.fastLiveTimerInterval)

        // Disabling chain alerts alone keeps 1.0s cadence while the active chain countdown
        // remains visible in the menu bar.
        app.alertPreferences.chainExpiringEnabled = false
        XCTAssertTrue(app.liveTimer.isRunning)
        XCTAssertEqual(app.liveTimer.interval, AppState.fastLiveTimerInterval)
        XCTAssertEqual(app.player.menuBarDisplay, .activeChain(current: 15, maximum: 100, seconds: 120))

        // Clearing the active chain leaves only the distant energy event, stepping cadence back down to 60.0s.
        app.faction.basic = nil
        app.manageLiveTimer()
        XCTAssertTrue(app.liveTimer.isRunning)
        XCTAssertEqual(app.liveTimer.interval, AppState.coarseLiveTimerInterval)
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 7140))

        app.liveTimer.stop()
    }

    @MainActor
    func testActiveChainOverridesDrugMedicalAndBoosterCooldowns() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        defer { app.liveTimer.stop() }
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        app.faction.basic = FactionData(
            chain: FactionChain(current: 420, max: 500, timeout: 1102, cooldown: 0)
        )

        let cooldownCases: [CooldownEnds] = [
            CooldownEnds(drugEndsAt: 1300, boosterEndsAt: 0, medicalEndsAt: 0),
            CooldownEnds(drugEndsAt: 0, boosterEndsAt: 0, medicalEndsAt: 1150),
            CooldownEnds(drugEndsAt: 0, boosterEndsAt: 1600, medicalEndsAt: 0),
            CooldownEnds(drugEndsAt: 1300, boosterEndsAt: 1600, medicalEndsAt: 1150)
        ]

        for ends in cooldownCases {
            app.player.cooldownEnds = ends
            app.manageLiveTimer()
            XCTAssertEqual(
                app.player.menuBarDisplay,
                .activeChain(current: 420, maximum: 500, seconds: 102)
            )
            XCTAssertTrue(app.liveTimer.isRunning)
            XCTAssertEqual(app.liveTimer.interval, AppState.fastLiveTimerInterval)
        }

        XCTAssertEqual(
            MenuBarLabel.formatActiveChainText(current: 420, seconds: 102, style: .compact),
            "1:42"
        )
        XCTAssertEqual(
            MenuBarLabel.formatActiveChainText(current: 420, seconds: 102, style: .verbose),
            "420 · 1:42"
        )
    }

    @MainActor
    func testActiveChainYieldsToTravelHospitalAndJail() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        defer { app.liveTimer.stop() }
        app.faction.basic = FactionData(
            chain: FactionChain(current: 42, max: 100, timeout: 1200, cooldown: 0)
        )
        app.player.lastFetchTime = clock.now

        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"travel":{"destination":"Japan","time_left":300,"timestamp":1300}}"#.utf8)
        )
        app.manageLiveTimer()
        XCTAssertEqual(app.player.menuBarDisplay, .traveling(destination: "Japan", seconds: 300))

        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"status":{"description":"In hospital","state":"Hospital","until":1250}}"#.utf8)
        )
        app.manageLiveTimer()
        XCTAssertEqual(app.player.menuBarDisplay, .hospitalAtHome(seconds: 250))

        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"travel":{"destination":"Mexico","timestamp":0,"departed":0,"time_left":0},"status":{"description":"In hospital","state":"Hospital","until":1250}}"#.utf8)
        )
        app.manageLiveTimer()
        XCTAssertEqual(app.player.menuBarDisplay, .hospitalAbroad(destination: "Mexico", seconds: 250))

        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"status":{"description":"In jail","state":"Jail","until":1180}}"#.utf8)
        )
        app.manageLiveTimer()
        XCTAssertEqual(app.player.menuBarDisplay, .jail(seconds: 180))
    }

    @MainActor
    func testActiveChainRevertsOnExpiryOrToggleOff() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        defer { app.liveTimer.stop() }
        app.alertPreferences.chainExpiringEnabled = false
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        app.player.cooldownEnds = CooldownEnds(drugEndsAt: 1300, boosterEndsAt: 0, medicalEndsAt: 0)
        app.faction.basic = FactionData(
            chain: FactionChain(current: 42, max: 100, timeout: 1120, cooldown: 0)
        )

        app.manageLiveTimer()
        XCTAssertEqual(app.player.menuBarDisplay, .activeChain(current: 42, maximum: 100, seconds: 120))

        // Toggling off immediately falls back to the running drug cooldown.
        app.preferences.menuBarActiveChain = false
        XCTAssertEqual(app.player.menuBarDisplay, .cooldown(kind: .drug, seconds: 300))

        // Re-enabling immediately restores the active chain override.
        app.preferences.menuBarActiveChain = true
        XCTAssertEqual(app.player.menuBarDisplay, .activeChain(current: 42, maximum: 100, seconds: 120))

        // Expiring the chain falls back to the remaining drug cooldown on tick.
        clock.advance(120)
        app.tick()
        XCTAssertEqual(app.player.menuBarDisplay, .cooldown(kind: .drug, seconds: 180))

        // Without any cooldown, toggling off stops the live timer and restores the fallback icon.
        app.player.cooldownEnds = nil
        app.faction.basic = FactionData(
            chain: FactionChain(current: 43, max: 100, timeout: 1240, cooldown: 0)
        )
        app.manageLiveTimer()
        XCTAssertEqual(app.player.menuBarDisplay, .activeChain(current: 43, maximum: 100, seconds: 120))
        XCTAssertTrue(app.liveTimer.isRunning)

        app.preferences.menuBarActiveChain = false
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        XCTAssertFalse(app.liveTimer.isRunning)
    }

    @MainActor
    func testChainOnCooldownOrWithoutTimeoutDoesNotOverrideMenuBar() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        defer { app.liveTimer.stop() }
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        app.player.cooldownEnds = CooldownEnds(drugEndsAt: 1300, boosterEndsAt: 0, medicalEndsAt: 0)

        // Missing faction data falls through to cooldown.
        app.faction.basic = nil
        app.manageLiveTimer()
        XCTAssertEqual(app.player.menuBarDisplay, .cooldown(kind: .drug, seconds: 300))

        // Chain on cooldown does not show .activeChain.
        app.faction.basic = FactionData(
            chain: FactionChain(current: 0, max: 100, timeout: 0, cooldown: 3600)
        )
        app.manageLiveTimer()
        XCTAssertEqual(app.player.menuBarDisplay, .cooldown(kind: .drug, seconds: 300))

        // Chain with hits but unavailable timeout (0) avoids showing a frozen 0:00 timer.
        app.faction.basic = FactionData(
            chain: FactionChain(current: 25, max: 100, timeout: 0, cooldown: 0)
        )
        app.manageLiveTimer()
        XCTAssertEqual(app.player.menuBarDisplay, .cooldown(kind: .drug, seconds: 300))
    }

    @MainActor
    func testLiveBarIdleReplacesFallbackIconWithCoarseOrStoppedCadence() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        defer { app.liveTimer.stop() }
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":125,"maximum":150,"fulltime":1559},"nerve":{"current":60,"maximum":60,"fulltime":0},"life":{"current":5000,"maximum":5000,"fulltime":0},"happy":{"current":4500,"maximum":5000,"fulltime":45}}"#.utf8)
        )
        app.player.lastFetchTime = clock.now

        // Default Off keeps fallback icon and timer stopped.
        app.manageLiveTimer()
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        XCTAssertFalse(app.liveTimer.isRunning)

        // Selecting Energy (filling) shows quantized whole-minute fulltime at 60s coarse cadence (never 1 Hz).
        app.preferences.menuBarLiveBar = .energy
        XCTAssertEqual(
            app.player.menuBarDisplay,
            .liveBar(kind: .energy, current: 125, maximum: 150, fulltimeSeconds: 1500)
        )
        XCTAssertTrue(app.liveTimer.isRunning)
        XCTAssertEqual(app.liveTimer.interval, AppState.coarseLiveTimerInterval)

        // Sub-minute remainder collapses into a single `<1m` bucket without promoting to 1 Hz.
        app.preferences.menuBarLiveBar = .happy
        XCTAssertEqual(
            app.player.menuBarDisplay,
            .liveBar(kind: .happy, current: 4500, maximum: 5000, fulltimeSeconds: 1)
        )
        XCTAssertTrue(app.liveTimer.isRunning)
        XCTAssertEqual(app.liveTimer.interval, AppState.coarseLiveTimerInterval)

        // Selecting a full bar (Nerve 60/60) stops the timer completely (zero wakeups).
        app.preferences.menuBarLiveBar = .nerve
        XCTAssertEqual(
            app.player.menuBarDisplay,
            .liveBar(kind: .nerve, current: 60, maximum: 60, fulltimeSeconds: nil)
        )
        XCTAssertFalse(app.liveTimer.isRunning)
    }

    @MainActor
    func testLiveBarIdleYieldsToTimersAndAbroadWhilePinnedOverridesTimers() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        defer { app.liveTimer.stop() }
        app.preferences.menuBarLiveBar = .nerve
        app.preferences.menuBarLiveBarPriority = .whenIdle
        app.player.lastFetchTime = clock.now
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":100,"maximum":150,"fulltime":3000},"nerve":{"current":45,"maximum":60,"fulltime":900},"life":{"current":5000,"maximum":5000,"fulltime":0},"happy":{"current":5000,"maximum":5000,"fulltime":0},"travel":{"destination":"Japan","timestamp":0,"departed":0,"time_left":0}}"#.utf8)
        )

        // When idle and abroad, fallbackIcon is preserved so the abroad globe indicator remains visible.
        app.manageLiveTimer()
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        XCTAssertFalse(app.liveTimer.isRunning)

        // When idle with an active cooldown, the cooldown wins.
        app.player.data = try JSONDecoder().decode(
            TornResponse.self,
            from: Data(#"{"energy":{"current":100,"maximum":150,"fulltime":3000},"nerve":{"current":45,"maximum":60,"fulltime":900},"life":{"current":5000,"maximum":5000,"fulltime":0},"happy":{"current":5000,"maximum":5000,"fulltime":0}}"#.utf8)
        )
        app.player.cooldownEnds = CooldownEnds(drugEndsAt: 1200, boosterEndsAt: 0, medicalEndsAt: 0)
        app.manageLiveTimer()
        XCTAssertEqual(app.player.menuBarDisplay, .cooldown(kind: .drug, seconds: 200))
        XCTAssertEqual(app.liveTimer.interval, AppState.fastLiveTimerInterval)

        // Switching to Always pinned overrides cooldown and steps timer down to coarse cadence.
        app.preferences.menuBarLiveBarPriority = .alwaysPinned
        XCTAssertEqual(
            app.player.menuBarDisplay,
            .liveBar(kind: .nerve, current: 45, maximum: 60, fulltimeSeconds: 900)
        )
        XCTAssertEqual(app.liveTimer.interval, AppState.coarseLiveTimerInterval)

        // Formatting matches Compact and Verbose styles.
        XCTAssertEqual(
            MenuBarLabel.formatLiveBarText(current: 125, maximum: 150, fulltimeSeconds: 1500, style: .compact),
            "125/150"
        )
        XCTAssertEqual(
            MenuBarLabel.formatLiveBarText(current: 125, maximum: 150, fulltimeSeconds: 1500, style: .verbose),
            "125/150 · 25m"
        )
        XCTAssertEqual(
            MenuBarLabel.formatLiveBarText(current: 125, maximum: 150, fulltimeSeconds: 4500, style: .verbose),
            "125/150 · 1h 15m"
        )
        XCTAssertEqual(
            MenuBarLabel.formatLiveBarText(current: 149, maximum: 150, fulltimeSeconds: 1, style: .verbose),
            "149/150 · <1m"
        )
        XCTAssertEqual(
            MenuBarLabel.formatLiveBarText(current: 150, maximum: 150, fulltimeSeconds: nil, style: .verbose),
            "150/150"
        )
    }
}
