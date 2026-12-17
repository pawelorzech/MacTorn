import XCTest
@testable import MacTorn

/// Etap J — the Next Action engine: correct ordering, future-only, hide config.
final class NextActionTests: XCTestCase {

    private let engine = NextActionEngine()
    private let now = 1_700_000_000

    private func snapshot(_ configure: (inout NextActionSnapshot) -> Void) -> NextActionSnapshot {
        var s = NextActionSnapshot(now: now)
        configure(&s)
        return s
    }

    func testEventsSortedSoonestFirst() {
        let s = snapshot {
            $0.energyFullAt = now + 300
            $0.chainTimeoutAt = now + 45
            $0.travelArrivalAt = now + 120
        }
        let events = engine.events(from: s)
        XCTAssertEqual(events.map(\.category), [.chain, .travel, .energy])
        XCTAssertEqual(events.first?.eta, 45)
    }

    func testNearestIsTheSoonest() {
        let s = snapshot {
            $0.energyFullAt = now + 300
            $0.drugReadyAt = now + 60
        }
        XCTAssertEqual(engine.nearest(from: s)?.category, .drug)
    }

    func testPastAndPresentTimedEventsAreDropped() {
        let s = snapshot {
            $0.drugReadyAt = now - 10   // cooldown already ended
            $0.energyFullAt = now       // exactly now
            $0.nerveFullAt = now + 30   // future
        }
        XCTAssertEqual(engine.events(from: s).map(\.category), [.nerve])
    }

    func testRefillsAppearAsReadyState() {
        let s = snapshot { $0.refillsAvailable = true }
        let events = engine.events(from: s)
        XCTAssertEqual(events.map(\.category), [.refills])
        XCTAssertTrue(events.first!.isReady)
        XCTAssertEqual(events.first!.eta, 0)
    }

    func testStockBonusAppearsReadyAndCanBeHidden() {
        let s = snapshot { $0.stockBonusReady = true }
        XCTAssertEqual(engine.events(from: s).map(\.category), [.stockBonus])
        XCTAssertTrue(engine.events(from: s).first!.isReady)
        XCTAssertTrue(engine.events(from: s, hidden: [.stockBonus]).isEmpty)
    }

    func testHiddenCategoriesAreExcluded() {
        let s = snapshot {
            $0.chainTimeoutAt = now + 45
            $0.energyFullAt = now + 300
        }
        let events = engine.events(from: s, hidden: [.chain])
        XCTAssertEqual(events.map(\.category), [.energy])
    }

    func testTieBreakUsesCategoryOrder() {
        // energy and nerve both fire at the same instant → energy (earlier in the enum) first.
        let s = snapshot {
            $0.nerveFullAt = now + 100
            $0.energyFullAt = now + 100
        }
        XCTAssertEqual(engine.events(from: s).map(\.category), [.energy, .nerve])
    }

    func testEmptySnapshotYieldsNoEvents() {
        XCTAssertTrue(engine.events(from: snapshot { _ in }).isEmpty)
        XCTAssertNil(engine.nearest(from: snapshot { _ in }))
    }

    @MainActor
    func testAppStateMakeNextActionSnapshot_barFulltimeCountsDownAsTimeAdvances() throws {
        let mockSession = MockNetworkSession()
        let appState = AppState(session: mockSession)
        
        let fetchTime = Date(timeIntervalSince1970: 1_700_000_000)
        appState.player.lastFetchTime = fetchTime
        let dict: [String: Any] = [
            "energy": ["current": 100, "maximum": 150, "fulltime": 600],
            "nerve": ["current": 50, "maximum": 50, "fulltime": 0],
            "life": ["current": 100, "maximum": 100, "fulltime": 0],
            "happy": ["current": 500, "maximum": 500, "fulltime": 0]
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: dict)
        appState.player.data = try JSONDecoder().decode(TornResponse.self, from: jsonData)

        // At fetch time (t = 0), energy full ETA is 600s
        let eventsAtT0 = appState.nextEvents(now: fetchTime)
        XCTAssertEqual(eventsAtT0.count, 1)
        XCTAssertEqual(eventsAtT0.first?.category, .energy)
        XCTAssertEqual(eventsAtT0.first?.eta, 600)

        // 300s later (t = 300), without re-fetching, energy full ETA must count down to 300s
        let t300 = fetchTime.addingTimeInterval(300)
        let eventsAtT300 = appState.nextEvents(now: t300)
        XCTAssertEqual(eventsAtT300.count, 1)
        XCTAssertEqual(eventsAtT300.first?.category, .energy)
        XCTAssertEqual(eventsAtT300.first?.eta, 300)

        // 600s later (t = 600), energy is full, so event should be dropped
        let t600 = fetchTime.addingTimeInterval(600)
        let eventsAtT600 = appState.nextEvents(now: t600)
        XCTAssertTrue(eventsAtT600.isEmpty)
    }

    @MainActor
    func testAppStateMakeNextActionSnapshot_travelArrivalAnchoredToFetchTime() throws {
        let mockSession = MockNetworkSession()
        let appState = AppState(session: mockSession)

        let fetchTime = Date(timeIntervalSince1970: 1_700_000_000)
        appState.player.lastFetchTime = fetchTime
        let dict: [String: Any] = [
            "travel": [
                "destination": "Mexico",
                "timestamp": 1_700_000_120,
                "departed": 1_700_000_000,
                "time_left": 120
            ]
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: dict)
        appState.player.data = try JSONDecoder().decode(TornResponse.self, from: jsonData)

        let eventsAtT0 = appState.nextEvents(now: fetchTime)
        XCTAssertEqual(eventsAtT0.first?.category, .travel)
        XCTAssertEqual(eventsAtT0.first?.eta, 120)

        let t50 = fetchTime.addingTimeInterval(50)
        let eventsAtT50 = appState.nextEvents(now: t50)
        XCTAssertEqual(eventsAtT50.first?.category, .travel)
        XCTAssertEqual(eventsAtT50.first?.eta, 70)
    }

    func testCityBankMaturesOrderedSoonestFirstAndCanBeHidden() {
        let s = snapshot {
            $0.energyFullAt = now + 600
            $0.cityBankMaturesAt = now + 240
            $0.drugReadyAt = now + 120
        }
        let events = engine.events(from: s)
        XCTAssertEqual(events.map(\.category), [.drug, .cityBank, .energy])
        let bankEvent = events[1]
        XCTAssertEqual(bankEvent.title, "City Bank matures")
        XCTAssertEqual(bankEvent.systemImage, "building.columns.fill")
        XCTAssertEqual(bankEvent.eta, 240)
        XCTAssertFalse(bankEvent.isReady)

        let filtered = engine.events(from: s, hidden: [.cityBank])
        XCTAssertEqual(filtered.map(\.category), [.drug, .energy])
    }

    func testCityBankReadyAppearsAsReadyAndDoesNotDuplicateFutureEvent() {
        let readySnapshot = snapshot { $0.cityBankReady = true }
        let readyEvents = engine.events(from: readySnapshot)
        XCTAssertEqual(readyEvents.map(\.category), [.cityBank])
        XCTAssertTrue(readyEvents.first?.isReady == true)
        XCTAssertEqual(readyEvents.first?.eta, 0)
        XCTAssertTrue(engine.events(from: readySnapshot, hidden: [.cityBank]).isEmpty)

        let bothSet = snapshot {
            $0.cityBankMaturesAt = now + 300
            $0.cityBankReady = true
        }
        let bothEvents = engine.events(from: bothSet)
        XCTAssertEqual(bothEvents.filter { $0.category == .cityBank }.count, 1)
        XCTAssertEqual(bothEvents.first?.eta, 300)
    }

    @MainActor
    func testAppStateMakeNextActionSnapshot_cityBankAnchoredToServerClockAndTransitionsToReady() {
        let appState = AppState(session: MockNetworkSession(), defaults: .createMockDefaults())
        defer { appState.stopPolling() }

        let fetchTime = Date(timeIntervalSince1970: 1_700_000_000)
        // Simulate a +90s server clock skew: Torn is 90s ahead of the Mac.
        appState.player.serverClock = ServerClock(anchor: 1_700_000_090, localNow: fetchTime)
        appState.player.lastFetchTime = fetchTime
        appState.player.moneyData = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: 600)

        let snapAtT0 = appState.makeNextActionSnapshot(now: fetchTime)
        XCTAssertEqual(snapAtT0.cityBankMaturesAt, 1_700_000_690)
        XCTAssertFalse(snapAtT0.cityBankReady)
        let eventsAtT0 = appState.nextEvents(now: fetchTime)
        XCTAssertEqual(eventsAtT0.first?.category, .cityBank)
        XCTAssertEqual(eventsAtT0.first?.eta, 600)

        // 250s later on the Mac clock, ETA drops to 350s despite clock skew.
        let t250 = fetchTime.addingTimeInterval(250)
        XCTAssertEqual(appState.nextEvents(now: t250).first?.eta, 350)

        // At maturity (600s later), it transitions to Ready without waiting for a poll.
        let t600 = fetchTime.addingTimeInterval(600)
        let snapAtT600 = appState.makeNextActionSnapshot(now: t600)
        XCTAssertNil(snapAtT600.cityBankMaturesAt)
        XCTAssertTrue(snapAtT600.cityBankReady)
        XCTAssertTrue(appState.nextEvents(now: t600).first?.isReady == true)

        // Zero balance produces no City Bank event.
        appState.player.moneyData = MoneyData(cityBankAmount: 0, cityBankTimeLeft: 0)
        let emptySnap = appState.makeNextActionSnapshot(now: fetchTime)
        XCTAssertNil(emptySnap.cityBankMaturesAt)
        XCTAssertFalse(emptySnap.cityBankReady)

        // Overflowing time_left does not falsely mark ready.
        appState.player.moneyData = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: Int.max)
        let overflowSnap = appState.makeNextActionSnapshot(now: fetchTime)
        XCTAssertNil(overflowSnap.cityBankMaturesAt)
        XCTAssertFalse(overflowSnap.cityBankReady)
    }
}
