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
}
