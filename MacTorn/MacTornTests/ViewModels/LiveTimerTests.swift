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
        app.liveNextAction.manageLiveTimer()
        XCTAssertTrue(app.liveNextAction.liveTimer.isRunning)
        clock.advance(10)
        app.liveNextAction.tick()
        XCTAssertFalse(app.liveNextAction.liveTimer.isRunning)
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
        app.player.cooldownEnds = CooldownEnds(drugEndsAt: 1030, boosterEndsAt: 0, medicalEndsAt: 0)
        app.liveNextAction.manageLiveTimer()
        XCTAssertTrue(app.liveNextAction.liveTimer.isRunning)
        app.resetAccountScopedState()
    }

    @MainActor
    func testExpiredTravelStopsTimerWithoutConfirmingArrival() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = AppState(defaults: .createMockDefaults(), time: clock)
        app.player.data = try JSONDecoder().decode(TornResponse.self, from: Data(#"{"travel":{"destination":"Japan","time_left":10,"timestamp":1010}}"#.utf8))
        app.liveNextAction.manageLiveTimer()
        XCTAssertTrue(app.liveNextAction.liveTimer.isRunning)
        clock.advance(10)
        app.liveNextAction.tick()
        XCTAssertFalse(app.liveNextAction.liveTimer.isRunning)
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

        app.liveNextAction.manageLiveTimer()
        XCTAssertTrue(app.liveNextAction.liveTimer.isRunning, "active watched chain must start the 1s live timer")

        app.notifications.alertPreferences.chainExpiringEnabled = false
        XCTAssertFalse(app.liveNextAction.liveTimer.isRunning, "disabling chain expiring must stop the live timer")

        app.notifications.alertPreferences.chainExpiringEnabled = true
        XCTAssertTrue(app.liveNextAction.liveTimer.isRunning, "re-enabling chain expiring must restart the live timer")

        app.notifications.alertPreferences.masterEnabled = false
        XCTAssertFalse(app.liveNextAction.liveTimer.isRunning, "muting master alerts must stop the chain live timer")

        app.notifications.alertPreferences.masterEnabled = true
        XCTAssertTrue(app.liveNextAction.liveTimer.isRunning)

        // Disable all thresholds -> timer stops.
        for setting in app.notifications.alertPreferences.chainThresholds {
            app.notifications.updateChainThreshold(id: setting.id, enabled: false)
        }
        XCTAssertFalse(app.liveNextAction.liveTimer.isRunning, "disabling all chain thresholds must stop the live timer")

        // Re-enable 60s and advance past expiry -> timer stops on tick.
        app.notifications.updateChainThreshold(id: "chain_60s", enabled: true)
        XCTAssertTrue(app.liveNextAction.liveTimer.isRunning)
        clock.advance(125)
        app.liveNextAction.tick()
        XCTAssertFalse(app.liveNextAction.liveTimer.isRunning, "expired chain must stop the live timer")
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

        app.liveNextAction.manageLiveTimer()
        XCTAssertTrue(app.liveNextAction.liveTimer.isRunning)
        XCTAssertEqual(app.liveNextAction.liveTimer.interval, LiveNextActionStore.coarseLiveTimerInterval)
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 3600))

        // Intermediate seconds inside the >= 1h window stay quantized and keep coarse cadence.
        clock.advance(49)
        app.liveNextAction.tick()
        XCTAssertEqual(app.liveNextAction.liveTimer.interval, LiveNextActionStore.coarseLiveTimerInterval)
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 3600))

        // Crossing below 3600s automatically promotes the timer back to 1.0s cadence.
        clock.advance(2)
        app.liveNextAction.tick()
        XCTAssertTrue(app.liveNextAction.liveTimer.isRunning)
        XCTAssertEqual(app.liveNextAction.liveTimer.interval, LiveNextActionStore.fastLiveTimerInterval)
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 3599))

        // Reaching expiry stops the timer cleanly.
        clock.advance(3599)
        app.liveNextAction.tick()
        XCTAssertFalse(app.liveNextAction.liveTimer.isRunning)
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

        app.liveNextAction.manageLiveTimer()
        XCTAssertEqual(app.liveNextAction.liveTimer.interval, LiveNextActionStore.coarseLiveTimerInterval)

        // Higher-priority cooldown promotes cadence to 1.0s.
        app.player.cooldownEnds = CooldownEnds(drugEndsAt: 1030, boosterEndsAt: 0, medicalEndsAt: 0)
        app.liveNextAction.manageLiveTimer()
        XCTAssertEqual(app.liveNextAction.liveTimer.interval, LiveNextActionStore.fastLiveTimerInterval)
        XCTAssertEqual(app.player.menuBarDisplay, .cooldown(kind: .drug, seconds: 30))

        // When the cooldown ends and only the distant next event remains, cadence steps back down to 60.0s.
        clock.advance(30)
        app.liveNextAction.tick()
        XCTAssertTrue(app.liveNextAction.liveTimer.isRunning)
        XCTAssertEqual(app.liveNextAction.liveTimer.interval, LiveNextActionStore.coarseLiveTimerInterval)
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 7140))

        // An active watched chain promotes cadence back to 1.0s.
        app.faction.basic = FactionData(
            chain: FactionChain(current: 15, max: 100, timeout: 1150, cooldown: 0)
        )
        app.liveNextAction.manageLiveTimer()
        XCTAssertEqual(app.liveNextAction.liveTimer.interval, LiveNextActionStore.fastLiveTimerInterval)

        // Disabling chain alerts alone keeps 1.0s cadence while the active chain countdown
        // remains the soonest visible next event in the menu bar.
        app.notifications.alertPreferences.chainExpiringEnabled = false
        XCTAssertTrue(app.liveNextAction.liveTimer.isRunning)
        XCTAssertEqual(app.liveNextAction.liveTimer.interval, LiveNextActionStore.fastLiveTimerInterval)
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .chain, seconds: 120))

        // Clearing the active chain leaves only the distant energy event, stepping cadence back down to 60.0s.
        app.faction.basic = nil
        app.liveNextAction.manageLiveTimer()
        XCTAssertTrue(app.liveNextAction.liveTimer.isRunning)
        XCTAssertEqual(app.liveNextAction.liveTimer.interval, LiveNextActionStore.coarseLiveTimerInterval)
        XCTAssertEqual(app.player.menuBarDisplay, .nextEvent(category: .energy, seconds: 7140))

        app.liveNextAction.liveTimer.stop()
    }
}
