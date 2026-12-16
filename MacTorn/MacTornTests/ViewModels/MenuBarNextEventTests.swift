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
    func testHiddenCategoriesAreNotShown() throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1000))
        let app = try makeApp(optedIn: true, clock: clock)
        app.hiddenNextActionCategories = [.energy]
        app.tick()
        XCTAssertEqual(app.player.menuBarDisplay, .fallbackIcon)
    }
}
