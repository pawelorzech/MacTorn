import Observation
import SwiftUI
import XCTest
@testable import MacTorn

@MainActor
final class CompanionStoreTests: XCTestCase {
    func testOnDemandHistoryExplainsOfflineAndDoesNotSpendBudget() async {
        let session = MockNetworkSession()
        let app = makeApp(session)
        (app.connectivity as? ControllableConnectivity)?.goOffline()
        await app.companion.loadWarfare(.ranked)
        XCTAssertTrue(app.companion.errors["faction.warfareranked"]?.contains("No internet connection") == true)
        XCTAssertTrue(session.requestedURLs.isEmpty)
        XCTAssertTrue(app.requester.inFlight.isEmpty)
    }

    func testOptionalModuleExplainsMissingPermissionsBeforeBuildingNarrowedURL() async {
        let session = MockNetworkSession()
        let app = makeApp(session)
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 1, type: "Custom", faction: false),
            user: .init(id: 42, factionId: nil),
            selections: .init(user: ["bars"], faction: [], market: [], property: [], torn: [],
                              racing: [], forum: [], key: ["info"], company: [])
        )
        let value: CompetitionResponse? = await app.companion.request("user.competition")
        XCTAssertNil(value)
        XCTAssertNotNil(app.companion.errors["user.competition"])
        XCTAssertTrue(session.requestedURLs.isEmpty)
    }

    private func makeTempCacheURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacTornCompanionTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir.appendingPathComponent("item-catalog-cache.json", isDirectory: false)
    }

    private func makeApp(_ session: NetworkSession, defaults: UserDefaults = .createMockDefaults(),
                         time: TimeSource = SystemTimeSource()) -> AppState {
        AppState(session: session, connectivity: ControllableConnectivity(), defaults: defaults,
                 time: time,
                 accountSession: AccountSessionStore(defaults: defaults, credentialStore: CompanionTestKeyStore(), hydrateSynchronously: true),
                 itemCatalogCacheURL: makeTempCacheURL())
    }

    private func waitForCompanion(_ app: AppState) async {
        let tasks = Array(app.companion.featureTasks.values)
        for task in tasks {
            await task.value
        }
    }
    func testStockWireKeepsFractionalTransactionPricesAndBonus() throws {
        let response = try JSONDecoder().decode(StocksV2Response.self, from: Data(#"{"stocks":[{"id":1,"shares":10,"bonus":{"available":true,"increment":1,"progress":7,"frequency":7},"transactions":[{"id":3,"shares":10,"price":12.75,"timestamp":100}]}]}"#.utf8))
        XCTAssertEqual(response.stocks[0].costBasis, 127.5)
        XCTAssertTrue(response.stocks[0].bonus.available)
    }
    func testRecruitingFiltersOccupiedSlotsAndCPRWithoutDeprecatedNumber() throws {
        let response = try JSONDecoder().decode(RecruitingResponse.self, from: Data(#"{"organizedcrimes":[{"id":1,"name":"Test crime","status":"Recruiting","slots":[{"position":"Muscle","position_info":{"id":"P1","label":"Muscle #1"},"checkpoint_pass_rate":90,"user":null},{"position":"Driver","position_info":{"id":"P2","label":"Driver"},"checkpoint_pass_rate":40,"user":null},{"position":"Thief","position_info":{"id":"P3","label":"Thief"},"checkpoint_pass_rate":99,"user":{"id":2}}]}]}"#.utf8))
        let (store, _) = makeIsolatedStore()
        store.minimumCPR = 70
        store.recruiting = response.organizedcrimes
        XCTAssertEqual(store.eligibleSlots.count, 1)
        XCTAssertEqual(store.eligibleSlots[0].slot.positionInfo.label, "Muscle #1")
        XCTAssertNil(store.eligibleSlots[0].slot.itemRequirement)
    }

    func testRecruitingSlot_decodesOptionalItemRequirementAndDegradesCleanly() throws {
        let payload = Data(#"""
        {
          "organizedcrimes": [
            {
              "id": 10,
              "name": "Break the Bank",
              "status": "Recruiting",
              "slots": [
                {
                  "position": "Picklock",
                  "position_info": {"id": "P1", "label": "Picklock #1"},
                  "checkpoint_pass_rate": 85,
                  "user": null,
                  "item_requirement": {"id": 206, "is_reusable": false, "is_available": true}
                },
                {
                  "position": "Driver",
                  "position_info": {"id": "P2", "label": "Driver"},
                  "checkpoint_pass_rate": 80,
                  "user": null,
                  "item_requirement": null
                },
                {
                  "position": "Lookout",
                  "position_info": {"id": "P3", "label": "Lookout"},
                  "checkpoint_pass_rate": 75,
                  "user": null
                },
                {
                  "position": "Hacker",
                  "position_info": {"id": "P4", "label": "Hacker"},
                  "checkpoint_pass_rate": 72,
                  "user": null,
                  "item_requirement": "unexpected-shape"
                }
              ]
            }
          ]
        }
        """#.utf8)
        let response = try JSONDecoder().decode(RecruitingResponse.self, from: payload)
        let crime = try XCTUnwrap(response.organizedcrimes.first)
        XCTAssertEqual(crime.slots.count, 4)

        let picklock = crime.slots[0]
        XCTAssertEqual(picklock.itemRequirement?.id, 206)
        XCTAssertEqual(picklock.itemRequirement?.isReusable, false)
        XCTAssertEqual(picklock.itemRequirement?.isAvailable, true)
        XCTAssertEqual(picklock.itemRequirement?.usageLabel, "Consumed")

        XCTAssertNil(crime.slots[1].itemRequirement)
        XCTAssertNil(crime.slots[2].itemRequirement)
        XCTAssertNil(crime.slots[3].itemRequirement)
    }

    func testRecruitingPanel_formatsSlotDetailAndAccessibilityWithItemRequirement() {
        let lookup: (Int) -> String = { id in
            id == 206 ? "Lockpick" : "Item #\(id)"
        }
        let slotWithItem = RecruitingCrime.Slot(
            position: "Picklock",
            positionInfo: .init(id: "P1", label: "Picklock #1"),
            checkpointPassRate: 85,
            user: nil,
            itemRequirement: OCItemRequirement(id: 206, isReusable: false, isAvailable: true)
        )
        let slotWithoutItem = RecruitingCrime.Slot(
            position: "Driver",
            positionInfo: .init(id: "P2", label: "Driver"),
            checkpointPassRate: 90,
            user: nil,
            itemRequirement: nil
        )

        XCTAssertEqual(
            RecruitingPanel.slotDetail(crimeName: "Break the Bank", slot: slotWithItem, itemName: lookup),
            "Break the Bank · Requires Lockpick (Consumed)"
        )
        XCTAssertEqual(
            RecruitingPanel.slotAccessibilityLabel(crimeName: "Break the Bank", slot: slotWithItem, itemName: lookup),
            "Break the Bank, Picklock #1, 85 percent pass rate, requires Lockpick (Consumed)"
        )
        XCTAssertEqual(
            RecruitingPanel.slotDetail(crimeName: "Break the Bank", slot: slotWithoutItem, itemName: lookup),
            "Break the Bank"
        )
        XCTAssertEqual(
            RecruitingPanel.slotAccessibilityLabel(crimeName: "Break the Bank", slot: slotWithoutItem, itemName: lookup),
            "Break the Bank, Driver, 90 percent pass rate"
        )
    }
    func testEliminationNewFieldsDecodeAndOtherEventDoesNotActivateIt() throws {
        let data = Data(#"{"elimination":[{"id":2,"name":"Team","participants_left":23,"position":1,"score":8,"lives":10,"eliminated":false,"attacking_summary":[{"team_id":3,"attacks":12}]}]}"#.utf8)
        let teams = try JSONDecoder().decode(EliminationResponse.self, from: data).elimination
        XCTAssertEqual(teams[0].participantsLeft, 23)
        XCTAssertEqual(teams[0].attackingSummary[0].attacks, 12)
        let other = try JSONDecoder().decode(CompetitionResponse.self, from: Data(#"{"competition":{"name":"Halloween"}}"#.utf8))
        XCTAssertFalse(try XCTUnwrap(other.competition).isElimination)
    }
    func testShopsUseNewArrayWithNullablePrices() throws {
        let catalog = ReferenceCatalogStore.decodeItemCatalogResponse(
            from: Data(#"{"items":[{"id":2,"name":"Flower","value":{"market_price":123,"shops":[{"country":"Mexico","shop":"Flower shop","buy_price":50,"sell_price":null}]}}]}"#.utf8)
        )
        let shop = try XCTUnwrap(catalog[2]?.shops.first)
        XCTAssertEqual(shop.buyPrice, 50)
        XCTAssertNil(shop.sellPrice)
    }
    func testShopModuleReusesFreshItemCatalogRequestAndCache() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let payload = Data(#"{"items":[{"id":2,"name":"Flower","value":{"market_price":123,"shops":[{"country":"Mexico","shop":"Flower shop","buy_price":50,"sell_price":null}]}},{"id":3,"name":"Name only"}]}"#.utf8)
        let session = MockNetworkSession(mockData: payload)
        let app = makeApp(session, defaults: defaults)

        await app.fetchItemCatalog()
        XCTAssertEqual(session.requestedURLs.count, 1)
        XCTAssertEqual(app.itemCatalog[3], "Name only",
                       "an item without optional shop details must remain usable for names")

        app.companion.setEnabled(.shops, true)
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(session.requestedURLs.count, 1,
                       "enabling shops must reuse the fresh full-catalog response")
        XCTAssertEqual(app.companion.shops.first?.value.shops.first?.buyPrice, 50)

        app.companion.reset()
        app.companion.setEnabled(.shops, true)
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(session.requestedURLs.count, 1,
                       "account-scoped reset must reload the public cache without downloading it")
        XCTAssertEqual(app.companion.shops.map(\.id), [2])
    }

    func testMalformedCatalogRefreshPreservesCachedShops() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let session = MockNetworkSession(mockData: Data(#"{"items":[{"id":2,"name":"Flower","value":{"market_price":123,"shops":[{"country":"Mexico","shop":"Flowers","buy_price":50,"sell_price":null}]}}]}"#.utf8))
        let app = makeApp(session, defaults: defaults)
        await app.fetchItemCatalog()
        XCTAssertEqual(app.cachedShopItems().count, 1)

        session.mockData = Data(#"{"items":"broken"}"#.utf8)
        await app.fetchItemCatalog()
        XCTAssertEqual(app.cachedShopItems().count, 1)
        XCTAssertEqual(app.itemCatalog[2], "Flower")
    }
    func testShopEnableCoalescesWithCatalogRequestAlreadyInFlight() async {
        let payload = Data(#"{"items":[{"id":2,"name":"Flower","value":{"market_price":123,"shops":[{"country":"Mexico","shop":"Flowers","buy_price":50,"sell_price":null}]}}]}"#.utf8)
        let session = CompanionSuspendedSession(responseData: payload)
        let app = makeApp(session)
        let catalog = Task { await app.fetchItemCatalog() }
        await session.waitForRequest()

        app.companion.setEnabled(.shops, true)
        app.companion.start()
        await waitForCompanion(app)
        let countWhilePending = await session.requestCount
        XCTAssertEqual(countWhilePending, 1)

        await session.finish()
        await catalog.value
        app.companion.start()
        await waitForCompanion(app)
        let finalCount = await session.requestCount
        XCTAssertEqual(finalCount, 1)
        XCTAssertEqual(app.companion.shops.map(\.id), [2])
        XCTAssertFalse(app.requester.isInFlight("torn.items"))
    }
    func testShopGateDenialIsNotRecordedAsWeekLongSuccess() async throws {
        let session = MockNetworkSession(mockData: Data(#"{"items":[]}"#.utf8))
        let app = makeApp(session)
        let infoData = try JSONSerialization.data(withJSONObject: [
            "info": [
                "access": ["level": 4, "type": "Custom", "faction": false, "company": false],
                "user": ["id": 42, "faction_id": NSNull(), "company_id": NSNull()],
                "selections": [
                    "user": [], "faction": [], "market": [], "property": [], "torn": [],
                    "racing": [], "forum": [], "key": ["info"], "company": []
                ]
            ]
        ])
        app.requester.testKeyInfo = try JSONDecoder().decode(TornKeyInfo.Response.self, from: infoData).info
        app.companion.setEnabled(.shops, true)
        app.companion.start()
        await waitForCompanion(app)

        XCTAssertTrue(session.requestedURLs.isEmpty)
        XCTAssertNotNil(app.companion.errors["torn.items"])
        XCTAssertNil(app.companion.fetchedAt["torn.items"])
        XCTAssertFalse(app.requester.isInFlight("torn.items"))

        // A subsequent tick evaluates the gate again; denial never becomes the normal
        // one-week successful cadence.
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertNotNil(app.companion.errors["torn.items"])
        XCTAssertNil(app.companion.fetchedAt["torn.items"])
    }
    private static let recruitingJSON = Data(#"{"organizedcrimes":[{"id":1,"name":"Test crime","status":"Recruiting","slots":[{"position":"Muscle","position_info":{"id":"P1","label":"Muscle #1"},"checkpoint_pass_rate":90,"user":null}]}]}"#.utf8)

    /// Runs one recruiting refresh whose single eligible slot is new against an empty baseline.
    private func recruitingAlerts(master: Bool) async -> [RecordingNotifier.Sent] {
        let notifier = RecordingNotifier()
        let defaults = UserDefaults.createMockDefaults()
        let app = AppState(session: MockNetworkSession(mockData: Self.recruitingJSON), connectivity: ControllableConnectivity(),
                           defaults: defaults,
                           accountSession: AccountSessionStore(defaults: defaults, credentialStore: CompanionTestKeyStore(), hydrateSynchronously: true),
                           notifier: notifier)
        app.alertPreferences.masterEnabled = master
        app.companion.minimumCPR = 70
        app.companion.setAlerts(.recruiting, true)
        app.companion.setEnabled(.recruiting, true)
        _ = app.companion.newlyAvailable([], feature: .recruiting)
        app.companion.start()
        await waitForCompanion(app)
        app.companion.reset()
        return notifier.sent
    }
    func testCompanionAlertsAreDeliveredWhenAlertsAreOn() async {
        let sent = await recruitingAlerts(master: true)
        XCTAssertEqual(sent.map(\.type), [.ocOpportunity])
    }
    func testMasterMuteSilencesCompanionAlerts() async {
        let sent = await recruitingAlerts(master: false)
        XCTAssertTrue(sent.isEmpty, "Enable alerts off must cover module alerts too")
    }
    func testAlertBaselinesAndResetAreAccountScoped() {
        let defaults = UserDefaults.createMockDefaults()
        let (store, env) = makeIsolatedStore(defaults: defaults)
        XCTAssertTrue(store.newlyAvailable(["1"], feature: .stocks).isEmpty)
        XCTAssertTrue(store.newlyAvailable(["1"], feature: .stocks).isEmpty)
        XCTAssertEqual(store.newlyAvailable(["1", "2"], feature: .stocks), ["2"])
        // Session reset (e.g. transient permanent-key error) preserves persisted dedup baselines.
        store.reset()
        XCTAssertTrue(store.newlyAvailable(["1", "2"], feature: .stocks).isEmpty)
        // Genuine API key change resets NotificationCoordinator so the next poll seeds silently.
        env.notificationSettings.resetDeduplicationForAPIKeyChange()
        XCTAssertTrue(store.newlyAvailable(["1", "2"], feature: .stocks).isEmpty)
        XCTAssertEqual(store.newlyAvailable(["1", "2", "3"], feature: .stocks), ["3"])
    }

    func testDerivedCachesUpdateAndClearOnReset() {
        let (store, _) = makeIsolatedStore()
        store.shops = [
            ShopItem(id: 1, name: "A", value: .init(marketPrice: 100, shops: [
                .init(country: "Japan", shop: "S1", buyPrice: 50, sellPrice: nil),
                .init(country: "Canada", shop: "S2", buyPrice: 60, sellPrice: nil)
            ])),
            ShopItem(id: 2, name: "B", value: .init(marketPrice: 200, shops: [
                .init(country: "Japan", shop: "S3", buyPrice: 70, sellPrice: nil)
            ]))
        ]
        XCTAssertEqual(store.shopCountries, ["Canada", "Japan"])

        store.stockReferences = [
            StockReferenceV2(id: 7, name: "Symbiotic", acronym: "SYM",
                             market: .init(price: 500), bonus: .init(passive: false, frequency: 7, requirement: 500_000, description: "Drug pack"))
        ]
        XCTAssertEqual(store.stockReferenceByID[7]?.acronym, "SYM")

        store.calendarStartTime = "04:00 TCT"
        store.calendarActivities = [
            (activity: CalendarActivity(title: "Test Event", description: "D", start: 1_780_000_000, end: 1_780_086_400, fixedStartTime: false), isCompetition: false)
        ]
        XCTAssertEqual(store.calendarEntries.count, 1)
        XCTAssertEqual(store.calendarEntries[0].start, Date(timeIntervalSince1970: 1_780_000_000 + 4 * 3600))

        store.reset()
        XCTAssertTrue(store.shopCountries.isEmpty)
        XCTAssertTrue(store.stockReferenceByID.isEmpty)
        XCTAssertTrue(store.calendarEntries.isEmpty)
    }
    func testNoRequestsUntilOptedInAndNoDuplicatePollWithinCadence() async throws {
        let session = MockNetworkSession(mockData: Data(#"{"trades":[]}"#.utf8))
        let app = makeApp(session)
        app.companion.start()
        XCTAssertTrue(app.companion.featureTasks.isEmpty)
        XCTAssertFalse(app.companion.isRefreshing)
        app.companion.setEnabled(.trades, true)
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(session.requestedURLs.count, 1)
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(session.requestedURLs.count, 1)
        app.companion.reset()
    }
    func testCompetitionOutsideEliminationDoesNotFetchTeams() async {
        let session = MockNetworkSession(mockData: Data(#"{"competition":{"name":"Halloween"}}"#.utf8))
        let app = makeApp(session)
        app.companion.setEnabled(.competition, true)
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(Set(session.requestedURLs.map(\.path)), ["/v2/user/competition", "/v2/torn/calendar", "/v2/user/calendar"])
        XCTAssertEqual(session.requestedURLs.count, 3)
        app.companion.reset()
    }
    // MARK: - Competition variants, error codes 32/33, calendar

    private func decodeCompetition(_ json: String) throws -> CompetitionV2? {
        try JSONDecoder().decode(CompetitionResponse.self, from: Data(json.utf8)).competition
    }
    func testAllFourCompetitionVariantsAndNullDecode() throws {
        let rps = try XCTUnwrap(decodeCompetition(#"{"competition":{"name":"Rock, Paper, Scissors","status":"scissors","hp":{"current":669,"maximum":671}}}"#))
        XCTAssertEqual(rps.status, "scissors")
        XCTAssertEqual(rps.hp?.current, 669)
        XCTAssertEqual(rps.hp?.maximum, 671)
        XCTAssertFalse(rps.isElimination)
        let halloween = try XCTUnwrap(decodeCompetition(#"{"competition":{"name":"Halloween","treats_collected":12,"basket":{"id":3,"name":"Pumpkin"}}}"#))
        XCTAssertEqual(halloween.treatsCollected, 12)
        XCTAssertEqual(halloween.basket?.name, "Pumpkin")
        let easter = try XCTUnwrap(decodeCompetition(#"{"competition":{"name":"Easter Egg Hunt","score":3,"total":10}}"#))
        XCTAssertEqual(easter.score, 3)
        XCTAssertEqual(easter.total, 10)
        let elimination = try XCTUnwrap(decodeCompetition(#"{"competition":{"name":"Elimination","score":5,"attacks":2,"team":"Red","team_id":4}}"#))
        XCTAssertTrue(elimination.isElimination)
        XCTAssertEqual(elimination.teamId, 4)
        XCTAssertNil(try decodeCompetition(#"{"competition":null}"#))
    }
    private let eliminationJSON = #"{"competition":{"name":"Elimination","score":5,"attacks":2,"team":"Red","team_id":4}}"#
    private func seedElimination(_ app: AppState) throws {
        app.companion.competition = try decodeCompetition(eliminationJSON)
        app.companion.teams = try JSONDecoder().decode(EliminationResponse.self, from: Data(#"{"elimination":[{"id":4,"name":"Red","participants_left":23,"position":1,"score":8,"lives":10,"eliminated":false,"attacking_summary":[]}]}"#.utf8)).elimination
    }
    func testNoCompetitionCodeClearsStateWithoutErrorOrHealthFailure() async throws {
        let clock = MutableTimeSource()
        let session = MockNetworkSession(mockData: Data(#"{"error":{"code":33,"error":"No competition available"}}"#.utf8))
        let app = makeApp(session, time: clock)
        try seedElimination(app)
        app.companion.setEnabled(.competition, true)
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertNil(app.companion.competition)
        XCTAssertTrue(app.companion.teams.isEmpty)
        XCTAssertNil(app.companion.errors["user.competition"])
        XCTAssertEqual(app.companion.notAvailable["user.competition"], 33)
        XCTAssertEqual(app.requester.health.latest(for: "user.competition")?.outcome, .ok)
        XCTAssertNil(app.errorMsg)

        // Once Elimination is cleared, a subsequent competition poll does not request torn.elimination.
        let eliminationCallsAfterClear = session.requests(to: "/v2/torn/elimination")
        clock.advance(3601)
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(session.requests(to: "/v2/torn/elimination"), eliminationCallsAfterClear)
        app.companion.reset()
    }
    func testClosedEliminationCodeKeepsTeamsAndRecordsNoFailure() async throws {
        let session = MockNetworkSession(mockData: Data(#"{"error":{"code":32,"error":"Closed"}}"#.utf8))
        let app = makeApp(session)
        try seedElimination(app)
        app.companion.setEnabled(.competition, true)
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertNotNil(app.companion.competition)
        XCTAssertEqual(app.companion.teams.count, 1)
        XCTAssertEqual(app.companion.notAvailable["torn.elimination"], 32)
        XCTAssertNil(app.companion.errors["torn.elimination"])
        XCTAssertEqual(app.requester.health.latest(for: "torn.elimination")?.outcome, .ok)
        app.companion.reset()
    }
    func testNullCompetitionClearsStateThroughRefresh() async throws {
        let session = MockNetworkSession(mockData: Data(#"{"competition":null}"#.utf8))
        let app = makeApp(session)
        try seedElimination(app)
        app.companion.setEnabled(.competition, true)
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertNil(app.companion.competition)
        XCTAssertTrue(app.companion.teams.isEmpty)
        XCTAssertNil(app.companion.errors["user.competition"])
        app.companion.reset()
    }

    private func liveCalendar() throws -> TornCalendarResponse {
        let json = #"""
        {"calendar":{"competitions":[{"title":"Elimination","description":"d","start":1820145600,"end":1789732800,"fixed_start_time":true}],
        "events":[{"title":"Weekend Road Trip","description":"d","start":1801396800,"end":1770033599,"fixed_start_time":true},
        {"title":"Valentine's Day","description":"d","start":1771027200,"end":1771113599,"fixed_start_time":false}]}}
        """#
        return try JSONDecoder().decode(TornCalendarResponse.self, from: Data(json.utf8))
    }
    func testCalendarEndBeforeStartQuirkUsesNextOccurrence() throws {
        let cal = try liveCalendar().calendar
        let elimination = CalendarEntry(cal.competitions[0], isCompetition: true, personalOffset: nil)
        // Start 2027-09-05 12:00 UTC; 2026-09-05 -> 2026-09-18 12:00 is 13 days, so it ends 2027-09-18.
        XCTAssertEqual(elimination.start, Date(timeIntervalSince1970: 1820145600))
        XCTAssertEqual(elimination.end, Date(timeIntervalSince1970: 1820145600 + 13 * 86_400))
        let trip = CalendarEntry(cal.events[0], isCompetition: false, personalOffset: nil)
        XCTAssertEqual(trip.start, Date(timeIntervalSince1970: 1801396800))
        XCTAssertEqual(trip.end.timeIntervalSince(trip.start), 1770033599 - (1801396800 - 365 * 86_400), accuracy: 0)
        XCTAssertTrue(trip.end > trip.start)
    }
    func testNonFixedActivitiesShiftByPersonalStartTimeAndFixedDoNot() throws {
        let cal = try liveCalendar().calendar
        let offset = CalendarEntry.offset(from: "10:30 TCT")
        XCTAssertEqual(offset, 37_800)
        let valentine = CalendarEntry(cal.events[1], isCompetition: false, personalOffset: offset)
        XCTAssertEqual(valentine.start, Date(timeIntervalSince1970: 1771027200 + 37_800))
        XCTAssertEqual(valentine.end, Date(timeIntervalSince1970: 1771113599 + 37_800))
        let fixed = CalendarEntry(cal.events[0], isCompetition: false, personalOffset: offset)
        XCTAssertEqual(fixed.start, Date(timeIntervalSince1970: 1801396800))
    }
    func testMalformedStartTimeMeansNoShift() throws {
        for bad in [nil, "", "10:30", "25:00 TCT", "10:61 TCT", "ab:cd TCT", "10:30 UTC", "10:30:00 TCT"] as [String?] {
            XCTAssertNil(CalendarEntry.offset(from: bad), "\(bad ?? "nil")")
        }
        let entry = CalendarEntry(try liveCalendar().calendar.events[1], isCompetition: false,
                                  personalOffset: CalendarEntry.offset(from: "garbage"))
        XCTAssertEqual(entry.start, Date(timeIntervalSince1970: 1771027200))
    }
    func testUserCalendarStartTimeDecodes() throws {
        let value = try JSONDecoder().decode(UserCalendarResponse.self, from: Data(#"{"calendar":{"start_time":"10:30 TCT"}}"#.utf8))
        XCTAssertEqual(value.calendar.startTime, "10:30 TCT")
    }
    func testCalendarSelectsActiveAndNextThreeUpcomingAtFixedNow() {
        func entry(_ title: String, _ start: Int, _ end: Int) -> CalendarEntry {
            CalendarEntry(CalendarActivity(title: title, description: "", start: start, end: end, fixedStartTime: true),
                          isCompetition: false, personalOffset: nil)
        }
        let now = Date(timeIntervalSince1970: 1_000_000)
        let entries = [
            entry("Past", 100, 200), entry("Later", 1_400_000, 1_500_000), entry("Active B", 900_000, 1_200_000),
            entry("Soon", 1_100_000, 1_150_000), entry("Active A", 950_000, 1_050_000),
            entry("Mid", 1_300_000, 1_350_000), entry("Far", 1_900_000, 2_000_000),
        ]
        let (active, upcoming) = CalendarEntry.select(entries, now: now)
        XCTAssertEqual(active.map(\.title), ["Active A", "Active B"])
        XCTAssertEqual(upcoming.map(\.title), ["Soon", "Mid", "Later"])
    }
    func testCalendarEndpointsLoadIntoStoreAndUserCalendarIsOptional() async throws {
        let session = MockNetworkSession(mockData: try JSONEncoder().encode(
            ["calendar": ["competitions": [String](), "events": [String]()]]))
        let app = makeApp(session)
        app.companion.setEnabled(.competition, true)
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertNotNil(app.companion.fetchedAt["torn.calendar"])
        XCTAssertNil(app.companion.calendarStartTime)
        XCTAssertTrue(app.companion.calendarEntries.isEmpty)
        app.companion.reset()
    }
    func testMalformedResponsePreservesLastGoodDataAndShowsError() async throws {
        let session = MockNetworkSession(mockData: Data(#"{"trades":[{"id":1,"user":{"id":1},"trader":{"id":2},"description":"Exchange","completed_at":null,"expires_at":500,"modified_at":100}]}"#.utf8))
        let app = makeApp(session)
        app.companion.setEnabled(.trades, true)
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(app.companion.trades.count, 1)
        session.mockData = Data(#"{"trades":"broken"}"#.utf8)
        let result: TradesResponse? = await app.companion.request("user.trades")
        XCTAssertNil(result)
        XCTAssertEqual(app.companion.trades.count, 1)
        XCTAssertNotNil(app.companion.errors["user.trades"])
        app.companion.reset()
    }
    func testEnablingV2StocksStillPopulatesStocksDataFromFastPoll() async throws {
        let session = MockNetworkSession()
        let app = makeApp(session)
        app.apiKey = "valid_key"
        app.companion.setEnabled(.stocks, true)
        var json = TornAPIFixtures.validFullResponse()
        json["stocks"] = TornAPIFixtures.stocksData["stocks"]
        try session.setSuccessResponse(json: json)
        app.fetchData()
        try await Task.sleep(for: .seconds(1))
        XCTAssertNotNil(app.player.data, "precondition: the fast poll applied")
        XCTAssertFalse(app.player.stocksData.isEmpty,
                       "Money Total Tracked must keep counting stocks with Stock bonuses on")
    }
    func testWarfareUsesOnlyTimestampFromNextLinkAndCompletedChainCategory() throws {
        let page = WarfarePage.parse(["warfarechains": [["id": 12, "chain": 100, "start": 200, "end": 300, "faction": ["name": "Team"]]],
                                     "_metadata": ["links": ["next": "https://untrusted.invalid/?key=secret&to=199"]]], category: .chains)
        XCTAssertEqual(page?.nextTo, 199)
        XCTAssertEqual(page?.entries.first?.detail, "100 hits")
        let url = try XCTUnwrap(TornEndpointRegistry.endpoint(id: "faction.warfarechains")?.url(key: "test"))
        XCTAssertEqual(url.host, "api.torn.com")
        XCTAssertTrue(url.query!.contains("cat=complete"))
    }
    func testGlobalWarfareIsAllowedForFactionlessKey() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "info": [
                "access": ["level": 1, "type": "Public Only", "faction": false, "company": false],
                "user": ["id": 42, "faction_id": NSNull(), "company_id": NSNull()],
                "selections": [
                    "user": [], "faction": ["warfareranked"], "market": [], "property": [],
                    "torn": [], "racing": [], "forum": [], "key": ["info"], "company": []
                ]
            ]
        ])
        let info = try JSONDecoder().decode(TornKeyInfo.Response.self, from: data).info
        let app = makeApp(MockNetworkSession())
        XCTAssertNil(app.requester.gate.denial(for: "faction.warfareranked", keyInfo: info,
                                              coordinator: app.requester.budget))
        XCTAssertFalse(try XCTUnwrap(TornEndpointRegistry.endpoint(id: "faction.warfareranked")).requiresFaction)
    }
    func testShopDisableDuringFetchCannotRepublishSuccess() async {
        let session = CompanionSuspendedSession(responseData: Data(#"{"items":[{"id":2,"name":"Flower","value":{"market_price":100,"shops":[{"country":"Mexico","shop":"Shop","buy_price":50,"sell_price":null}]}}]}"#.utf8))
        let app = makeApp(session)
        app.companion.setEnabled(.shops, true)
        app.companion.start()
        let pending = app.companion.featureTasks[.shops]
        await session.waitForRequest()
        app.companion.setEnabled(.shops, false)
        await session.finish()
        await pending?.value
        XCTAssertTrue(app.companion.shops.isEmpty)
        XCTAssertNil(app.companion.fetchedAt["torn.items"])
        XCTAssertNil(app.companion.errors["torn.items"])
        XCTAssertTrue(app.requester.inFlight.isEmpty)
    }

    func testShopAccountChangeDuringFetchCannotRepublishSuccess() async {
        let session = CompanionSuspendedSession(responseData: Data(#"{"items":[{"id":2,"name":"Flower","value":{"market_price":100,"shops":[]}}]}"#.utf8))
        let app = makeApp(session)
        app.companion.setEnabled(.shops, true)
        app.companion.start()
        let pending = app.companion.featureTasks[.shops]
        await session.waitForRequest()
        app.apiKey = "other-account"
        await session.finish()
        await pending?.value
        XCTAssertTrue(app.companion.shops.isEmpty)
        XCTAssertNil(app.companion.fetchedAt["torn.items"])
        XCTAssertNil(app.companion.errors["torn.items"])
    }

    func testAccountSwitchDiscardsInFlightResponse() async {
        let session = CompanionSuspendedSession()
        let app = makeApp(session)
        let pending = Task { () -> TradesResponse? in await app.companion.request("user.trades") }
        await session.waitForRequest()
        app.apiKey = "other-test-key"
        await session.finish()
        let result = await pending.value
        XCTAssertNil(result)
        XCTAssertNil(app.companion.fetchedAt["user.trades"])
        XCTAssertTrue(app.requester.inFlight.isEmpty)
    }
    func testDisableFeatureDiscardsInFlightResponse() async {
        let session = CompanionSuspendedSession()
        let app = makeApp(session)
        app.companion.setEnabled(.trades, true)
        let pending = Task { () -> TradesResponse? in await app.companion.request("user.trades") }
        await session.waitForRequest()
        app.companion.setEnabled(.trades, false)
        await session.finish()
        let result = await pending.value
        XCTAssertNil(result)
        XCTAssertNil(app.companion.fetchedAt["user.trades"])
    }

    // MARK: - Per-feature tasks and bounded concurrency

    func testAllModulesEnabledRunConcurrentlyWithinBoundedLimitOfFour() async {
        let session = CompanionConcurrencySession(
            delay: .milliseconds(50),
            payloads: ["/v2/user/competition": Data(eliminationJSON.utf8)]
        )
        let app = makeApp(session)
        for feature in CompanionStore.Feature.allCases {
            app.companion.setEnabled(feature, true)
        }
        app.companion.start()
        XCTAssertTrue(app.companion.isRefreshing)
        XCTAssertEqual(app.companion.featureTasks.count, CompanionStore.Feature.allCases.count)
        await waitForCompanion(app)

        let maxInFlight = await session.maxInFlight
        let paths = await session.requestedPaths
        XCTAssertGreaterThan(maxInFlight, 1, "independent companion endpoints must overlap concurrently")
        XCTAssertLessThanOrEqual(maxInFlight, 4, "companion refresh must never exceed 4 concurrent requests")
        XCTAssertEqual(Set(paths), [
            "/v2/user/organizedcrimes",
            "/v2/torn/stocks",
            "/v2/user/stocks",
            "/v2/user/competition",
            "/v2/torn/elimination",
            "/v2/torn/calendar",
            "/v2/user/calendar",
            "/v2/user/trades",
            "/v2/torn/items",
            "/v2/user/jobpoints",
            "/v2/user/workstats"
        ])
        XCTAssertEqual(paths.count, 11)
        XCTAssertFalse(app.companion.isRefreshing)
        XCTAssertTrue(app.companion.featureTasks.isEmpty)
        app.companion.reset()
    }

    func testCompetitionDuringEliminationRequestsTeamsOnlyAfterCompetitionCompletes() async {
        let session = CompanionConcurrencySession(
            delay: .milliseconds(30),
            payloads: ["/v2/user/competition": Data(eliminationJSON.utf8)]
        )
        let app = makeApp(session)
        app.companion.setEnabled(.competition, true)
        app.companion.start()
        await waitForCompanion(app)

        let events = await session.events
        let competitionEnd = events.firstIndex(of: "end:/v2/user/competition")
        let eliminationStart = events.firstIndex(of: "start:/v2/torn/elimination")
        XCTAssertNotNil(competitionEnd)
        XCTAssertNotNil(eliminationStart)
        if let competitionEnd, let eliminationStart {
            XCTAssertLessThan(competitionEnd, eliminationStart,
                              "torn.elimination must run only after user.competition completes")
        }
        XCTAssertEqual(app.companion.competition?.isElimination, true)
        XCTAssertEqual(app.companion.teams.count, 1)
        app.companion.reset()
    }

    func testRetryOnIdleFeatureCompletesWhileAnotherFeatureIsSuspended() async {
        let clock = MutableTimeSource()
        let session = CompanionConcurrencySession(suspendedPaths: ["/v2/user/competition"])
        let app = makeApp(session, time: clock)
        app.companion.setEnabled(.competition, true)
        app.companion.setEnabled(.trades, true)
        app.companion.start()

        await session.waitForSuspended("/v2/user/competition")
        await app.companion.featureTasks[.trades]?.value

        XCTAssertTrue(app.companion.isRefreshing)
        XCTAssertTrue(app.companion.isRefreshing(.competition))
        XCTAssertFalse(app.companion.isRefreshing(.trades))
        let initialTradesCount = await session.requestCount(for: "/v2/user/trades")
        XCTAssertEqual(initialTradesCount, 1)

        clock.advance(31)
        app.companion.retry(.trades)
        XCTAssertTrue(app.companion.isRefreshing(.trades))
        await app.companion.featureTasks[.trades]?.value

        let retriedTradesCount = await session.requestCount(for: "/v2/user/trades")
        XCTAssertEqual(retriedTradesCount, 2, "manual retry for an idle feature must run while another feature is suspended")
        XCTAssertTrue(app.companion.isRefreshing(.competition))

        await session.resumeAll()
        await waitForCompanion(app)
        app.companion.reset()
    }

    func testDisablingOneFeatureDoesNotCancelOrClearOtherEnabledFeatures() async {
        let session = CompanionConcurrencySession(
            suspendedPaths: ["/v2/user/trades", "/v2/user/organizedcrimes"]
        )
        let app = makeApp(session)
        app.companion.setEnabled(.trades, true)
        app.companion.setEnabled(.recruiting, true)
        app.companion.start()

        let tradesTask = app.companion.featureTasks[.trades]
        let recruitingTask = app.companion.featureTasks[.recruiting]
        await session.waitForSuspended("/v2/user/trades")
        await session.waitForSuspended("/v2/user/organizedcrimes")

        app.companion.setEnabled(.trades, false)
        XCTAssertNil(app.companion.featureTasks[.trades])
        XCTAssertNotNil(app.companion.featureTasks[.recruiting])

        await session.resumeAll()
        await tradesTask?.value
        await recruitingTask?.value

        XCTAssertTrue(app.companion.trades.isEmpty)
        XCTAssertNil(app.companion.fetchedAt["user.trades"])
        XCTAssertEqual(app.companion.recruiting.count, 1)
        XCTAssertNotNil(app.companion.fetchedAt["user.recruiting"])
        app.companion.reset()
    }

    func testAccountSwitchCancelsAllActiveFeatureTasksAndDiscardsInFlightResponses() async {
        let session = CompanionConcurrencySession(
            suspendedPaths: ["/v2/user/trades", "/v2/user/organizedcrimes"]
        )
        let app = makeApp(session)
        app.companion.setEnabled(.trades, true)
        app.companion.setEnabled(.recruiting, true)
        app.companion.start()

        let pendingTasks = Array(app.companion.featureTasks.values)
        await session.waitForSuspended("/v2/user/trades")
        await session.waitForSuspended("/v2/user/organizedcrimes")

        app.apiKey = "other-account-key"
        XCTAssertTrue(app.companion.featureTasks.isEmpty)
        XCTAssertFalse(app.companion.isRefreshing)

        await session.resumeAll()
        for task in pendingTasks {
            await task.value
        }

        XCTAssertTrue(app.companion.trades.isEmpty)
        XCTAssertTrue(app.companion.recruiting.isEmpty)
        XCTAssertTrue(app.companion.fetchedAt.isEmpty)
        XCTAssertTrue(app.requester.inFlight.isEmpty)
    }

    func testMultiModuleRefreshLatencyDropsMoreThanFiftyPercentComparedToSequential() async {
        let perRequestDelaySeconds = 0.08
        let session = CompanionConcurrencySession(
            delay: .seconds(perRequestDelaySeconds)
        )
        let app = makeApp(session)
        for feature in CompanionStore.Feature.allCases {
            app.companion.setEnabled(feature, true)
        }

        let start = Date()
        app.companion.start()
        await waitForCompanion(app)
        let elapsed = Date().timeIntervalSince(start)

        let requestCount = await session.requestedPaths.count
        let sequentialBaseline = Double(requestCount) * perRequestDelaySeconds
        XCTAssertEqual(requestCount, 10)
        XCTAssertLessThan(elapsed, sequentialBaseline * 0.5,
                          "concurrent refresh (\(elapsed)s) must be >50% faster than sequential baseline (\(sequentialBaseline)s)")
        app.companion.reset()
    }

    // MARK: - Isolated CompanionStore (MockCompanionEnvironment) & Restart-Safe Deduplication

    private func makeIsolatedStore(
        session: NetworkSession = MockNetworkSession(),
        defaults: UserDefaults = .createMockDefaults(),
        time: TimeSource = SystemTimeSource(),
        notifier: Notifying = SilentNotifier(),
        hasActiveOrganizedCrime: Bool = false
    ) -> (CompanionStore, MockCompanionEnvironment) {
        let env = MockCompanionEnvironment(
            session: session,
            defaults: defaults,
            time: time,
            notifier: notifier,
            hasActiveOrganizedCrime: hasActiveOrganizedCrime
        )
        let store = CompanionStore(defaults: defaults, environment: env)
        return (store, env)
    }

    private func waitForStore(_ store: CompanionStore) async {
        for task in Array(store.featureTasks.values) {
            await task.value
        }
    }

    func testIsolatedCompanionStoreRecruitingAlertsDeduplicateAcrossRestartAndResetOnAPIKeyChange() async {
        let defaults = UserDefaults.createMockDefaults()
        let firstNotifier = RecordingNotifier()
        let firstPayload = Data(#"{"organizedcrimes":[{"id":1,"name":"First Crime","status":"Recruiting","slots":[{"position":"Muscle","position_info":{"id":"P1","label":"Muscle #1"},"checkpoint_pass_rate":90,"user":null}]}]}"#.utf8)
        let (store1, env1) = makeIsolatedStore(
            session: MockNetworkSession(mockData: firstPayload),
            defaults: defaults,
            notifier: firstNotifier
        )
        store1.minimumCPR = 70
        store1.setAlerts(.recruiting, true)
        store1.setEnabled(.recruiting, true)
        store1.start()
        await waitForStore(store1)
        XCTAssertTrue(firstNotifier.sent.isEmpty, "first observation seeds silently")

        // Simulate app restart with the same UserDefaults and the same recruiting payload.
        let secondNotifier = RecordingNotifier()
        let (store2, _) = makeIsolatedStore(
            session: MockNetworkSession(mockData: firstPayload),
            defaults: defaults,
            notifier: secondNotifier
        )
        store2.start()
        await waitForStore(store2)
        XCTAssertTrue(secondNotifier.sent.isEmpty, "same recruiting slot must not re-alert after app restart")

        // A genuinely new slot arrives after restart -> alerts once.
        let secondPayload = Data(#"{"organizedcrimes":[{"id":1,"name":"First Crime","status":"Recruiting","slots":[{"position":"Muscle","position_info":{"id":"P1","label":"Muscle #1"},"checkpoint_pass_rate":90,"user":null},{"position":"Driver","position_info":{"id":"P2","label":"Driver #2"},"checkpoint_pass_rate":85,"user":null}]}]}"#.utf8)
        let thirdNotifier = RecordingNotifier()
        let (store3, env3) = makeIsolatedStore(
            session: MockNetworkSession(mockData: secondPayload),
            defaults: defaults,
            notifier: thirdNotifier
        )
        store3.start()
        await waitForStore(store3)
        XCTAssertEqual(thirdNotifier.sent.map(\.type), [.ocOpportunity])

        // Genuine API key change resets persisted deduplication so the next launch seeds silently again.
        env1.notificationSettings.resetDeduplicationForAPIKeyChange()
        env3.notificationSettings.resetDeduplicationForAPIKeyChange()
        let fourthNotifier = RecordingNotifier()
        let (store4, _) = makeIsolatedStore(
            session: MockNetworkSession(mockData: secondPayload),
            defaults: defaults,
            notifier: fourthNotifier
        )
        store4.start()
        await waitForStore(store4)
        XCTAssertTrue(fourthNotifier.sent.isEmpty, "post-key-change poll seeds silently")
    }

    func testIsolatedCompanionStoreStockBonusAlertsDeduplicateAcrossRestart() async {
        let defaults = UserDefaults.createMockDefaults()
        let stockOne = Data(#"{"stocks":[{"id":7,"shares":500000,"bonus":{"available":true,"increment":1,"progress":7,"frequency":7},"transactions":[]}]}"#.utf8)
        let stockOneAndTwo = Data(#"{"stocks":[{"id":7,"shares":500000,"bonus":{"available":true,"increment":1,"progress":7,"frequency":7},"transactions":[]},{"id":9,"shares":100000,"bonus":{"available":true,"increment":1,"progress":7,"frequency":7},"transactions":[]}]}"#.utf8)

        let notifier1 = RecordingNotifier()
        let (store1, _) = makeIsolatedStore(
            session: CompanionConcurrencySession(payloads: ["/v2/user/stocks": stockOne]),
            defaults: defaults,
            notifier: notifier1
        )
        store1.setAlerts(.stocks, true)
        store1.setEnabled(.stocks, true)
        store1.start()
        await waitForStore(store1)
        XCTAssertTrue(notifier1.sent.isEmpty, "first stock bonus poll seeds silently")

        // Restart with the same bonus still available -> must not re-fire.
        let notifier2 = RecordingNotifier()
        let (store2, _) = makeIsolatedStore(
            session: CompanionConcurrencySession(payloads: ["/v2/user/stocks": stockOne]),
            defaults: defaults,
            notifier: notifier2
        )
        store2.start()
        await waitForStore(store2)
        XCTAssertTrue(notifier2.sent.isEmpty, "already-seen stock bonus must not re-fire after restart")

        // Restart when a second bonus becomes ready -> fires once.
        let notifier3 = RecordingNotifier()
        let (store3, _) = makeIsolatedStore(
            session: CompanionConcurrencySession(payloads: ["/v2/user/stocks": stockOneAndTwo]),
            defaults: defaults,
            notifier: notifier3
        )
        store3.start()
        await waitForStore(store3)
        XCTAssertEqual(notifier3.sent.map(\.type), [.stockBonus])
    }

    func testIsolatedCompanionStoreTradeAlertsDeduplicateAcrossRestart() async {
        let defaults = UserDefaults.createMockDefaults()
        let tradeV1 = Data(#"{"trades":[{"id":1,"user":{"id":1},"trader":{"id":2},"description":"Exchange","completed_at":null,"expires_at":500,"modified_at":100}]}"#.utf8)
        let tradeV2 = Data(#"{"trades":[{"id":1,"user":{"id":1},"trader":{"id":2},"description":"Exchange","completed_at":null,"expires_at":500,"modified_at":200}]}"#.utf8)

        let notifier1 = RecordingNotifier()
        let (store1, _) = makeIsolatedStore(
            session: MockNetworkSession(mockData: tradeV1),
            defaults: defaults,
            notifier: notifier1
        )
        store1.setAlerts(.trades, true)
        store1.setEnabled(.trades, true)
        store1.start()
        await waitForStore(store1)
        XCTAssertTrue(notifier1.sent.isEmpty, "first trades poll seeds silently")

        // Restart with unchanged trade snapshot -> must not fire.
        let notifier2 = RecordingNotifier()
        let (store2, _) = makeIsolatedStore(
            session: MockNetworkSession(mockData: tradeV1),
            defaults: defaults,
            notifier: notifier2
        )
        store2.start()
        await waitForStore(store2)
        XCTAssertTrue(notifier2.sent.isEmpty, "unchanged trade must not alert after restart")

        // Restart with modified trade -> fires once.
        let notifier3 = RecordingNotifier()
        let (store3, _) = makeIsolatedStore(
            session: MockNetworkSession(mockData: tradeV2),
            defaults: defaults,
            notifier: notifier3
        )
        store3.start()
        await waitForStore(store3)
        XCTAssertEqual(notifier3.sent.map(\.type), [.tradeChanged])
    }

    func testTradeSnapshotPersistsOnlyStableDigestNotRawDescriptionAndSkipsWhenAlertsOff() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let epochsStoreKey = ["notifications", "epochs", "v2"].joined(separator: ".")
        let descriptionA = "Private trade note: 500x Xanax for Bob"
        let descriptionB = "Second private trade memo"
        let updatedDescriptionA = "Updated trade note: 600x Xanax for Bob"

        let initialTrades = Data("""
        {"trades":[
          {"id":2,"user":{"id":1},"trader":{"id":3},"description":"\(descriptionB)","completed_at":null,"expires_at":600,"modified_at":100},
          {"id":1,"user":{"id":1},"trader":{"id":2},"description":"\(descriptionA)","completed_at":null,"expires_at":500,"modified_at":100}
        ]}
        """.utf8)
        let reorderedInitialTrades = Data("""
        {"trades":[
          {"id":1,"user":{"id":1},"trader":{"id":2},"description":"\(descriptionA)","completed_at":null,"expires_at":500,"modified_at":100},
          {"id":2,"user":{"id":1},"trader":{"id":3},"description":"\(descriptionB)","completed_at":null,"expires_at":600,"modified_at":100}
        ]}
        """.utf8)
        let changedDescriptionTrades = Data("""
        {"trades":[
          {"id":1,"user":{"id":1},"trader":{"id":2},"description":"\(updatedDescriptionA)","completed_at":null,"expires_at":500,"modified_at":100},
          {"id":2,"user":{"id":1},"trader":{"id":3},"description":"\(descriptionB)","completed_at":null,"expires_at":600,"modified_at":100}
        ]}
        """.utf8)

        // 1. With trade alerts OFF, polling trades must not write any trade snapshot to UserDefaults.
        let offNotifier = RecordingNotifier()
        let (storeOff, _) = makeIsolatedStore(
            session: MockNetworkSession(mockData: initialTrades),
            defaults: defaults,
            notifier: offNotifier
        )
        storeOff.setEnabled(.trades, true)
        XCTAssertFalse(storeOff.alerts.contains(.trades))
        storeOff.start()
        await waitForStore(storeOff)
        XCTAssertEqual(storeOff.trades.count, 2)
        XCTAssertTrue(offNotifier.sent.isEmpty)
        let epochsWhileOff = defaults.stringArray(forKey: epochsStoreKey) ?? []
        XCTAssertFalse(
            epochsWhileOff.contains { $0.hasPrefix("\(AlertKey.companionTrades)\u{1F}") },
            "trade alerts off must not persist a trade snapshot entry"
        )
        XCTAssertFalse(
            epochsWhileOff.joined(separator: "\n").contains(descriptionA),
            "raw trade description must never be persisted when alerts are off"
        )

        // 2. With trade alerts ON, first poll seeds silently and persists only a 64-char hex digest.
        storeOff.setAlerts(.trades, true)
        let notifier1 = RecordingNotifier()
        let (store1, _) = makeIsolatedStore(
            session: MockNetworkSession(mockData: initialTrades),
            defaults: defaults,
            notifier: notifier1
        )
        store1.start()
        await waitForStore(store1)
        XCTAssertTrue(notifier1.sent.isEmpty, "first poll with trade alerts enabled seeds silently")

        let epochsAfterSeed = defaults.stringArray(forKey: epochsStoreKey) ?? []
        let seededRow = try XCTUnwrap(
            epochsAfterSeed.first { $0.hasPrefix("\(AlertKey.companionTrades)\u{1F}") },
            "trade alerts enabled should persist a digest baseline"
        )
        XCTAssertFalse(seededRow.contains(descriptionA), "persisted payload must not contain raw trade description")
        XCTAssertFalse(seededRow.contains(descriptionB), "persisted payload must not contain raw trade description")
        let seededFields = seededRow.split(separator: "\u{1F}", omittingEmptySubsequences: false)
        XCTAssertGreaterThanOrEqual(seededFields.count, 2)
        let seededDigest = String(seededFields[1])
        XCTAssertEqual(seededDigest.count, 64, "persisted snapshot must be a SHA-256 hex digest")
        XCTAssertTrue(
            seededDigest.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) },
            "persisted snapshot digest must be lowercase hexadecimal"
        )

        // 3. Restart with the same trades in a different order -> canonical digest matches, no alert.
        let notifier2 = RecordingNotifier()
        let (store2, _) = makeIsolatedStore(
            session: MockNetworkSession(mockData: reorderedInitialTrades),
            defaults: defaults,
            notifier: notifier2
        )
        store2.start()
        await waitForStore(store2)
        XCTAssertTrue(notifier2.sent.isEmpty, "reordered identical trades must not fire after restart")

        // 4. Restart when only a trade's description changes -> digest changes and alert fires.
        let notifier3 = RecordingNotifier()
        let (store3, _) = makeIsolatedStore(
            session: MockNetworkSession(mockData: changedDescriptionTrades),
            defaults: defaults,
            notifier: notifier3
        )
        store3.start()
        await waitForStore(store3)
        XCTAssertEqual(notifier3.sent.map(\.type), [.tradeChanged], "trade description change must still alert after restart")

        let epochsAfterChange = defaults.stringArray(forKey: epochsStoreKey) ?? []
        let updatedRow = try XCTUnwrap(epochsAfterChange.first { $0.hasPrefix("\(AlertKey.companionTrades)\u{1F}") })
        XCTAssertFalse(updatedRow.contains(updatedDescriptionA), "updated payload must not contain raw trade description")
        let updatedDigest = String(updatedRow.split(separator: "\u{1F}", omittingEmptySubsequences: false)[1])
        XCTAssertEqual(updatedDigest.count, 64)
        XCTAssertNotEqual(updatedDigest, seededDigest, "changing trade description must change the persisted digest")
    }

    func testIsolatedCompanionStoreSkipsRecruitingAlertWhenAlreadyInActiveOC() async {
        let defaults = UserDefaults.createMockDefaults()
        let notifier = RecordingNotifier()
        let (store, env) = makeIsolatedStore(
            session: MockNetworkSession(mockData: Self.recruitingJSON),
            defaults: defaults,
            notifier: notifier,
            hasActiveOrganizedCrime: true
        )
        store.minimumCPR = 70
        store.setAlerts(.recruiting, true)
        store.setEnabled(.recruiting, true)
        _ = env.alertDispatcher.newlyAvailable([], forKey: AlertKey.companionRecruiting)
        store.start()
        await waitForStore(store)
        XCTAssertTrue(notifier.sent.isEmpty, "recruiting alerts must be suppressed while user is already in an active OC")
    }

    // MARK: - Torn calendar (default polling, descriptions, and scheduled notifications)

    func testCalendarEntryPreservesDescriptionAndPersonalTCTWindow() {
        let baseStart = 1_780_000_000 // 2026-05-29 12:26:40 UTC
        let baseEnd = baseStart + 86_400
        let offsetActivity = CalendarActivity(
            title: "CaffeineCon",
            description: "  Double energy drink effect.  ",
            start: baseStart,
            end: baseEnd,
            fixedStartTime: false
        )
        let fixedActivity = CalendarActivity(
            title: "World Population Day",
            description: "Global fixed event.",
            start: baseStart,
            end: baseEnd,
            fixedStartTime: true
        )

        let offsetEntry = CalendarEntry(offsetActivity, isCompetition: false, personalOffset: 3_600)
        XCTAssertEqual(offsetEntry.description, "  Double energy drink effect.  ")
        XCTAssertEqual(offsetEntry.trimmedDescription, "Double energy drink effect.")
        XCTAssertEqual(offsetEntry.start, Date(timeIntervalSince1970: Double(baseStart + 3_600)))
        XCTAssertEqual(offsetEntry.end, Date(timeIntervalSince1970: Double(baseEnd + 3_600)))
        XCTAssertTrue(offsetEntry.personalTCTWindow.contains("–"))
        XCTAssertTrue(offsetEntry.personalTCTEndLabel.hasSuffix(" TCT"))

        let fixedEntry = CalendarEntry(fixedActivity, isCompetition: false, personalOffset: 3_600)
        XCTAssertEqual(fixedEntry.description, "Global fixed event.")
        XCTAssertEqual(fixedEntry.start, Date(timeIntervalSince1970: Double(baseStart)))
        XCTAssertEqual(fixedEntry.end, Date(timeIntervalSince1970: Double(baseEnd)))
    }

    func testCalendarRefreshesWithoutCompetitionModuleAndRespectsSixHourCadence() async {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let start = Int(now.timeIntervalSince1970) + 7_200
        let end = start + 86_400
        let calendarPayload = Data("""
        {
          "calendar": {
            "competitions": [],
            "events": [
              {
                "title": "CaffeineCon",
                "description": "Double energy drink effect.",
                "start": \(start),
                "end": \(end),
                "fixed_start_time": false
              }
            ]
          }
        }
        """.utf8)
        let userCalendarPayload = Data(#"{"calendar":{"start_time":"11:00 TCT"}}"#.utf8)
        let session = CompanionConcurrencySession(payloads: [
            "/v2/torn/calendar": calendarPayload,
            "/v2/user/calendar": userCalendarPayload,
        ])
        let clock = MutableTimeSource(now)
        let app = makeApp(session, time: clock)

        XCTAssertFalse(app.companion.enabled.contains(.competition))

        // First refresh fetches torn.calendar and user.calendar even with .competition disabled.
        await app.companion.refreshCalendar()
        let firstTornCount = await session.requestCount(for: "/v2/torn/calendar")
        let firstUserCount = await session.requestCount(for: "/v2/user/calendar")
        XCTAssertEqual(firstTornCount, 1)
        XCTAssertEqual(firstUserCount, 1)
        XCTAssertEqual(app.companion.calendarEntries.count, 1)
        XCTAssertEqual(app.companion.calendarEntries[0].title, "CaffeineCon")
        XCTAssertEqual(app.companion.calendarEntries[0].trimmedDescription, "Double energy drink effect.")
        XCTAssertEqual(app.companion.calendarVersion, 1)

        // Immediate second refresh within 6h cadence must not re-fetch.
        clock.advance(3_600)
        await app.companion.refreshCalendar()
        let midTornCount = await session.requestCount(for: "/v2/torn/calendar")
        let midUserCount = await session.requestCount(for: "/v2/user/calendar")
        XCTAssertEqual(midTornCount, 1)
        XCTAssertEqual(midUserCount, 1)

        // After 6 hours (21600s), calendar endpoints become due again.
        clock.advance(18_000)
        await app.companion.refreshCalendar()
        let laterTornCount = await session.requestCount(for: "/v2/torn/calendar")
        let laterUserCount = await session.requestCount(for: "/v2/user/calendar")
        XCTAssertEqual(laterTornCount, 2)
        XCTAssertEqual(laterUserCount, 2)
    }

    func testCalendarEntriesWaitForThePersonalStartTimeWhenTornCalendarAnswersFirst() async {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let start = Int(now.timeIntervalSince1970) + 7_200
        let session = CompanionConcurrencySession(
            payloads: [
                "/v2/torn/calendar": Data("""
                {"calendar":{"competitions":[],"events":[{"title":"CaffeineCon","description":"","start":\(start),"end":\(start + 86_400),"fixed_start_time":false}]}}
                """.utf8),
                "/v2/user/calendar": Data(#"{"calendar":{"start_time":"11:00 TCT"}}"#.utf8),
            ],
            suspendedPaths: ["/v2/user/calendar"]
        )
        let app = makeApp(session, time: MutableTimeSource(now))

        let refresh = Task { await app.companion.refreshCalendar() }
        await session.waitForSuspended("/v2/user/calendar")
        let deadline = Date().addingTimeInterval(5)
        while app.companion.fetchedAt["torn.calendar"] == nil, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(app.companion.fetchedAt["torn.calendar"])
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(app.companion.calendarEntries.isEmpty, "entries must not be published with the 00:00 TCT fallback")

        await session.resumeAll()
        await refresh.value
        XCTAssertEqual(app.companion.calendarVersion, 1)
        XCTAssertEqual(
            app.companion.calendarEntries.first?.start,
            Date(timeIntervalSince1970: TimeInterval(start + 11 * 3_600))
        )
    }

    func testCalendarEventNotificationsScheduleCancelAndHonorSuppression() throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = MutableTimeSource(now)
        let notifier = RecordingNotifier()
        let defaults = UserDefaults.createMockDefaults()
        let store = NotificationSettingsStore(
            defaults: defaults,
            notifier: notifier,
            time: clock
        )

        let eventStart = now.addingTimeInterval(7_200) // +2h
        let eventEnd = eventStart.addingTimeInterval(86_400)
        let entry = CalendarEntry(
            CalendarActivity(
                title: "CaffeineCon",
                description: "Double energy drink effect.",
                start: Int(eventStart.timeIntervalSince1970),
                end: Int(eventEnd.timeIntervalSince1970),
                fixedStartTime: false
            ),
            isCompetition: false,
            personalOffset: nil
        )

        // Default preferences: enabled with 60m lead time.
        XCTAssertTrue(store.alertPreferences.calendarEventEnabled)
        XCTAssertEqual(store.alertPreferences.calendarEventLeadMinutes, 60)

        store.syncScheduledCalendarNotifications(entries: [entry])
        XCTAssertEqual(notifier.scheduledEntries.count, 1)
        let scheduled = try XCTUnwrap(notifier.scheduledEntries.first)
        XCTAssertEqual(scheduled.type, .calendarEvent)
        XCTAssertEqual(scheduled.url, TornLink.calendar)
        XCTAssertEqual(scheduled.date, eventStart.addingTimeInterval(-3_600))
        XCTAssertTrue(scheduled.title.contains("CaffeineCon"))
        XCTAssertTrue(scheduled.body.contains("Double energy drink effect."))
        XCTAssertTrue(scheduled.body.contains("TCT"))

        // Changing lead time to 15m cancels the old notification and reschedules at -15m.
        let previousID = scheduled.identifier
        var prefs = store.alertPreferences
        prefs.calendarEventLeadMinutes = 15
        store.alertPreferences = prefs
        store.syncScheduledCalendarNotifications(entries: [entry])

        XCTAssertTrue(notifier.cancelled.flatMap { $0 }.contains(previousID))
        let rescheduled = try XCTUnwrap(notifier.scheduledEntries.last)
        XCTAssertEqual(rescheduled.date, eventStart.addingTimeInterval(-900))

        // Temporary mute covering the fire time cancels pending calendar notifications.
        let countBeforeMute = notifier.scheduledEntries.count
        var mutedPrefs = store.alertPreferences
        mutedPrefs.mutedUntil = eventStart.addingTimeInterval(600)
        store.alertPreferences = mutedPrefs
        store.syncScheduledCalendarNotifications(entries: [entry])
        XCTAssertEqual(notifier.scheduledEntries.count, countBeforeMute)
        XCTAssertTrue(notifier.cancelled.flatMap { $0 }.contains(rescheduled.identifier))

        // Unmuting and disabling calendar alerts keeps them unscheduled.
        var disabledPrefs = store.alertPreferences
        disabledPrefs.mutedUntil = nil
        disabledPrefs.calendarEventEnabled = false
        store.alertPreferences = disabledPrefs
        store.syncScheduledCalendarNotifications(entries: [entry])
        XCTAssertEqual(notifier.scheduledEntries.count, countBeforeMute)

        // Re-enabling at "At start" (0m) schedules at eventStart, and account change cancels it.
        var atStartPrefs = store.alertPreferences
        atStartPrefs.calendarEventEnabled = true
        atStartPrefs.calendarEventLeadMinutes = 0
        store.alertPreferences = atStartPrefs
        store.syncScheduledCalendarNotifications(entries: [entry])
        let atStart = try XCTUnwrap(notifier.scheduledEntries.last)
        XCTAssertEqual(atStart.date, eventStart)

        store.resetForAccountChange()
        XCTAssertTrue(notifier.cancelled.flatMap { $0 }.contains(atStart.identifier))
    }

    func testFetchedCalendarNonEmptyToEmptyCancelsPendingNotifications() async throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let eventStart = Int(now.timeIntervalSince1970) + 50_400 // +14h so still upcoming after two 6h cadences
        let eventEnd = eventStart + 86_400
        let nonEmptyPayload = Data("""
        {
          "calendar": {
            "competitions": [],
            "events": [
              {
                "title": "CaffeineCon",
                "description": "Double energy drink effect.",
                "start": \(eventStart),
                "end": \(eventEnd),
                "fixed_start_time": true
              }
            ]
          }
        }
        """.utf8)
        let emptyPayload = Data(#"{"calendar":{"competitions":[],"events":[]}}"#.utf8)
        let userCalendarPayload = Data(#"{"calendar":{"start_time":"00:00 TCT"}}"#.utf8)

        let session = CompanionConcurrencySession(payloads: [
            "/v2/torn/calendar": nonEmptyPayload,
            "/v2/user/calendar": userCalendarPayload,
        ])
        let clock = MutableTimeSource(now)
        let defaults = UserDefaults.createMockDefaults()
        let notifier = RecordingNotifier()
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: clock,
            accountSession: AccountSessionStore(defaults: defaults, credentialStore: CompanionTestKeyStore(), hydrateSynchronously: true),
            notifier: notifier,
            hydratePersistedStateSynchronously: true,
            itemCatalogCacheURL: makeTempCacheURL()
        )

        XCTAssertFalse(app.companion.hasLoadedCalendar)
        XCTAssertNil(app.companion.loadedCalendarEntries)

        // First authoritative fetch schedules the event notification.
        await app.companion.refreshCalendar()
        XCTAssertTrue(app.companion.hasLoadedCalendar)
        XCTAssertEqual(app.companion.loadedCalendarEntries?.count, 1)
        let scheduled = try XCTUnwrap(notifier.scheduledEntries.first)
        XCTAssertEqual(scheduled.type, .calendarEvent)

        // Subsequent authoritative empty fetch (event removed/cancelled) cancels the pending alert.
        await session.setPayload(emptyPayload, for: "/v2/torn/calendar")
        clock.advance(21_600)
        await app.companion.refreshCalendar()
        XCTAssertTrue(app.companion.hasLoadedCalendar)
        XCTAssertEqual(app.companion.loadedCalendarEntries, [])
        XCTAssertTrue(
            notifier.cancelled.flatMap { $0 }.contains(scheduled.identifier),
            "authoritative nonempty->empty calendar fetch must cancel pending event notifications"
        )

        // Re-introducing the same event on a later fetch reschedules it (dedup epoch was forgotten).
        let countAfterCancel = notifier.scheduledEntries.count
        await session.setPayload(nonEmptyPayload, for: "/v2/torn/calendar")
        clock.advance(21_600)
        await app.companion.refreshCalendar()
        XCTAssertEqual(notifier.scheduledEntries.count, countAfterCancel + 1)
        XCTAssertEqual(notifier.scheduledEntries.last?.identifier, scheduled.identifier)

        // Relaunching with persisted pending alert and receiving an authoritative empty first fetch
        // must also reconcile and cancel the persisted notification.
        let emptySession = CompanionConcurrencySession(payloads: [
            "/v2/torn/calendar": emptyPayload,
            "/v2/user/calendar": userCalendarPayload,
        ])
        let relaunchedNotifier = RecordingNotifier()
        let relaunched = AppState(
            session: emptySession,
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: clock,
            accountSession: AccountSessionStore(defaults: defaults, credentialStore: CompanionTestKeyStore(), hydrateSynchronously: true),
            notifier: relaunchedNotifier,
            hydratePersistedStateSynchronously: true,
            itemCatalogCacheURL: makeTempCacheURL()
        )
        XCTAssertFalse(relaunched.companion.hasLoadedCalendar)
        XCTAssertNil(relaunched.companion.loadedCalendarEntries)

        await relaunched.companion.refreshCalendar()
        XCTAssertTrue(relaunched.companion.hasLoadedCalendar)
        XCTAssertEqual(relaunched.companion.loadedCalendarEntries, [])
        XCTAssertTrue(
            relaunchedNotifier.cancelled.flatMap { $0 }.contains(scheduled.identifier),
            "first authoritative empty fetch after relaunch must cancel persisted calendar notifications"
        )
    }

    func testRelaunchPrePollCalendarSettingsFailClosedAndHydrationPreserves() async throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let eventStart = Int(now.timeIntervalSince1970) + 7_200 // +2h
        let eventEnd = eventStart + 86_400
        let calendarPayload = Data("""
        {
          "calendar": {
            "competitions": [],
            "events": [
              {
                "title": "CaffeineCon",
                "description": "Double energy drink effect.",
                "start": \(eventStart),
                "end": \(eventEnd),
                "fixed_start_time": true
              }
            ]
          }
        }
        """.utf8)
        let userCalendarPayload = Data(#"{"calendar":{"start_time":"00:00 TCT"}}"#.utf8)

        func makeSession() -> CompanionConcurrencySession {
            CompanionConcurrencySession(payloads: [
                "/v2/torn/calendar": calendarPayload,
                "/v2/user/calendar": userCalendarPayload,
            ])
        }

        func seedAndRelaunch(
            hydrateSynchronously: Bool = true
        ) async throws -> (app: AppState, notifier: RecordingNotifier, scheduledID: String) {
            let defaults = UserDefaults.createMockDefaults()
            let clock = MutableTimeSource(now)
            let seedNotifier = RecordingNotifier()
            let first = AppState(
                session: makeSession(),
                connectivity: ControllableConnectivity(),
                defaults: defaults,
                time: clock,
                accountSession: AccountSessionStore(defaults: defaults, credentialStore: CompanionTestKeyStore(), hydrateSynchronously: true),
                notifier: seedNotifier,
                hydratePersistedStateSynchronously: true,
                itemCatalogCacheURL: makeTempCacheURL()
            )
            first.alertPreferences.sound = .ping
            await first.companion.refreshCalendar()
            let scheduled = try XCTUnwrap(seedNotifier.scheduledEntries.first)

            let relaunchedNotifier = RecordingNotifier()
            let relaunched = AppState(
                session: makeSession(),
                connectivity: ControllableConnectivity(),
                defaults: defaults,
                time: clock,
                accountSession: AccountSessionStore(defaults: defaults, credentialStore: CompanionTestKeyStore(), hydrateSynchronously: true),
                notifier: relaunchedNotifier,
                hydratePersistedStateSynchronously: hydrateSynchronously,
                itemCatalogCacheURL: makeTempCacheURL()
            )
            return (relaunched, relaunchedNotifier, scheduled.identifier)
        }

        // 1. Quiet Hours enabled before first calendar fetch fails closed.
        do {
            let (app, notifier, scheduledID) = try await seedAndRelaunch()
            XCTAssertNil(app.companion.loadedCalendarEntries)
            app.alertPreferences.quietHoursEnabled = true
            XCTAssertTrue(notifier.cancelled.flatMap { $0 }.contains(scheduledID))
        }

        // 2. Quick Mute before first calendar fetch fails closed; resuming + fetching reschedules.
        do {
            let (app, notifier, scheduledID) = try await seedAndRelaunch()
            app.muteAlerts(for: .thirtyMinutes)
            XCTAssertTrue(notifier.cancelled.flatMap { $0 }.contains(scheduledID))

            app.resumeAlerts()
            await app.companion.refreshCalendar()
            XCTAssertEqual(notifier.scheduledEntries.count, 1)
            XCTAssertEqual(notifier.scheduledEntries.first?.identifier, scheduledID)
        }

        // 3. Lead time edit before first calendar fetch fails closed; next fetch reschedules at new lead.
        do {
            let (app, notifier, scheduledID) = try await seedAndRelaunch()
            app.alertPreferences.calendarEventLeadMinutes = 15
            XCTAssertTrue(notifier.cancelled.flatMap { $0 }.contains(scheduledID))

            await app.companion.refreshCalendar()
            let rescheduled = try XCTUnwrap(notifier.scheduledEntries.first)
            XCTAssertEqual(
                rescheduled.date,
                Date(timeIntervalSince1970: TimeInterval(eventStart - 15 * 60))
            )
        }

        // 4. Sound silencing before first calendar fetch fails closed; next fetch reschedules with .none.
        do {
            let (app, notifier, scheduledID) = try await seedAndRelaunch()
            app.alertPreferences.sound = .none
            XCTAssertTrue(notifier.cancelled.flatMap { $0 }.contains(scheduledID))

            await app.companion.refreshCalendar()
            let rescheduled = try XCTUnwrap(notifier.scheduledEntries.first)
            XCTAssertEqual(rescheduled.sound, .none)
        }

        // 5. Async startup hydration preserves persisted calendar alerts before first fetch.
        do {
            let (app, notifier, _) = try await seedAndRelaunch(hydrateSynchronously: false)
            await app.waitForHydration()
            XCTAssertEqual(app.alertPreferences.sound, .ping)
            XCTAssertTrue(
                notifier.cancelled.isEmpty,
                "async startup hydration must not cancel persisted calendar alerts before first fetch"
            )

            // Fetching the same calendar event does not schedule a duplicate due to persisted epoch.
            await app.companion.refreshCalendar()
            XCTAssertTrue(notifier.scheduledEntries.isEmpty)
        }
    }

    func testCalendarEventNotificationUsesServerClockOffsetForLocalFireDate() throws {
        let localNow = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = MutableTimeSource(localNow)
        let serverStartUnix = Int(localNow.timeIntervalSince1970) + 7_200 // +2h in server time
        let entry = CalendarEntry(
            CalendarActivity(
                title: "CaffeineCon",
                description: "Double energy drink effect.",
                start: serverStartUnix,
                end: serverStartUnix + 86_400,
                fixedStartTime: true
            ),
            isCompetition: false,
            personalOffset: nil
        )

        // Positive offset (+300s: Mac is 5 minutes behind Torn) shifts local fire date 5 minutes earlier.
        do {
            let notifier = RecordingNotifier()
            let store = NotificationSettingsStore(
                defaults: .createMockDefaults(),
                notifier: notifier,
                time: clock
            )
            let serverClock = ServerClock(offset: 300)
            store.syncScheduledCalendarNotifications(entries: [entry], serverClock: serverClock)

            let scheduled = try XCTUnwrap(notifier.scheduledEntries.first)
            let expectedLocalFireDate = serverClock
                .localDate(forServerTimestamp: serverStartUnix)
                .addingTimeInterval(-3_600)
            XCTAssertEqual(scheduled.date, expectedLocalFireDate)
            XCTAssertEqual(
                scheduled.date,
                Date(timeIntervalSince1970: TimeInterval(serverStartUnix - 300 - 3_600))
            )
        }

        // Negative offset (-180s: Mac is 3 minutes ahead of Torn) shifts local fire date 3 minutes later.
        do {
            let notifier = RecordingNotifier()
            let store = NotificationSettingsStore(
                defaults: .createMockDefaults(),
                notifier: notifier,
                time: clock
            )
            let serverClock = ServerClock(offset: -180)
            store.syncScheduledCalendarNotifications(entries: [entry], serverClock: serverClock)

            let scheduled = try XCTUnwrap(notifier.scheduledEntries.first)
            let expectedLocalFireDate = serverClock
                .localDate(forServerTimestamp: serverStartUnix)
                .addingTimeInterval(-3_600)
            XCTAssertEqual(scheduled.date, expectedLocalFireDate)
            XCTAssertEqual(
                scheduled.date,
                Date(timeIntervalSince1970: TimeInterval(serverStartUnix + 180 - 3_600))
            )
        }

        // Event after localNow (+120s) but already in the past in server time (+300s skew) must not schedule.
        do {
            let notifier = RecordingNotifier()
            let store = NotificationSettingsStore(
                defaults: .createMockDefaults(),
                notifier: notifier,
                time: clock
            )
            store.alertPreferences.calendarEventLeadMinutes = 0
            let pastInServerEntry = CalendarEntry(
                CalendarActivity(
                    title: "Past Event",
                    description: "Already started on Torn.",
                    start: Int(localNow.timeIntervalSince1970) + 120,
                    end: Int(localNow.timeIntervalSince1970) + 86_520,
                    fixedStartTime: true
                ),
                isCompetition: false,
                personalOffset: nil
            )
            store.syncScheduledCalendarNotifications(
                entries: [pastInServerEntry],
                serverClock: ServerClock(offset: 300)
            )
            XCTAssertTrue(notifier.scheduledEntries.isEmpty)
        }
    }

    func testCalendarEventNotificationReconcilesClockCorrectionWithoutRefiringFiredAlerts() async throws {
        let localNow = Date(timeIntervalSince1970: 1_780_000_000)
        let localNowUnix = Int(localNow.timeIntervalSince1970)
        let earlierStartUnix = localNowUnix + 7_200 // +2h -> 60m lead at T + 3,600
        let laterStartUnix = localNowUnix + 10_800  // +3h -> 60m lead at T + 7,200

        let earlierEntry = CalendarEntry(
            CalendarActivity(
                title: "CaffeineCon",
                description: "Double energy drink effect.",
                start: earlierStartUnix,
                end: earlierStartUnix + 86_400,
                fixedStartTime: true
            ),
            isCompetition: false,
            personalOffset: nil
        )
        let laterEntry = CalendarEntry(
            CalendarActivity(
                title: "Tourism Day",
                description: "Extra travel items.",
                start: laterStartUnix,
                end: laterStartUnix + 86_400,
                fixedStartTime: true
            ),
            isCompetition: false,
            personalOffset: nil
        )
        let entries = [earlierEntry, laterEntry]
        let earlierID = NotificationSettingsStore.calendarEventNotificationIdentifier(for: earlierEntry, leadMinutes: 60)
        let laterID = NotificationSettingsStore.calendarEventNotificationIdentifier(for: laterEntry, leadMinutes: 60)

        // 1. Direct NotificationSettingsStore reconciliation across clock shift, firing, reversal, and restart.
        do {
            let defaults = UserDefaults.createMockDefaults()
            let notifier = RecordingNotifier()
            let clock = MutableTimeSource(localNow)
            let store = NotificationSettingsStore(
                defaults: defaults,
                notifier: notifier,
                time: clock
            )

            // Initial schedule with offset = 0.
            store.syncScheduledCalendarNotifications(entries: entries, serverClock: .synchronized)
            XCTAssertEqual(notifier.scheduledEntries.count, 2)

            // Corrected serverClock (+600s) reschedules both pending alerts 600s earlier.
            let correctedEarlierClock = ServerClock(offset: 600)
            store.syncScheduledCalendarNotifications(entries: entries, serverClock: correctedEarlierClock)
            XCTAssertEqual(notifier.scheduledEntries.count, 4)
            let rescheduledByID = Dictionary(
                uniqueKeysWithValues: notifier.scheduledEntries.suffix(2).map { ($0.identifier, $0) }
            )
            XCTAssertEqual(rescheduledByID[earlierID]?.date, localNow.addingTimeInterval(3_000))
            XCTAssertEqual(rescheduledByID[laterID]?.date, localNow.addingTimeInterval(6_600))

            // Re-syncing with the same corrected clock does not duplicate.
            store.syncScheduledCalendarNotifications(entries: entries, serverClock: correctedEarlierClock)
            XCTAssertEqual(notifier.scheduledEntries.count, 4)

            // Advance time to T + 3,060: CaffeineCon (scheduled for T + 3,000) has already fired,
            // while Tourism Day (T + 6,600) is still pending.
            clock.set(localNow.addingTimeInterval(3_060))

            // Correct serverClock back to offset = 0 (+600s shift):
            // - CaffeineCon's projected local time moves to T + 3,600 (> now), but it ALREADY fired -> MUST NOT refire.
            // - Tourism Day is still pending -> MUST reschedule to T + 7,200.
            store.syncScheduledCalendarNotifications(entries: entries, serverClock: .synchronized)
            XCTAssertEqual(notifier.scheduledEntries.count, 5)
            let afterFired = try XCTUnwrap(notifier.scheduledEntries.last)
            XCTAssertEqual(afterFired.identifier, laterID)
            XCTAssertEqual(afterFired.date, localNow.addingTimeInterval(7_200))

            // Simulate app restart with a further clock shift (-300s):
            // already-fired CaffeineCon (pruned from pending store, epoch preserved) still does not refire,
            // while pending Tourism Day reschedules to T + 7,500.
            let restartedNotifier = RecordingNotifier()
            let restartedStore = NotificationSettingsStore(
                defaults: defaults,
                notifier: restartedNotifier,
                time: clock
            )
            restartedStore.syncScheduledCalendarNotifications(
                entries: entries,
                serverClock: ServerClock(offset: -300)
            )
            XCTAssertEqual(restartedNotifier.scheduledEntries.count, 1)
            XCTAssertEqual(restartedNotifier.scheduledEntries.first?.identifier, laterID)
            XCTAssertEqual(restartedNotifier.scheduledEntries.first?.date, localNow.addingTimeInterval(7_500))
        }

        // 2. Poll resync via AppState.publishSnapshot when serverClock updates with identical calendar entries.
        do {
            let calendarPayload = Data("""
            {
              "calendar": {
                "competitions": [],
                "events": [
                  {
                    "title": "CaffeineCon",
                    "description": "Double energy drink effect.",
                    "start": \(earlierStartUnix),
                    "end": \(earlierStartUnix + 86_400),
                    "fixed_start_time": true
                  },
                  {
                    "title": "Tourism Day",
                    "description": "Extra travel items.",
                    "start": \(laterStartUnix),
                    "end": \(laterStartUnix + 86_400),
                    "fixed_start_time": true
                  }
                ]
              }
            }
            """.utf8)
            let userCalendarPayload = Data(#"{"calendar":{"start_time":"00:00 TCT"}}"#.utf8)
            let session = CompanionConcurrencySession(payloads: [
                "/v2/torn/calendar": calendarPayload,
                "/v2/user/calendar": userCalendarPayload,
            ])
            let clock = MutableTimeSource(localNow)
            let defaults = UserDefaults.createMockDefaults()
            let notifier = RecordingNotifier()
            let app = AppState(
                session: session,
                connectivity: ControllableConnectivity(),
                defaults: defaults,
                time: clock,
                accountSession: AccountSessionStore(defaults: defaults, credentialStore: CompanionTestKeyStore(), hydrateSynchronously: true),
                notifier: notifier,
                hydratePersistedStateSynchronously: true,
                itemCatalogCacheURL: makeTempCacheURL()
            )
            defer { app.stopPolling() }

            func makePollPayload(serverTime: Int) -> UserSnapshotPayload {
                UserSnapshotPayload(
                    snapshot: TornResponse(
                        name: "TestPlayer",
                        playerId: 123,
                        energy: nil,
                        nerve: nil,
                        life: nil,
                        happy: nil,
                        cooldowns: nil,
                        travel: nil,
                        status: nil,
                        events: nil,
                        serverTimestamp: serverTime,
                        legacyTimestamp: nil
                    ),
                    money: MoneyData(cash: 0, vault: 0, points: 0, tokens: 0, cayman: 0, cityBankAmount: 0, cityBankTimeLeft: nil),
                    battleStats: BattleStats(strength: 0, defense: 0, speed: 0, dexterity: 0),
                    recentAttacks: nil,
                    properties: nil,
                    stocks: []
                )
            }

            // Initial calendar fetch schedules both events under default synchronized clock.
            await app.companion.refreshCalendar()
            XCTAssertEqual(notifier.scheduledEntries.count, 2)

            // User poll corrects serverClock to +600s without re-fetching calendar entries:
            // both pending calendar notifications must be rescheduled 600s earlier.
            app.publishSnapshot(makePollPayload(serverTime: localNowUnix + 600), receivedAt: clock.now)
            XCTAssertEqual(app.player.serverClock, ServerClock(offset: 600))
            XCTAssertEqual(notifier.scheduledEntries.count, 4)
            let pollRescheduled = Dictionary(
                uniqueKeysWithValues: notifier.scheduledEntries.suffix(2).map { ($0.identifier, $0) }
            )
            XCTAssertEqual(pollRescheduled[earlierID]?.date, localNow.addingTimeInterval(3_000))
            XCTAssertEqual(pollRescheduled[laterID]?.date, localNow.addingTimeInterval(6_600))
            let tornCalendarFetchCount = await session.requestCount(for: "/v2/torn/calendar")
            XCTAssertEqual(tornCalendarFetchCount, 1)

            // Repeating poll with unchanged +600s skew does not duplicate schedules.
            app.publishSnapshot(makePollPayload(serverTime: localNowUnix + 600), receivedAt: clock.now)
            XCTAssertEqual(notifier.scheduledEntries.count, 4)

            // After CaffeineCon fires (T + 3,060), a poll correcting serverClock back to offset = 0
            // reschedules only still-pending Tourism Day and never refires CaffeineCon.
            clock.set(localNow.addingTimeInterval(3_060))
            app.publishSnapshot(makePollPayload(serverTime: localNowUnix + 3_060), receivedAt: clock.now)
            XCTAssertEqual(app.player.serverClock, .synchronized)
            XCTAssertEqual(notifier.scheduledEntries.count, 5)
            XCTAssertEqual(notifier.scheduledEntries.last?.identifier, laterID)
            XCTAssertEqual(notifier.scheduledEntries.last?.date, localNow.addingTimeInterval(7_200))
        }
    }

    func testAlertPreferencesCalendarEventDefaultsAndValidation() throws {
        // Legacy payload missing calendar fields decodes with enabled=true, lead=60m.
        let legacyJSON = Data(#"{"quietHoursEnabled":false}"#.utf8)
        let decoded = try JSONDecoder().decode(AlertPreferences.self, from: legacyJSON)
        XCTAssertTrue(decoded.calendarEventEnabled)
        XCTAssertEqual(decoded.calendarEventLeadMinutes, 60)
        XCTAssertEqual(decoded.effectiveCalendarEventLeadMinutes, 60)

        // Unsupported lead minute values fall back to the default (60m).
        XCTAssertEqual(AlertPreferences.validatedCalendarEventLeadMinutes(0), 0)
        XCTAssertEqual(AlertPreferences.validatedCalendarEventLeadMinutes(15), 15)
        XCTAssertEqual(AlertPreferences.validatedCalendarEventLeadMinutes(60), 60)
        XCTAssertEqual(AlertPreferences.validatedCalendarEventLeadMinutes(1440), 1440)
        XCTAssertEqual(AlertPreferences.validatedCalendarEventLeadMinutes(42), 60)
    }

    // MARK: - Shop search index and bounded search

    private static func legacyFilterShops(_ shops: [ShopItem], query: String, country: String?) -> [ShopItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return shops.filter { item in
            let matchesName = trimmed.isEmpty || item.name.localizedCaseInsensitiveContains(trimmed)
            guard matchesName else { return false }
            guard let country else { return !item.value.shops.isEmpty }
            return item.value.shops.contains { $0.country == country }
        }
    }

    private static func makeBenchmarkShopItems(count: Int) -> [ShopItem] {
        let countries = ["Torn", "Mexico", "Canada", "Japan", "Switzerland", "UK", "UAE", "China", "Argentina", "South Africa"]
        return (0..<count).map { idx in
            let primary = countries[idx % countries.count]
            var shops = [
                ShopItem.Shop(country: primary, shop: "Shop \(idx % 17)", buyPrice: 100 + idx, sellPrice: nil)
            ]
            if idx.isMultiple(of: 5) {
                shops.append(ShopItem.Shop(country: primary, shop: "Outlet \(idx % 7)", buyPrice: 90 + idx, sellPrice: nil))
            }
            if idx.isMultiple(of: 3) {
                let secondary = countries[(idx + 3) % countries.count]
                shops.append(ShopItem.Shop(country: secondary, shop: "Market \(idx % 11)", buyPrice: 120 + idx, sellPrice: nil))
            }
            return ShopItem(
                id: idx + 1,
                name: idx.isMultiple(of: 20) ? "Travel Plushie \(idx)" : "Catalog Item \(idx)",
                value: ShopItem.Value(marketPrice: 500 + idx, shops: shops)
            )
        }
    }

    func testSearchShopsMatchesLegacyFilteringAcrossQueriesCountriesAndEdgeCases() {
        let (store, _) = makeIsolatedStore()
        let fixtures: [ShopItem] = [
            ShopItem(id: 1, name: "No Shop Item", value: .init(marketPrice: 10, shops: [])),
            ShopItem(id: 2, name: "Xanax", value: .init(marketPrice: 834_500, shops: [
                .init(country: "South Africa", shop: "Pharmacy A", buyPrice: 752_000, sellPrice: nil),
                .init(country: "South Africa", shop: "Pharmacy B", buyPrice: 755_000, sellPrice: nil),
                .init(country: "Japan", shop: "Clinic", buyPrice: 760_000, sellPrice: nil)
            ])),
            ShopItem(id: 3, name: "Café Mocha", value: .init(marketPrice: 400, shops: [
                .init(country: "Switzerland", shop: "Roastery", buyPrice: 150, sellPrice: nil),
                .init(country: "Switzerland", shop: "Bistro", buyPrice: 175, sellPrice: nil)
            ])),
            ShopItem(id: 4, name: "Crème Brûlée", value: .init(marketPrice: 900, shops: [
                .init(country: "Switzerland", shop: "Bakery", buyPrice: 300, sellPrice: nil)
            ])),
            ShopItem(id: 5, name: "Camel Plushie", value: .init(marketPrice: 61_250, shops: [
                .init(country: "UAE", shop: "Toy Shop", buyPrice: 14_000, sellPrice: nil)
            ])),
            ShopItem(id: 6, name: "Panda Plushie", value: .init(marketPrice: 2_500, shops: [
                .init(country: "China", shop: "Souvenirs", buyPrice: 400, sellPrice: nil)
            ])),
            ShopItem(id: 7, name: "Jaguar Plushie", value: .init(marketPrice: 15_000, shops: [
                .init(country: "Mexico", shop: "Market", buyPrice: 10_000, sellPrice: nil),
                .init(country: "Mexico", shop: "Kiosk", buyPrice: 10_500, sellPrice: nil)
            ]))
        ]
        store.shops = fixtures

        let cases: [(query: String, country: String?, limit: Int)] = [
            ("", nil, 12),
            ("   \n\t ", nil, 12),
            ("", "Switzerland", 12),
            ("", "South Africa", 12),
            ("", "Unknown Country", 12),
            ("plushie", nil, 12),
            ("PLUSHIE", nil, 2),
            ("xan", "South Africa", 12),
            ("xan", "Japan", 12),
            ("xan", "Mexico", 12),
            ("café", nil, 12),
            ("CAFÉ", "Switzerland", 12),
            ("brûlée", nil, 12),
            ("mocha", "Switzerland", 12),
            ("No Shop", nil, 12),
            ("plushie", nil, 0),
            ("plushie", nil, -5)
        ]

        for testCase in cases {
            let expected = Self.legacyFilterShops(fixtures, query: testCase.query, country: testCase.country)
            let actual = store.searchShops(query: testCase.query, country: testCase.country, limit: testCase.limit)
            let expectedSlice = testCase.limit > 0 ? Array(expected.prefix(testCase.limit)) : []
            XCTAssertEqual(actual.totalCount, expected.count,
                           "totalCount mismatch for query='\(testCase.query)' country=\(testCase.country ?? "nil")")
            XCTAssertEqual(actual.items.map(\.id), expectedSlice.map(\.id),
                           "items mismatch for query='\(testCase.query)' country=\(testCase.country ?? "nil") limit=\(testCase.limit)")
        }

        // Duplicate-country shops must appear only once in each country bucket.
        XCTAssertEqual(store.shopSearchIndex.entriesByCountry["South Africa"]?.map(\.item.id), [2])
        XCTAssertEqual(store.shopSearchIndex.entriesByCountry["Switzerland"]?.map(\.item.id), [3, 4])
        XCTAssertEqual(store.shopSearchIndex.entriesByCountry["Mexico"]?.map(\.item.id), [7])
        XCTAssertEqual(store.shopSearchIndex.allEntries.map(\.item.id), [2, 3, 4, 5, 6, 7])
    }

    func testRefreshShopsPrebuildsIndexOffMainActorAndDirectAssignmentRebuildsLazily() async {
        let payload = Data(#"{"items":[{"id":1,"name":"Xanax","value":{"market_price":834500,"shops":[{"country":"South Africa","shop":"Pharmacy","buy_price":752000,"sell_price":null}]}},{"id":2,"name":"Dahlia","value":{"market_price":3120,"shops":[{"country":"Mexico","shop":"Flowers","buy_price":300,"sell_price":null}]}},{"id":3,"name":"No Shops","value":{"market_price":100,"shops":[]}}]}"#.utf8)
        let session = MockNetworkSession(mockData: payload)
        let app = makeApp(session)

        // Empty store starts clean and returns empty results.
        XCTAssertFalse(app.companion.shopSearchIndexDirty)
        XCTAssertEqual(app.companion.searchShops(query: "xan", country: nil, limit: 12).totalCount, 0)

        // refreshShops prebuilds the index off MainActor before installing shops.
        app.companion.setEnabled(.shops, true)
        app.companion.start()
        await waitForCompanion(app)

        XCTAssertEqual(app.companion.shops.count, 2)
        XCTAssertFalse(app.companion.shopSearchIndexDirty,
                       "refreshShops must prebuild shopSearchIndex off MainActor")
        XCTAssertEqual(app.companion.shopSearchIndex.allEntries.count, 2)
        XCTAssertEqual(app.companion.searchShops(query: "dahlia", country: "Mexico", limit: 12).items.map(\.id), [2])

        // Direct shops assignment marks the index dirty and rebuilds lazily on first search.
        app.companion.shops = [
            ShopItem(id: 10, name: "Camel Plushie", value: .init(marketPrice: 61_250, shops: [
                .init(country: "UAE", shop: "Toy Shop", buyPrice: 14_000, sellPrice: nil)
            ]))
        ]
        XCTAssertTrue(app.companion.shopSearchIndexDirty)
        XCTAssertTrue(app.companion.shopSearchIndex.allEntries.isEmpty)

        let lazyResult = app.companion.searchShops(query: "camel", country: "UAE", limit: 12)
        XCTAssertFalse(app.companion.shopSearchIndexDirty)
        XCTAssertEqual(lazyResult.totalCount, 1)
        XCTAssertEqual(lazyResult.items.map(\.id), [10])

        // reset() clears both shops and search index cleanly.
        app.companion.reset()
        XCTAssertFalse(app.companion.shopSearchIndexDirty)
        XCTAssertTrue(app.companion.shopSearchIndex.allEntries.isEmpty)
        XCTAssertTrue(app.companion.shopSearchIndex.entriesByCountry.isEmpty)
    }

    func testShopSearchBaselineICUScanFiveThousandItems() {
        let items = Self.makeBenchmarkShopItems(count: 5_000)
        measure {
            let matches = Self.legacyFilterShops(items, query: "plushie", country: "Japan")
            XCTAssertGreaterThan(matches.count, 12)
            XCTAssertEqual(matches.prefix(12).count, 12)
        }
    }

    func testShopSearchIndexedFiveThousandItems() {
        let (store, _) = makeIsolatedStore()
        store.shops = Self.makeBenchmarkShopItems(count: 5_000)
        store.rebuildShopSearchIndex()
        XCTAssertFalse(store.shopSearchIndexDirty)

        measure {
            XCTAssertFalse(store.shopSearchIndexDirty)
            let result = store.searchShops(query: "plushie", country: "Japan", limit: 12)
            XCTAssertGreaterThan(result.totalCount, 12)
            XCTAssertEqual(result.items.count, 12)
        }
    }

    func testUnchangedCompanionRecruitingStocksAndTradesPollsPerformZeroEpochWrites() async {
        let recording = UserDefaults.createRecordingDefaults()
        let clock = MutableTimeSource()
        let session = CompanionConcurrencySession(payloads: [
            "/v2/user/stocks": Data(#"{"stocks":[{"id":1,"shares":10,"bonus":{"available":true,"increment":1,"progress":7,"frequency":7},"transactions":[]}]}"#.utf8),
        ])
        let app = makeApp(session, defaults: recording, time: clock)
        app.companion.minimumCPR = 70
        for feature in [CompanionStore.Feature.recruiting, .stocks, .trades] {
            app.companion.setEnabled(feature, true)
            app.companion.setAlerts(feature, true)
        }

        // First poll seeds recruiting, stocks, and trades baselines.
        recording.resetWriteCounts()
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.epochsStoreID), 3,
                       "initial seeding of recruiting, stocks, and trades should write each baseline once")

        // Subsequent unchanged poll after endpoints become due again must perform zero epoch writes.
        recording.resetWriteCounts()
        clock.advance(600)
        app.requester.makeDue(["user.recruiting", "user.stocksv2", "torn.stocksv2", "user.trades"])
        app.companion.start()
        await waitForCompanion(app)

        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.epochsStoreID), 0,
                       "unchanged recruiting, stocks, and trades polls must perform zero UserDefaults writes")
        let recruitingRequests = await session.requestCount(for: "/v2/user/organizedcrimes")
        let stocksRequests = await session.requestCount(for: "/v2/user/stocks")
        let tradesRequests = await session.requestCount(for: "/v2/user/trades")
        XCTAssertEqual(recruitingRequests, 2)
        XCTAssertEqual(stocksRequests, 2)
        XCTAssertEqual(tradesRequests, 2)
        app.companion.reset()
    }

    // MARK: - Stock Price Alerts & Watchlist

    func testStockPriceAlertsPersistAcrossRestartsAndStayAccountScoped() {
        let defaults = UserDefaults.createMockDefaults()
        let env1 = MockCompanionEnvironment(defaults: defaults)
        let store1 = CompanionStore(defaults: defaults, environment: env1)

        store1.watchStock(stockId: 2, acronym: "TCT", name: "Torn City Times", priceFalls: 215.0)
        store1.setStockPriceAlert(stockId: 7, acronym: "FHG", name: "Feathery Hotels Group", priceFalls: 690.0, priceReaches: 750.0)

        // Session reset for the same account clears live responses but preserves persisted rules.
        store1.stockReferences = [
            StockReferenceV2(id: 2, name: "Torn City Times", acronym: "TCT",
                             market: .init(price: 221.4), bonus: .init(passive: false, frequency: 31, requirement: 100_000, description: "Cash"))
        ]
        store1.reset()
        XCTAssertTrue(store1.stockReferences.isEmpty)
        XCTAssertEqual(store1.stockPriceAlertRule(for: 2)?.priceFalls, 215.0)
        XCTAssertTrue(store1.stockPriceAlertRule(for: 2)?.isWatched == true)
        XCTAssertEqual(store1.stockPriceAlertRule(for: 7)?.priceReaches, 750.0)

        // New CompanionStore instance for the same account restores persisted rules.
        let envReload = MockCompanionEnvironment(defaults: defaults)
        let storeReload = CompanionStore(defaults: defaults, environment: envReload)
        XCTAssertEqual(storeReload.stockPriceAlertRule(for: 2)?.priceFalls, 215.0)
        XCTAssertEqual(storeReload.stockPriceAlertRule(for: 7)?.priceReaches, 750.0)

        // Switching to a different API key isolates rules to the new account boundary.
        _ = envReload.accountSession.updateAPIKeySynchronously("second_key")
        storeReload.resetForAccountChange()
        XCTAssertNil(storeReload.stockPriceAlertRule(for: 2))
        XCTAssertNil(storeReload.stockPriceAlertRule(for: 7))

        // Switching back to the original account restores its rules.
        _ = envReload.accountSession.updateAPIKeySynchronously("companion-test-key")
        storeReload.resetForAccountChange()
        XCTAssertEqual(storeReload.stockPriceAlertRule(for: 2)?.priceFalls, 215.0)
    }

    func testStockPriceAlertsReloadAfterAsynchronousKeyHydration() async {
        let defaults = UserDefaults.createMockDefaults()
        let seed = CompanionStore(defaults: defaults, environment: MockCompanionEnvironment(defaults: defaults))
        seed.watchStock(stockId: 2, acronym: "TCT", name: "Torn City Times", priceFalls: 215.0)

        let app = AppState(
            session: MockNetworkSession(),
            defaults: defaults,
            accountSession: AccountSessionStore(defaults: defaults, credentialStore: CompanionTestKeyStore(), hydrateSynchronously: false)
        )
        XCTAssertNil(app.companion.stockPriceAlertRule(for: 2))

        await app.accountSession.hydrateCredentials()

        XCTAssertEqual(app.companion.stockPriceAlertRule(for: 2)?.priceFalls, 215.0)
    }

    func testUnreadableStockPriceAlertBlobIsBackedUpAndSurvivesBackgroundEvaluation() throws {
        let defaults = UserDefaults.createMockDefaults()
        let store = CompanionStore(defaults: defaults, environment: MockCompanionEnvironment(defaults: defaults))
        store.watchStock(stockId: 2, acronym: "TCT", name: "Torn City Times", priceFalls: 215.0)
        let key = try XCTUnwrap(defaults.dictionaryRepresentation().keys.first {
            $0.hasPrefix("companion.stockPriceAlerts.v1.") && !$0.hasSuffix(".unreadable")
        })
        let unreadable = Data("not json".utf8)
        defaults.set(unreadable, forKey: key)

        store.reset()
        XCTAssertTrue(store.stockPriceAlerts.isEmpty)
        XCTAssertEqual(defaults.data(forKey: "\(key).unreadable"), unreadable,
                       "unreadable blob must be backed up under <key>.unreadable")

        let triggers = store.evaluateStockPriceAlerts(using: [
            StockReferenceV2(id: 2, name: "Torn City Times", acronym: "TCT",
                             market: .init(price: 200.0),
                             bonus: .init(passive: false, frequency: 31, requirement: 100_000, description: "Cash"))
        ])
        XCTAssertTrue(triggers.isEmpty)
        XCTAssertEqual(defaults.data(forKey: key), unreadable,
                       "background evaluation must leave an unreadable blob intact")
    }

    func testPartlyUnreadableStockPriceAlertsAreBackedUpBeforeAnySave() throws {
        let defaults = UserDefaults.createMockDefaults()
        let store = CompanionStore(defaults: defaults, environment: MockCompanionEnvironment(defaults: defaults))
        store.watchStock(stockId: 2, acronym: "TCT", name: "Torn City Times", priceFalls: 215.0)
        let key = try XCTUnwrap(defaults.dictionaryRepresentation().keys.first {
            $0.hasPrefix("companion.stockPriceAlerts.v1.") && !$0.contains(".unreadable")
        })
        // One rule decodes, one does not (its stockId has the wrong type).
        let original = Data(#"[{"stockId":2,"priceFalls":215,"isWatched":true},{"stockId":"7","priceFalls":690}]"#.utf8)
        defaults.set(original, forKey: key)

        store.reset()
        XCTAssertEqual(store.stockPriceAlerts.keys.sorted(), [2])
        XCTAssertEqual(defaults.data(forKey: "\(key).unreadable"), original,
                       "the raw bytes must be saved before any save can drop the unreadable rule")

        store.watchStock(stockId: 9, acronym: "SYM", name: "Symbiotic", priceFalls: 100.0)
        XCTAssertNotEqual(defaults.data(forKey: key), original)
        XCTAssertEqual(defaults.data(forKey: "\(key).unreadable"), original)

        // A later failure in the already reduced list gets its own slot and leaves the first one alone.
        let reduced = Data(#"[{"stockId":2,"priceFalls":215,"isWatched":true},{"stockId":"9"}]"#.utf8)
        defaults.set(reduced, forKey: key)
        store.reset()
        store.reset()
        XCTAssertEqual(defaults.data(forKey: "\(key).unreadable"), original)
        XCTAssertEqual(defaults.data(forKey: "\(key).unreadable.2"), reduced)
        XCTAssertNil(defaults.data(forKey: "\(key).unreadable.3"), "reloading the same bytes adds no copy")
    }

    func testNoOpStockPriceAlertEditsKeepUnreadableGuardLocked() throws {
        let defaults = UserDefaults.createMockDefaults()
        let store = CompanionStore(defaults: defaults, environment: MockCompanionEnvironment(defaults: defaults))
        store.watchStock(stockId: 2, acronym: "TCT", name: "Torn City Times", priceFalls: 215.0)
        let key = try XCTUnwrap(defaults.dictionaryRepresentation().keys.first {
            $0.hasPrefix("companion.stockPriceAlerts.v1.") && !$0.hasSuffix(".unreadable")
        })
        let unreadable = Data("not json".utf8)
        defaults.set(unreadable, forKey: key)

        store.reset()

        store.unwatchStock(stockId: 2)
        store.clearStockPriceTargets(stockId: 2)
        store.setStockPriceAlert(stockId: 2, priceFalls: nil, priceReaches: nil, isWatched: false)

        XCTAssertEqual(defaults.data(forKey: key), unreadable,
                       "no-op edits must not clear the unreadable guard or delete the primary key")
        XCTAssertEqual(defaults.data(forKey: "\(key).unreadable"), unreadable)
    }

    func testExplicitUserEditsTakeOverUnreadableStockPriceAlertStore() throws {
        let defaults = UserDefaults.createMockDefaults()
        let store = CompanionStore(defaults: defaults, environment: MockCompanionEnvironment(defaults: defaults))
        store.watchStock(stockId: 2, acronym: "TCT", name: "Torn City Times", priceFalls: 215.0)
        let key = try XCTUnwrap(defaults.dictionaryRepresentation().keys.first {
            $0.hasPrefix("companion.stockPriceAlerts.v1.") && !$0.hasSuffix(".unreadable")
        })
        let unreadable = Data("not json".utf8)
        defaults.set(unreadable, forKey: key)

        store.reset()
        XCTAssertEqual(defaults.data(forKey: "\(key).unreadable"), unreadable)

        store.watchStock(stockId: 7, acronym: "FHG", name: "Feathery Hotels Group", priceFalls: 690.0)
        store.setStockPriceAlert(stockId: 2, acronym: "TCT", name: "Torn City Times", priceFalls: nil, priceReaches: 250.0)

        XCTAssertEqual(defaults.data(forKey: "\(key).unreadable"), unreadable,
                       "backup copy must remain intact after user edits take over the primary key")
        XCTAssertNotEqual(defaults.data(forKey: key), unreadable)

        // Persisted rules survive reset() on the same instance.
        store.reset()
        XCTAssertEqual(store.stockPriceAlertRule(for: 7)?.priceFalls, 690.0)
        XCTAssertEqual(store.stockPriceAlertRule(for: 7)?.isWatched, true)
        XCTAssertEqual(store.stockPriceAlertRule(for: 2)?.priceReaches, 250.0)

        // Persisted rules survive relaunch (fresh CompanionStore instance).
        let relaunched = CompanionStore(defaults: defaults, environment: MockCompanionEnvironment(defaults: defaults))
        XCTAssertEqual(relaunched.stockPriceAlertRule(for: 7)?.priceFalls, 690.0)
        XCTAssertEqual(relaunched.stockPriceAlertRule(for: 7)?.isWatched, true)
        XCTAssertEqual(relaunched.stockPriceAlertRule(for: 2)?.priceReaches, 250.0)

        // Removing all rules after takeover clears the primary key while keeping the .unreadable backup.
        relaunched.unwatchStock(stockId: 7)
        relaunched.clearStockPriceTargets(stockId: 2)
        XCTAssertNil(defaults.data(forKey: key))
        XCTAssertEqual(defaults.data(forKey: "\(key).unreadable"), unreadable)
    }

    func testRefreshStockReferencesDispatchesOncePerCrossingRearmsAndBatchesMultipleAlerts() async {
        let notifier = RecordingNotifier()
        let defaults = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let stockRefPayload = Data(#"{"stocks":[{"id":1,"name":"Symbiotic Ltd.","acronym":"SYMP","market":{"price":705.0},"bonus":{"passive":false,"frequency":7,"requirement":500000,"description":"Drug pack"}},{"id":2,"name":"Torn City Times","acronym":"TCT","market":{"price":210.0},"bonus":{"passive":false,"frequency":31,"requirement":100000,"description":"Cash"}}]}"#.utf8)
        let session = CompanionConcurrencySession(payloads: [
            "/v2/torn/stocks": stockRefPayload,
            "/v2/user/stocks": Data(#"{"stocks":[]}"#.utf8),
        ])
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: clock,
            accountSession: AccountSessionStore(defaults: defaults, credentialStore: CompanionTestKeyStore(), hydrateSynchronously: true),
            notifier: notifier
        )
        app.alertPreferences.masterEnabled = true
        app.companion.setEnabled(.stocks, true)
        app.companion.setStockPriceAlert(stockId: 1, acronym: "SYMP", name: "Symbiotic Ltd.", priceFalls: nil, priceReaches: 700.0)
        app.companion.watchStock(stockId: 2, acronym: "TCT", name: "Torn City Times", priceFalls: 215.0)

        // First poll: both SYMP (>= 700) and TCT (<= 215) cross -> batched into one summary banner.
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent[0].type, .stockPriceAlert)
        XCTAssertEqual(notifier.sent[0].title, "2 stock price alerts")
        XCTAssertTrue(notifier.sent[0].body.contains("SYMP ↑ $705.00"))
        XCTAssertTrue(notifier.sent[0].body.contains("TCT ↓ $210.00"))

        // Second identical poll after cadence -> must NOT repeat alerts.
        clock.advance(301)
        app.requester.makeDue(["torn.stocksv2", "user.stocksv2"])
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(notifier.sent.count, 1, "identical subsequent poll must not repeat triggered stock alerts")

        // Editing SYMP's target re-arms it so the next poll fires a single alert for SYMP.
        app.companion.setStockPriceAlert(stockId: 1, acronym: "SYMP", name: "Symbiotic Ltd.", priceFalls: nil, priceReaches: 702.0)
        clock.advance(301)
        app.requester.makeDue(["torn.stocksv2", "user.stocksv2"])
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(notifier.sent.count, 2)
        XCTAssertEqual(notifier.sent[1].type, .stockPriceAlert)
        XCTAssertEqual(notifier.sent[1].title, "Stock sell target hit: SYMP")

        // Master mute silences stock price alerts too.
        app.alertPreferences.masterEnabled = false
        app.companion.setStockPriceAlert(stockId: 1, acronym: "SYMP", name: "Symbiotic Ltd.", priceFalls: nil, priceReaches: 701.0)
        clock.advance(301)
        app.requester.makeDue(["torn.stocksv2", "user.stocksv2"])
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(notifier.sent.count, 2, "masterEnabled=false must silence stock price alerts")
        app.companion.reset()
    }

    func testSearchStockReferencesRanksAcronymMatchesAndExcludesOwned() {
        let (store, _) = makeIsolatedStore()
        store.stockReferences = [
            StockReferenceV2(id: 1, name: "Symbiotic Ltd.", acronym: "SYMP",
                             market: .init(price: 684.2), bonus: .init(passive: false, frequency: 7, requirement: 500_000, description: "Drug pack")),
            StockReferenceV2(id: 2, name: "Torn City Times", acronym: "TCT",
                             market: .init(price: 221.4), bonus: .init(passive: false, frequency: 31, requirement: 100_000, description: "Cash")),
            StockReferenceV2(id: 3, name: "Wind Lines Travel", acronym: "WLT",
                             market: .init(price: 652.1), bonus: .init(passive: true, frequency: 7, requirement: 9_000_000, description: "Private jet")),
        ]

        let results = store.searchStockReferences(query: "tct", excluding: [1], limit: 6)
        XCTAssertEqual(results.map(\.acronym), ["TCT"])

        let travelMatches = store.searchStockReferences(query: "travel", excluding: [1], limit: 6)
        XCTAssertEqual(travelMatches.map(\.acronym), ["WLT"])

        let allUnowned = store.searchStockReferences(query: "", excluding: [1], limit: 6)
        XCTAssertEqual(allUnowned.map(\.acronym), ["TCT", "WLT"])
    }

    // MARK: - Idle poll gating, per-feature refresh isolation, and write guards

    func testIdlePollsSpawnZeroFeatureTasksAndRetryStillRunsAfterCooldown() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let session = CompanionConcurrencySession()
        let app = makeApp(session, time: clock)
        for feature in CompanionStore.Feature.allCases {
            app.companion.setEnabled(feature, true)
        }

        // First poll: all five features are due and spawn tasks.
        app.companion.start()
        XCTAssertEqual(app.companion.featureTasks.count, CompanionStore.Feature.allCases.count)
        await waitForCompanion(app)

        // Idle poll 15 seconds later: nothing is due, zero tasks spawn, zero refresh invalidations fire.
        clock.advance(15)
        let aggregateChanges = CompanionObservationCounter()
        let tradesChanges = CompanionObservationCounter()
        let competitionChanges = CompanionObservationCounter()
        withObservationTracking {
            _ = app.companion.isRefreshing
        } onChange: {
            aggregateChanges.increment()
        }
        withObservationTracking {
            _ = app.companion.isRefreshing(.trades)
        } onChange: {
            tradesChanges.increment()
        }
        withObservationTracking {
            _ = app.companion.isRefreshing(.competition)
        } onChange: {
            competitionChanges.increment()
        }

        app.companion.start()
        XCTAssertTrue(app.companion.featureTasks.isEmpty, "idle poll must not allocate feature tasks")
        XCTAssertFalse(app.companion.isRefreshing)
        XCTAssertEqual(aggregateChanges.count, 0)
        XCTAssertEqual(tradesChanges.count, 0)
        XCTAssertEqual(competitionChanges.count, 0)

        // Retry within the 30-second cooldown also spawns no task.
        app.companion.retry(.trades)
        XCTAssertTrue(app.companion.featureTasks.isEmpty, "retry within 30s cooldown must not spawn a no-op task")

        // Retry after the 30-second cooldown makes the endpoint due and spawns a task.
        clock.advance(20)
        app.companion.retry(.trades)
        XCTAssertNotNil(app.companion.featureTasks[.trades])
        XCTAssertTrue(app.companion.isRefreshing(.trades))
        await waitForCompanion(app)
        let tradesRequests = await session.requestCount(for: "/v2/user/trades")
        XCTAssertEqual(tradesRequests, 2)

        // Recruiting must not spawn a task while the user is already in an active OC.
        let (busyStore, _) = makeIsolatedStore(
            session: MockNetworkSession(mockData: Self.recruitingJSON),
            hasActiveOrganizedCrime: true
        )
        busyStore.setEnabled(.recruiting, true)
        busyStore.start()
        XCTAssertTrue(busyStore.featureTasks.isEmpty, "recruiting must not spawn a task when user is in an active OC")
        XCTAssertFalse(busyStore.isRefreshing(.recruiting))
        app.companion.reset()
    }

    func testRefreshingObservationIsIsolatedPerFeatureAndNotifiesOnReset() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let session = CompanionConcurrencySession(
            suspendedPaths: ["/v2/user/trades", "/v2/user/organizedcrimes"]
        )
        let app = makeApp(session, time: clock)
        app.companion.setEnabled(.trades, true)

        let recruitingWhileTradesRuns = CompanionObservationCounter()
        let tradesStartChanges = CompanionObservationCounter()
        withObservationTracking {
            _ = app.companion.isRefreshing(.recruiting)
        } onChange: {
            recruitingWhileTradesRuns.increment()
        }
        withObservationTracking {
            _ = app.companion.isRefreshing(.trades)
        } onChange: {
            tradesStartChanges.increment()
        }

        app.companion.start()
        await session.waitForSuspended("/v2/user/trades")
        XCTAssertEqual(tradesStartChanges.count, 1, "starting trades must notify trades observers")
        XCTAssertEqual(recruitingWhileTradesRuns.count, 0, "starting trades must not invalidate recruiting observers")

        let tradesFinishChanges = CompanionObservationCounter()
        withObservationTracking {
            _ = app.companion.isRefreshing(.trades)
        } onChange: {
            tradesFinishChanges.increment()
        }
        await session.resumeAll()
        await waitForCompanion(app)
        XCTAssertEqual(tradesFinishChanges.count, 1, "finishing trades must notify trades observers")
        XCTAssertEqual(recruitingWhileTradesRuns.count, 0, "finishing trades must not invalidate recruiting observers")

        // Verify invalidate(_:) and reset() notify only active feature cells.
        let suspendedSession = CompanionConcurrencySession(
            suspendedPaths: ["/v2/user/trades", "/v2/user/organizedcrimes"]
        )
        let app2 = makeApp(suspendedSession, time: clock)
        app2.companion.setEnabled(.trades, true)
        app2.companion.setEnabled(.recruiting, true)
        app2.companion.start()
        let pendingTasks = Array(app2.companion.featureTasks.values)
        await suspendedSession.waitForSuspended("/v2/user/trades")
        await suspendedSession.waitForSuspended("/v2/user/organizedcrimes")

        let tradesInvalidateChanges = CompanionObservationCounter()
        let recruitingDuringTradesInvalidate = CompanionObservationCounter()
        let idleStocksChanges = CompanionObservationCounter()
        withObservationTracking {
            _ = app2.companion.isRefreshing(.trades)
        } onChange: {
            tradesInvalidateChanges.increment()
        }
        withObservationTracking {
            _ = app2.companion.isRefreshing(.recruiting)
        } onChange: {
            recruitingDuringTradesInvalidate.increment()
        }
        withObservationTracking {
            _ = app2.companion.isRefreshing(.stocks)
        } onChange: {
            idleStocksChanges.increment()
        }

        app2.companion.setEnabled(.trades, false)
        XCTAssertEqual(tradesInvalidateChanges.count, 1, "disabling an active feature must notify its refresh observers")
        XCTAssertEqual(recruitingDuringTradesInvalidate.count, 0, "disabling trades must not invalidate recruiting observers")
        XCTAssertEqual(idleStocksChanges.count, 0, "disabling trades must not invalidate idle stocks observers")

        app2.companion.reset()
        XCTAssertEqual(recruitingDuringTradesInvalidate.count, 1, "reset() must notify active recruiting observers")
        XCTAssertEqual(idleStocksChanges.count, 0, "reset() must not notify already-idle feature observers")

        let noopResetChanges = CompanionObservationCounter()
        withObservationTracking {
            _ = app2.companion.isRefreshing(.recruiting)
        } onChange: {
            noopResetChanges.increment()
        }
        app2.companion.reset()
        XCTAssertEqual(noopResetChanges.count, 0, "reset() when already idle must not fire spurious notifications")

        await suspendedSession.resumeAll()
        for task in pendingTasks {
            await task.value
        }
        app.companion.reset()
    }

    func testUnchangedCompanionResponsesSkipWritesAndIndexRebuilds() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let stockRefsJSON = Data(#"{"stocks":[{"id":1,"name":"Symbiotic Ltd.","acronym":"SYMP","market":{"price":705.0},"bonus":{"passive":false,"frequency":7,"requirement":500000,"description":"Drug pack"}}]}"#.utf8)
        let userStocksJSON = Data(#"{"stocks":[{"id":1,"shares":500000,"bonus":{"available":true,"increment":1,"progress":7,"frequency":7},"transactions":[{"id":10,"shares":500000,"price":700.0,"timestamp":100}]}]}"#.utf8)
        let calendarJSON = Data(#"{"calendar":{"competitions":[{"title":"Elimination","description":"d","start":1820145600,"end":1821268800,"fixed_start_time":true}],"events":[{"title":"Valentine's Day","description":"d","start":1771027200,"end":1771113599,"fixed_start_time":false}]}}"#.utf8)
        let session = CompanionConcurrencySession(payloads: [
            "/v2/torn/stocks": stockRefsJSON,
            "/v2/user/stocks": userStocksJSON,
            "/v2/user/competition": Data(eliminationJSON.utf8),
            "/v2/torn/calendar": calendarJSON,
        ])
        let app = makeApp(session, time: clock)
        for feature in [CompanionStore.Feature.recruiting, .stocks, .competition, .trades] {
            app.companion.setEnabled(feature, true)
        }

        // First poll populates all companion fields and derived indexes.
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(app.companion.recruiting.count, 1)
        XCTAssertEqual(app.companion.stockReferenceByID[1]?.acronym, "SYMP")
        XCTAssertEqual(app.companion.stocks.count, 1)
        XCTAssertEqual(app.companion.competition?.isElimination, true)
        XCTAssertEqual(app.companion.teams.count, 1)
        XCTAssertEqual(app.companion.calendarEntries.count, 2)
        XCTAssertEqual(app.companion.calendarStartTime, "10:30 TCT")
        XCTAssertEqual(app.companion.trades.count, 1)

        // Track every stored field and derived index across an identical refresh.
        let recruitingChanges = CompanionObservationCounter()
        let stockRefsChanges = CompanionObservationCounter()
        let stockRefIndexChanges = CompanionObservationCounter()
        let stocksChanges = CompanionObservationCounter()
        let competitionChanges = CompanionObservationCounter()
        let teamsChanges = CompanionObservationCounter()
        let calendarActivitiesChanges = CompanionObservationCounter()
        let calendarStartTimeChanges = CompanionObservationCounter()
        let calendarEntriesChanges = CompanionObservationCounter()
        let tradesChanges = CompanionObservationCounter()

        withObservationTracking { _ = app.companion.recruiting } onChange: { recruitingChanges.increment() }
        withObservationTracking { _ = app.companion.stockReferences } onChange: { stockRefsChanges.increment() }
        withObservationTracking { _ = app.companion.stockReferenceByID } onChange: { stockRefIndexChanges.increment() }
        withObservationTracking { _ = app.companion.stocks } onChange: { stocksChanges.increment() }
        withObservationTracking { _ = app.companion.competition } onChange: { competitionChanges.increment() }
        withObservationTracking { _ = app.companion.teams } onChange: { teamsChanges.increment() }
        withObservationTracking { _ = app.companion.calendarActivities } onChange: { calendarActivitiesChanges.increment() }
        withObservationTracking { _ = app.companion.calendarStartTime } onChange: { calendarStartTimeChanges.increment() }
        withObservationTracking { _ = app.companion.calendarEntries } onChange: { calendarEntriesChanges.increment() }
        withObservationTracking { _ = app.companion.trades } onChange: { tradesChanges.increment() }

        // Advance past all cadences (including 21_600s calendar) so every endpoint fetches again.
        clock.advance(22_000)
        app.companion.start()
        await waitForCompanion(app)

        for path in [
            "/v2/user/organizedcrimes",
            "/v2/torn/stocks",
            "/v2/user/stocks",
            "/v2/user/competition",
            "/v2/torn/elimination",
            "/v2/torn/calendar",
            "/v2/user/calendar",
            "/v2/user/trades",
        ] {
            let count = await session.requestCount(for: path)
            XCTAssertEqual(count, 2, "expected second fetch for \(path)")
        }
        XCTAssertEqual(app.companion.fetchedAt["torn.stocksv2"], clock.now)
        XCTAssertEqual(app.companion.fetchedAt["torn.calendar"], clock.now)

        XCTAssertEqual(recruitingChanges.count, 0)
        XCTAssertEqual(stockRefsChanges.count, 0)
        XCTAssertEqual(stockRefIndexChanges.count, 0, "unchanged stockReferences must skip stockReferenceByID rebuild")
        XCTAssertEqual(stocksChanges.count, 0)
        XCTAssertEqual(competitionChanges.count, 0)
        XCTAssertEqual(teamsChanges.count, 0)
        XCTAssertEqual(calendarActivitiesChanges.count, 0)
        XCTAssertEqual(calendarStartTimeChanges.count, 0)
        XCTAssertEqual(calendarEntriesChanges.count, 0, "unchanged calendar fields must skip rebuildCalendarEntries")
        XCTAssertEqual(tradesChanges.count, 0)
        app.companion.reset()
    }

    func testUnchangedTradesPollPreservesTradeDetailsAndChangedPollClearsThem() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let tradeV1 = Data(#"{"trades":[{"id":1,"user":{"id":1},"trader":{"id":2},"description":"Exchange","completed_at":null,"expires_at":500,"modified_at":100}]}"#.utf8)
        let tradeV2 = Data(#"{"trades":[{"id":1,"user":{"id":1},"trader":{"id":2},"description":"Exchange","completed_at":null,"expires_at":500,"modified_at":200}]}"#.utf8)
        let tradeV3 = Data(#"{"trades":[{"id":1,"user":{"id":1},"trader":{"id":2},"description":"Exchange","completed_at":null,"expires_at":500,"modified_at":300}]}"#.utf8)
        let session = MockNetworkSession(mockData: tradeV1)
        let app = makeApp(session, time: clock)
        app.companion.setEnabled(.trades, true)

        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(app.companion.trades.count, 1)

        // Seed cached trade details as if the user expanded trade #1.
        app.companion.tradeDetails[1] = [
            TradeDetailItem(userId: 2, type: "Item", details: .init(id: 206, name: "Xanax", amount: 10, days: nil))
        ]

        // Identical trades response after cadence must preserve tradeDetails without mutating it.
        let unchangedDetailsChanges = CompanionObservationCounter()
        withObservationTracking {
            _ = app.companion.tradeDetails
        } onChange: {
            unchangedDetailsChanges.increment()
        }
        clock.advance(121)
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(session.requestedURLs.count, 2)
        XCTAssertEqual(app.companion.tradeDetails[1]?.count, 1, "unchanged trades must preserve cached tradeDetails")
        XCTAssertEqual(unchangedDetailsChanges.count, 0)

        // Changed trades response must clear non-empty tradeDetails.
        session.mockData = tradeV2
        clock.advance(121)
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(session.requestedURLs.count, 3)
        XCTAssertTrue(app.companion.tradeDetails.isEmpty, "changed trades must clear stale tradeDetails")
        XCTAssertEqual(unchangedDetailsChanges.count, 1)

        // Subsequent changed trades response while tradeDetails is already empty must not write tradeDetails.
        let emptyDetailsChanges = CompanionObservationCounter()
        withObservationTracking {
            _ = app.companion.tradeDetails
        } onChange: {
            emptyDetailsChanges.increment()
        }
        session.mockData = tradeV3
        clock.advance(121)
        app.companion.start()
        await waitForCompanion(app)
        XCTAssertEqual(session.requestedURLs.count, 4)
        XCTAssertEqual(emptyDetailsChanges.count, 0, "already-empty tradeDetails must not be rewritten on trade updates")
        app.companion.reset()
    }

    func testRestoreStockPriceAlertPreservesOwnedTargetsAndTriggerHistory() throws {
        let defaults = UserDefaults.createMockDefaults()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = MutableTimeSource(now)
        let env = MockCompanionEnvironment(defaults: defaults, time: clock)
        let store = CompanionStore(defaults: defaults, environment: env)

        store.setStockPriceAlert(
            stockId: 7,
            acronym: "FHG",
            name: "Feathery Hotels Group",
            priceFalls: 690.0,
            priceReaches: 750.0
        )
        let reference = StockReferenceV2(
            id: 7,
            name: "Feathery Hotels Group",
            acronym: "FHG",
            market: .init(price: 755.0),
            bonus: .init(passive: false, frequency: 7, requirement: 2_000_000, description: "Feathery Hotel Coupon")
        )
        _ = store.evaluateStockPriceAlerts(using: [reference])

        let captured = try XCTUnwrap(store.stockPriceAlertRule(for: 7))
        XCTAssertTrue(captured.reachesTriggered)
        XCTAssertEqual(captured.lastTriggeredReachesAt, now)
        XCTAssertFalse(captured.isWatched)

        store.clearStockPriceTargets(stockId: 7)
        XCTAssertNil(store.stockPriceAlertRule(for: 7))
        XCTAssertFalse(store.hasConfiguredStockPriceTargets)

        XCTAssertTrue(store.restoreStockPriceAlert(captured))
        XCTAssertEqual(store.stockPriceAlertRule(for: 7), captured)
        XCTAssertTrue(store.hasConfiguredStockPriceTargets)

        // Verify persisted restoration survives reload.
        let reloaded = CompanionStore(defaults: defaults, environment: MockCompanionEnvironment(defaults: defaults, time: clock))
        XCTAssertEqual(reloaded.stockPriceAlertRule(for: 7), captured)
    }

    func testRestoreStockPriceAlertPreservesWatchedFlagAndTargetsAfterClearAndUnwatch() throws {
        let defaults = UserDefaults.createMockDefaults()
        let now = Date(timeIntervalSince1970: 1_700_000_500)
        let clock = MutableTimeSource(now)
        let env = MockCompanionEnvironment(defaults: defaults, time: clock)
        let store = CompanionStore(defaults: defaults, environment: env)

        store.watchStock(
            stockId: 2,
            acronym: "TCT",
            name: "Torn City Times",
            priceFalls: 215.0,
            priceReaches: 250.0
        )
        let reference = StockReferenceV2(
            id: 2,
            name: "Torn City Times",
            acronym: "TCT",
            market: .init(price: 210.0),
            bonus: .init(passive: false, frequency: 31, requirement: 100_000, description: "Cash")
        )
        _ = store.evaluateStockPriceAlerts(using: [reference])

        let captured = try XCTUnwrap(store.stockPriceAlertRule(for: 2))
        XCTAssertTrue(captured.isWatched)
        XCTAssertTrue(captured.fallsTriggered)
        XCTAssertEqual(captured.lastTriggeredFallsAt, now)

        // Clear targets keeps watched row without targets, then restore brings exact rule back.
        store.clearStockPriceTargets(stockId: 2)
        XCTAssertEqual(store.stockPriceAlertRule(for: 2)?.isWatched, true)
        XCTAssertNil(store.stockPriceAlertRule(for: 2)?.priceFalls)
        XCTAssertFalse(store.hasConfiguredStockPriceTargets)

        XCTAssertTrue(store.restoreStockPriceAlert(captured, expectingRemoved: false))
        XCTAssertEqual(store.stockPriceAlertRule(for: 2), captured)
        XCTAssertTrue(store.hasConfiguredStockPriceTargets)

        // Unwatch removes rule completely, then restore brings watched row, targets, and history back.
        store.unwatchStock(stockId: 2)
        XCTAssertNil(store.stockPriceAlertRule(for: 2))
        XCTAssertFalse(store.hasConfiguredStockPriceTargets)

        XCTAssertTrue(store.restoreStockPriceAlert(captured, expectingRemoved: true))
        XCTAssertEqual(store.stockPriceAlertRule(for: 2), captured)

        let reloaded = CompanionStore(defaults: defaults, environment: MockCompanionEnvironment(defaults: defaults, time: clock))
        XCTAssertEqual(reloaded.stockPriceAlertRule(for: 2), captured)
    }

    func testRestoreStockPriceAlertDoesNotOverwriteNewerWatchedTargetAfterClearAndSave() throws {
        let defaults = UserDefaults.createMockDefaults()
        let t0 = Date(timeIntervalSince1970: 1_700_001_000)
        let clock = MutableTimeSource(t0)
        let store = CompanionStore(defaults: defaults, environment: MockCompanionEnvironment(defaults: defaults, time: clock))

        store.watchStock(stockId: 2, acronym: "TCT", name: "Torn City Times", priceFalls: 215.0, priceReaches: 250.0)
        let oldCaptured = try XCTUnwrap(store.stockPriceAlertRule(for: 2))

        // User clears targets, then immediately saves a different target and triggers it.
        store.clearStockPriceTargets(stockId: 2)
        store.setStockPriceAlert(
            stockId: 2,
            acronym: "TCT",
            name: "Torn City Times",
            priceFalls: 205.0,
            priceReaches: nil,
            isWatched: true
        )
        let triggeredRef = StockReferenceV2(
            id: 2,
            name: "Torn City Times",
            acronym: "TCT",
            market: .init(price: 200.0),
            bonus: .init(passive: false, frequency: 31, requirement: 100_000, description: "Cash")
        )
        _ = store.evaluateStockPriceAlerts(using: [triggeredRef])
        let newerRule = try XCTUnwrap(store.stockPriceAlertRule(for: 2))
        XCTAssertEqual(newerRule.priceFalls, 205.0)
        XCTAssertTrue(newerRule.fallsTriggered)

        // Late undo of the earlier clear must not overwrite the newer threshold or trigger history.
        XCTAssertFalse(store.restoreStockPriceAlert(oldCaptured, expectingRemoved: false))
        XCTAssertEqual(store.stockPriceAlertRule(for: 2), newerRule)
    }

    func testRestoreStockPriceAlertDoesNotOverwriteReaddedWatchedStockAfterUnwatch() throws {
        let defaults = UserDefaults.createMockDefaults()
        let store = CompanionStore(defaults: defaults, environment: MockCompanionEnvironment(defaults: defaults))

        store.watchStock(stockId: 2, acronym: "TCT", name: "Torn City Times", priceFalls: 215.0, priceReaches: 250.0)
        let oldCaptured = try XCTUnwrap(store.stockPriceAlertRule(for: 2))

        // Sequence A: remove watched stock, then re-add the same stock with new targets.
        store.unwatchStock(stockId: 2)
        store.watchStock(stockId: 2, acronym: "TCT", name: "Torn City Times", priceFalls: 190.0, priceReaches: nil)
        let readdedWithTarget = try XCTUnwrap(store.stockPriceAlertRule(for: 2))

        XCTAssertFalse(store.restoreStockPriceAlert(oldCaptured, expectingRemoved: true))
        XCTAssertEqual(store.stockPriceAlertRule(for: 2), readdedWithTarget)

        // Sequence B: remove watched stock, then re-add the same stock with no targets.
        store.unwatchStock(stockId: 2)
        store.watchStock(stockId: 2, acronym: "TCT", name: "Torn City Times", priceFalls: nil, priceReaches: nil)
        let readdedWithoutTargets = try XCTUnwrap(store.stockPriceAlertRule(for: 2))
        XCTAssertTrue(readdedWithoutTargets.isWatched)
        XCTAssertFalse(readdedWithoutTargets.hasAnyTarget)

        XCTAssertFalse(store.restoreStockPriceAlert(oldCaptured, expectingRemoved: true))
        XCTAssertEqual(store.stockPriceAlertRule(for: 2), readdedWithoutTargets)
    }

    func testRestoreStockPriceAlertDoesNotOverwriteNewerOwnedTargetAfterClearAndSave() throws {
        let (store, _) = makeIsolatedStore()
        store.setStockPriceAlert(stockId: 7, acronym: "FHG", name: "Feathery Hotels Group", priceFalls: 690.0, priceReaches: 750.0)
        let oldCaptured = try XCTUnwrap(store.stockPriceAlertRule(for: 7))

        store.clearStockPriceTargets(stockId: 7)
        store.setStockPriceAlert(stockId: 7, acronym: "FHG", name: "Feathery Hotels Group", priceFalls: 640.0, priceReaches: nil)
        let newerRule = try XCTUnwrap(store.stockPriceAlertRule(for: 7))

        XCTAssertFalse(store.restoreStockPriceAlert(oldCaptured))
        XCTAssertEqual(store.stockPriceAlertRule(for: 7), newerRule)
    }

    func testRestoreStockPriceAlertIgnoresInvalidOrEmptyRule() {
        let (store, _) = makeIsolatedStore()
        XCTAssertFalse(store.restoreStockPriceAlert(StockPriceAlertRule(stockId: 0, priceFalls: 100.0, isWatched: true)))
        XCTAssertNil(store.stockPriceAlertRule(for: 0))

        XCTAssertFalse(store.restoreStockPriceAlert(StockPriceAlertRule(stockId: 9, priceFalls: nil, priceReaches: nil, isWatched: false)))
        XCTAssertNil(store.stockPriceAlertRule(for: 9))
        XCTAssertFalse(store.hasConfiguredStockPriceTargets)
    }

    // MARK: - CompetitionPanel Torn calendar timeline & formatting

    private func makeCalendarEntry(_ title: String, start: Int, end: Int) -> CalendarEntry {
        CalendarEntry(
            CalendarActivity(title: title, description: "", start: start, end: end, fixedStartTime: true),
            isCompetition: false,
            personalOffset: nil
        )
    }

    func testCompetitionPanelActiveCountdownText_formatsSubMinuteAndBoundaries() {
        XCTAssertEqual(CompetitionPanel.activeCountdownText(remainingSeconds: 90_000), "ends in 1d 1h")
        XCTAssertEqual(CompetitionPanel.activeCountdownText(remainingSeconds: 3_660), "ends in 1h 1m")
        XCTAssertEqual(CompetitionPanel.activeCountdownText(remainingSeconds: 60), "ends in 1m")
        XCTAssertEqual(CompetitionPanel.activeCountdownText(remainingSeconds: 59), "ends in < 1m")
        XCTAssertEqual(CompetitionPanel.activeCountdownText(remainingSeconds: 45), "ends in < 1m")
        XCTAssertEqual(CompetitionPanel.activeCountdownText(remainingSeconds: 1), "ends in < 1m")
        XCTAssertEqual(CompetitionPanel.activeCountdownText(remainingSeconds: 0), "ends in 0m")
        XCTAssertEqual(CompetitionPanel.activeCountdownText(remainingSeconds: -15), "ends in 0m")
        // TornFormatter.coarseDuration remains unchanged for existing callers.
        XCTAssertEqual(TornFormatter.coarseDuration(59), "0m")
    }

    func testCompetitionPanelCalendarSchedule_emptyAndExpiredEmitOnlyAnchorDate() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let nowUnix = Int(now.timeIntervalSince1970)

        let emptySchedule = CompetitionPanel.CalendarSchedule(entries: [], serverClock: .synchronized)
        XCTAssertEqual(Array(emptySchedule.entries(from: now, mode: .normal)), [now])

        let expiredEntries = [
            makeCalendarEntry("Ended Earlier", start: nowUnix - 7_200, end: nowUnix - 3_600),
            makeCalendarEntry("Ended Just Now", start: nowUnix - 3_600, end: nowUnix),
        ]
        let expiredSchedule = CompetitionPanel.CalendarSchedule(entries: expiredEntries, serverClock: .synchronized)
        XCTAssertEqual(Array(expiredSchedule.entries(from: now, mode: .normal)), [now])
    }

    func testCompetitionPanelCalendarSchedule_activeEventTicksBoundariesAndStopsAtExpiry() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let nowUnix = Int(now.timeIntervalSince1970)
        // Active event with 120s remaining: 120s ("2m") -> +1s (119s, "1m") -> +61s (59s, "< 1m") -> +120s (0s, expired).
        let entry = makeCalendarEntry("CaffeineCon", start: nowUnix - 300, end: nowUnix + 120)
        let schedule = CompetitionPanel.CalendarSchedule(entries: [entry], serverClock: .synchronized)

        let ticks = Array(schedule.entries(from: now, mode: .normal))
        XCTAssertEqual(ticks, [
            now,
            now.addingTimeInterval(1),
            now.addingTimeInterval(61),
            now.addingTimeInterval(120),
        ])

        XCTAssertEqual(
            CompetitionPanel.activeCountdownText(remainingSeconds: (nowUnix + 120) - Int(ticks[0].timeIntervalSince1970)),
            "ends in 2m"
        )
        XCTAssertEqual(
            CompetitionPanel.activeCountdownText(remainingSeconds: (nowUnix + 120) - Int(ticks[1].timeIntervalSince1970)),
            "ends in 1m"
        )
        XCTAssertEqual(
            CompetitionPanel.activeCountdownText(remainingSeconds: (nowUnix + 120) - Int(ticks[2].timeIntervalSince1970)),
            "ends in < 1m"
        )

        // At the expiry tick, CalendarEntry.select drops the ended event so the calendar section hides.
        let atExpiry = CalendarEntry.select([entry], now: ticks[3])
        XCTAssertTrue(atExpiry.active.isEmpty)
        XCTAssertTrue(atExpiry.upcoming.isEmpty)
    }

    func testCompetitionPanelCalendarSchedule_upcomingEventTransitionsToActiveThenExpires() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let nowUnix = Int(now.timeIntervalSince1970)
        // Starts in 90s, runs for 90s (ends at +180s).
        let entry = makeCalendarEntry("Slash Wednesday", start: nowUnix + 90, end: nowUnix + 180)
        let schedule = CompetitionPanel.CalendarSchedule(entries: [entry], serverClock: .synchronized)

        let ticks = Array(schedule.entries(from: now, mode: .normal))
        // Upcoming: +31s (59s before start), +90s (exact start -> becomes active with 90s left).
        // Active: +121s (59s before end -> "< 1m"), +180s (exact end -> expires and stops).
        XCTAssertEqual(ticks, [
            now,
            now.addingTimeInterval(31),
            now.addingTimeInterval(90),
            now.addingTimeInterval(121),
            now.addingTimeInterval(180),
        ])

        let beforeStart = CalendarEntry.select([entry], now: ticks[1])
        XCTAssertTrue(beforeStart.active.isEmpty)
        XCTAssertEqual(beforeStart.upcoming.map(\.title), ["Slash Wednesday"])

        let atStart = CalendarEntry.select([entry], now: ticks[2])
        XCTAssertEqual(atStart.active.map(\.title), ["Slash Wednesday"])
        XCTAssertTrue(atStart.upcoming.isEmpty)

        let atEnd = CalendarEntry.select([entry], now: ticks[4])
        XCTAssertTrue(atEnd.active.isEmpty)
        XCTAssertTrue(atEnd.upcoming.isEmpty)
    }

    func testCompetitionPanelCalendarSchedule_alignsWithServerClockSkewAndCalendarSelect() {
        let localNow = Date(timeIntervalSince1970: 1_780_000_000)
        // Mac clock is 900s (15 min) behind Torn server.
        let skewedClock = ServerClock(offset: 900)
        let serverNow = skewedClock.serverNow(localNow)
        let serverNowUnix = skewedClock.serverUnix(localNow)

        // Event started 300s ago on server time (still 600s in the future on raw local clock!),
        // and ends in 45s on server time.
        let entry = makeCalendarEntry("Tourism Day", start: serverNowUnix - 300, end: serverNowUnix + 45)

        // Raw local clock would wrongly classify this event as upcoming; ServerClock aligns with LiveNextActionStore.
        let localSelection = CalendarEntry.select([entry], now: localNow)
        XCTAssertTrue(localSelection.active.isEmpty)
        XCTAssertEqual(localSelection.upcoming.map(\.title), ["Tourism Day"])

        let panelSelection = CalendarEntry.select([entry], now: serverNow)
        let storeSelection = CalendarEntry.select([entry], now: Date(timeIntervalSince1970: TimeInterval(serverNowUnix)))
        XCTAssertEqual(panelSelection.active, storeSelection.active)
        XCTAssertEqual(panelSelection.upcoming, storeSelection.upcoming)
        XCTAssertEqual(panelSelection.active.map(\.title), ["Tourism Day"])

        let schedule = CompetitionPanel.CalendarSchedule(entries: [entry], serverClock: skewedClock)
        let ticks = Array(schedule.entries(from: localNow, mode: .normal))
        // 45s remaining -> only anchor + exact expiry at localNow + 45s.
        XCTAssertEqual(ticks, [
            localNow,
            localNow.addingTimeInterval(45),
        ])
        XCTAssertEqual(skewedClock.serverNow(ticks[1]), entry.end)

        let afterExpiry = CalendarEntry.select([entry], now: skewedClock.serverNow(ticks[1]))
        XCTAssertTrue(afterExpiry.active.isEmpty)
        XCTAssertTrue(afterExpiry.upcoming.isEmpty)
    }

    func testCompetitionPanelCalendarSchedule_promotesFourthUpcomingEntryWhenEarlierStarts() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let nowUnix = Int(now.timeIntervalSince1970)
        let entries = [
            makeCalendarEntry("Event 1", start: nowUnix + 30, end: nowUnix + 60),
            makeCalendarEntry("Event 2", start: nowUnix + 100, end: nowUnix + 130),
            makeCalendarEntry("Event 3", start: nowUnix + 200, end: nowUnix + 230),
            makeCalendarEntry("Event 4", start: nowUnix + 300, end: nowUnix + 330),
        ]

        let schedule = CompetitionPanel.CalendarSchedule(entries: entries, serverClock: .synchronized, limit: 3)
        let ticks = Array(schedule.entries(from: now, mode: .normal))

        // Must reach Event 4's start (+300s) and end (+330s) after earlier events start and promote it.
        XCTAssertTrue(ticks.contains(now.addingTimeInterval(30)))
        XCTAssertTrue(ticks.contains(now.addingTimeInterval(300)))
        XCTAssertEqual(ticks.last, now.addingTimeInterval(330))
    }

    // MARK: - Seller Listings

    func testSellerListingsModelsDecodeAndComputeSummaryWithNumericSafety() throws {
        let itemMarketJSON = Data(#"""
        {
          "itemmarket": [
            {
              "id": 9001,
              "price": 840000,
              "average_price": 835000,
              "amount": 50,
              "is_anonymous": false,
              "available": 50,
              "item": {"id": 206, "name": "Xanax", "type": "Drug"}
            },
            {
              "id": 9002,
              "price": 510000,
              "amount": 2,
              "item": {"id": 367, "name": "Feathery Hotel Coupon", "type": "Booster"}
            }
          ],
          "_metadata": {
            "links": {
              "next": null,
              "prev": null
            }
          }
        }
        """#.utf8)
        let bazaarJSON = Data(#"""
        {
          "bazaar": [
            {
              "ID": 258,
              "UID": 111,
              "name": "Jaguar Plushie",
              "type": "Plushie",
              "quantity": 100,
              "price": 17500,
              "market_price": 17400
            },
            {
              "ID": 180,
              "name": "Bottle of Beer",
              "quantity": 1,
              "price": 900
            }
          ]
        }
        """#.utf8)

        let market = try JSONDecoder().decode(UserItemMarketResponse.self, from: itemMarketJSON)
        let bazaar = try JSONDecoder().decode(UserBazaarResponse.self, from: bazaarJSON)
        XCTAssertEqual(market.itemmarket.count, 2)
        XCTAssertEqual(market.itemmarket[0].lineTotal, 42_000_000)
        XCTAssertEqual(market.itemmarket[0].tornURL, TornLink.itemMarket(itemID: 206))
        XCTAssertEqual(bazaar.bazaar.count, 2)
        XCTAssertEqual(bazaar.bazaar[0].lineTotal, 1_750_000)
        XCTAssertEqual(bazaar.bazaar[0].tornURL, TornLink.bazaar)

        let summary = SellerListingsSummary(itemMarket: market.itemmarket, bazaar: bazaar.bazaar)
        XCTAssertEqual(summary.itemMarketCount, 52)
        XCTAssertEqual(summary.itemMarketValue, 43_020_000)
        XCTAssertEqual(summary.bazaarCount, 101)
        XCTAssertEqual(summary.bazaarValue, 1_750_900)
        XCTAssertEqual(summary.totalItemCount, 153)
        XCTAssertEqual(summary.totalPendingValue, 44_770_900)
        XCTAssertEqual(SellerListingsSummary.itemCountLabel(1), "1 item")
        XCTAssertEqual(SellerListingsSummary.itemCountLabel(52), "52 items")
        XCTAssertEqual(SellerListingsSummary.groupSummary(count: 0, value: 0, isEmpty: true), "None")

        // Per-source status summaries never misreport partial/unavailable/closed sources as a full total.
        let bazaarUnavailableSummary = SellerListingsSummary(
            itemMarket: market.itemmarket,
            bazaar: [],
            itemMarketStatus: .available,
            bazaarStatus: .unavailable
        )
        XCTAssertFalse(bazaarUnavailableSummary.isComplete)
        XCTAssertEqual(bazaarUnavailableSummary.totalLabel, "Known subtotal")
        XCTAssertEqual(bazaarUnavailableSummary.totalPendingValue, 43_020_000)
        XCTAssertEqual(bazaarUnavailableSummary.totalItemCount, 52)
        XCTAssertEqual(bazaarUnavailableSummary.totalDetailText, "52 items · Bazaar unavailable")
        XCTAssertEqual(
            SellerListingsSummary.groupSummary(status: .unavailable, count: nil, value: nil, isEmpty: true),
            "Unavailable"
        )

        let bazaarClosedSummary = SellerListingsSummary(
            itemMarket: market.itemmarket,
            bazaar: bazaar.bazaar,
            itemMarketStatus: .available,
            bazaarStatus: .closed
        )
        XCTAssertEqual(bazaarClosedSummary.totalLabel, "Known subtotal")
        XCTAssertEqual(bazaarClosedSummary.totalPendingValue, 43_020_000)
        XCTAssertNil(bazaarClosedSummary.bazaarValue)
        XCTAssertEqual(bazaarClosedSummary.totalDetailText, "52 items · Bazaar closed")
        XCTAssertEqual(
            SellerListingsSummary.groupSummary(status: .closed, count: nil, value: nil, isEmpty: true),
            "Closed"
        )

        let marketDeniedSummary = SellerListingsSummary(
            itemMarket: [],
            bazaar: bazaar.bazaar,
            itemMarketStatus: .unavailable,
            bazaarStatus: .available
        )
        XCTAssertEqual(marketDeniedSummary.totalLabel, "Known subtotal")
        XCTAssertEqual(marketDeniedSummary.totalPendingValue, 1_750_900)
        XCTAssertEqual(marketDeniedSummary.totalDetailText, "101 items · Item Market unavailable")

        let bothUnavailableSummary = SellerListingsSummary(
            itemMarket: [],
            bazaar: [],
            itemMarketStatus: .unavailable,
            bazaarStatus: .unavailable
        )
        XCTAssertEqual(bothUnavailableSummary.totalValueText, "Unavailable")
        XCTAssertEqual(bothUnavailableSummary.totalDetailText, "Sources unavailable")

        let notLoadedSummary = SellerListingsSummary(
            itemMarket: [],
            bazaar: [],
            itemMarketStatus: .notLoaded,
            bazaarStatus: .notLoaded
        )
        XCTAssertEqual(notLoadedSummary.totalValueText, "—")
        XCTAssertEqual(notLoadedSummary.totalDetailText, "Not loaded yet")
        XCTAssertEqual(
            SellerListingsSummary.groupSummary(status: .notLoaded, count: nil, value: nil, isEmpty: true),
            "Not loaded"
        )

        // Overflowing price * amount degrades cleanly to nil instead of trapping.
        let huge = UserItemMarketListing(
            id: 9999,
            price: Int.max / 2,
            amount: 4,
            item: .init(id: 1, name: "Huge")
        )
        XCTAssertNil(huge.lineTotal)
        let overflowSummary = SellerListingsSummary(itemMarket: [huge], bazaar: [])
        XCTAssertNil(overflowSummary.itemMarketValue)
        XCTAssertNil(overflowSummary.totalPendingValue)

        // Validated v1 open/closed (`bazaar_is_open`) and documented v2 open/closed bazaar states decode cleanly.
        let emptyBazaar = try JSONDecoder().decode(UserBazaarResponse.self, from: Data(#"{"bazaar":[]}"#.utf8))
        XCTAssertTrue(emptyBazaar.bazaar.isEmpty)
        XCTAssertEqual(emptyBazaar.state, .available)

        let v1OpenIntBazaar = try JSONDecoder().decode(
            UserBazaarResponse.self,
            from: Data(#"{"bazaar_is_open":1,"bazaar":[]}"#.utf8)
        )
        XCTAssertEqual(v1OpenIntBazaar.state, .available)

        let v1OpenBoolBazaar = try JSONDecoder().decode(
            UserBazaarResponse.self,
            from: Data(#"{"bazaar_is_open":true,"bazaar":[]}"#.utf8)
        )
        XCTAssertEqual(v1OpenBoolBazaar.state, .available)

        let v1ClosedIntBazaar = try JSONDecoder().decode(
            UserBazaarResponse.self,
            from: Data(#"{"bazaar_is_open":0,"bazaar":[]}"#.utf8)
        )
        XCTAssertTrue(v1ClosedIntBazaar.bazaar.isEmpty)
        XCTAssertEqual(v1ClosedIntBazaar.state, .closed)

        let v1ClosedBoolBazaar = try JSONDecoder().decode(
            UserBazaarResponse.self,
            from: Data(#"{"bazaar_is_open":false,"bazaar":[]}"#.utf8)
        )
        XCTAssertTrue(v1ClosedBoolBazaar.bazaar.isEmpty)
        XCTAssertEqual(v1ClosedBoolBazaar.state, .closed)

        let closedBazaar = try JSONDecoder().decode(
            UserBazaarResponse.self,
            from: Data(#"{"bazaar":{"exists":true,"is_open":false,"items":[]}}"#.utf8)
        )
        XCTAssertTrue(closedBazaar.bazaar.isEmpty)
        XCTAssertEqual(closedBazaar.state, .closed)

        let nonExistentBazaar = try JSONDecoder().decode(
            UserBazaarResponse.self,
            from: Data(#"{"bazaar":{"exists":false,"is_open":false,"items":[]}}"#.utf8)
        )
        XCTAssertEqual(nonExistentBazaar.state, .closed)

        // Missing, null, or malformed bazaar/itemmarket payloads must fail decoding instead of coercing to [].
        for malformedBazaar in [
            #"{}"#,
            #"{"bazaar":null}"#,
            #"{"bazaar":"unavailable"}"#,
            #"{"bazaar":[{"broken":true}]}"#,
            #"{"bazaar":{"items":[]}}"#,
            #"{"bazaar_is_open":null,"bazaar":[]}"#,
            #"{"bazaar_is_open":2,"bazaar":[]}"#,
            #"{"bazaar_is_open":"yes","bazaar":[]}"#,
        ] {
            XCTAssertThrowsError(
                try JSONDecoder().decode(UserBazaarResponse.self, from: Data(malformedBazaar.utf8)),
                "expected decoding failure for \(malformedBazaar)"
            )
        }
        for malformedMarket in [
            #"{}"#,
            #"{"itemmarket":null}"#,
            #"{"itemmarket":[{"broken":true}],"_metadata":{"links":{"next":null,"prev":null}}}"#,
            #"{"itemmarket":[]}"#,
            #"{"itemmarket":[],"_metadata":null}"#,
            #"{"itemmarket":[],"_metadata":"bad"}"#,
            #"{"itemmarket":[],"_metadata":{}}"#,
            #"{"itemmarket":[],"_metadata":{"links":null}}"#,
            #"{"itemmarket":[],"_metadata":{"links":{}}}"#,
            #"{"itemmarket":[],"_metadata":{"links":{"prev":null}}}"#,
            #"{"itemmarket":[],"_metadata":{"links":{"next":null}}}"#,
        ] {
            XCTAssertThrowsError(
                try JSONDecoder().decode(UserItemMarketResponse.self, from: Data(malformedMarket.utf8)),
                "expected decoding failure for \(malformedMarket)"
            )
        }

        // Metadata link cursor extraction parses only non-negative integer offset; empty string next is invalid.
        let pagedMarket = try JSONDecoder().decode(
            UserItemMarketResponse.self,
            from: Data(#"{"itemmarket":[],"_metadata":{"links":{"next":"https://api.torn.com/v2/user/itemmarket?offset=100","prev":null}}}"#.utf8)
        )
        XCTAssertEqual(pagedMarket.nextPageCursor, .offset(100))

        let endMarket = try JSONDecoder().decode(
            UserItemMarketResponse.self,
            from: Data(#"{"itemmarket":[],"_metadata":{"links":{"next":null,"prev":null}}}"#.utf8)
        )
        XCTAssertEqual(endMarket.nextPageCursor, .end)

        let badLinkMarket = try JSONDecoder().decode(
            UserItemMarketResponse.self,
            from: Data(#"{"itemmarket":[],"_metadata":{"links":{"next":"https://api.torn.com/v2/user/itemmarket?cursor=abc","prev":null}}}"#.utf8)
        )
        XCTAssertEqual(badLinkMarket.nextPageCursor, .invalid)

        let emptyStringNextMarket = try JSONDecoder().decode(
            UserItemMarketResponse.self,
            from: Data(#"{"itemmarket":[],"_metadata":{"links":{"next":"","prev":null}}}"#.utf8)
        )
        XCTAssertEqual(emptyStringNextMarket.nextPageCursor, .invalid)
    }

    func testListingsDisabledSpendsZeroRequestsAndEnabledFetchesBothWithThrottle() async {
        let clock = MutableTimeSource()
        let marketPayload = Data(#"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}}],"_metadata":{"links":{"next":null,"prev":null}}}"#.utf8)
        let bazaarPayload = Data(#"{"bazaar_is_open":1,"bazaar":[{"ID":258,"name":"Jaguar Plushie","quantity":20,"price":17500}]}"#.utf8)
        let bazaarPath = TornEndpointRegistry.endpoint(id: "user.bazaar")!.url(key: "k")!.path
        let session = CompanionConcurrencySession(payloads: [
            "/v2/user/itemmarket": marketPayload,
            bazaarPath: bazaarPayload,
        ])
        let (store, _) = makeIsolatedStore(session: session, time: clock)

        // Disabled by default -> zero network requests.
        store.start()
        await waitForStore(store)
        XCTAssertEqual(await session.requestCount(for: "/v2/user/itemmarket"), 0)
        XCTAssertEqual(await session.requestCount(for: bazaarPath), 0)

        // Enabling and starting fetches both endpoints immediately.
        store.setEnabled(.listings, true)
        store.start()
        await waitForStore(store)
        XCTAssertEqual(await session.requestCount(for: "/v2/user/itemmarket"), 1)
        XCTAssertEqual(await session.requestCount(for: bazaarPath), 1)
        XCTAssertEqual(store.itemMarketListings.count, 1)
        XCTAssertEqual(store.bazaarListings.count, 1)

        // Within the 120s throttle window, start() does not re-fetch.
        clock.advance(60)
        store.start()
        await waitForStore(store)
        XCTAssertEqual(await session.requestCount(for: "/v2/user/itemmarket"), 1)
        XCTAssertEqual(await session.requestCount(for: bazaarPath), 1)

        // After 120s, start() refreshes both endpoints.
        clock.advance(61)
        store.start()
        await waitForStore(store)
        XCTAssertEqual(await session.requestCount(for: "/v2/user/itemmarket"), 2)
        XCTAssertEqual(await session.requestCount(for: bazaarPath), 2)

        // reset() clears listings and errors.
        store.reset()
        XCTAssertTrue(store.itemMarketListings.isEmpty)
        XCTAssertTrue(store.bazaarListings.isEmpty)
    }

    func testListingsInsufficientKeyPermissionsSurfaceErrorWithoutNetworkCalls() async {
        let session = MockNetworkSession()
        let app = makeApp(session)
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 2, type: "Minimal Access", faction: false),
            user: .init(id: 42, factionId: nil),
            selections: .init(user: ["bars", "money"], faction: [], market: [], property: [], torn: [],
                              racing: [], forum: [], key: ["info"], company: [])
        )
        app.companion.setEnabled(.listings, true)
        app.companion.start()
        await waitForCompanion(app)

        XCTAssertTrue(session.requestedURLs.isEmpty)
        XCTAssertNotNil(app.companion.errors["user.itemmarket"])
        XCTAssertNotNil(app.companion.errors["user.bazaar"])
    }

    func testListingsAlertsUseRemovedOrSoldWordingForDelistingAndBazaarWithdrawal() async {
        let clock = MutableTimeSource()
        let notifier = RecordingNotifier()
        let bazaarPath = TornEndpointRegistry.endpoint(id: "user.bazaar")!.url(key: "k")!.path
        let initialMarket = Data(#"{"itemmarket":[{"id":1,"price":840000,"amount":50,"item":{"id":206,"name":"Xanax"}}],"_metadata":{"links":{"next":null,"prev":null}}}"#.utf8)
        let initialBazaar = Data(#"{"bazaar_is_open":1,"bazaar":[{"ID":258,"name":"Jaguar Plushie","quantity":20,"price":17500}]}"#.utf8)
        let session = CompanionConcurrencySession(payloads: [
            "/v2/user/itemmarket": initialMarket,
            bazaarPath: initialBazaar,
        ])
        let (store, _) = makeIsolatedStore(session: session, time: clock, notifier: notifier)
        store.setAlerts(.listings, true)
        store.setEnabled(.listings, true)
        store.start()
        await waitForStore(store)
        XCTAssertTrue(notifier.sent.isEmpty, "initial load seeds silently")

        // Quantity increase must not alert.
        await session.setPayload(
            Data(#"{"itemmarket":[{"id":1,"price":840000,"amount":60,"item":{"id":206,"name":"Xanax"}}],"_metadata":{"links":{"next":null,"prev":null}}}"#.utf8),
            for: "/v2/user/itemmarket"
        )
        clock.advance(121)
        store.start()
        await waitForStore(store)
        XCTAssertTrue(notifier.sent.isEmpty, "adding stock must not trigger an alert")

        // Item Market quantity decrease (sale or manual delisting) uses "removed or sold" wording.
        await session.setPayload(
            Data(#"{"itemmarket":[{"id":1,"price":840000,"amount":45,"item":{"id":206,"name":"Xanax"}}],"_metadata":{"links":{"next":null,"prev":null}}}"#.utf8),
            for: "/v2/user/itemmarket"
        )
        clock.advance(121)
        store.start()
        await waitForStore(store)
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent.last?.type, .listingSold)
        XCTAssertEqual(notifier.sent.last?.title, "Item Market listing changed")
        XCTAssertTrue(notifier.sent.last?.body.contains("removed or sold") == true)
        XCTAssertEqual(notifier.sent.last?.url, TornLink.itemMarket)

        // Validated open empty Bazaar (sold or withdrawn) uses "Bazaar now empty" + "removed or sold" wording.
        await session.setPayload(Data(#"{"bazaar_is_open":1,"bazaar":[]}"#.utf8), for: bazaarPath)
        clock.advance(121)
        store.start()
        await waitForStore(store)
        XCTAssertEqual(notifier.sent.count, 2)
        XCTAssertEqual(notifier.sent.last?.type, .listingSold)
        XCTAssertEqual(notifier.sent.last?.title, "Bazaar now empty")
        XCTAssertTrue(notifier.sent.last?.body.contains("removed or sold") == true)
        XCTAssertEqual(notifier.sent.last?.url, TornLink.bazaar)
    }

    func testMalformedBazaarPayloadRetainsLastGoodSnapshotAndClosedStateSuppressesAlert() async {
        let clock = MutableTimeSource()
        let notifier = RecordingNotifier()
        let bazaarPath = TornEndpointRegistry.endpoint(id: "user.bazaar")!.url(key: "k")!.path
        let initialMarket = Data(#"{"itemmarket":[],"_metadata":{"links":{"next":null,"prev":null}}}"#.utf8)
        let initialBazaar = Data(#"{"bazaar_is_open":1,"bazaar":[{"ID":258,"name":"Jaguar Plushie","quantity":20,"price":17500}]}"#.utf8)
        let session = CompanionConcurrencySession(payloads: [
            "/v2/user/itemmarket": initialMarket,
            bazaarPath: initialBazaar,
        ])
        let (store, _) = makeIsolatedStore(session: session, time: clock, notifier: notifier)
        store.setAlerts(.listings, true)
        store.setEnabled(.listings, true)
        store.start()
        await waitForStore(store)
        XCTAssertEqual(store.bazaarListings.count, 1)
        XCTAssertEqual(store.bazaarState, .available)
        XCTAssertEqual(store.listingsSourceStatus(for: "user.bazaar"), .available)
        XCTAssertTrue(notifier.sent.isEmpty)

        // Missing or malformed bazaar payload must fail decoding, retain last good snapshot, and never alert.
        for badPayload in [#"{"bazaar":null}"#, #"{}"#, #"{"bazaar":[{"broken":true}]}"#, #"{"bazaar_is_open":null,"bazaar":[]}"#] {
            await session.setPayload(Data(badPayload.utf8), for: bazaarPath)
            clock.advance(121)
            store.start()
            await waitForStore(store)
            XCTAssertEqual(store.bazaarListings.count, 1, "last good bazaar snapshot must be retained on \(badPayload)")
            XCTAssertEqual(store.bazaarListings.first?.quantity, 20)
            XCTAssertNotNil(store.errors["user.bazaar"])
            XCTAssertTrue(notifier.sent.isEmpty, "malformed bazaar payload must not trigger false alert")
        }

        // Actual v1 closed bazaar (`bazaar_is_open: 0` with empty array) must clear listings without firing sold-out/empty alert.
        await session.setPayload(
            Data(#"{"bazaar_is_open":0,"bazaar":[]}"#.utf8),
            for: bazaarPath
        )
        clock.advance(121)
        store.start()
        await waitForStore(store)
        XCTAssertTrue(store.bazaarListings.isEmpty)
        XCTAssertEqual(store.bazaarState, .closed)
        XCTAssertEqual(store.listingsSourceStatus(for: "user.bazaar"), .closed)
        XCTAssertNil(store.errors["user.bazaar"])
        XCTAssertTrue(notifier.sent.isEmpty, "v1 closed bazaar with empty array must not trigger sold-out alert")

        // Re-seed open bazaar, then verify v1 boolean `bazaar_is_open: false` also suppresses alert.
        await session.setPayload(initialBazaar, for: bazaarPath)
        clock.advance(121)
        store.start()
        await waitForStore(store)
        XCTAssertEqual(store.bazaarListings.count, 1)
        XCTAssertEqual(store.bazaarState, .available)

        await session.setPayload(
            Data(#"{"bazaar_is_open":false,"bazaar":[]}"#.utf8),
            for: bazaarPath
        )
        clock.advance(121)
        store.start()
        await waitForStore(store)
        XCTAssertTrue(store.bazaarListings.isEmpty)
        XCTAssertEqual(store.bazaarState, .closed)
        XCTAssertTrue(notifier.sent.isEmpty, "v1 boolean closed bazaar must not trigger sold-out alert")

        // Documented closed v2 bazaar state clears displayed stock without firing a false alert.
        await session.setPayload(
            Data(#"{"bazaar":{"exists":true,"is_open":false,"items":[]}}"#.utf8),
            for: bazaarPath
        )
        clock.advance(121)
        store.start()
        await waitForStore(store)
        XCTAssertTrue(store.bazaarListings.isEmpty)
        XCTAssertEqual(store.bazaarState, .closed)
        XCTAssertNil(store.errors["user.bazaar"])
        XCTAssertTrue(notifier.sent.isEmpty, "documented closed bazaar state must not trigger false alert")
    }

    func testItemMarketMalformedMetadataOnFirstAndLaterPageRetainsBaselineWithoutFalseAlerts() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let notifier = RecordingNotifier()
        let bazaarPath = TornEndpointRegistry.endpoint(id: "user.bazaar")!.url(key: "k")!.path
        let session = PaginatedListingsSession()
        await session.setResponse(Data(#"{"bazaar_is_open":1,"bazaar":[]}"#.utf8), for: bazaarPath)

        let validPage1 = Data(#"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}}],"_metadata":{"links":{"next":"https://api.torn.com/v2/user/itemmarket?offset=1","prev":null}}}"#.utf8)
        let validPage2 = Data(#"{"itemmarket":[{"id":2,"price":500000,"amount":5,"item":{"id":367,"name":"Feathery Hotel Coupon"}}],"_metadata":{"links":{"next":null,"prev":"https://api.torn.com/v2/user/itemmarket?offset=0"}}}"#.utf8)

        await session.setResponse(validPage1, for: "/v2/user/itemmarket", offset: nil)
        await session.setResponse(validPage2, for: "/v2/user/itemmarket", offset: 1)

        let (store, _) = makeIsolatedStore(session: session, time: clock, notifier: notifier)
        store.setAlerts(.listings, true)
        store.setEnabled(.listings, true)
        store.start()
        await waitForStore(store)

        XCTAssertEqual(store.itemMarketListings.map(\.id), [1, 2])
        let initialFetchedAt = store.fetchedAt["user.itemmarket"]
        XCTAssertNotNil(initialFetchedAt)
        XCTAssertTrue(notifier.sent.isEmpty)

        let malformedMetadataPages = [
            #"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}}]}"#,
            #"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}}],"_metadata":null}"#,
            #"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}}],"_metadata":{}}"#,
            #"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}}],"_metadata":{"links":{"prev":null}}}"#,
            #"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}}],"_metadata":{"links":{"next":"","prev":null}}}"#,
        ]

        // Malformed metadata on first page must never be accepted as complete or emit false removals.
        for badFirstPage in malformedMetadataPages {
            await session.setResponse(Data(badFirstPage.utf8), for: "/v2/user/itemmarket", offset: nil)
            clock.advance(121)
            store.start()
            await waitForStore(store)
            XCTAssertEqual(store.itemMarketListings.map(\.id), [1, 2], "first-page malformed metadata must retain baseline: \(badFirstPage)")
            XCTAssertEqual(store.fetchedAt["user.itemmarket"], initialFetchedAt)
            XCTAssertNotNil(store.errors["user.itemmarket"])
            XCTAssertTrue(notifier.sent.isEmpty, "first-page malformed metadata must not emit false removal alert")
        }

        // Malformed metadata on a later page (page 2) must also retain baseline and emit no false removals.
        await session.setResponse(validPage1, for: "/v2/user/itemmarket", offset: nil)
        for badLaterPage in malformedMetadataPages {
            await session.setResponse(Data(badLaterPage.utf8), for: "/v2/user/itemmarket", offset: 1)
            clock.advance(121)
            store.start()
            await waitForStore(store)
            XCTAssertEqual(store.itemMarketListings.map(\.id), [1, 2], "later-page malformed metadata must retain baseline: \(badLaterPage)")
            XCTAssertEqual(store.fetchedAt["user.itemmarket"], initialFetchedAt)
            XCTAssertNotNil(store.errors["user.itemmarket"])
            XCTAssertTrue(notifier.sent.isEmpty, "later-page malformed metadata must not emit false removal alert")
        }
    }

    func testListingsSourceStatusReflectsNotLoadedDeniedAvailableAndClosed() async {
        let bazaarPath = TornEndpointRegistry.endpoint(id: "user.bazaar")!.url(key: "k")!.path
        let marketPayload = Data(#"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}}],"_metadata":{"links":{"next":null,"prev":null}}}"#.utf8)
        let session = CompanionConcurrencySession(payloads: [
            "/v2/user/itemmarket": marketPayload,
            bazaarPath: Data(#"{"bazaar_is_open":0,"bazaar":[]}"#.utf8),
        ])
        let app = makeApp(session)

        // Before first fetch, both sources are notLoaded.
        XCTAssertEqual(app.companion.listingsSourceStatus(for: "user.itemmarket"), .notLoaded)
        XCTAssertEqual(app.companion.listingsSourceStatus(for: "user.bazaar"), .notLoaded)

        // Custom key allowing itemmarket only (denying bazaar): itemmarket loads, bazaar is unavailable.
        app.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 3, type: "Limited Access", faction: false),
            user: .init(id: 42, factionId: nil),
            selections: .init(user: ["itemmarket"], faction: [], market: [], property: [], torn: [],
                              racing: [], forum: [], key: ["info"], company: [])
        )
        app.companion.setEnabled(.listings, true)
        app.companion.start()
        await waitForCompanion(app)

        XCTAssertEqual(app.companion.listingsSourceStatus(for: "user.itemmarket"), .available)
        XCTAssertEqual(app.companion.listingsSourceStatus(for: "user.bazaar"), .unavailable)
        let partialSummary = SellerListingsSummary(
            itemMarket: app.companion.itemMarketListings,
            bazaar: app.companion.bazaarListings,
            itemMarketStatus: app.companion.listingsSourceStatus(for: "user.itemmarket"),
            bazaarStatus: app.companion.listingsSourceStatus(for: "user.bazaar")
        )
        XCTAssertEqual(partialSummary.totalLabel, "Known subtotal")
        XCTAssertEqual(partialSummary.totalPendingValue, 8_400_000)
        XCTAssertEqual(partialSummary.totalDetailText, "10 items · Bazaar unavailable")
    }

    func testItemMarketPaginationCombinesNextPageDeduplicatesAndHandlesReorderingAndDelisting() async {
        let clock = MutableTimeSource()
        let notifier = RecordingNotifier()
        let bazaarPath = TornEndpointRegistry.endpoint(id: "user.bazaar")!.url(key: "k")!.path
        let session = PaginatedListingsSession()
        await session.setResponse(Data(#"{"bazaar":[]}"#.utf8), for: bazaarPath)

        // Poll 1: two pages with listing #1 duplicated across the page boundary.
        await session.setResponse(
            Data(#"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}}],"_metadata":{"links":{"next":"https://api.torn.com/v2/user/itemmarket?offset=1","prev":null}}}"#.utf8),
            for: "/v2/user/itemmarket",
            offset: nil
        )
        await session.setResponse(
            Data(#"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}},{"id":2,"price":500000,"amount":5,"item":{"id":367,"name":"Feathery Hotel Coupon"}}],"_metadata":{"links":{"next":null,"prev":"https://api.torn.com/v2/user/itemmarket?offset=0"}}}"#.utf8),
            for: "/v2/user/itemmarket",
            offset: 1
        )

        let (store, _) = makeIsolatedStore(session: session, time: clock, notifier: notifier)
        store.setAlerts(.listings, true)
        store.setEnabled(.listings, true)
        store.start()
        await waitForStore(store)

        XCTAssertEqual(store.itemMarketListings.map(\.id), [1, 2])
        let summary = SellerListingsSummary(itemMarket: store.itemMarketListings, bazaar: store.bazaarListings)
        XCTAssertEqual(summary.itemMarketCount, 15)
        XCTAssertEqual(summary.itemMarketValue, 10_900_000)
        XCTAssertNil(store.errors["user.itemmarket"])
        XCTAssertTrue(notifier.sent.isEmpty, "initial paginated snapshot seeds silently")

        // Poll 2: listings swap pages (reordering across page boundaries) with identical quantities -> zero alerts.
        await session.setResponse(
            Data(#"{"itemmarket":[{"id":2,"price":500000,"amount":5,"item":{"id":367,"name":"Feathery Hotel Coupon"}}],"_metadata":{"links":{"next":"https://api.torn.com/v2/user/itemmarket?offset=1","prev":null}}}"#.utf8),
            for: "/v2/user/itemmarket",
            offset: nil
        )
        await session.setResponse(
            Data(#"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}}],"_metadata":{"links":{"next":null,"prev":"https://api.torn.com/v2/user/itemmarket?offset=0"}}}"#.utf8),
            for: "/v2/user/itemmarket",
            offset: 1
        )
        clock.advance(121)
        store.start()
        await waitForStore(store)
        XCTAssertEqual(store.itemMarketListings.map(\.id), [2, 1])
        XCTAssertTrue(notifier.sent.isEmpty, "reordering across pages must not trigger false alerts")

        // Poll 3: delisting listing #2 collapses back to one page -> alerts with "removed or sold" wording.
        await session.setResponse(
            Data(#"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}}],"_metadata":{"links":{"next":null,"prev":null}}}"#.utf8),
            for: "/v2/user/itemmarket",
            offset: nil
        )
        clock.advance(121)
        store.start()
        await waitForStore(store)
        XCTAssertEqual(store.itemMarketListings.map(\.id), [1])
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent.last?.body, "5 Item Market items were removed or sold.")
    }

    func testItemMarketPaginationPartialFailureInvalidCursorAndPageLimitRetainLastGoodSnapshot() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let notifier = RecordingNotifier()
        let bazaarPath = TornEndpointRegistry.endpoint(id: "user.bazaar")!.url(key: "k")!.path
        let session = PaginatedListingsSession()
        await session.setResponse(Data(#"{"bazaar":[]}"#.utf8), for: bazaarPath)

        // Poll 1: complete 2-page snapshot establishes baseline.
        await session.setResponse(
            Data(#"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}}],"_metadata":{"links":{"next":"https://api.torn.com/v2/user/itemmarket?offset=1","prev":null}}}"#.utf8),
            for: "/v2/user/itemmarket",
            offset: nil
        )
        await session.setResponse(
            Data(#"{"itemmarket":[{"id":2,"price":500000,"amount":5,"item":{"id":367,"name":"Feathery Hotel Coupon"}}],"_metadata":{"links":{"next":null,"prev":null}}}"#.utf8),
            for: "/v2/user/itemmarket",
            offset: 1
        )

        let (store, _) = makeIsolatedStore(session: session, time: clock, notifier: notifier)
        store.setAlerts(.listings, true)
        store.setEnabled(.listings, true)
        store.start()
        await waitForStore(store)
        XCTAssertEqual(store.itemMarketListings.map(\.id), [1, 2])
        let initialFetchedAt = store.fetchedAt["user.itemmarket"]
        XCTAssertNotNil(initialFetchedAt)

        // Poll 2: page 1 succeeds, page 2 fails with HTTP 500 -> retain last good snapshot, no alert.
        await session.setResponse(Data(), statusCode: 500, for: "/v2/user/itemmarket", offset: 1)
        clock.advance(121)
        store.start()
        await waitForStore(store)
        XCTAssertEqual(store.itemMarketListings.map(\.id), [1, 2], "partial page failure must not truncate stored listings")
        XCTAssertEqual(store.fetchedAt["user.itemmarket"], initialFetchedAt)
        XCTAssertNotNil(store.errors["user.itemmarket"])
        XCTAssertTrue(notifier.sent.isEmpty)

        // Poll 3: non-advancing next link -> retain last good snapshot, record error, no alert.
        await session.setResponse(
            Data(#"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}}],"_metadata":{"links":{"next":"https://api.torn.com/v2/user/itemmarket?offset=0","prev":null}}}"#.utf8),
            for: "/v2/user/itemmarket",
            offset: nil
        )
        clock.advance(121)
        store.start()
        await waitForStore(store)
        XCTAssertEqual(store.itemMarketListings.map(\.id), [1, 2])
        XCTAssertEqual(store.fetchedAt["user.itemmarket"], initialFetchedAt)
        XCTAssertNotNil(store.errors["user.itemmarket"])
        XCTAssertTrue(notifier.sent.isEmpty)

        // Poll 4: unbounded chain exceeding maxItemMarketPages -> stops at bound, retains last good snapshot, no alert.
        await session.clearResponses(for: "/v2/user/itemmarket")
        await session.setDefaultNextPageGenerator(for: "/v2/user/itemmarket")
        let requestsBeforeBound = await session.requestCount(for: "/v2/user/itemmarket")
        clock.advance(121)
        store.start()
        await waitForStore(store)
        let requestsAfterBound = await session.requestCount(for: "/v2/user/itemmarket")
        XCTAssertEqual(requestsAfterBound - requestsBeforeBound, CompanionStore.maxItemMarketPages)
        XCTAssertEqual(store.itemMarketListings.map(\.id), [1, 2])
        XCTAssertEqual(store.fetchedAt["user.itemmarket"], initialFetchedAt)
        XCTAssertNotNil(store.errors["user.itemmarket"])
        XCTAssertTrue(notifier.sent.isEmpty)
    }

    func testItemMarketPaginationSuspendedPage2DefersFreshnessAndErrorClearingOnInitialAndPriorSnapshot() async throws {
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = MutableTimeSource(t1)
        let notifier = RecordingNotifier()
        let bazaarPath = TornEndpointRegistry.endpoint(id: "user.bazaar")!.url(key: "k")!.path
        let session = PaginatedListingsSession()

        let bazaarPayload = Data(#"{"bazaar_is_open":1,"bazaar":[{"ID":258,"UID":2580,"name":"Bottle of Beer","type":"Alcohol","quantity":50,"price":1000,"market_price":1050}]}"#.utf8)
        let page1Payload = Data(#"{"itemmarket":[{"id":1,"price":840000,"amount":10,"item":{"id":206,"name":"Xanax"}}],"_metadata":{"links":{"next":"https://api.torn.com/v2/user/itemmarket?offset=1","prev":null}}}"#.utf8)
        let page2Payload = Data(#"{"itemmarket":[{"id":2,"price":500000,"amount":5,"item":{"id":367,"name":"Feathery Hotel Coupon"}}],"_metadata":{"links":{"next":null,"prev":"https://api.torn.com/v2/user/itemmarket?offset=0"}}}"#.utf8)
        let page2UpdatedPayload = Data(#"{"itemmarket":[{"id":3,"price":250000,"amount":4,"item":{"id":366,"name":"Erotic DVD"}}],"_metadata":{"links":{"next":null,"prev":"https://api.torn.com/v2/user/itemmarket?offset=0"}}}"#.utf8)

        await session.setResponse(bazaarPayload, for: bazaarPath)
        await session.setResponse(page1Payload, for: "/v2/user/itemmarket", offset: nil)
        await session.setResponse(page2Payload, for: "/v2/user/itemmarket", offset: 1)
        await session.suspend(for: "/v2/user/itemmarket", offset: 1)

        let (store, _) = makeIsolatedStore(session: session, time: clock, notifier: notifier)
        store.setAlerts(.listings, true)
        store.setEnabled(.listings, true)

        // 1. Initial load: page 1 succeeds and Bazaar finishes, while page 2 is suspended.
        store.start()
        await session.waitForSuspended(for: "/v2/user/itemmarket", offset: 1)

        XCTAssertTrue(store.itemMarketListings.isEmpty, "initial partial pagination must not publish listings before completion")
        XCTAssertNil(store.fetchedAt["user.itemmarket"], "initial page 1 success must not set fetchedAt while page 2 is suspended")
        XCTAssertNil(store.errors["user.itemmarket"])
        XCTAssertEqual(store.listingsSourceStatus(for: "user.itemmarket"), .notLoaded)
        XCTAssertTrue(store.bazaarListings.isEmpty, "bazaar listings must not claim fresh before atomic commit")
        XCTAssertNil(store.fetchedAt["user.bazaar"])
        XCTAssertEqual(store.listingsSourceStatus(for: "user.bazaar"), .notLoaded)
        let midInitialSummary = SellerListingsSummary(
            itemMarket: store.itemMarketListings,
            bazaar: store.bazaarListings,
            itemMarketStatus: store.listingsSourceStatus(for: "user.itemmarket"),
            bazaarStatus: store.listingsSourceStatus(for: "user.bazaar")
        )
        XCTAssertFalse(midInitialSummary.isComplete, "suspended initial pagination must not present a false complete $0 summary")
        XCTAssertNil(midInitialSummary.totalPendingValue)
        XCTAssertEqual(midInitialSummary.totalValueText, "—")
        XCTAssertEqual(midInitialSummary.totalDetailText, "Not loaded yet")

        // Resume page 2 -> complete snapshot commits atomically with fetchedAt == t1.
        await session.resume(for: "/v2/user/itemmarket", offset: 1)
        await waitForStore(store)

        XCTAssertEqual(store.itemMarketListings.map(\.id), [1, 2])
        XCTAssertEqual(store.bazaarListings.map(\.itemId), [258])
        XCTAssertEqual(store.fetchedAt["user.itemmarket"], t1)
        XCTAssertEqual(store.fetchedAt["user.bazaar"], t1)
        XCTAssertNil(store.errors["user.itemmarket"])
        XCTAssertEqual(store.listingsSourceStatus(for: "user.itemmarket"), .available)
        XCTAssertEqual(store.listingsSourceStatus(for: "user.bazaar"), .available)

        // 2. Prior snapshot with a recorded error: next poll's page 1 succeeds while page 2 is suspended.
        // Induce a prior error on user.itemmarket while retaining the complete [1, 2] snapshot from t1.
        await session.setResponse(Data(), statusCode: 500, for: "/v2/user/itemmarket", offset: nil)
        clock.advance(121)
        store.start()
        await waitForStore(store)
        XCTAssertEqual(store.itemMarketListings.map(\.id), [1, 2])
        XCTAssertEqual(store.fetchedAt["user.itemmarket"], t1)
        let priorError = try XCTUnwrap(store.errors["user.itemmarket"])

        // Restore valid page 1, suspend page 2 (which will fail with HTTP 500 when resumed).
        await session.setResponse(page1Payload, for: "/v2/user/itemmarket", offset: nil)
        await session.setResponse(Data(), statusCode: 500, for: "/v2/user/itemmarket", offset: 1)
        await session.suspend(for: "/v2/user/itemmarket", offset: 1)
        clock.advance(121)
        store.start()
        await session.waitForSuspended(for: "/v2/user/itemmarket", offset: 1)

        XCTAssertEqual(store.itemMarketListings.map(\.id), [1, 2], "prior snapshot must remain intact while page 2 is suspended")
        XCTAssertEqual(store.fetchedAt["user.itemmarket"], t1, "page 1 success must not bump fetchedAt on the prior snapshot while page 2 is suspended")
        XCTAssertEqual(store.errors["user.itemmarket"], priorError, "page 1 success must not clear prior error before pagination finishes")

        await session.resume(for: "/v2/user/itemmarket", offset: 1)
        await waitForStore(store)
        XCTAssertEqual(store.itemMarketListings.map(\.id), [1, 2])
        XCTAssertEqual(store.fetchedAt["user.itemmarket"], t1)
        XCTAssertNotNil(store.errors["user.itemmarket"])
        XCTAssertTrue(notifier.sent.isEmpty)

        // 3. Subsequent poll with page 2 suspended and then succeeding commits updated snapshot, new fetchedAt, and clears error atomically.
        await session.setResponse(page2UpdatedPayload, for: "/v2/user/itemmarket", offset: 1)
        await session.suspend(for: "/v2/user/itemmarket", offset: 1)
        clock.advance(121)
        let t4 = clock.now
        store.start()
        await session.waitForSuspended(for: "/v2/user/itemmarket", offset: 1)

        XCTAssertEqual(store.itemMarketListings.map(\.id), [1, 2])
        XCTAssertEqual(store.fetchedAt["user.itemmarket"], t1)
        XCTAssertNotNil(store.errors["user.itemmarket"])

        await session.resume(for: "/v2/user/itemmarket", offset: 1)
        await waitForStore(store)
        XCTAssertEqual(store.itemMarketListings.map(\.id), [1, 3])
        XCTAssertEqual(store.fetchedAt["user.itemmarket"], t4)
        XCTAssertNil(store.errors["user.itemmarket"])
    }

    func testSellerListingsChangeIgnoresPartialFailureAndClosedBazaar() {
        // If Bazaar fetch failed (currentBazaar == nil), no false empty alert is produced.
        let partialFailure = SellerListingsChange.detect(
            previousItemMarket: [206: 10],
            currentItemMarket: [UserItemMarketListing(id: 1, price: 840_000, amount: 10, item: .init(id: 206, name: "Xanax"))],
            previousBazaar: [258: 50],
            currentBazaar: nil
        )
        XCTAssertNil(partialFailure)

        // Documented closed Bazaar state suppresses false empty/removed-or-sold alerts.
        let closedBazaar = SellerListingsChange.detect(
            previousItemMarket: [206: 10],
            currentItemMarket: [UserItemMarketListing(id: 1, price: 840_000, amount: 10, item: .init(id: 206, name: "Xanax"))],
            previousBazaar: [258: 50],
            currentBazaar: [],
            bazaarState: .closed
        )
        XCTAssertNil(closedBazaar)

        // Single-item decrease uses singular grammar and "removed or sold" wording.
        let singleDelist = SellerListingsChange.detect(
            previousItemMarket: [206: 10],
            currentItemMarket: [UserItemMarketListing(id: 1, price: 840_000, amount: 9, item: .init(id: 206, name: "Xanax"))],
            previousBazaar: nil,
            currentBazaar: nil
        )
        XCTAssertEqual(singleDelist?.body, "1 Item Market item was removed or sold.")
    }
}

@MainActor
private final class MockCompanionEnvironment: CompanionEnvironment {
    let requester: TornRequester
    let connectivity: NetworkConnectivity
    let time: TimeSource
    let accountSession: AccountSessionStore
    let catalogStore: ReferenceCatalogStore
    let notificationSettings: NotificationSettingsStore
    var alertDispatcher: any AlertDispatching { notificationSettings }
    var hasActiveOrganizedCrime: Bool
    var canTalkToTornOverride: Bool?

    init(
        session: NetworkSession = MockNetworkSession(),
        defaults: UserDefaults = .createMockDefaults(),
        time: TimeSource = SystemTimeSource(),
        notifier: Notifying = SilentNotifier(),
        hasActiveOrganizedCrime: Bool = false
    ) {
        let connectivity = ControllableConnectivity()
        let accountSession = AccountSessionStore(defaults: defaults, credentialStore: CompanionTestKeyStore(), hydrateSynchronously: true)
        let requester = TornRequester(session: session, time: time, account: accountSession)
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacTornCompanionEnv-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("item-catalog-cache.json", isDirectory: false)
        let catalogStore = ReferenceCatalogStore(
            defaults: defaults,
            time: time,
            requester: requester,
            accountSession: accountSession,
            itemCatalogCacheURL: cacheURL
        )
        let notificationSettings = NotificationSettingsStore(defaults: defaults, notifier: notifier, time: time)
        self.requester = requester
        self.connectivity = connectivity
        self.time = time
        self.accountSession = accountSession
        self.catalogStore = catalogStore
        self.notificationSettings = notificationSettings
        self.hasActiveOrganizedCrime = hasActiveOrganizedCrime
    }

    var canTalkToTorn: Bool {
        if let canTalkToTornOverride { return canTalkToTornOverride }
        return !accountSession.apiKey.isEmpty && !accountSession.isHalted && connectivity.isConnected
    }
}
private final class CompanionTestKeyStore: APIKeyStoring, @unchecked Sendable {
    private var key = "companion-test-key"
    func get() -> String? { key }
    @discardableResult func set(_ value: String) -> Bool { key = value; return true }
}
private actor CompanionSuspendedSession: NetworkSession {
    private var waiting: CheckedContinuation<Void, Never>?
    private var requested = false
    private(set) var requestCount = 0
    private let responseData: Data
    init(responseData: Data = Data(#"{"trades":[]}"#.utf8)) { self.responseData = responseData }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requested = true
        requestCount += 1
        await withCheckedContinuation { waiting = $0 }
        return (responseData, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    func waitForRequest() async { while !requested { await Task.yield() } }
    func finish() { waiting?.resume(); waiting = nil }
}
private actor CompanionConcurrencySession: NetworkSession {
    private static let defaultPayloads: [String: Data] = [
        "/v2/user/organizedcrimes": Data(#"{"organizedcrimes":[{"id":1,"name":"Test crime","status":"Recruiting","slots":[{"position":"Muscle","position_info":{"id":"P1","label":"Muscle #1"},"checkpoint_pass_rate":90,"user":null}]}]}"#.utf8),
        "/v2/torn/stocks": Data(#"{"stocks":[]}"#.utf8),
        "/v2/user/stocks": Data(#"{"stocks":[]}"#.utf8),
        "/v2/user/competition": Data(#"{"competition":{"name":"Halloween"}}"#.utf8),
        "/v2/torn/elimination": Data(#"{"elimination":[{"id":4,"name":"Red","participants_left":23,"position":1,"score":8,"lives":10,"eliminated":false,"attacking_summary":[]}]}"#.utf8),
        "/v2/torn/calendar": Data(#"{"calendar":{"competitions":[],"events":[]}}"#.utf8),
        "/v2/user/calendar": Data(#"{"calendar":{"start_time":"10:30 TCT"}}"#.utf8),
        "/v2/user/trades": Data(#"{"trades":[{"id":1,"user":{"id":1},"trader":{"id":2},"description":"Exchange","completed_at":null,"expires_at":500,"modified_at":100}]}"#.utf8),
        "/v2/user/itemmarket": Data(#"{"itemmarket":[],"_metadata":{"links":{"next":null,"prev":null}}}"#.utf8),
        "/user": Data(#"{"bazaar_is_open":1,"bazaar":[]}"#.utf8),
        "/user/": Data(#"{"bazaar_is_open":1,"bazaar":[]}"#.utf8),
        "/v2/torn/items": Data(#"{"items":[{"id":2,"name":"Flower","value":{"market_price":123,"shops":[{"country":"Mexico","shop":"Flower shop","buy_price":50,"sell_price":null}]}}]}"#.utf8),
    ]

    private let delay: Duration
    private var payloads: [String: Data]
    private var suspendedPaths: Set<String>
    private var waitingByPath: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var inFlight = 0
    private(set) var maxInFlight = 0
    private(set) var requestedPaths: [String] = []
    private(set) var events: [String] = []

    init(delay: Duration = .zero,
         payloads: [String: Data] = [:],
         suspendedPaths: Set<String> = []) {
        self.delay = delay
        self.payloads = Self.defaultPayloads.merging(payloads) { _, override in override }
        self.suspendedPaths = suspendedPaths
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let path = request.url?.path ?? ""
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        requestedPaths.append(path)
        events.append("start:\(path)")
        defer {
            inFlight -= 1
            events.append("end:\(path)")
        }

        if suspendedPaths.contains(path) {
            await withCheckedContinuation { continuation in
                waitingByPath[path, default: []].append(continuation)
            }
        }
        if delay > .zero {
            try? await Task.sleep(for: delay)
        }

        let body = payloads[path] ?? Data("{}".utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (body, response)
    }

    func waitForSuspended(_ path: String) async {
        while waitingByPath[path]?.isEmpty ?? true {
            await Task.yield()
        }
    }

    func resumeAll() {
        suspendedPaths.removeAll()
        let pending = waitingByPath.values.flatMap { $0 }
        waitingByPath.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    func setPayload(_ data: Data, for path: String) {
        payloads[path] = data
    }

    func requestCount(for path: String) -> Int {
        requestedPaths.filter { $0 == path }.count
    }
}

private actor PaginatedListingsSession: NetworkSession {
    private struct Key: Hashable {
        let path: String
        let offset: Int?
    }

    private var responses: [Key: (Data, Int)] = [:]
    private var infinitePaginationPaths: Set<String> = []
    private var suspendedKeys: Set<Key> = []
    private var waitingByKey: [Key: [CheckedContinuation<Void, Never>]] = [:]
    private var suspensionWaiters: [Key: [CheckedContinuation<Void, Never>]] = [:]
    private(set) var requestedPaths: [String] = []

    func setResponse(_ data: Data, statusCode: Int = 200, for path: String, offset: Int? = nil) {
        responses[Key(path: path, offset: offset)] = (data, statusCode)
    }

    func clearResponses(for path: String) {
        responses = responses.filter { $0.key.path != path }
    }

    func setDefaultNextPageGenerator(for path: String) {
        infinitePaginationPaths.insert(path)
    }

    func suspend(for path: String, offset: Int? = nil) {
        suspendedKeys.insert(Key(path: path, offset: offset))
    }

    func waitForSuspended(for path: String, offset: Int? = nil) async {
        let key = Key(path: path, offset: offset)
        if !(waitingByKey[key]?.isEmpty ?? true) {
            return
        }
        await withCheckedContinuation { continuation in
            suspensionWaiters[key, default: []].append(continuation)
        }
    }

    func resume(for path: String, offset: Int? = nil) {
        let key = Key(path: path, offset: offset)
        suspendedKeys.remove(key)
        let pending = waitingByKey.removeValue(forKey: key) ?? []
        for continuation in pending {
            continuation.resume()
        }
    }

    func requestCount(for path: String) -> Int {
        requestedPaths.filter { $0 == path }.count
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        let path = url.path
        requestedPaths.append(path)
        let offset = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "offset" })?
            .value
            .flatMap(Int.init)

        let key = Key(path: path, offset: offset)
        if suspendedKeys.contains(key) {
            await withCheckedContinuation { continuation in
                waitingByKey[key, default: []].append(continuation)
                let waiters = suspensionWaiters.removeValue(forKey: key) ?? []
                for waiter in waiters {
                    waiter.resume()
                }
            }
        }

        if let entry = responses[key] {
            let response = HTTPURLResponse(url: url, statusCode: entry.1, httpVersion: nil, headerFields: nil)!
            return (entry.0, response)
        }

        if infinitePaginationPaths.contains(path) {
            let currentOffset = offset ?? 0
            let nextOffset = currentOffset + 1
            let body = Data(#"{"itemmarket":[{"id":\#(nextOffset),"price":1000,"amount":1,"item":{"id":1,"name":"Item \#(nextOffset)"}}],"_metadata":{"links":{"next":"https://api.torn.com/v2/user/itemmarket?offset=\#(nextOffset)","prev":null}}}"#.utf8)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (body, response)
        }

        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data("{}".utf8), response)
    }
}

private final class CompanionObservationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    func increment() {
        lock.withLock { storage += 1 }
    }

    var count: Int {
        lock.withLock { storage }
    }
}
