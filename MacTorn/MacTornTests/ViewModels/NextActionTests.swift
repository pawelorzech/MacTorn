import Observation
import SwiftUI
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
        let versionBeforeMoneyUpdate = appState.player.nextActionInputsVersion
        appState.player.moneyData = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: 600)
        XCTAssertEqual(appState.player.nextActionInputsVersion, versionBeforeMoneyUpdate &+ 1)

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

        // Positive balance with missing/invalid time_left stays unconfirmed (never marked ready).
        appState.player.moneyData = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: nil)
        let unknownTimerSnap = appState.makeNextActionSnapshot(now: fetchTime)
        XCTAssertNil(unknownTimerSnap.cityBankMaturesAt)
        XCTAssertFalse(unknownTimerSnap.cityBankReady)
        XCTAssertTrue(appState.nextEvents(now: fetchTime).filter { $0.category == .cityBank }.isEmpty)
    }

    @MainActor
    func testAppStateMakeNextActionSnapshot_racingCountdownAndReadyActionTransition() {
        let appState = AppState(session: MockNetworkSession(), defaults: .createMockDefaults())
        defer { appState.stopPolling() }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let nowUnix = Int(now.timeIntervalSince1970)

        // Unfetched racing produces neither countdown nor Ready now button.
        XCTAssertNil(appState.makeNextActionSnapshot(now: now).raceFinishesAt)
        XCTAssertFalse(appState.makeNextActionSnapshot(now: now).racingReady)
        XCTAssertFalse(NextUpSection.readyActions(
            events: appState.nextEvents(now: now),
            player: appState.player,
            hiddenCategories: [],
            now: now
        ).contains { $0.id == "racing" })

        // Fetched idle racing (no active race) produces neither countdown nor Ready now button.
        appState.player.racing = RacingStatus(activeRace: nil)
        let idleSnap = appState.makeNextActionSnapshot(now: now)
        XCTAssertNil(idleSnap.raceFinishesAt)
        XCTAssertFalse(idleSnap.racingReady)
        let idleEvents = appState.nextEvents(now: now)
        XCTAssertTrue(idleEvents.filter { $0.category == .racing }.isEmpty)
        XCTAssertFalse(NextUpSection.readyActions(
            events: idleEvents,
            player: appState.player,
            hiddenCategories: [],
            now: now
        ).contains { $0.id == "racing" })

        // Open race without a finish timestamp produces neither countdown nor Ready now button.
        appState.player.racing = RacingStatus(activeRace: ActiveRace(id: 98, title: "Waiting", finishesAt: nil))
        let openSnap = appState.makeNextActionSnapshot(now: now)
        XCTAssertNil(openSnap.raceFinishesAt)
        XCTAssertFalse(openSnap.racingReady)
        XCTAssertFalse(NextUpSection.readyActions(
            events: appState.nextEvents(now: now),
            player: appState.player,
            hiddenCategories: [],
            now: now
        ).contains { $0.id == "racing" })

        // Active race bumps nextActionInputsVersion and produces a future countdown.
        let versionBefore = appState.player.nextActionInputsVersion
        appState.player.racing = RacingStatus(activeRace: ActiveRace(id: 99, title: "Mudpit", finishesAt: nowUnix + 600))
        XCTAssertEqual(appState.player.nextActionInputsVersion, versionBefore &+ 1)

        let activeSnap = appState.makeNextActionSnapshot(now: now)
        XCTAssertEqual(activeSnap.raceFinishesAt, nowUnix + 600)
        XCTAssertFalse(activeSnap.racingReady)
        let activeEvents = appState.nextEvents(now: now)
        XCTAssertEqual(activeEvents.first?.category, .racing)
        XCTAssertEqual(activeEvents.first?.title, "Race finishes")
        XCTAssertEqual(activeEvents.first?.eta, 600)
        XCTAssertFalse(NextUpSection.readyActions(
            events: activeEvents,
            player: appState.player,
            hiddenCategories: [],
            now: now
        ).contains { $0.id == "racing" })

        // Once finish timestamp passes, transitions to ready without waiting for a poll.
        let afterFinish = now.addingTimeInterval(600)
        let finishedSnap = appState.makeNextActionSnapshot(now: afterFinish)
        XCTAssertNil(finishedSnap.raceFinishesAt)
        XCTAssertTrue(finishedSnap.racingReady)
        let readyButtons = NextUpSection.readyActions(
            events: appState.nextEvents(now: afterFinish),
            player: appState.player,
            hiddenCategories: [],
            now: afterFinish
        )
        let racingButton = readyButtons.first { $0.id == "racing" }
        XCTAssertEqual(racingButton?.title, "Racing")
        XCTAssertEqual(racingButton?.url, TornLink.racing)
        XCTAssertTrue(NextUpSection.readyActions(
            events: [],
            player: appState.player,
            hiddenCategories: [],
            now: afterFinish
        ).contains { $0.id == "racing" })

        // Hiding .racing removes both the ready action and timeline event.
        XCTAssertFalse(NextUpSection.readyActions(
            events: appState.nextEvents(now: afterFinish),
            player: appState.player,
            hiddenCategories: [.racing],
            now: afterFinish
        ).contains { $0.id == "racing" })
    }

    func testPropertyRentOrderedSoonestFirstAndCanBeHidden() {
        let s = snapshot {
            $0.drugReadyAt = now + 4_320
            $0.propertyRentEndsAt = now + 2 * 86_400
            $0.propertyRentTitle = "Property rent · Private Island"
            $0.cityBankMaturesAt = now + 4 * 86_400
        }
        let events = engine.events(from: s)
        XCTAssertEqual(events.map(\.category), [.drug, .propertyRent, .cityBank])
        let rentEvent = events[1]
        XCTAssertEqual(rentEvent.title, "Property rent · Private Island")
        XCTAssertEqual(rentEvent.systemImage, "house.fill")
        XCTAssertEqual(NextActionCategory.propertyRent.label, "Property rent")
        XCTAssertEqual(rentEvent.eta, 2 * 86_400)
        XCTAssertFalse(rentEvent.isReady)

        let defaultTitleSnapshot = snapshot {
            $0.propertyRentEndsAt = now + 86_400
        }
        XCTAssertEqual(engine.events(from: defaultTitleSnapshot).first?.title, "Property rent")

        let filtered = engine.events(from: s, hidden: [.propertyRent])
        XCTAssertEqual(filtered.map(\.category), [.drug, .cityBank])
    }

    @MainActor
    func testAppStateMakeNextActionSnapshot_propertyRentFiltersThresholdAndTenantsAndPicksSoonest() {
        let appState = AppState(session: MockNetworkSession(), defaults: .createMockDefaults())
        defer { appState.stopPolling() }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let nowUnix = Int(now.timeIntervalSince1970)
        appState.alertPreferences.propertyRentLeadDays = 3
        appState.alertPreferences.propertyRentIncludeTenants = false

        // Non-urgent lease (> 3d) and tenant lease (excluded by default) produce no Next Up event.
        let versionBefore = appState.player.nextActionInputsVersion
        appState.player.propertiesData = [
            PropertyInfo(id: 1, propertyType: "Private Island", status: "Rented from Alice", rented: true, rentDaysLeft: 10),
            PropertyInfo(id: 2, propertyType: "Mansion", status: "Owned by you and rented to Bob", rented: true, rentDaysLeft: 1),
        ]
        XCTAssertEqual(appState.player.nextActionInputsVersion, versionBefore &+ 1)
        XCTAssertTrue(appState.nextEvents(now: now).filter { $0.category == .propertyRent }.isEmpty)

        // Enabling tenant leases surfaces the 1-day tenant Mansion.
        appState.alertPreferences.propertyRentIncludeTenants = true
        let tenantEvent = appState.nextEvents(now: now).first { $0.category == .propertyRent }
        XCTAssertEqual(tenantEvent?.title, "Tenant lease · Mansion")
        XCTAssertEqual(tenantEvent?.fireAt, nowUnix + 86_400)

        // When both own and tenant leases are eligible, picks the soonest (or own lease on tie).
        appState.player.propertiesData = [
            PropertyInfo(id: 2, propertyType: "Mansion", status: "Owned by you and rented to Bob", rented: true, rentDaysLeft: 2),
            PropertyInfo(id: 3, propertyType: "Private Island", status: "Rented from Alice", rented: true, rentDaysLeft: 2),
        ]
        let tieEvent = appState.nextEvents(now: now).first { $0.category == .propertyRent }
        XCTAssertEqual(tieEvent?.title, "Property rent · Private Island")
        XCTAssertEqual(tieEvent?.fireAt, nowUnix + 2 * 86_400)

        // Hiding .propertyRent removes it from Next Up.
        appState.hiddenNextActionCategories.insert(.propertyRent)
        XCTAssertTrue(appState.nextEvents(now: now).filter { $0.category == .propertyRent }.isEmpty)
        appState.hiddenNextActionCategories.remove(.propertyRent)

        // Renewing above threshold hides it again.
        appState.player.propertiesData = [
            PropertyInfo(id: 3, propertyType: "Private Island", status: "Rented from Alice", rented: true, rentDaysLeft: 30),
        ]
        XCTAssertTrue(appState.nextEvents(now: now).filter { $0.category == .propertyRent }.isEmpty)
    }

    @MainActor
    func testAppStateMakeNextActionSnapshot_propertyRentLeadDaysAndTenantsApplyWhenBannersDisabled() {
        let appState = AppState(session: MockNetworkSession(), defaults: .createMockDefaults())
        defer { appState.stopPolling() }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let nowUnix = Int(now.timeIntervalSince1970)
        appState.alertPreferences.propertyRentExpiringEnabled = false
        appState.alertPreferences.propertyRentLeadDays = 1
        appState.alertPreferences.propertyRentIncludeTenants = false

        appState.player.propertiesData = [
            PropertyInfo(id: 10, propertyType: "Private Island", status: "Rented from Alice", rented: true, rentDaysLeft: 5),
            PropertyInfo(id: 11, propertyType: "Mansion", status: "Owned by you and rented to Bob", rented: true, rentDaysLeft: 2),
        ]

        // At 1-day lead time with tenants excluded, neither lease surfaces in Next Up.
        XCTAssertTrue(appState.nextEvents(now: now).filter { $0.category == .propertyRent }.isEmpty)

        // Widening lead time to 7 days surfaces the player's own 5-day lease even with banners off.
        appState.alertPreferences.propertyRentLeadDays = 7
        let ownEvent = appState.nextEvents(now: now).first { $0.category == .propertyRent }
        XCTAssertEqual(ownEvent?.title, "Property rent · Private Island")
        XCTAssertEqual(ownEvent?.fireAt, nowUnix + 5 * 86_400)

        // Including tenant leases surfaces the sooner 2-day tenant lease with tenant terminology.
        appState.alertPreferences.propertyRentIncludeTenants = true
        let tenantEvent = appState.nextEvents(now: now).first { $0.category == .propertyRent }
        XCTAssertEqual(tenantEvent?.title, "Tenant lease · Mansion")
        XCTAssertEqual(tenantEvent?.fireAt, nowUnix + 2 * 86_400)
    }

    @MainActor
    func testNextUpSection_overridesOCReadyTitleAndToneWhenItemMissingWithoutChangingEngine() {
        let s = snapshot { $0.ocReadyAt = now + 3_600 }
        let events = engine.events(from: s)
        let ocEvent = events.first { $0.category == .organizedCrime }
        XCTAssertEqual(ocEvent?.title, "OC ready", "NextActionEngine remains purely time-based")

        guard let ocEvent else {
            XCTFail("Expected .organizedCrime event")
            return
        }
        XCTAssertEqual(NextUpSection.displayTitle(for: ocEvent, hasMissingOCItem: false), "OC ready")
        XCTAssertEqual(NextUpSection.displayTitle(for: ocEvent, hasMissingOCItem: true), "OC (missing item)")
        XCTAssertFalse(NextUpSection.displayTitle(for: ocEvent, hasMissingOCItem: true).contains("ready"))
        XCTAssertEqual(NextUpSection.rowTone(for: .organizedCrime, remaining: 3_600, hasMissingOCItem: false), .counting)
        XCTAssertEqual(NextUpSection.rowTone(for: .organizedCrime, remaining: 3_600, hasMissingOCItem: true), .alert)

        // Unrelated categories are unaffected when an OC item is missing.
        let energyEvent = NextEvent(category: .energy, title: "Energy full", fireAt: now + 600, eta: 600)
        XCTAssertEqual(NextUpSection.displayTitle(for: energyEvent, hasMissingOCItem: true), "Energy full")
        XCTAssertEqual(NextUpSection.rowTone(for: .energy, remaining: 600, hasMissingOCItem: true), .counting)
    }
}

final class NextUpTimelineScheduleTests: XCTestCase {
    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    func testBoardTransitionDates_includesExpiryThresholdStockBonusCutoffAndLocalMidnight() {
        let calendar = utcCalendar()
        let now = calendar.date(from: DateComponents(year: 2026, month: 5, day: 20, hour: 12, minute: 0, second: 0))!
        let serverClock = ServerClock(offset: 120)
        let nowUnix = serverClock.serverUnix(now)

        let energyFireAt = nowUnix + 600
        let educationFireAt = nowUnix + 90_000
        let hiddenDrugEndsAt = nowUnix + 1_800

        let events = [
            NextEvent(category: .energy, title: "Energy full", fireAt: energyFireAt, eta: 600),
            NextEvent(category: .education, title: "Course complete", fireAt: educationFireAt, eta: 90_000),
        ]
        let cooldownEnds = CooldownEnds(drugEndsAt: hiddenDrugEndsAt, boosterEndsAt: 0, medicalEndsAt: 0)
        let stockCheckedAt = now.addingTimeInterval(-120)

        let dates = NextUpSchedule.boardTransitionDates(
            events: events,
            cooldownEnds: cooldownEnds,
            serverClock: serverClock,
            stockBonusCheckedAt: stockCheckedAt,
            now: now,
            calendar: calendar
        )

        let expectedStockCutoff = now.addingTimeInterval(480)
        let expectedEnergyExpiry = serverClock.localDate(forServerTimestamp: energyFireAt)
        let expectedHiddenDrugExpiry = serverClock.localDate(forServerTimestamp: hiddenDrugEndsAt)
        let expectedThresholdCrossing = serverClock.localDate(forServerTimestamp: educationFireAt - 86_399)
        let expectedMidnight = calendar.date(from: DateComponents(year: 2026, month: 5, day: 21, hour: 0, minute: 0, second: 0))!
        let expectedEducationExpiry = serverClock.localDate(forServerTimestamp: educationFireAt)

        XCTAssertEqual(
            dates,
            [
                expectedStockCutoff,
                expectedEnergyExpiry,
                expectedHiddenDrugExpiry,
                expectedThresholdCrossing,
                expectedMidnight,
                expectedEducationExpiry,
            ]
        )
    }

    func testBoardTransitionDates_excludesPastStockCutoffChainAndReadyEvents() {
        let calendar = utcCalendar()
        let now = calendar.date(from: DateComponents(year: 2026, month: 5, day: 20, hour: 12, minute: 0, second: 0))!
        let serverClock = ServerClock.synchronized
        let nowUnix = serverClock.serverUnix(now)

        let events = [
            NextEvent(category: .refills, title: "Refills available", fireAt: nowUnix, eta: 0),
            NextEvent(category: .chain, title: "Chain timeout", fireAt: nowUnix + 180, eta: 180),
        ]

        let dates = NextUpSchedule.boardTransitionDates(
            events: events,
            cooldownEnds: nil,
            serverClock: serverClock,
            stockBonusCheckedAt: now.addingTimeInterval(-700),
            now: now,
            calendar: calendar
        )

        let expectedMidnight = calendar.date(from: DateComponents(year: 2026, month: 5, day: 21, hour: 0, minute: 0, second: 0))!
        XCTAssertEqual(dates, [expectedMidnight])
    }

    func testCoarseRowTransitionDates_alignsToHourlyCoarseDurationChanges() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let serverClock = ServerClock.synchronized
        let nowUnix = serverClock.serverUnix(now)

        // 90_050s = 25h 0m 50s -> "1d 1h". Drops to "1d 0h" at +51s (89_999s) and to 23:59:59 at +3_651s (86_399s).
        let fireAt = nowUnix + 90_050
        XCTAssertEqual(NextUpSchedule.rowCadence(remainingSeconds: 90_050), .coarse)
        XCTAssertEqual(NextUpSchedule.rowCadence(remainingSeconds: 86_400), .coarse)
        XCTAssertEqual(NextUpSchedule.rowCadence(remainingSeconds: 86_399), .perSecond)

        let transitions = NextUpSchedule.coarseRowTransitionDates(
            fireAt: fireAt,
            serverClock: serverClock,
            now: now
        )

        XCTAssertEqual(transitions, [
            now.addingTimeInterval(51),
            now.addingTimeInterval(3_651),
        ])
        XCTAssertEqual(TornFormatter.coarseDuration(fireAt - serverClock.serverUnix(now)), "1d 1h")
        XCTAssertEqual(TornFormatter.coarseDuration(fireAt - serverClock.serverUnix(transitions[0])), "1d 0h")
        XCTAssertLessThan(fireAt - serverClock.serverUnix(transitions[1]), NextUpSchedule.coarseThresholdSeconds)

        // Under-24-hour events use 1Hz leaf cadence rather than coarse transitions.
        XCTAssertTrue(
            NextUpSchedule.coarseRowTransitionDates(fireAt: nowUnix + 3_600, serverClock: serverClock, now: now).isEmpty
        )

        // Very long multi-week timers stay bounded by `maxEntries`.
        let thirtyDays = NextUpSchedule.coarseRowTransitionDates(
            fireAt: nowUnix + 30 * 86_400,
            serverClock: serverClock,
            now: now,
            maxEntries: 25
        )
        XCTAssertEqual(thirtyDays.count, 25)
    }

    func testOuterBoardSchedule_zeroPerSecondTicksInOneMinuteWindowRegression() {
        let calendar = utcCalendar()
        let now = calendar.date(from: DateComponents(year: 2026, month: 5, day: 20, hour: 12, minute: 0, second: 0))!
        let oneMinuteLater = now.addingTimeInterval(60)
        let serverClock = ServerClock.synchronized
        let nowUnix = serverClock.serverUnix(now)

        // Scenario 1: Ready actions + multi-day timer only (no boundary inside 60s).
        let readyAndMultiDayDates = NextUpSchedule.boardScheduleDates(
            events: [
                NextEvent(category: .refills, title: "Refills available", fireAt: nowUnix, eta: 0),
                NextEvent(category: .education, title: "Course complete", fireAt: nowUnix + 2 * 86_400, eta: 2 * 86_400),
            ],
            cooldownEnds: CooldownEnds(drugEndsAt: 0, boosterEndsAt: 0, medicalEndsAt: 0),
            serverClock: serverClock,
            stockBonusCheckedAt: nil,
            now: now,
            calendar: calendar
        )
        let readyEntries = Array(ExplicitTimelineSchedule(readyAndMultiDayDates).entries(from: now, mode: .normal))
        let readyTicksInMinute = readyEntries.filter { $0 > now && $0 < oneMinuteLater }
        XCTAssertEqual(readyTicksInMinute.count, 0, "Outer board must not rebuild at 1Hz when only ready actions or multi-day timers are shown")

        // Scenario 2: Active under-24h countdown + active chain (no boundary inside 60s).
        let activeCountdownDates = NextUpSchedule.boardScheduleDates(
            events: [
                NextEvent(category: .chain, title: "Chain timeout", fireAt: nowUnix + 180, eta: 180),
                NextEvent(category: .energy, title: "Energy full", fireAt: nowUnix + 600, eta: 600),
            ],
            cooldownEnds: nil,
            serverClock: serverClock,
            stockBonusCheckedAt: nil,
            now: now,
            calendar: calendar
        )
        let activeEntries = Array(ExplicitTimelineSchedule(activeCountdownDates).entries(from: now, mode: .normal))
        let activeTicksInMinute = activeEntries.filter { $0 > now && $0 < oneMinuteLater }
        XCTAssertEqual(activeTicksInMinute.count, 0, "Outer board must not tick at 1Hz during active countdowns or faction chains")
    }

    // MARK: - Destination Labels & Event Routing (All 23 Categories)

    func testAllNextActionCategoriesHaveNonEmptyDestinationLabels() {
        XCTAssertEqual(NextActionCategory.allCases.count, 23)

        for category in NextActionCategory.allCases {
            XCTAssertFalse(category.destinationLabel.isEmpty, "Destination label must be non-empty for \(category.rawValue)")
        }

        XCTAssertEqual(NextActionCategory.virus.destinationLabel, "Open Computer")
    }

    func testNPCLootEventOpensTheAttackPageOrNothing() {
        var snapshot = NextActionSnapshot(now: 1_700_000_000)
        snapshot.npcLootAt = snapshot.now + 900
        XCTAssertNil(NextActionEngine().events(from: snapshot).first?.destination())

        snapshot.npcLootTargetID = 4
        XCTAssertEqual(NextActionEngine().events(from: snapshot).first?.destination()?.fallbackURL, TornLink.attack(4))
    }

    // MARK: - Narrow Travel Conflict Snapshot

    @MainActor
    func testMakeTravelConflictSnapshotMatchesMakeNextActionSnapshotForAllSixTravelTimers() throws {
        let appState = AppState(session: MockNetworkSession(), defaults: .createMockDefaults())
        defer { appState.stopPolling() }

        let fetchTime = Date(timeIntervalSince1970: 1_700_000_000)
        // Include clock skew so serverClock alignment is verified too.
        appState.player.serverClock = ServerClock(anchor: 1_700_000_060, localNow: fetchTime)
        appState.player.lastFetchTime = fetchTime
        let nowUnix = appState.player.serverClock.serverUnix(fetchTime)

        let barsDict: [String: Any] = [
            "energy": ["current": 100, "maximum": 150, "fulltime": 1_800],
            "nerve": ["current": 40, "maximum": 60, "fulltime": 2_400],
            "life": ["current": 500, "maximum": 1_000, "fulltime": 900],
            "happy": ["current": 4_000, "maximum": 5_000, "fulltime": 600],
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: barsDict)
        appState.player.data = try JSONDecoder().decode(TornResponse.self, from: jsonData)
        appState.player.cooldownEnds = CooldownEnds(
            drugEndsAt: nowUnix + 3_600,
            boosterEndsAt: nowUnix + 7_200,
            medicalEndsAt: nowUnix + 1_200
        )
        appState.player.organizedCrime = OrganizedCrime2(id: 42, name: "Stage Fright", readyAt: nowUnix + 5_400)

        // Populate unrelated Next Action inputs that makeTravelConflictSnapshot must omit.
        appState.player.education = EducationStatus(current: CurrentEducation(id: 1, until: nowUnix + 1_500))
        appState.player.refills = Refills(energy: false, nerve: true, token: true)
        appState.player.virus = VirusProgramming(itemID: 1, name: "Trojan", until: nowUnix + 2_000)
        appState.player.moneyData = MoneyData(cityBankAmount: 1_000_000, cityBankTimeLeft: 900)
        appState.player.racing = RacingStatus(activeRace: ActiveRace(id: 7, title: "Mudpit", finishesAt: nowUnix + 800))

        let full = appState.makeNextActionSnapshot(now: fetchTime)
        let narrow = appState.makeTravelConflictSnapshot(now: fetchTime)

        XCTAssertEqual(narrow.now, full.now)
        XCTAssertEqual(narrow.energyFullAt, full.energyFullAt)
        XCTAssertEqual(narrow.nerveFullAt, full.nerveFullAt)
        XCTAssertEqual(narrow.drugReadyAt, full.drugReadyAt)
        XCTAssertEqual(narrow.medicalReadyAt, full.medicalReadyAt)
        XCTAssertEqual(narrow.boosterReadyAt, full.boosterReadyAt)
        XCTAssertEqual(narrow.ocReadyAt, full.ocReadyAt)

        XCTAssertEqual(
            TravelConflictEvaluator.activeDeadlines(in: narrow),
            TravelConflictEvaluator.activeDeadlines(in: full)
        )
        XCTAssertEqual(
            TravelConflictEvaluator.summariesByDestination(method: .airstrip, snapshot: narrow),
            TravelConflictEvaluator.summariesByDestination(method: .airstrip, snapshot: full)
        )

        // Unrelated fields are intentionally left unset on the narrow snapshot.
        XCTAssertNil(narrow.happyFullAt)
        XCTAssertNil(narrow.lifeFullAt)
        XCTAssertNil(narrow.educationEndsAt)
        XCTAssertFalse(narrow.refillsAvailable)
        XCTAssertNil(narrow.virusFinishesAt)
        XCTAssertNil(narrow.cityBankMaturesAt)
        XCTAssertNil(narrow.raceFinishesAt)
    }

    @MainActor
    func testMakeTravelConflictSnapshotDoesNotObserveUnrelatedStoreMutations() {
        let appState = AppState(session: MockNetworkSession(), defaults: .createMockDefaults())
        defer { appState.stopPolling() }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let nowUnix = Int(now.timeIntervalSince1970)

        let unrelatedChanges = NextActionObservationCounter()
        withObservationTracking {
            _ = appState.makeTravelConflictSnapshot(now: now)
        } onChange: {
            unrelatedChanges.increment()
        }

        // Mutate unrelated @Observable inputs that makeNextActionSnapshot reads.
        appState.player.education = EducationStatus(current: CurrentEducation(id: 1, until: nowUnix + 3_600))
        appState.player.refills = Refills(energy: false, nerve: true, token: true)
        appState.player.virus = VirusProgramming(itemID: 1, name: "Trojan", until: nowUnix + 7_200)
        appState.player.moneyData = MoneyData(cityBankAmount: 500_000, cityBankTimeLeft: 1_200)
        appState.player.racing = RacingStatus(activeRace: ActiveRace(id: 3, title: "Sprint", finishesAt: nowUnix + 900))
        appState.player.propertiesData = []
        appState.notifications.alertPreferences.propertyRentLeadDays = 5
        XCTAssertEqual(
            unrelatedChanges.count,
            0,
            "Unrelated store mutations must not invalidate makeTravelConflictSnapshot observers"
        )

        // Mutating one of the 6 tracked travel timers must invalidate the observer.
        appState.player.cooldownEnds = CooldownEnds(drugEndsAt: nowUnix + 1_800, boosterEndsAt: 0, medicalEndsAt: 0)
        XCTAssertEqual(unrelatedChanges.count, 1)

        // Verify Organized Crime changes also invalidate the observer.
        let ocChanges = NextActionObservationCounter()
        withObservationTracking {
            _ = appState.makeTravelConflictSnapshot(now: now)
        } onChange: {
            ocChanges.increment()
        }
        appState.player.organizedCrime = OrganizedCrime2(id: 9, name: "OC", readyAt: nowUnix + 3_600)
        XCTAssertEqual(ocChanges.count, 1)

        // Verify Ranked War changes also invalidate the travel conflict snapshot observer.
        let warChanges = NextActionObservationCounter()
        withObservationTracking {
            _ = appState.makeTravelConflictSnapshot(now: now)
        } onChange: {
            warChanges.increment()
        }
        appState.faction.wars = [
            RankedWar(id: 77, start: nowUnix + 5_400, end: 0, target: 1_250, winner: nil, factions: [])
        ]
        XCTAssertEqual(warChanges.count, 1)
        XCTAssertEqual(appState.makeTravelConflictSnapshot(now: now).rankedWarStartAt, nowUnix + 5_400)
    }

    @MainActor
    func testUpcomingRankedWarAppearsInNextEventsAndClearsOnceStarted() throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let nowUnix = Int(now.timeIntervalSince1970)
        let appState = AppState(
            session: MockNetworkSession(),
            defaults: .createMockDefaults(),
            time: MutableTimeSource(now),
            hydratePersistedStateSynchronously: true
        )
        defer { appState.stopPolling() }

        let upcomingWar = RankedWar(
            id: 501,
            start: nowUnix + 7_200,
            end: 0,
            target: 1_250,
            winner: nil,
            factions: [
                RankedWarFaction(id: 1, name: "Monarch", score: 0, chain: 0),
                RankedWarFaction(id: 2, name: "Natural Selection", score: 0, chain: 0),
            ]
        )
        appState.faction.wars = [upcomingWar]

        let events = appState.nextEvents(now: now)
        let warEvent = try XCTUnwrap(events.first { $0.category == .rankedWarStart })
        XCTAssertEqual(warEvent.fireAt, nowUnix + 7_200)
        XCTAssertEqual(warEvent.eta, 7_200)
        XCTAssertEqual(warEvent.title, "Ranked war starts")

        // Once kickoff time is reached, the event drops out of Next Up.
        let atKickoff = Date(timeIntervalSince1970: TimeInterval(nowUnix + 7_200))
        XCTAssertNil(appState.nextEvents(now: atKickoff).first { $0.category == .rankedWarStart })
    }
}

private final class NextActionObservationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    func increment() {
        lock.withLock { storage += 1 }
    }

    var count: Int {
        lock.withLock { storage }
    }
}

final class NextUpDestinationTests: XCTestCase {
    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    func testModuleBackedCategories_routeToExpectedTabsWithVerifiedWebFallbacks() throws {
        let expected: [(NextActionCategory, AppTab, URL, String)] = [
            (.travel, .travel, TornLink.travelAgency, "Torn Travel Agency"),
            (.organizedCrime, .faction, TornLink.factionCrimes, "Torn Faction Crimes"),
            (.cityBank, .money, TornLink.bank, "Torn City Bank"),
            (.stockBonus, .stocks, TornLink.stocks, "Torn Stocks"),
            (.chain, .faction, TornLink.factionWars, "Torn Faction"),
            (.rankedWarStart, .faction, TornLink.factionWars, "Torn Faction Wars"),
        ]

        for (category, expectedTab, expectedFallback, expectedPage) in expected {
            let destination = try XCTUnwrap(NextUpDestination.resolve(for: category))
            XCTAssertEqual(destination.tab, expectedTab, "Unexpected tab for \(category)")
            XCTAssertEqual(destination.fallbackURL, expectedFallback, "Unexpected fallback URL for \(category)")
            XCTAssertTrue(BrowserManager.isWebURL(destination.fallbackURL), "Fallback URL must be web URL for \(category)")

            // With navigation available -> in-app tab selection + chevron cue + tab hint
            XCTAssertEqual(destination.action(hasNavigation: true), .selectTab(expectedTab))
            XCTAssertEqual(destination.cue(hasNavigation: true), .inAppTab)
            XCTAssertEqual(destination.cue(hasNavigation: true).systemImage, "chevron.right")
            XCTAssertEqual(
                destination.accessibilityHint(hasNavigation: true),
                "Opens \(expectedTab.rawValue) tab in MacTorn"
            )

            // Without navigation -> Torn web fallback + external link cue + browser hint
            XCTAssertEqual(destination.action(hasNavigation: false), .openURL(expectedFallback))
            XCTAssertEqual(destination.cue(hasNavigation: false), .externalLink)
            XCTAssertEqual(destination.cue(hasNavigation: false).systemImage, "arrow.up.right")
            XCTAssertEqual(
                destination.accessibilityHint(hasNavigation: false),
                "Opens \(expectedPage) in your browser"
            )
        }

        // Property rent routes to Money with the Properties section expanded.
        let propertyDestination = try XCTUnwrap(NextUpDestination.resolve(for: .propertyRent))
        XCTAssertEqual(propertyDestination.tab, .money)
        XCTAssertEqual(propertyDestination.fallbackURL, TornLink.properties)
        XCTAssertTrue(BrowserManager.isWebURL(propertyDestination.fallbackURL))
        XCTAssertEqual(propertyDestination.action(hasNavigation: true), .selectMoneyProperties)
        XCTAssertEqual(propertyDestination.cue(hasNavigation: true), .inAppTab)
        XCTAssertEqual(
            propertyDestination.accessibilityHint(hasNavigation: true),
            "Opens Properties in Money tab in MacTorn"
        )
        XCTAssertEqual(propertyDestination.action(hasNavigation: false), .openURL(TornLink.properties))
        XCTAssertEqual(propertyDestination.cue(hasNavigation: false), .externalLink)
        XCTAssertEqual(
            propertyDestination.accessibilityHint(hasNavigation: false),
            "Opens Torn Properties in your browser"
        )
    }

    func testTornOnlyCategories_routeToVerifiedTornLinks() throws {
        XCTAssertEqual(TornLink.jail, TornLink.page("jailview.php"))
        XCTAssertEqual(TornLink.jail.absoluteString, "https://www.torn.com/jailview.php")

        let expected: [(NextActionCategory, URL, String)] = [
            (.energy, TornLink.gym, "Torn Gym"),
            (.happy, TornLink.gym, "Torn Gym"),
            (.nerve, TornLink.crimes, "Torn Crimes"),
            (.virus, TornLink.computer, "Torn Computer"),
            (.life, TornLink.hospital, "Torn Hospital"),
            (.hospital, TornLink.hospital, "Torn Hospital"),
            (.jail, TornLink.page("jailview.php"), "Torn Jail"),
            (.drug, TornLink.drugItems, "Torn Drugs"),
            (.medical, TornLink.medicalItems, "Torn Medical Items"),
            (.booster, TornLink.boosterItems, "Torn Boosters"),
            (.education, TornLink.education, "Torn Education"),
            (.racing, TornLink.racing, "Torn Racing"),
            (.refills, TornLink.points, "Torn Points"),
            (.npcLoot, TornLink.attack(4), "Torn Attack"),
            (.mission, TornLink.missions, "Torn Missions"),
        ]

        for (category, expectedURL, expectedPage) in expected {
            let destination = try XCTUnwrap(NextUpDestination.resolve(for: category, npcID: 4))
            XCTAssertNil(destination.tab, "Expected web-only destination for \(category)")
            XCTAssertEqual(destination.fallbackURL, expectedURL, "Unexpected URL for \(category)")
            XCTAssertTrue(BrowserManager.isWebURL(destination.fallbackURL), "URL must be web URL for \(category)")

            for hasNavigation in [true, false] {
                XCTAssertEqual(destination.action(hasNavigation: hasNavigation), .openURL(expectedURL))
                XCTAssertEqual(destination.cue(hasNavigation: hasNavigation), .externalLink)
                XCTAssertEqual(destination.cue(hasNavigation: hasNavigation).systemImage, "arrow.up.right")
                XCTAssertEqual(
                    destination.accessibilityHint(hasNavigation: hasNavigation),
                    "Opens \(expectedPage) in your browser"
                )
            }
        }
    }

    func testBoosterDestination_respectsBoosterCooldownTargetPreference() throws {
        let boosters = try XCTUnwrap(NextUpDestination.resolve(for: .booster, boosterTarget: .boosters))
        XCTAssertEqual(boosters.action(hasNavigation: true), .openURL(TornLink.boosterItems))
        XCTAssertEqual(boosters.accessibilityHint(hasNavigation: true), "Opens Torn Boosters in your browser")

        let alcohol = try XCTUnwrap(NextUpDestination.resolve(for: .booster, boosterTarget: .alcohol))
        XCTAssertEqual(alcohol.action(hasNavigation: true), .openURL(TornLink.alcoholItems))
        XCTAssertEqual(alcohol.accessibilityHint(hasNavigation: true), "Opens Torn Alcohol in your browser")
    }

    func testAllNextActionCategories_haveValidDestinationsAndNonEmptyHints() throws {
        XCTAssertEqual(NextActionCategory.allCases.count, 23)
        XCTAssertNil(NextUpDestination.resolve(for: .npcLoot))
        for category in NextActionCategory.allCases {
            let destination = try XCTUnwrap(NextUpDestination.resolve(for: category, npcID: 4))
            XCTAssertTrue(BrowserManager.isWebURL(destination.fallbackURL))
            XCTAssertFalse(destination.accessibilityHint(hasNavigation: true).isEmpty)
            XCTAssertFalse(destination.accessibilityHint(hasNavigation: false).isEmpty)
        }
    }

    @MainActor
    func testMissionNextActionSnapshotAndReadyActions() throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let nowUnix = Int(now.timeIntervalSince1970)
        let clock = MutableTimeSource(now)
        let appState = AppState(
            defaults: UserDefaults.createMockDefaults(),
            time: clock,
            hydratePersistedStateSynchronously: true
        )

        appState.player.missions = UserMissions(
            credits: 80,
            givers: [
                MissionGiver(id: 1, name: "Duke", contracts: [
                    MissionContract(title: "Undercover", status: "Accepted", expiresAt: nowUnix + 14_400),
                    MissionContract(title: "Shakedown", status: "Available"),
                    MissionContract(title: "Hired Muscle", status: "Available"),
                ]),
            ],
            rewards: []
        )

        let events = appState.nextEvents(now: now)
        let missionEvent = try XCTUnwrap(events.first { $0.category == .mission })
        XCTAssertEqual(missionEvent.title, "Mission: Undercover")
        XCTAssertEqual(missionEvent.detailPrefix, "Duke")
        XCTAssertEqual(missionEvent.fireAt, nowUnix + 14_400)
        XCTAssertEqual(missionEvent.destination()?.fallbackURL, TornLink.missions)

        let detail = try XCTUnwrap(NextUpSection.detailText(for: missionEvent, serverClock: .synchronized, now: now))
        XCTAssertTrue(detail.hasPrefix("Duke · "), "Expected giver prefix in detail text, got: \(detail)")

        // Ready now surfaces Missions when giver is at contract limit even while a contract counts down.
        let ready = NextUpSection.readyActions(
            events: events,
            player: appState.player,
            hiddenCategories: [],
            now: now
        )
        XCTAssertTrue(ready.contains { $0.id == "mission" && $0.title == "Missions" && $0.url == TornLink.missions })

        // Hiding .mission removes both the timeline row and the Ready now button.
        let hiddenReady = NextUpSection.readyActions(
            events: appState.nextEvents(now: now),
            player: appState.player,
            hiddenCategories: [.mission],
            now: now
        )
        XCTAssertFalse(hiddenReady.contains { $0.id == "mission" })
        appState.hiddenNextActionCategories.insert(.mission)
        XCTAssertFalse(appState.nextEvents(now: now).contains { $0.category == .mission })
    }

    @MainActor
    func testMissionReadyDetailText_formatsContractLimitsExpiringRewardsAndCombined() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let serverClock = ServerClock(offset: 120)
        let nowUnix = serverClock.serverUnix(now)

        XCTAssertNil(NextUpSection.missionReadyDetailText(missions: nil, serverClock: serverClock, now: now))
        XCTAssertNil(NextUpSection.missionReadyDetailText(missions: UserMissions(), serverClock: serverClock, now: now))

        let dukeFull = MissionGiver(id: 1, name: "Duke", contracts: [
            MissionContract(title: "One", status: "Accepted", expiresAt: nowUnix + 10_000),
            MissionContract(title: "Two", status: "Available"),
            MissionContract(title: "Three", status: "Available"),
        ])
        let georgeFull = MissionGiver(id: 2, name: "George", contracts: [
            MissionContract(title: "A", status: "Available"),
            MissionContract(title: "B", status: "Available"),
            MissionContract(title: "C", status: "Available"),
        ])

        XCTAssertEqual(
            NextUpSection.missionReadyDetailText(
                missions: UserMissions(givers: [dukeFull]),
                serverClock: serverClock,
                now: now
            ),
            "Duke at 3/3 contracts"
        )
        XCTAssertEqual(
            NextUpSection.missionReadyDetailText(
                missions: UserMissions(givers: [dukeFull, georgeFull]),
                serverClock: serverClock,
                now: now
            ),
            "Duke, George at 3/3 contracts"
        )

        let reward1ExpiresAt = nowUnix + 14_400
        let reward2ExpiresAt = nowUnix + 28_800
        let reward1 = MissionReward(
            type: "Item",
            details: MissionRewardDetails(id: 367, name: "Book : Ugly Energy"),
            expiresAt: reward1ExpiresAt
        )
        let reward2 = MissionReward(
            type: "Ammo",
            details: MissionRewardDetails(id: 999, name: "Hollow Point"),
            expiresAt: reward2ExpiresAt
        )
        let expectedWhen = NextUpSection.when(
            serverClock.localDate(forServerTimestamp: reward1ExpiresAt),
            from: now
        )

        XCTAssertEqual(
            NextUpSection.missionReadyDetailText(
                missions: UserMissions(rewards: [reward1]),
                serverClock: serverClock,
                now: now
            ),
            "Reward Book : Ugly Energy expires \(expectedWhen)"
        )
        XCTAssertEqual(
            NextUpSection.missionReadyDetailText(
                missions: UserMissions(rewards: [reward2, reward1]),
                serverClock: serverClock,
                now: now
            ),
            "Reward Book : Ugly Energy expires \(expectedWhen) (+1 more)"
        )
        XCTAssertEqual(
            NextUpSection.missionReadyDetailText(
                missions: UserMissions(givers: [dukeFull], rewards: [reward1]),
                serverClock: serverClock,
                now: now
            ),
            "Duke at 3/3 contracts · Reward Book : Ugly Energy expires \(expectedWhen)"
        )
    }

    @MainActor
    func testMissionReadyActions_spokenLabelIncludesReasonAndFallback() throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let nowUnix = Int(now.timeIntervalSince1970)
        let player = PlayerState()

        let dukeFull = MissionGiver(id: 1, name: "Duke", contracts: [
            MissionContract(title: "One", status: "Available"),
            MissionContract(title: "Two", status: "Available"),
            MissionContract(title: "Three", status: "Available"),
        ])
        let rewardExpiresAt = nowUnix + 14_400
        let reward = MissionReward(
            type: "Item",
            details: MissionRewardDetails(id: 367, name: "Book : Ugly Energy"),
            expiresAt: rewardExpiresAt
        )
        let expectedWhen = NextUpSection.when(
            player.serverClock.localDate(forServerTimestamp: rewardExpiresAt),
            from: now
        )

        // Giver at contract limit.
        player.missions = UserMissions(givers: [dukeFull])
        let giverAction = try XCTUnwrap(
            NextUpSection.readyActions(events: [], player: player, hiddenCategories: [], now: now)
                .first { $0.id == "mission" }
        )
        XCTAssertEqual(giverAction.spoken, "Open Torn Missions: Duke at 3/3 contracts")

        // Expiring reward only.
        player.missions = UserMissions(rewards: [reward])
        let rewardAction = try XCTUnwrap(
            NextUpSection.readyActions(events: [], player: player, hiddenCategories: [], now: now)
                .first { $0.id == "mission" }
        )
        XCTAssertEqual(
            rewardAction.spoken,
            "Open Torn Missions: Reward Book : Ugly Energy expires \(expectedWhen)"
        )

        // Both contract limit and expiring reward active.
        player.missions = UserMissions(givers: [dukeFull], rewards: [reward])
        let combinedAction = try XCTUnwrap(
            NextUpSection.readyActions(events: [], player: player, hiddenCategories: [], now: now)
                .first { $0.id == "mission" }
        )
        XCTAssertEqual(
            combinedAction.spoken,
            "Open Torn Missions: Duke at 3/3 contracts · Reward Book : Ugly Energy expires \(expectedWhen)"
        )

        // Fallback when ready mission event exists without populated UserMissions details.
        player.missions = nil
        let syntheticReady = [NextEvent(category: .mission, title: "Missions", fireAt: nowUnix, eta: 0)]
        let fallbackAction = try XCTUnwrap(
            NextUpSection.readyActions(events: syntheticReady, player: player, hiddenCategories: [], now: now)
                .first { $0.id == "mission" }
        )
        XCTAssertEqual(fallbackAction.spoken, "Open Torn Missions")
    }

    func testBoardTransitionDates_schedulesMissionRewardWindowEntryAndExpiryBoundaries() {
        let calendar = utcCalendar()
        let now = calendar.date(from: DateComponents(year: 2026, month: 5, day: 20, hour: 12, minute: 0, second: 0))!
        let serverClock = ServerClock(offset: 120)
        let nowUnix = serverClock.serverUnix(now)

        // Far reward (> 24h away): should schedule both window entry (expiresAt - 86_400) and expiry.
        let farExpiry = nowUnix + 120_000
        let farWindowEntry = farExpiry - UserMissions.rewardExpiryWindowSeconds
        // Near reward (already inside 24h window): should omit past window entry and include expiry.
        let nearExpiry = nowUnix + 10_800
        // Duplicate of nearExpiry to verify deduplication.
        // Past and nil rewards should be ignored.
        let missions = UserMissions(rewards: [
            MissionReward(type: "Item", details: MissionRewardDetails(id: 1, name: "Far"), expiresAt: farExpiry),
            MissionReward(type: "Item", details: MissionRewardDetails(id: 2, name: "Near"), expiresAt: nearExpiry),
            MissionReward(type: "Item", details: MissionRewardDetails(id: 3, name: "Near Dup"), expiresAt: nearExpiry),
            MissionReward(type: "Item", details: MissionRewardDetails(id: 4, name: "Expired"), expiresAt: nowUnix - 60),
            MissionReward(type: "Item", details: MissionRewardDetails(id: 5, name: "At Now"), expiresAt: nowUnix),
            MissionReward(type: "Item", details: MissionRewardDetails(id: 6, name: "No Expiry"), expiresAt: nil),
        ])

        let dates = NextUpSchedule.boardTransitionDates(
            events: [],
            cooldownEnds: nil,
            serverClock: serverClock,
            stockBonusCheckedAt: nil,
            missions: missions,
            now: now,
            calendar: calendar
        )

        let expectedNearExpiry = serverClock.localDate(forServerTimestamp: nearExpiry)
        let expectedFarWindowEntry = serverClock.localDate(forServerTimestamp: farWindowEntry)
        let expectedMidnight = calendar.date(from: DateComponents(year: 2026, month: 5, day: 21, hour: 0, minute: 0, second: 0))!
        let expectedFarExpiry = serverClock.localDate(forServerTimestamp: farExpiry)

        XCTAssertEqual(
            dates,
            [
                expectedNearExpiry,
                expectedFarWindowEntry,
                expectedMidnight,
                expectedFarExpiry,
            ]
        )

        let scheduleDates = NextUpSchedule.boardScheduleDates(
            events: [],
            cooldownEnds: nil,
            serverClock: serverClock,
            stockBonusCheckedAt: nil,
            missions: missions,
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(scheduleDates, [now] + dates)
    }

    @MainActor
    func testCalendarEventNextActionSnapshotAndWidgetSnapshot() throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let nowUnix = Int(now.timeIntervalSince1970)
        let clock = MutableTimeSource(now)
        let appState = AppState(
            defaults: UserDefaults.createMockDefaults(),
            time: clock,
            hydratePersistedStateSynchronously: true
        )

        // Upcoming calendar event surfaces with its title and start timestamp.
        let upcomingStart = now.addingTimeInterval(3_600)
        let upcomingEnd = upcomingStart.addingTimeInterval(86_400)
        appState.companion.calendarActivities = [
            (
                CalendarActivity(
                    title: "CaffeineCon",
                    description: "Double energy drink effect.",
                    start: Int(upcomingStart.timeIntervalSince1970),
                    end: Int(upcomingEnd.timeIntervalSince1970),
                    fixedStartTime: false
                ),
                false
            ),
        ]

        let upcomingEvents = appState.nextEvents(now: now)
        let upcomingEvent = try XCTUnwrap(upcomingEvents.first { $0.category == .calendarEvent })
        XCTAssertEqual(upcomingEvent.title, "CaffeineCon")
        XCTAssertEqual(upcomingEvent.fireAt, nowUnix + 3_600)
        XCTAssertEqual(upcomingEvent.destination()?.fallbackURL, TornLink.calendar)

        appState.player.data = try JSONDecoder().decode(TornResponse.self, from: Data("{}".utf8))
        let upcomingSnapshot = try XCTUnwrap(appState.makeWidgetSnapshot())
        let widgetEvent = try XCTUnwrap(upcomingSnapshot.events.first { $0.title == "CaffeineCon" })
        XCTAssertEqual(widgetEvent.date, upcomingStart)

        // Active calendar event takes precedence and counts down to its end.
        let activeStart = now.addingTimeInterval(-1_800)
        let activeEnd = now.addingTimeInterval(7_200)
        appState.companion.calendarActivities = [
            (
                CalendarActivity(
                    title: "Awareness Week",
                    description: "Increased city find rate.",
                    start: Int(activeStart.timeIntervalSince1970),
                    end: Int(activeEnd.timeIntervalSince1970),
                    fixedStartTime: false
                ),
                false
            ),
            (
                CalendarActivity(
                    title: "CaffeineCon",
                    description: "Double energy drink effect.",
                    start: Int(upcomingStart.timeIntervalSince1970),
                    end: Int(upcomingEnd.timeIntervalSince1970),
                    fixedStartTime: false
                ),
                false
            ),
        ]

        let activeEvents = appState.nextEvents(now: now)
        let activeEvent = try XCTUnwrap(activeEvents.first { $0.category == .calendarEvent })
        XCTAssertEqual(activeEvent.title, "Awareness Week ends")
        XCTAssertEqual(activeEvent.fireAt, nowUnix + 7_200)

        // Hiding .calendarEvent removes it from Next Up.
        appState.hiddenNextActionCategories.insert(.calendarEvent)
        XCTAssertFalse(appState.nextEvents(now: now).contains { $0.category == .calendarEvent })
    }
}
