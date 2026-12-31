import SwiftUI
import XCTest
@testable import MacTorn

@MainActor
final class FactionServiceTests: XCTestCase {
    private let basicJSON: [String: Any] = [
        "name": "The Masters",
        "ID": 11_559,
        "respect": 12_345,
        "chain": [
            "current": 42,
            "max": 100,
            "timeout": 250,
            "cooldown": 0,
        ],
    ]

    func testLoadsAndPublishesBasicFactionOnlyAfterFacadeDecision() async throws {
        let (service, mock) = makeService()
        try mock.setSuccessResponse(json: basicJSON)

        let result = try await TornAPIClient.loadJSON(from: endpoint("faction"), session: mock, decode: FactionStore.decodeBasic)

        XCTAssertNil(service.basic, "Transport must not bypass facade publication policy")
        guard case .success(let payload, let bytes) = result else {
            return XCTFail("Expected decoded faction.basic payload")
        }
        XCTAssertEqual(payload.name, "The Masters")
        XCTAssertEqual(payload.factionId, 11_559)
        XCTAssertEqual(payload.respect, 12_345)
        XCTAssertEqual(payload.chain.current, 42)
        XCTAssertEqual(bytes, mock.mockData?.count)

        service.basic = payload
        XCTAssertEqual(service.basic?.factionId, 11_559)
    }

    func testLoadsAndPublishesRankedWarsOnlyAfterFacadeDecision() async throws {
        let (service, mock) = makeService()
        try mock.setSuccessResponse(json: TornAPIFixtures.rankedWarsResponse())

        let result = try await TornAPIClient.loadJSON(from: endpoint("rankedwars"), session: mock, decode: FactionStore.decodeWars)

        XCTAssertTrue(service.wars.isEmpty)
        guard case .success(let payload, _) = result else {
            return XCTFail("Expected decoded faction.wars payload")
        }
        XCTAssertEqual(payload.count, 2)
        XCTAssertEqual(payload.first?.id, 44_751)

        service.wars = payload
        XCTAssertEqual(service.wars.count, 2)
    }

    func testLoadsAndPublishesNewsOnlyAfterFacadeDecision() async throws {
        let (service, mock) = makeService()
        try mock.setSuccessResponse(json: TornAPIFixtures.factionNewsResponse)

        let result = try await TornAPIClient.loadJSON(from: endpoint("news"), session: mock, decode: FactionStore.decodeNews)

        XCTAssertTrue(service.news.isEmpty)
        guard case .success(let payload, _) = result else {
            return XCTFail("Expected decoded faction.news payload")
        }
        XCTAssertEqual(payload.count, 2)
        XCTAssertEqual(payload.first?.id, "zL8X")

        service.news = payload
        XCTAssertEqual(service.news.count, 2)
    }

    func testBasicReportsAPIErrorWithoutPublishing() async throws {
        let (service, mock) = makeService()
        try mock.setTornAPIError(code: 2, message: "Incorrect key")

        let result = try await TornAPIClient.loadJSON(from: endpoint("faction"), session: mock, decode: FactionStore.decodeBasic)

        guard case .apiError(let error, _) = result else {
            return XCTFail("Expected faction.basic API error")
        }
        XCTAssertEqual(error.classification, .permanentKey)
        XCTAssertNil(service.basic)
    }

    func testWarsReportsAPIErrorWithoutPublishing() async throws {
        let (service, mock) = makeService()
        try mock.setTornAPIErrorV2(code: 16, message: "Access level too low")

        let result = try await TornAPIClient.loadJSON(from: endpoint("rankedwars"), session: mock, decode: FactionStore.decodeWars)

        guard case .apiError(let error, _) = result else {
            return XCTFail("Expected faction.wars API error")
        }
        XCTAssertEqual(error.classification, .insufficientPermissions, "code 16 refreshes capabilities; it does not invalidate the key")
        XCTAssertTrue(service.wars.isEmpty)
    }

    func testNewsReportsCategoryAPIErrorWithoutPublishing() async throws {
        let (service, mock) = makeService()
        try mock.setTornAPIErrorV2(code: 14, message: "Daily read limit reached")

        let result = try await TornAPIClient.loadJSON(from: endpoint("news"), session: mock, decode: FactionStore.decodeNews)

        guard case .apiError(let error, _) = result else {
            return XCTFail("Expected faction.news API error")
        }
        XCTAssertEqual(error.classification, .dailyRowLimit)
        XCTAssertTrue(service.news.isEmpty)
    }

    func testBasicRejectsMissingRequiredFieldsAsMalformed() async throws {
        let (service, mock) = makeService()
        try mock.setSuccessResponse(json: ["name": "Looks plausible"])

        let result = try await TornAPIClient.loadJSON(from: endpoint("faction"), session: mock, decode: FactionStore.decodeBasic)

        guard case .malformed(let bytes) = result else {
            return XCTFail("Expected malformed faction.basic response")
        }
        XCTAssertEqual(bytes, mock.mockData?.count)
    }

    func testWarsRejectsMalformedElementAsMalformed() async throws {
        let (service, mock) = makeService()
        try mock.setSuccessResponse(json: ["rankedwars": [["id": "not-an-int"]]])

        let result = try await TornAPIClient.loadJSON(from: endpoint("rankedwars"), session: mock, decode: FactionStore.decodeWars)

        guard case .malformed = result else {
            return XCTFail("Expected malformed faction.wars response")
        }
    }

    func testWarsRejectsMalformedOptionalFieldsAndBasicPreservesChainEnd() async throws {
        // Malformed optional `winner` (string instead of Int/null) must be rejected.
        let badWinner: [String: Any] = [
            "rankedwars": [[
                "id": 1, "start": 100, "end": 200, "target": 500, "winner": "bad",
                "factions": [["id": 10, "name": "A", "score": 500]]
            ]]
        ]
        XCTAssertNil(FactionStore.decodeWars(Data(), badWinner))

        // Malformed optional `chain` inside faction must be rejected.
        let badChain: [String: Any] = [
            "rankedwars": [[
                "id": 1, "start": 100, "end": 0, "target": 500, "winner": NSNull(),
                "factions": [["id": 10, "name": "A", "score": 100, "chain": "bad"]]
            ]]
        ]
        XCTAssertNil(FactionStore.decodeWars(Data(), badChain))

        // `decodeBasic` preserves positive `end` and normalizes 0/missing to nil.
        var withEnd = basicJSON
        withEnd["chain"] = ["current": 5, "max": 10, "timeout": 100, "cooldown": 0, "end": 1_800_000_000]
        XCTAssertEqual(FactionStore.decodeBasic(Data(), withEnd)?.chain.end, 1_800_000_000)

        var withZeroEnd = basicJSON
        withZeroEnd["chain"] = ["current": 5, "max": 10, "timeout": 100, "cooldown": 0, "end": 0]
        XCTAssertNil(FactionStore.decodeBasic(Data(), withZeroEnd)?.chain.end)
    }

    func testNewsRejectsMissingArrayAsMalformed() async throws {
        let (service, mock) = makeService()
        try mock.setSuccessResponse(json: ["news": "not-an-array"])

        let result = try await TornAPIClient.loadJSON(from: endpoint("news"), session: mock, decode: FactionStore.decodeNews)

        guard case .malformed = result else {
            return XCTFail("Expected malformed faction.news response")
        }
    }

    func testResetClearsAllOwnedFactionState() async throws {
        let (service, mock) = makeService()
        try mock.setSuccessResponse(json: basicJSON)
        if case .success(let basic, _) = try await TornAPIClient.loadJSON(from: endpoint("faction"), session: mock, decode: FactionStore.decodeBasic) {
            service.basic = basic
        }
        try mock.setSuccessResponse(json: TornAPIFixtures.rankedWarsResponse())
        if case .success(let wars, _) = try await TornAPIClient.loadJSON(from: endpoint("rankedwars"), session: mock, decode: FactionStore.decodeWars) {
            service.wars = wars
        }
        try mock.setSuccessResponse(json: TornAPIFixtures.factionNewsResponse)
        if case .success(let news, _) = try await TornAPIClient.loadJSON(from: endpoint("news"), session: mock, decode: FactionStore.decodeNews) {
            service.news = news
        }

        service.reset()

        XCTAssertNil(service.basic)
        XCTAssertTrue(service.wars.isEmpty)
        XCTAssertTrue(service.news.isEmpty)
    }

    func testAppStateFacadePublishesServiceStateAndResetsItOnAccountChange() {
        let state = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults()
        )
        let service = state.faction
        state.apiKey = "account-a"
        service.basic = (
            FactionData(
                name: "Faction A",
                factionId: 1,
                respect: 2,
                chain: FactionChain(current: 3, max: 4, timeout: 5, cooldown: 0)
            )
        )
        service.wars = []
        service.news = []

        XCTAssertEqual(state.factionData?.name, "Faction A")
        XCTAssertEqual(state.faction.wars.count, service.wars.count)
        XCTAssertEqual(state.faction.news.count, service.news.count)

        state.apiKey = "account-b"

        XCTAssertNil(state.factionData)
        XCTAssertTrue(state.faction.wars.isEmpty)
        XCTAssertTrue(state.faction.news.isEmpty)
        XCTAssertTrue(state.faction.enemyMembers.isEmpty)
        XCTAssertNil(state.faction.enemyFactionId)
    }

    // MARK: - Enemy Roster Decoding, Filtering & Sorting

    func testDecodesEnemyFactionMembersPayload() throws {
        let json: [String: Any] = [
            "members": [
                [
                    "id": 101,
                    "name": "ViperX",
                    "level": 84,
                    "status": [
                        "state": "Okay",
                        "description": "Okay",
                        "details": NSNull(),
                        "until": NSNull(),
                    ],
                    "last_action": [
                        "status": "Online",
                    ],
                ],
                [
                    "id": 202,
                    "name": "Nyx",
                    "level": 68,
                    "status": [
                        "state": "Hospital",
                        "description": "In hospital for 4 mins",
                        "details": "Hospitalized by someone",
                        "until": 1_800_000_258,
                    ],
                    "last_action": [
                        "status": "Offline",
                    ],
                ],
                [
                    "id": 303,
                    "name": "Draco",
                    "level": 91,
                    "status": [
                        "state": "Hospital",
                        "description": "In hospital",
                        "until": "1800000702",
                    ],
                    "last_action": [
                        "status": "Idle",
                    ],
                ],
                [
                    "id": 404,
                    "name": "Riven",
                    "level": 63,
                    "status": [
                        "state": "Traveling",
                        "description": "Traveling to Japan",
                        "until": 0,
                    ],
                    "last_action": [
                        "status": "Online",
                    ],
                ],
            ]
        ]

        let members = try XCTUnwrap(FactionStore.decodeMembers(Data(), json))
        XCTAssertEqual(members.count, 4)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(members[0].id, 101)
        XCTAssertEqual(members[0].name, "ViperX")
        XCTAssertEqual(members[0].level, 84)
        XCTAssertTrue(members[0].status.isOkay)
        XCTAssertTrue(members[0].status.isOnline)
        XCTAssertEqual(members[0].statusText(at: now), "Okay · Online")

        XCTAssertTrue(members[1].status.isInHospital)
        XCTAssertEqual(members[1].status.until, 1_800_000_258)
        XCTAssertEqual(members[1].status.releaseTimeRemaining(at: now), 258)
        XCTAssertTrue(members[1].status.hasActiveCountdown(at: now))
        XCTAssertEqual(members[1].statusText(at: now), "Hospital · 4:18")

        XCTAssertEqual(members[2].status.until, 1_800_000_702)
        XCTAssertEqual(members[2].status.releaseTimeRemaining(at: now), 702)

        XCTAssertTrue(members[3].status.isTraveling)
        XCTAssertNil(members[3].status.until)
        XCTAssertEqual(members[3].statusText(at: now), "Traveling to Japan")
    }

    func testDecodeMembersRejectsMalformedPayloads() {
        XCTAssertNil(FactionStore.decodeMembers(Data(), [:]))
        XCTAssertNil(FactionStore.decodeMembers(Data(), ["members": "not-an-array"]))
        XCTAssertNil(FactionStore.decodeMembers(Data(), ["members": [["id": 0, "name": "Bad", "level": 10]]]))
        XCTAssertNil(FactionStore.decodeMembers(Data(), ["members": [["id": 1, "level": 10]]]))
        XCTAssertNil(FactionStore.decodeMembers(Data(), ["members": [["id": 1, "name": "NoLevel"]]]))
    }

    func testEnemyRosterFilteringAndSorting() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let members = [
            EnemyFactionMember(id: 1, name: "Riven", level: 63, status: TornPlayerStatus(state: "Traveling", lastActionStatus: "Online")),
            EnemyFactionMember(id: 2, name: "Draco", level: 91, status: TornPlayerStatus(state: "Hospital", until: 1_800_000_700, lastActionStatus: "Offline")),
            EnemyFactionMember(id: 3, name: "Kestrel", level: 72, status: TornPlayerStatus(state: "Okay", lastActionStatus: "Idle")),
            EnemyFactionMember(id: 4, name: "Nyx", level: 68, status: TornPlayerStatus(state: "Hospital", until: 1_800_000_258, lastActionStatus: "Offline")),
            EnemyFactionMember(id: 5, name: "ViperX", level: 84, status: TornPlayerStatus(state: "Okay", lastActionStatus: "Online")),
        ]

        // Filter counts
        XCTAssertEqual(members.filter { EnemyRosterFilter.all.matches($0) }.count, 5)
        XCTAssertEqual(members.filter { EnemyRosterFilter.okay.matches($0) }.count, 2)
        XCTAssertEqual(members.filter { EnemyRosterFilter.hospital.matches($0) }.count, 2)
        XCTAssertEqual(members.filter { EnemyRosterFilter.online.matches($0) }.count, 2)

        // Attackable first: Okay (Online > Idle), then Hospital (soonest release), then Traveling
        let attackable = EnemyRosterSort.filteredAndSorted(members, filter: .all, sort: .attackableFirst, at: now)
        XCTAssertEqual(attackable.map(\.name), ["ViperX", "Kestrel", "Nyx", "Draco", "Riven"])

        // Hospital timer: active countdown soonest first, then Okay (level desc), then Traveling
        let hospFirst = EnemyRosterSort.filteredAndSorted(members, filter: .all, sort: .hospitalTimer, at: now)
        XCTAssertEqual(hospFirst.map(\.name), ["Nyx", "Draco", "ViperX", "Kestrel", "Riven"])

        // Hospital filter + hospital timer
        let onlyHosp = EnemyRosterSort.filteredAndSorted(members, filter: .hospital, sort: .hospitalTimer, at: now)
        XCTAssertEqual(onlyHosp.map(\.name), ["Nyx", "Draco"])

        // Level descending
        let byLevel = EnemyRosterSort.filteredAndSorted(members, filter: .all, sort: .level, at: now)
        XCTAssertEqual(byLevel.map(\.name), ["Draco", "ViperX", "Kestrel", "Nyx", "Riven"])
    }

    func testEnemyRosterFilterCounts_matchesSingleFilterPasses() {
        let emptyCounts = EnemyRosterFilterCounts(members: [])
        for filter in EnemyRosterFilter.allCases {
            XCTAssertEqual(emptyCounts.count(for: filter), 0)
        }

        let members = [
            EnemyFactionMember(id: 1, name: "A", level: 50, status: TornPlayerStatus(state: "Okay", lastActionStatus: "Online")),
            EnemyFactionMember(id: 2, name: "B", level: 60, status: TornPlayerStatus(state: "Okay", lastActionStatus: "Idle")),
            EnemyFactionMember(id: 3, name: "C", level: 70, status: TornPlayerStatus(state: "Hospital", until: 1_800_000_120, lastActionStatus: "Online")),
            EnemyFactionMember(id: 4, name: "D", level: 80, status: TornPlayerStatus(state: "Hospital", until: 1_800_000_240, lastActionStatus: "Offline")),
            EnemyFactionMember(id: 5, name: "E", level: 40, status: TornPlayerStatus(state: "Jail", until: 1_800_000_060, lastActionStatus: "Offline")),
            EnemyFactionMember(id: 6, name: "F", level: 90, status: TornPlayerStatus(state: "Traveling", lastActionStatus: "Online")),
            EnemyFactionMember(id: 7, name: "G", level: 30, status: TornPlayerStatus(state: "Abroad", lastActionStatus: "Offline")),
        ]

        let counts = EnemyRosterFilterCounts(members: members)
        XCTAssertEqual(counts.all, 7)
        XCTAssertEqual(counts.okay, 2)
        XCTAssertEqual(counts.hospital, 2)
        XCTAssertEqual(counts.online, 3)

        for filter in EnemyRosterFilter.allCases {
            XCTAssertEqual(
                counts.count(for: filter),
                members.filter { filter.matches($0) }.count,
                "Single-pass count for \(filter) must match filter.matches(_:)"
            )
        }
    }

    func testEnemyRosterExpiryDates_extractsSortedUniqueFutureBoundariesAndSkipsLevelSort() {
        let localNow = Date(timeIntervalSince1970: 1_800_000_000)
        let syncedClock = ServerClock.synchronized
        let nowUnix = syncedClock.serverUnix(localNow)

        let members = [
            // Future confined with duplicate expiry timestamps and unsorted order.
            EnemyFactionMember(id: 1, name: "Late", level: 80, status: TornPlayerStatus(state: "Hospital", until: nowUnix + 120)),
            EnemyFactionMember(id: 2, name: "SoonA", level: 70, status: TornPlayerStatus(state: "Jail", until: nowUnix + 30)),
            EnemyFactionMember(id: 3, name: "SoonB", level: 90, status: TornPlayerStatus(state: "Hospital", until: nowUnix + 30)),
            // Elapsed, zero, negative, and nil confined timestamps must be excluded.
            EnemyFactionMember(id: 4, name: "AtZero", level: 50, status: TornPlayerStatus(state: "Hospital", until: nowUnix)),
            EnemyFactionMember(id: 5, name: "Past", level: 50, status: TornPlayerStatus(state: "Hospital", until: nowUnix - 10)),
            EnemyFactionMember(id: 6, name: "Zero", level: 50, status: TornPlayerStatus(state: "Jail", until: 0)),
            EnemyFactionMember(id: 7, name: "Negative", level: 50, status: TornPlayerStatus(state: "Jail", until: -5)),
            EnemyFactionMember(id: 8, name: "NoUntil", level: 50, status: TornPlayerStatus(state: "Hospital", until: nil)),
            // Non-confined members with stale future status.until must be ignored.
            EnemyFactionMember(id: 9, name: "OkayStale", level: 60, status: TornPlayerStatus(state: "Okay", until: nowUnix + 45)),
            EnemyFactionMember(id: 10, name: "TravelStale", level: 60, status: TornPlayerStatus(state: "Traveling", until: nowUnix + 60)),
        ]

        let expectedSynced = [
            localNow.addingTimeInterval(30),
            localNow.addingTimeInterval(120),
        ]
        XCTAssertEqual(
            EnemyRosterSort.expiryDates(for: members, sort: .attackableFirst, serverClock: syncedClock, now: localNow),
            expectedSynced
        )
        XCTAssertEqual(
            EnemyRosterSort.expiryDates(for: members, sort: .hospitalTimer, serverClock: syncedClock, now: localNow),
            expectedSynced
        )
        XCTAssertEqual(
            EnemyRosterSort.expiryDates(for: members, sort: .level, serverClock: syncedClock, now: localNow),
            [],
            ".level sort never depends on now and must schedule zero expiry boundaries"
        )

        // Verify exact boundary transition under .hospitalTimer and .attackableFirst.
        let beforeBoundary = syncedClock.serverNow(localNow.addingTimeInterval(29))
        let atBoundary = syncedClock.serverNow(expectedSynced[0])
        let hospBefore = EnemyRosterSort.filteredAndSorted(
            [members[0], members[1], members[2], members[8]],
            filter: .all,
            sort: .hospitalTimer,
            at: beforeBoundary
        )
        XCTAssertEqual(hospBefore.map(\.name), ["SoonB", "SoonA", "Late", "OkayStale"])

        let hospAtBoundary = EnemyRosterSort.filteredAndSorted(
            [members[0], members[1], members[2], members[8]],
            filter: .all,
            sort: .hospitalTimer,
            at: atBoundary
        )
        XCTAssertEqual(
            hospAtBoundary.map(\.name),
            ["Late", "OkayStale", "SoonB", "SoonA"],
            "Expired confined members must move into the expired bucket at the exact boundary"
        )

        // Positive skew: Mac is 45s behind Torn -> serverNow = localNow + 45.
        let behindClock = ServerClock(offset: 45)
        let behindNowUnix = behindClock.serverUnix(localNow) // 1_800_000_045
        let skewedMembers = [
            // Already elapsed under skewed server clock (localNow + 40 < behindNowUnix).
            EnemyFactionMember(id: 11, name: "SkewElapsed", level: 50, status: TornPlayerStatus(state: "Hospital", until: behindNowUnix - 5)),
            // Expires 15s from now in server time -> localDate = localNow + 15.
            EnemyFactionMember(id: 12, name: "SkewFuture", level: 50, status: TornPlayerStatus(state: "Hospital", until: behindNowUnix + 15)),
        ]
        XCTAssertEqual(
            EnemyRosterSort.expiryDates(for: skewedMembers, sort: .hospitalTimer, serverClock: behindClock, now: localNow),
            [localNow.addingTimeInterval(15)]
        )

        // Negative skew: Mac is 120s ahead of Torn -> serverNow = localNow - 120.
        let aheadClock = ServerClock(offset: -120)
        let aheadNowUnix = aheadClock.serverUnix(localNow)
        let aheadMembers = [
            EnemyFactionMember(id: 13, name: "AheadFuture", level: 50, status: TornPlayerStatus(state: "Jail", until: aheadNowUnix + 25)),
        ]
        XCTAssertEqual(
            EnemyRosterSort.expiryDates(for: aheadMembers, sort: .attackableFirst, serverClock: aheadClock, now: localNow),
            [localNow.addingTimeInterval(25)]
        )
    }

    func testEnemyRosterBoundaryScheduleAndStakeoutLookup_on100MemberRosterWith15Stakeouts() {
        let localNow = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = ServerClock.synchronized
        let nowUnix = clock.serverUnix(localNow)

        // 100 members: 20 confined sharing 5 distinct expiry timestamps within 60s, 80 static.
        let expiryOffsets = [10, 20, 30, 45, 60]
        let members: [EnemyFactionMember] = (1...100).map { idx in
            if idx <= 20 {
                let offset = expiryOffsets[(idx - 1) % expiryOffsets.count]
                return EnemyFactionMember(
                    id: idx,
                    name: "Enemy\(idx)",
                    level: 50 + (idx % 50),
                    status: TornPlayerStatus(
                        state: idx % 2 == 0 ? "Hospital" : "Jail",
                        until: nowUnix + offset,
                        lastActionStatus: idx % 4 == 0 ? "Online" : "Offline"
                    )
                )
            } else {
                let state = idx % 3 == 0 ? "Traveling" : (idx % 5 == 0 ? "Abroad" : "Okay")
                return EnemyFactionMember(
                    id: idx,
                    name: "Enemy\(idx)",
                    level: 30 + (idx % 70),
                    status: TornPlayerStatus(
                        state: state,
                        until: nil,
                        lastActionStatus: idx % 2 == 0 ? "Online" : "Idle"
                    )
                )
            }
        }

        // Single-pass filter counts match 4-pass filter results.
        let counts = EnemyRosterFilterCounts(members: members)
        for filter in EnemyRosterFilter.allCases {
            XCTAssertEqual(counts.count(for: filter), members.filter { filter.matches($0) }.count)
        }

        // Only 5 boundary re-sorts over 60 seconds instead of 60 per-second sorts.
        let boundaries = EnemyRosterSort.expiryDates(
            for: members,
            sort: .hospitalTimer,
            serverClock: clock,
            now: localNow
        )
        XCTAssertEqual(boundaries.count, expiryOffsets.count)
        XCTAssertEqual(
            boundaries,
            expiryOffsets.map { localNow.addingTimeInterval(TimeInterval($0)) }
        )

        // Zero wakeups after all timers expire.
        let afterAllExpired = localNow.addingTimeInterval(60)
        XCTAssertTrue(
            EnemyRosterSort.expiryDates(
                for: members,
                sort: .hospitalTimer,
                serverClock: clock,
                now: afterAllExpired
            ).isEmpty
        )

        // Zero wakeups under .level sort even while timers are active.
        XCTAssertTrue(
            EnemyRosterSort.expiryDates(
                for: members,
                sort: .level,
                serverClock: clock,
                now: localNow
            ).isEmpty
        )

        // O(1) watchedPlayerIDs lookup matches linear target membership across all 100 members.
        let stakeouts = StakeoutService(defaults: .createMockDefaults())
        let stakedIDs = Set((1...StakeoutConfig.maxTargets).map { $0 * 5 })
        for id in stakedIDs.sorted() {
            XCTAssertEqual(stakeouts.add(playerID: id, name: "Enemy\(id)"), .added(id))
        }
        XCTAssertEqual(stakeouts.watchedPlayerIDs, stakedIDs)
        for member in members {
            let expected = stakedIDs.contains(member.id)
            XCTAssertEqual(stakeouts.watchedPlayerIDs.contains(member.id), expected)
            XCTAssertEqual(stakeouts.isWatching(member.id), expected)
        }
    }

    func testFetchEnemyRosterAndClearsWhenWarEndsOrAccountChanges() async throws {
        let mock = MockNetworkSession()
        let state = AppState(
            session: mock,
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults()
        )
        defer { state.stopPolling() }

        state.apiKey = "war-key-1"
        state.faction.basic = FactionData(
            name: "Monarch",
            factionId: 100,
            respect: 500_000,
            chain: FactionChain()
        )
        state.faction.wars = [
            RankedWar(
                id: 99,
                start: 1_799_900_000,
                end: 0,
                target: 4_500,
                winner: nil,
                factions: [
                    RankedWarFaction(id: 100, name: "Monarch", score: 2_840, chain: 0),
                    RankedWarFaction(id: 200, name: "Shadow Syndicate", score: 2_190, chain: 0),
                ]
            )
        ]

        try mock.setSuccessResponse(json: [
            "members": [
                [
                    "id": 501,
                    "name": "ViperX",
                    "level": 84,
                    "status": ["state": "Okay", "description": "Okay", "until": NSNull()],
                    "last_action": ["status": "Online"],
                ]
            ]
        ])

        await state.fetchEnemyRoster(opponentFactionId: 200)

        XCTAssertEqual(state.faction.enemyFactionId, 200)
        XCTAssertEqual(state.faction.enemyMembers.count, 1)
        XCTAssertEqual(state.faction.enemyMembers.first?.name, "ViperX")
        XCTAssertNotNil(state.faction.enemyMembersUpdatedAt)
        XCTAssertNil(state.faction.enemyMembersError)
        XCTAssertFalse(state.faction.isLoadingEnemyMembers)
        XCTAssertEqual(mock.seenURLs.last?.path, "/v2/faction/200/members")

        state.startEnemyRosterPolling(opponentFactionId: 200, cadence: .seconds30)
        XCTAssertTrue(state.enemyRosterTimer.isRunning)

        // Ending the war clears enemy members and stops polling.
        state.faction.wars = [
            RankedWar(
                id: 99,
                start: 1_799_900_000,
                end: 1_800_000_000,
                target: 4_500,
                winner: 100,
                factions: [
                    RankedWarFaction(id: 100, name: "Monarch", score: 4_500, chain: 0),
                    RankedWarFaction(id: 200, name: "Shadow Syndicate", score: 2_190, chain: 0),
                ]
            )
        ]
        state.syncEnemyRosterForActiveWar()

        XCTAssertTrue(state.faction.enemyMembers.isEmpty)
        XCTAssertNil(state.faction.enemyFactionId)
        XCTAssertNil(state.faction.enemyMembersUpdatedAt)
        XCTAssertFalse(state.enemyRosterTimer.isRunning)
    }

    func testEnemyMemberExpiredTimersDistinguishStaleAndRefreshing() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let expiredHospital = EnemyFactionMember(
            id: 1,
            name: "Nyx",
            level: 68,
            status: TornPlayerStatus(
                state: "Hospital",
                until: 1_799_999_990
            )
        )
        XCTAssertEqual(expiredHospital.statusText(at: now), "Hospital · Stale")
        XCTAssertEqual(expiredHospital.statusText(at: now, isRefreshing: false), "Hospital · Stale")
        XCTAssertEqual(expiredHospital.statusText(at: now, isRefreshing: true), "Hospital · Refreshing")

        let expiredJail = EnemyFactionMember(
            id: 2,
            name: "Draco",
            level: 91,
            status: TornPlayerStatus(
                state: "Jail",
                until: 1_800_000_000
            )
        )
        XCTAssertEqual(expiredJail.statusText(at: now, isRefreshing: false), "Jail · Stale")
        XCTAssertEqual(expiredJail.statusText(at: now, isRefreshing: true), "Jail · Refreshing")

        let noUntilHospital = EnemyFactionMember(
            id: 3,
            name: "Kestrel",
            level: 72,
            status: TornPlayerStatus(
                state: "Hospital",
                until: nil
            )
        )
        XCTAssertEqual(noUntilHospital.statusText(at: now), "Hospital · Stale")
        XCTAssertEqual(noUntilHospital.statusText(at: now, isRefreshing: true), "Hospital · Refreshing")

        let noUntilJail = EnemyFactionMember(
            id: 4,
            name: "Riven",
            level: 63,
            status: TornPlayerStatus(
                state: "Jail",
                until: nil
            )
        )
        XCTAssertEqual(noUntilJail.statusText(at: now, isRefreshing: false), "Jail · Stale")
        XCTAssertEqual(noUntilJail.statusText(at: now, isRefreshing: true), "Jail · Refreshing")

        let activeHospital = EnemyFactionMember(
            id: 5,
            name: "ViperX",
            level: 84,
            status: TornPlayerStatus(
                state: "Hospital",
                until: 1_800_000_125
            )
        )
        XCTAssertEqual(activeHospital.statusText(at: now, isRefreshing: false), "Hospital · \(TornFormatter.clock(125))")
        XCTAssertEqual(activeHospital.statusText(at: now, isRefreshing: true), "Hospital · \(TornFormatter.clock(125))")

        let activeJail = EnemyFactionMember(
            id: 6,
            name: "Sable",
            level: 77,
            status: TornPlayerStatus(
                state: "Jail",
                until: 1_800_000_045
            )
        )
        XCTAssertEqual(activeJail.statusText(at: now, isRefreshing: false), "Jail · \(TornFormatter.clock(45))")
        XCTAssertEqual(activeJail.statusText(at: now, isRefreshing: true), "Jail · \(TornFormatter.clock(45))")
    }

    func testFactionStoreResetsHoistedEnemyRosterControlsOnClearAccountChangeAndWarTransitions() {
        let state = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults()
        )
        defer { state.stopPolling() }

        let store = state.faction
        state.apiKey = "war-key-a"
        store.basic = FactionData(
            name: "Monarch",
            factionId: 100,
            respect: 500_000,
            chain: FactionChain()
        )
        store.wars = [
            RankedWar(
                id: 99,
                start: 1_799_900_000,
                end: 0,
                target: 4_500,
                winner: nil,
                factions: [
                    RankedWarFaction(id: 100, name: "Monarch", score: 1_000, chain: 0),
                    RankedWarFaction(id: 200, name: "Shadow Syndicate", score: 800, chain: 0),
                ]
            )
        ]

        func seedRosterControls() {
            store.enemyFactionId = 200
            store.enemyMembers = [EnemyFactionMember(id: 501, name: "ViperX", level: 84, status: TornPlayerStatus(state: "Okay"))]
            store.enemyMembersUpdatedAt = Date(timeIntervalSince1970: 1_800_000_000)
            store.enemyMembersError = "Temporary failure"
            store.isLoadingEnemyMembers = true
            store.isEnemyRosterExpanded = true
            store.enemyRosterFilter = .hospital
            store.enemyRosterSort = .hospitalTimer
            store.enemyRosterPollCadence = .seconds30
        }

        func assertRosterReset(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertNil(store.enemyFactionId, file: file, line: line)
            XCTAssertTrue(store.enemyMembers.isEmpty, file: file, line: line)
            XCTAssertNil(store.enemyMembersUpdatedAt, file: file, line: line)
            XCTAssertNil(store.enemyMembersError, file: file, line: line)
            XCTAssertFalse(store.isLoadingEnemyMembers, file: file, line: line)
            XCTAssertFalse(store.isEnemyRosterExpanded, file: file, line: line)
            XCTAssertEqual(store.enemyRosterFilter, .all, file: file, line: line)
            XCTAssertEqual(store.enemyRosterSort, .attackableFirst, file: file, line: line)
            XCTAssertEqual(store.enemyRosterPollCadence, .off, file: file, line: line)
        }

        // 1. Direct clearEnemyRoster()
        seedRosterControls()
        store.clearEnemyRoster()
        assertRosterReset()

        // 2. Opposing faction changes during active war
        seedRosterControls()
        state.startEnemyRosterPolling(opponentFactionId: 200, cadence: .seconds30)
        XCTAssertTrue(state.enemyRosterTimer.isRunning)
        store.wars = [
            RankedWar(
                id: 100,
                start: 1_800_100_000,
                end: 0,
                target: 4_500,
                winner: nil,
                factions: [
                    RankedWarFaction(id: 100, name: "Monarch", score: 0, chain: 0),
                    RankedWarFaction(id: 300, name: "Iron Vanguard", score: 0, chain: 0),
                ]
            )
        ]
        state.syncEnemyRosterForActiveWar()
        assertRosterReset()
        XCTAssertFalse(state.enemyRosterTimer.isRunning)

        // 3. Active war ends
        seedRosterControls()
        state.startEnemyRosterPolling(opponentFactionId: 300, cadence: .seconds60)
        XCTAssertTrue(state.enemyRosterTimer.isRunning)
        store.wars = []
        state.syncEnemyRosterForActiveWar()
        assertRosterReset()
        XCTAssertFalse(state.enemyRosterTimer.isRunning)

        // 4. Account change resets hoisted controls via resetForAccountChange() and stops polling
        store.wars = [
            RankedWar(
                id: 101,
                start: 1_800_200_000,
                end: 0,
                target: 4_500,
                winner: nil,
                factions: [
                    RankedWarFaction(id: 100, name: "Monarch", score: 0, chain: 0),
                    RankedWarFaction(id: 400, name: "Nightfall", score: 0, chain: 0),
                ]
            )
        ]
        seedRosterControls()
        state.startEnemyRosterPolling(opponentFactionId: 400, cadence: .seconds30)
        XCTAssertTrue(state.enemyRosterTimer.isRunning)
        state.apiKey = "war-key-b"
        assertRosterReset()
        XCTAssertFalse(state.enemyRosterTimer.isRunning)
    }

    func testLiveChainMapsFactionBasicChainAndReturnsNilWhenMissing() {
        let store = FactionStore()
        XCTAssertNil(store.liveChain)

        store.basic = FactionData(
            name: "Faction A",
            factionId: 1,
            respect: 2,
            chain: FactionChain(current: 42, max: 100, timeout: 250, cooldown: 15)
        )

        XCTAssertEqual(store.liveChain?.current, 42)
        XCTAssertEqual(store.liveChain?.maximum, 100)
        XCTAssertEqual(store.liveChain?.timeout, 250)
        XCTAssertEqual(store.liveChain?.cooldown, 15)

        store.reset()
        XCTAssertNil(store.liveChain)
    }

    func testFactionStoreMemoizedRosterMatchesBaselineAcrossFiltersSortsExpiriesAndResets() {
        let store = FactionStore()
        let baseUnix = 1_800_000_000
        let members = [
            EnemyFactionMember(id: 40, name: "Shadow", level: 75, status: TornPlayerStatus(state: "Okay", lastActionStatus: "Online")),
            EnemyFactionMember(id: 12, name: "shadow", level: 75, status: TornPlayerStatus(state: "Okay", lastActionStatus: "Online")),
            EnemyFactionMember(id: 18, name: "Alpha", level: 75, status: TornPlayerStatus(state: "Okay", lastActionStatus: "Online")),
            EnemyFactionMember(id: 19, name: "alpha", level: 75, status: TornPlayerStatus(state: "Okay", lastActionStatus: "Idle")),
            EnemyFactionMember(id: 21, name: "Bravó", level: 75, status: TornPlayerStatus(state: "Hospital", until: baseUnix + 30, lastActionStatus: "Online")),
            EnemyFactionMember(id: 22, name: "bravo", level: 75, status: TornPlayerStatus(state: "Hospital", until: baseUnix + 30, lastActionStatus: "Offline")),
            EnemyFactionMember(id: 23, name: "Cobalt", level: 90, status: TornPlayerStatus(state: "Jail", until: baseUnix + 90, lastActionStatus: "Offline")),
            EnemyFactionMember(id: 24, name: "Delta", level: 60, status: TornPlayerStatus(state: "Hospital", until: baseUnix - 10, lastActionStatus: "Offline")),
            EnemyFactionMember(id: 25, name: "Echo", level: 85, status: TornPlayerStatus(state: "Hospital", until: nil, lastActionStatus: "Online")),
            EnemyFactionMember(id: 26, name: "Foxtrot", level: 85, status: TornPlayerStatus(state: "Traveling", lastActionStatus: "Online")),
            EnemyFactionMember(id: 27, name: "Golf", level: 75, status: TornPlayerStatus(state: "Abroad", lastActionStatus: "Offline")),
        ]

        store.enemyFactionId = 200
        store.enemyMembers = members

        XCTAssertEqual(store.enemyRosterFilterCounts, EnemyRosterFilterCounts(members: members))
        XCTAssertEqual(store.enemyMemberNameRanks.count, members.count)

        let timestamps: [Date] = [
            Date(timeIntervalSince1970: Double(baseUnix)),
            Date(timeIntervalSince1970: Double(baseUnix + 29)),
            Date(timeIntervalSince1970: Double(baseUnix + 30)),
            Date(timeIntervalSince1970: Double(baseUnix + 89)),
            Date(timeIntervalSince1970: Double(baseUnix + 90)),
            Date(timeIntervalSince1970: Double(baseUnix + 120)),
        ]

        for now in timestamps {
            for filter in EnemyRosterFilter.allCases {
                for sort in EnemyRosterSort.allCases {
                    store.enemyRosterFilter = filter
                    store.enemyRosterSort = sort

                    let baseline = EnemyRosterSort.filteredAndSorted(
                        members,
                        filter: filter,
                        sort: sort,
                        at: now
                    )
                    let preRanked = EnemyRosterSort.filteredAndSorted(
                        members,
                        filter: filter,
                        sort: sort,
                        nameRanks: store.enemyMemberNameRanks,
                        at: now
                    )
                    let memoized = store.sortedEnemyMembers(at: now)

                    XCTAssertEqual(preRanked, baseline, "Pre-ranked sort diverged for filter=\(filter) sort=\(sort)")
                    XCTAssertEqual(memoized, baseline, "Memoized store sort diverged for filter=\(filter) sort=\(sort)")
                }
            }
        }

        // clearEnemyRoster() clears all derived caches.
        store.clearEnemyRoster()
        XCTAssertEqual(store.enemyRosterFilterCounts, .empty)
        XCTAssertTrue(store.enemyMemberNameRanks.isEmpty)
        XCTAssertTrue(store.cachedSortedRoster.isEmpty)
        XCTAssertTrue(store.sortedEnemyMembers(at: timestamps[0]).isEmpty)

        // Reload and verify resetForAccountChange() / reset() also clear all caches.
        store.enemyFactionId = 200
        store.enemyMembers = members
        _ = store.sortedEnemyMembers(at: timestamps[0])
        XCTAssertFalse(store.cachedSortedRoster.isEmpty)

        store.resetForAccountChange()
        XCTAssertEqual(store.enemyRosterFilterCounts, .empty)
        XCTAssertTrue(store.enemyMemberNameRanks.isEmpty)
        XCTAssertTrue(store.cachedSortedRoster.isEmpty)
        XCTAssertTrue(store.sortedEnemyMembers(at: timestamps[0]).isEmpty)
    }

    func testFactionStoreMemoizedRosterSkipsRecomputationOnUnchangedInputsAndInvalidatesOnBoundaries() {
        let store = FactionStore()
        let clock = ServerClock.synchronized
        let localNow = Date(timeIntervalSince1970: 1_800_000_000)
        let nowUnix = clock.serverUnix(localNow)

        let members = [
            EnemyFactionMember(id: 1, name: "Late", level: 80, status: TornPlayerStatus(state: "Hospital", until: nowUnix + 90)),
            EnemyFactionMember(id: 2, name: "Soon", level: 70, status: TornPlayerStatus(state: "Jail", until: nowUnix + 30)),
            EnemyFactionMember(id: 3, name: "Ready", level: 60, status: TornPlayerStatus(state: "Okay", lastActionStatus: "Online")),
        ]
        store.enemyFactionId = 200
        store.enemyMembers = members
        store.enemyRosterFilter = .all
        store.enemyRosterSort = .hospitalTimer

        XCTAssertEqual(store.sortedRosterComputeCount, 0)

        let boundaries = EnemyRosterSort.expiryDates(
            for: members,
            sort: .hospitalTimer,
            serverClock: clock,
            now: localNow
        )
        XCTAssertEqual(boundaries.count, 2)

        // Initial read computes once; repeated reads before first boundary hit cache.
        let initial = store.sortedEnemyMembers(at: clock.serverNow(localNow))
        XCTAssertEqual(store.sortedRosterComputeCount, 1)
        XCTAssertEqual(store.sortedEnemyMembers(at: clock.serverNow(localNow)), initial)
        XCTAssertEqual(store.sortedEnemyMembers(at: clock.serverNow(localNow.addingTimeInterval(15))), initial)
        XCTAssertEqual(store.sortedEnemyMembers(at: clock.serverNow(localNow.addingTimeInterval(29))), initial)
        XCTAssertEqual(store.sortedRosterComputeCount, 1, "Unchanged inputs before expiry boundary must not recompute")

        // Crossing first expiry boundary invalidates and re-sorts deterministically.
        let atFirst = clock.serverNow(boundaries[0])
        let afterFirst = store.sortedEnemyMembers(at: atFirst)
        XCTAssertEqual(store.sortedRosterComputeCount, 2)
        XCTAssertEqual(
            afterFirst,
            EnemyRosterSort.filteredAndSorted(members, filter: .all, sort: .hospitalTimer, at: atFirst)
        )
        XCTAssertEqual(store.sortedEnemyMembers(at: clock.serverNow(localNow.addingTimeInterval(60))), afterFirst)
        XCTAssertEqual(store.sortedRosterComputeCount, 2)

        // Crossing final expiry boundary invalidates once; subsequent times hit cache.
        let atSecond = clock.serverNow(boundaries[1])
        let afterSecond = store.sortedEnemyMembers(at: atSecond)
        XCTAssertEqual(store.sortedRosterComputeCount, 3)
        XCTAssertEqual(
            afterSecond,
            EnemyRosterSort.filteredAndSorted(members, filter: .all, sort: .hospitalTimer, at: atSecond)
        )
        XCTAssertEqual(store.sortedEnemyMembers(at: clock.serverNow(localNow.addingTimeInterval(300))), afterSecond)
        XCTAssertEqual(store.sortedRosterComputeCount, 3)

        // Filter change invalidates cache.
        store.enemyRosterFilter = .hospital
        _ = store.sortedEnemyMembers(at: atSecond)
        XCTAssertEqual(store.sortedRosterComputeCount, 4)
        _ = store.sortedEnemyMembers(at: atSecond)
        XCTAssertEqual(store.sortedRosterComputeCount, 4)

        // .level sort ignores expiry boundaries completely.
        store.enemyRosterFilter = .all
        store.enemyRosterSort = .level
        let byLevel = store.sortedEnemyMembers(at: clock.serverNow(localNow))
        XCTAssertEqual(store.sortedRosterComputeCount, 5)
        XCTAssertEqual(store.sortedEnemyMembers(at: atFirst), byLevel)
        XCTAssertEqual(store.sortedEnemyMembers(at: atSecond), byLevel)
        XCTAssertEqual(store.sortedRosterComputeCount, 5)

        // Assigning an identical member list preserves version and cache.
        let versionBefore = store.enemyMembersVersion
        store.enemyMembers = members
        XCTAssertEqual(store.enemyMembersVersion, versionBefore)
        XCTAssertEqual(store.sortedEnemyMembers(at: clock.serverNow(localNow)), byLevel)
        XCTAssertEqual(store.sortedRosterComputeCount, 5)

        // Assigning an updated member list bumps version, updates counts, and invalidates cache.
        store.enemyMembers = members + [
            EnemyFactionMember(id: 4, name: "Newcomer", level: 95, status: TornPlayerStatus(state: "Okay", lastActionStatus: "Online"))
        ]
        XCTAssertEqual(store.enemyMembersVersion, versionBefore &+ 1)
        XCTAssertEqual(store.enemyRosterFilterCounts.all, 4)
        XCTAssertEqual(store.enemyRosterFilterCounts.okay, 2)
        let updated = store.sortedEnemyMembers(at: clock.serverNow(localNow))
        XCTAssertEqual(store.sortedRosterComputeCount, 6)
        XCTAssertEqual(updated.first?.id, 4)
    }

    func testEnemyRoster100MemberMemoizedRedrawBenchmarkAndParity() {
        let baseUnix = 1_800_000_000
        let now = Date(timeIntervalSince1970: Double(baseUnix))
        let expiryOffsets = [15, 30, 60, 120, 300]

        let members: [EnemyFactionMember] = (1...100).map { idx in
            let level = 50 + (idx % 10)
            let name = idx % 2 == 0 ? "enemy_\(100 - idx)" : "Enemy_\(100 - idx)"
            if idx <= 40 {
                let offset = expiryOffsets[(idx - 1) % expiryOffsets.count]
                return EnemyFactionMember(
                    id: idx,
                    name: name,
                    level: level,
                    status: TornPlayerStatus(
                        state: idx % 3 == 0 ? "Jail" : "Hospital",
                        until: baseUnix + offset,
                        lastActionStatus: idx % 4 == 0 ? "Online" : "Offline"
                    )
                )
            } else if idx <= 80 {
                return EnemyFactionMember(
                    id: idx,
                    name: name,
                    level: level,
                    status: TornPlayerStatus(
                        state: "Okay",
                        until: nil,
                        lastActionStatus: idx % 3 == 0 ? "Online" : (idx % 3 == 1 ? "Idle" : "Offline")
                    )
                )
            } else {
                return EnemyFactionMember(
                    id: idx,
                    name: name,
                    level: level,
                    status: TornPlayerStatus(
                        state: idx % 2 == 0 ? "Traveling" : "Abroad",
                        until: nil,
                        lastActionStatus: "Offline"
                    )
                )
            }
        }

        let store = FactionStore()
        store.enemyFactionId = 200
        store.enemyMembers = members

        // Verify parity across all filter and sort combinations on the 100-member roster.
        for filter in EnemyRosterFilter.allCases {
            for sort in EnemyRosterSort.allCases {
                store.enemyRosterFilter = filter
                store.enemyRosterSort = sort
                let expected = EnemyRosterSort.filteredAndSorted(members, filter: filter, sort: sort, at: now)
                XCTAssertEqual(store.sortedEnemyMembers(at: now), expected)
            }
        }

        // Benchmark 500 repeated redraws (counts + filtered/sorted projection) on 100 members.
        let iterations = 500
        let clock = ContinuousClock()

        var baselineChecksum = 0
        let baselineDuration = clock.measure {
            for _ in 0..<iterations {
                let counts = EnemyRosterFilterCounts(members: members)
                let rows = EnemyRosterSort.filteredAndSorted(members, filter: .all, sort: .attackableFirst, at: now)
                baselineChecksum &+= counts.all &+ rows.count &+ (rows.first?.id ?? 0)
            }
        }

        // Fresh store so the single warm-up sort is included in the memoized measurement.
        let memoStore = FactionStore()
        memoStore.enemyFactionId = 200
        memoStore.enemyMembers = members
        memoStore.enemyRosterFilter = .all
        memoStore.enemyRosterSort = .attackableFirst

        var memoizedChecksum = 0
        let memoizedDuration = clock.measure {
            for _ in 0..<iterations {
                let counts = memoStore.enemyRosterFilterCounts
                let rows = memoStore.sortedEnemyMembers(at: now)
                memoizedChecksum &+= counts.all &+ rows.count &+ (rows.first?.id ?? 0)
            }
        }

        XCTAssertEqual(memoizedChecksum, baselineChecksum)
        XCTAssertEqual(memoStore.sortedRosterComputeCount, 1)
        XCTAssertLessThan(
            memoizedDuration,
            baselineDuration,
            "Memoized 100-member roster redraws (\(memoizedDuration)) should be faster than uncached baseline (\(baselineDuration))"
        )
    }

    // MARK: - Ranked War Phase, Countdown & Pre-Start Alerts

    func testRankedWarPhaseSecondsUntilStartAndSoonestUpcoming() {
        let nowUnix = 1_780_000_000
        let upcomingSoon = RankedWar(id: 1, start: nowUnix + 3_600, end: 0, target: 1_250, winner: nil, factions: [])
        let upcomingLater = RankedWar(id: 2, start: nowUnix + 14_400, end: 0, target: 1_250, winner: nil, factions: [])
        let activeWar = RankedWar(id: 3, start: nowUnix - 600, end: 0, target: 1_250, winner: nil, factions: [])
        let finishedWar = RankedWar(id: 4, start: nowUnix - 10_000, end: nowUnix - 500, target: 1_250, winner: 10, factions: [])

        XCTAssertEqual(upcomingSoon.phase(atServerUnix: nowUnix), .upcoming)
        XCTAssertEqual(upcomingSoon.secondsUntilStart(atServerUnix: nowUnix), 3_600)

        XCTAssertEqual(activeWar.phase(atServerUnix: nowUnix), .active)
        XCTAssertNil(activeWar.secondsUntilStart(atServerUnix: nowUnix))
        XCTAssertTrue(activeWar.isActive)

        XCTAssertEqual(finishedWar.phase(atServerUnix: nowUnix), .finished)
        XCTAssertNil(finishedWar.secondsUntilStart(atServerUnix: nowUnix))
        XCTAssertFalse(finishedWar.isActive)

        let soonest = RankedWar.soonestUpcoming(
            in: [finishedWar, upcomingLater, activeWar, upcomingSoon],
            atServerUnix: nowUnix
        )
        XCTAssertEqual(soonest?.id, 1)
    }

    func testRankedWarFormattedLocalStartCoversTodayTomorrowAndLaterDates() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let locale = Locale(identifier: "en_GB")

        // 2026-06-15 12:00:00 UTC
        let now = Date(timeIntervalSince1970: 1_781_524_800)
        // Server clock is 60s ahead of local clock
        let clock = ServerClock(anchor: 1_781_524_860, localNow: now)

        // Same day at 18:00 UTC local -> server timestamp is 18:01 UTC
        let todayServerUnix = 1_781_524_860 + 6 * 3_600
        let todayText = RankedWarView.formattedLocalStart(
            forServerTimestamp: todayServerUnix,
            serverClock: clock,
            now: now,
            calendar: calendar,
            locale: locale
        )
        XCTAssertEqual(todayText, "Starts Today, 18:00 local")

        // Tomorrow at 14:00 UTC local
        let tomorrowServerUnix = 1_781_524_860 + 26 * 3_600
        let tomorrowText = RankedWarView.formattedLocalStart(
            forServerTimestamp: tomorrowServerUnix,
            serverClock: clock,
            now: now,
            calendar: calendar,
            locale: locale
        )
        XCTAssertEqual(tomorrowText, "Starts Tomorrow, 14:00 local")

        // 3 days later
        let laterServerUnix = 1_781_524_860 + 72 * 3_600
        let laterText = RankedWarView.formattedLocalStart(
            forServerTimestamp: laterServerUnix,
            serverClock: clock,
            now: now,
            calendar: calendar,
            locale: locale
        )
        XCTAssertTrue(laterText.hasPrefix("Starts "))
        XCTAssertTrue(laterText.hasSuffix(" local"))
        XCTAssertFalse(laterText.contains("Today"))
        XCTAssertFalse(laterText.contains("Tomorrow"))
    }

    func testRankedWarFormattedLocalStartCacheConsistencyAcrossLocalesAndTimeZones() {
        let now = Date(timeIntervalSince1970: 1_781_524_800) // 2026-06-15 12:00:00 UTC
        let clock = ServerClock(anchor: 1_781_524_860, localNow: now)
        let laterServerUnix = 1_781_524_860 + 72 * 3_600

        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let enGB = Locale(identifier: "en_GB")

        var nyCalendar = Calendar(identifier: .gregorian)
        nyCalendar.timeZone = TimeZone(identifier: "America/New_York")!
        let enUS = Locale(identifier: "en_US")

        var tokyoCalendar = Calendar(identifier: .gregorian)
        tokyoCalendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let deDE = Locale(identifier: "de_DE")

        let firstUTC = RankedWarView.formattedLocalStart(
            forServerTimestamp: laterServerUnix,
            serverClock: clock,
            now: now,
            calendar: utcCalendar,
            locale: enGB
        )
        let firstNY = RankedWarView.formattedLocalStart(
            forServerTimestamp: laterServerUnix,
            serverClock: clock,
            now: now,
            calendar: nyCalendar,
            locale: enUS
        )
        let firstTokyo = RankedWarView.formattedLocalStart(
            forServerTimestamp: laterServerUnix,
            serverClock: clock,
            now: now,
            calendar: tokyoCalendar,
            locale: deDE
        )

        // Distinct (locale, timeZone) pairs must not cross-contaminate.
        XCTAssertNotEqual(firstUTC, firstNY)
        XCTAssertNotEqual(firstUTC, firstTokyo)
        XCTAssertNotEqual(firstNY, firstTokyo)

        // Repeated calls return identical strings.
        for _ in 0..<5 {
            XCTAssertEqual(
                RankedWarView.formattedLocalStart(
                    forServerTimestamp: laterServerUnix,
                    serverClock: clock,
                    now: now,
                    calendar: utcCalendar,
                    locale: enGB
                ),
                firstUTC
            )
            XCTAssertEqual(
                RankedWarView.formattedLocalStart(
                    forServerTimestamp: laterServerUnix,
                    serverClock: clock,
                    now: now,
                    calendar: nyCalendar,
                    locale: enUS
                ),
                firstNY
            )
            XCTAssertEqual(
                RankedWarView.formattedLocalStart(
                    forServerTimestamp: laterServerUnix,
                    serverClock: clock,
                    now: now,
                    calendar: tokyoCalendar,
                    locale: deDE
                ),
                firstTokyo
            )
        }

        // Exceeding the cache bound (> 16 distinct timeZones) evicts cleanly and remains accurate.
        for offsetHours in -10...10 {
            var tzCalendar = Calendar(identifier: .gregorian)
            tzCalendar.timeZone = TimeZone(secondsFromGMT: offsetHours * 3_600)!
            let result = RankedWarView.formattedLocalStart(
                forServerTimestamp: laterServerUnix,
                serverClock: clock,
                now: now,
                calendar: tzCalendar,
                locale: enGB
            )
            XCTAssertTrue(result.hasPrefix("Starts "))
            XCTAssertTrue(result.hasSuffix(" local"))
        }

        XCTAssertEqual(
            RankedWarView.formattedLocalStart(
                forServerTimestamp: laterServerUnix,
                serverClock: clock,
                now: now,
                calendar: utcCalendar,
                locale: enGB
            ),
            firstUTC
        )
    }

    func testRankedWarStructuralScheduleDatesCoversPhasesMidnightsToneThresholdAndHostileTimestamps() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        // 2026-06-15 12:00:00 UTC
        let now = Date(timeIntervalSince1970: 1_781_524_800)
        let clock = ServerClock(offset: 60)
        let nowUnix = clock.serverUnix(now)

        // Active, finished, and non-positive start wars emit only the anchor date.
        let activeWar = RankedWar(id: 1, start: nowUnix - 300, end: 0, target: 1_000, winner: nil, factions: [])
        XCTAssertEqual(
            RankedWarView.structuralScheduleDates(for: activeWar, serverClock: clock, now: now, calendar: calendar),
            [now]
        )

        let finishedWar = RankedWar(id: 2, start: nowUnix + 3_600, end: nowUnix + 7_200, target: 1_000, winner: 1, factions: [])
        XCTAssertEqual(
            RankedWarView.structuralScheduleDates(for: finishedWar, serverClock: clock, now: now, calendar: calendar),
            [now]
        )

        let invalidStartWar = RankedWar(id: 3, start: 0, end: 0, target: 1_000, winner: nil, factions: [])
        XCTAssertEqual(
            RankedWarView.structuralScheduleDates(for: invalidStartWar, serverClock: clock, now: now, calendar: calendar),
            [now]
        )

        // Multi-day upcoming war (starts 2026-06-18 14:00:00 UTC local -> 74 hours away):
        // Expect anchor, midnights on Jun 16, Jun 17, Jun 18, 24h tone threshold (Jun 17 14:00:01), and start (Jun 18 14:00:00).
        let multiDayStartUnix = nowUnix + 74 * 3_600
        let multiDayWar = RankedWar(id: 4, start: multiDayStartUnix, end: 0, target: 1_000, winner: nil, factions: [])
        let multiDaySchedule = RankedWarView.structuralScheduleDates(
            for: multiDayWar,
            serverClock: clock,
            now: now,
            calendar: calendar
        )
        let jun16Midnight = Date(timeIntervalSince1970: 1_781_568_000)
        let jun17Midnight = Date(timeIntervalSince1970: 1_781_654_400)
        let toneThreshold = clock.localDate(forServerTimestamp: multiDayStartUnix - 86_399)
        let jun18Midnight = Date(timeIntervalSince1970: 1_781_740_800)
        let multiDayStartDate = clock.localDate(forServerTimestamp: multiDayStartUnix)

        XCTAssertEqual(
            multiDaySchedule,
            [now, jun16Midnight, jun17Midnight, toneThreshold, jun18Midnight, multiDayStartDate]
        )

        // Verify exact 24h tone transition before and at `toneThreshold`.
        XCTAssertEqual(
            multiDayWar.secondsUntilStart(atServerUnix: clock.serverUnix(toneThreshold.addingTimeInterval(-1))),
            CountdownSchedule.coarseThresholdSeconds
        )
        XCTAssertEqual(
            multiDayWar.secondsUntilStart(atServerUnix: clock.serverUnix(toneThreshold)),
            CountdownSchedule.coarseThresholdSeconds - 1
        )

        // Verify exact phase transition before and at `multiDayStartDate`.
        XCTAssertEqual(
            multiDayWar.phase(atServerUnix: clock.serverUnix(multiDayStartDate.addingTimeInterval(-1))),
            .upcoming
        )
        XCTAssertEqual(
            multiDayWar.phase(atServerUnix: clock.serverUnix(multiDayStartDate)),
            .active
        )

        // Deduplication when 24h tone threshold lands on a local midnight:
        // start = Jun 17 23:59:59 UTC -> start - 86_399 = Jun 17 00:00:00 UTC (exact midnight).
        let coincidingStartDate = jun17Midnight.addingTimeInterval(86_399)
        let coincidingStartUnix = clock.serverUnix(coincidingStartDate)
        let coincidingWar = RankedWar(id: 5, start: coincidingStartUnix, end: 0, target: 1_000, winner: nil, factions: [])
        XCTAssertEqual(
            RankedWarView.structuralScheduleDates(for: coincidingWar, serverClock: clock, now: now, calendar: calendar),
            [now, jun16Midnight, jun17Midnight, coincidingStartDate]
        )

        // Sub-24h pre-war window: tone threshold is in the past, so outer structural schedule
        // emits only anchor, local midnight, and war start (3 ticks vs 86,400 1 Hz ticks).
        let twentyFourHourStartUnix = nowUnix + CountdownSchedule.coarseThresholdSeconds - 1
        let twentyFourHourWar = RankedWar(id: 6, start: twentyFourHourStartUnix, end: 0, target: 1_000, winner: nil, factions: [])
        let outerSchedule = RankedWarView.structuralScheduleDates(
            for: twentyFourHourWar,
            serverClock: clock,
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(
            outerSchedule,
            [now, jun16Midnight, clock.localDate(forServerTimestamp: twentyFourHourStartUnix)]
        )
        let leafSchedule = CountdownSchedule(
            targetTimestamp: twentyFourHourWar.start,
            serverClock: clock,
            precision: .coarseThenPerSecond,
            includeLocalMidnight: false
        )
        let leafTickCount = Array(leafSchedule.entries(from: now, mode: .normal)).count
        XCTAssertEqual(leafTickCount, CountdownSchedule.coarseThresholdSeconds)
        XCTAssertLessThan(outerSchedule.count, 5)
        XCTAssertEqual(outerSchedule.count, 3)

        // Hostile far-future and extreme timestamps never trap or allocate unbounded arrays.
        let farFutureWar = RankedWar(id: 7, start: Int.max, end: 0, target: 1_000, winner: nil, factions: [])
        let farFutureSchedule = RankedWarView.structuralScheduleDates(
            for: farFutureWar,
            serverClock: clock,
            now: now,
            calendar: calendar,
            maxMidnights: 31
        )
        XCTAssertEqual(farFutureSchedule.first, now)
        XCTAssertLessThanOrEqual(farFutureSchedule.count, 1 + 31 + 2)
        for index in 1..<farFutureSchedule.count {
            XCTAssertGreaterThan(farFutureSchedule[index], farFutureSchedule[index - 1])
        }

        let minStartWar = RankedWar(id: 8, start: Int.min, end: 0, target: 1_000, winner: nil, factions: [])
        XCTAssertEqual(
            RankedWarView.structuralScheduleDates(for: minStartWar, serverClock: clock, now: now, calendar: calendar),
            [now]
        )

        let earlyAnchor = Date(timeIntervalSince1970: 50)
        let smallStartWar = RankedWar(id: 9, start: 100, end: 0, target: 1_000, winner: nil, factions: [])
        XCTAssertEqual(
            RankedWarView.structuralScheduleDates(for: smallStartWar, serverClock: .synchronized, now: earlyAnchor, calendar: calendar),
            [earlyAnchor, Date(timeIntervalSince1970: 100)]
        )
    }

    func testRankedWarFormattedLocalStartPerformance() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let locale = Locale(identifier: "en_GB")
        let now = Date(timeIntervalSince1970: 1_781_524_800)
        let clock = ServerClock(anchor: 1_781_524_860, localNow: now)
        let laterServerUnix = 1_781_524_860 + 72 * 3_600

        let expected = RankedWarView.formattedLocalStart(
            forServerTimestamp: laterServerUnix,
            serverClock: clock,
            now: now,
            calendar: calendar,
            locale: locale
        )
        XCTAssertFalse(expected.isEmpty)

        measure {
            var lastFormatted = ""
            for _ in 0..<10_000 {
                lastFormatted = RankedWarView.formattedLocalStart(
                    forServerTimestamp: laterServerUnix,
                    serverClock: clock,
                    now: now,
                    calendar: calendar,
                    locale: locale
                )
            }
            XCTAssertEqual(lastFormatted, expected)
        }
    }

    func testAlertPreferencesRankedWarDefaultsValidationAndLegacyDecoding() throws {
        let defaults = AlertPreferences()
        XCTAssertTrue(defaults.rankedWarAlertsEnabled)
        XCTAssertEqual(defaults.rankedWarLeadMinutes, [360, 60, 30, 10])
        XCTAssertFalse(defaults.rankedWarStartAlertEnabled)
        XCTAssertNil(defaults.rankedWarSound)
        XCTAssertTrue(defaults.hasAnyRankedWarAlertSelected)
        XCTAssertNil(defaults.effectiveRankedWarSound)

        // Validation filters unsupported values, deduplicates, and sorts descending.
        XCTAssertEqual(
            AlertPreferences.validatedRankedWarLeadMinutes([10, 999, 60, 10, -5, 360]),
            [360, 60, 10]
        )

        // Legacy JSON missing all Ranked War keys decodes cleanly with defaults (nil = inherit).
        let legacyJSON = Data(#"{"masterEnabled":true,"sound":"Glass"}"#.utf8)
        let decoded = try JSONDecoder().decode(AlertPreferences.self, from: legacyJSON)
        XCTAssertTrue(decoded.rankedWarAlertsEnabled)
        XCTAssertEqual(decoded.rankedWarLeadMinutes, AlertPreferences.defaultRankedWarLeadMinutes)
        XCTAssertFalse(decoded.rankedWarStartAlertEnabled)
        XCTAssertNil(decoded.rankedWarSound)
        XCTAssertNil(decoded.effectiveRankedWarSound)

        // Explicit sound override decodes cleanly and preserves .default vs custom choices.
        let explicitJSON = Data(#"{"masterEnabled":true,"sound":"Ping","rankedWarSound":"Glass"}"#.utf8)
        let explicitDecoded = try JSONDecoder().decode(AlertPreferences.self, from: explicitJSON)
        XCTAssertEqual(explicitDecoded.rankedWarSound, .glass)
        XCTAssertEqual(explicitDecoded.effectiveRankedWarSound, .glass)
    }

    func testSyncScheduledRankedWarNotificationsSchedulesDeduplicatesAndRespectsClockSkew() {
        let defaults = UserDefaults.createMockDefaults()
        let notifier = RecordingNotifier()
        let localNow = Date(timeIntervalSince1970: 1_780_000_000)
        let time = MutableTimeSource(localNow)
        // Server clock is 30 seconds ahead of local clock.
        let serverClock = ServerClock(anchor: 1_780_000_030, localNow: localNow)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let store = NotificationSettingsStore(
            defaults: defaults,
            notifier: notifier,
            time: time,
            calendar: calendar
        )
        store.alertPreferences.rankedWarStartAlertEnabled = true
        store.alertPreferences.rankedWarSound = .hero

        // War starts 2 hours from server now -> 6h lead is in the past; 1h, 30m, 10m, and At start are in the future.
        let warStartServerUnix = 1_780_000_030 + 7_200
        let war = RankedWar(
            id: 9001,
            start: warStartServerUnix,
            end: 0,
            target: 1_250,
            winner: nil,
            factions: [
                RankedWarFaction(id: 10, name: "Monarch", score: 0, chain: 0),
                RankedWarFaction(id: 20, name: "Natural Selection", score: 0, chain: 0),
            ]
        )

        store.syncScheduledRankedWarNotifications(wars: [war], myFactionId: 10, serverClock: serverClock)

        XCTAssertEqual(notifier.scheduledEntries.count, 4)
        let byID = Dictionary(uniqueKeysWithValues: notifier.scheduledEntries.map { ($0.identifier, $0) })

        let oneHourID = NotificationSettingsStore.rankedWarStartingNotificationIdentifier(warID: 9001, leadMinutes: 60)
        let oneHourEntry = byID[oneHourID]
        XCTAssertEqual(oneHourEntry?.type, .rankedWarStarting)
        XCTAssertEqual(oneHourEntry?.url, TornLink.factionWars)
        XCTAssertEqual(oneHourEntry?.sound, .hero)
        XCTAssertEqual(oneHourEntry?.date, localNow.addingTimeInterval(3_600))
        XCTAssertTrue(oneHourEntry?.body.contains("Natural Selection") == true)

        let startID = NotificationSettingsStore.rankedWarStartedNotificationIdentifier(warID: 9001)
        let startEntry = byID[startID]
        XCTAssertEqual(startEntry?.type, .rankedWarStarted)
        XCTAssertEqual(startEntry?.date, localNow.addingTimeInterval(7_200))

        // Re-syncing with the same war does not duplicate scheduled notifications.
        store.syncScheduledRankedWarNotifications(wars: [war], myFactionId: 10, serverClock: serverClock)
        XCTAssertEqual(notifier.scheduledEntries.count, 4)

        // Simulating app restart on the same UserDefaults preserves dedup epochs.
        let restartedNotifier = RecordingNotifier()
        let restartedStore = NotificationSettingsStore(
            defaults: defaults,
            notifier: restartedNotifier,
            time: time,
            calendar: calendar
        )
        restartedStore.syncScheduledRankedWarNotifications(wars: [war], myFactionId: 10, serverClock: serverClock)
        XCTAssertTrue(restartedNotifier.scheduledEntries.isEmpty)

        // Disabling Ranked War alerts cancels pending notifications.
        restartedStore.alertPreferences.rankedWarAlertsEnabled = false
        restartedStore.syncScheduledRankedWarNotifications(wars: [war], myFactionId: 10, serverClock: serverClock)
        XCTAssertEqual(Set(restartedNotifier.cancelled.flatMap { $0 }).count, 4)
    }

    func testSyncScheduledRankedWarNotificationsResolvesInheritedAndExplicitSounds() {
        let defaults = UserDefaults.createMockDefaults()
        let notifier = RecordingNotifier()
        let localNow = Date(timeIntervalSince1970: 1_780_000_000)
        let time = MutableTimeSource(localNow)
        let serverClock = ServerClock.synchronized
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let store = NotificationSettingsStore(
            defaults: defaults,
            notifier: notifier,
            time: time,
            calendar: calendar
        )
        store.alertPreferences.sound = .glass
        store.alertPreferences.rankedWarSound = nil
        store.alertPreferences.rankedWarLeadMinutes = [60]
        store.alertPreferences.rankedWarStartAlertEnabled = true

        let war = RankedWar(
            id: 9010,
            start: Int(localNow.timeIntervalSince1970) + 7_200,
            end: 0,
            target: 1_250,
            winner: nil,
            factions: []
        )

        // Inherited sound (rankedWarSound == nil) resolves to alertPreferences.sound (.glass).
        store.syncScheduledRankedWarNotifications(wars: [war], myFactionId: nil, serverClock: serverClock)
        XCTAssertEqual(notifier.scheduledEntries.count, 2)
        XCTAssertEqual(Set(notifier.scheduledEntries.map(\.sound)), [.glass])

        // Changing global sound while inheriting reschedules pending alerts with the new global sound.
        store.alertPreferences.sound = .ping
        store.syncScheduledRankedWarNotifications(wars: [war], myFactionId: nil, serverClock: serverClock)
        XCTAssertEqual(notifier.scheduledEntries.count, 4)
        XCTAssertEqual(Set(notifier.scheduledEntries.suffix(2).map(\.sound)), [.ping])

        // Setting an explicit Ranked War sound override reschedules with the explicit sound.
        store.alertPreferences.rankedWarSound = .hero
        store.syncScheduledRankedWarNotifications(wars: [war], myFactionId: nil, serverClock: serverClock)
        XCTAssertEqual(notifier.scheduledEntries.count, 6)
        XCTAssertEqual(Set(notifier.scheduledEntries.suffix(2).map(\.sound)), [.hero])

        // Changing global sound while an explicit override is set does not reschedule.
        store.alertPreferences.sound = .submarine
        store.syncScheduledRankedWarNotifications(wars: [war], myFactionId: nil, serverClock: serverClock)
        XCTAssertEqual(notifier.scheduledEntries.count, 6)

        // Clearing the explicit override falls back to inheriting the global sound (.submarine).
        store.alertPreferences.rankedWarSound = nil
        store.syncScheduledRankedWarNotifications(wars: [war], myFactionId: nil, serverClock: serverClock)
        XCTAssertEqual(notifier.scheduledEntries.count, 8)
        XCTAssertEqual(Set(notifier.scheduledEntries.suffix(2).map(\.sound)), [.submarine])
    }

    func testSyncScheduledRankedWarNotificationsReconcilesClockCorrectionWithoutRefiringFiredAlerts() {
        let defaults = UserDefaults.createMockDefaults()
        let notifier = RecordingNotifier()
        let localNow = Date(timeIntervalSince1970: 1_780_000_000)
        let time = MutableTimeSource(localNow)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let store = NotificationSettingsStore(
            defaults: defaults,
            notifier: notifier,
            time: time,
            calendar: calendar
        )
        store.alertPreferences.rankedWarLeadMinutes = [60, 10]
        store.alertPreferences.rankedWarStartAlertEnabled = true

        // War starts at server unix T + 7,200 (2h ahead under synchronized clock).
        let warStartServerUnix = Int(localNow.timeIntervalSince1970) + 7_200
        let war = RankedWar(
            id: 9020,
            start: warStartServerUnix,
            end: 0,
            target: 1_250,
            winner: nil,
            factions: []
        )

        // Initial schedule with offset = 0:
        // - 60m lead fires at T + 3,600
        // - 10m lead fires at T + 6,600
        // - At start fires at T + 7,200
        store.syncScheduledRankedWarNotifications(wars: [war], myFactionId: nil, serverClock: .synchronized)
        XCTAssertEqual(notifier.scheduledEntries.count, 3)

        // Server clock is corrected to +600s (Mac was 10m behind Torn):
        // all 3 pending alerts must be rescheduled 600s earlier.
        let correctedEarlierClock = ServerClock(offset: 600)
        store.syncScheduledRankedWarNotifications(wars: [war], myFactionId: nil, serverClock: correctedEarlierClock)
        XCTAssertEqual(notifier.scheduledEntries.count, 6)
        let rescheduledByID = Dictionary(
            uniqueKeysWithValues: notifier.scheduledEntries.suffix(3).map { ($0.identifier, $0) }
        )
        let lead60ID = NotificationSettingsStore.rankedWarStartingNotificationIdentifier(warID: 9020, leadMinutes: 60)
        let lead10ID = NotificationSettingsStore.rankedWarStartingNotificationIdentifier(warID: 9020, leadMinutes: 10)
        let startID = NotificationSettingsStore.rankedWarStartedNotificationIdentifier(warID: 9020)
        XCTAssertEqual(rescheduledByID[lead60ID]?.date, localNow.addingTimeInterval(3_000))
        XCTAssertEqual(rescheduledByID[lead10ID]?.date, localNow.addingTimeInterval(6_000))
        XCTAssertEqual(rescheduledByID[startID]?.date, localNow.addingTimeInterval(6_600))

        // Re-syncing with the same corrected clock does not duplicate.
        store.syncScheduledRankedWarNotifications(wars: [war], myFactionId: nil, serverClock: correctedEarlierClock)
        XCTAssertEqual(notifier.scheduledEntries.count, 6)

        // Advance time to T + 3,060: the 60m alert (scheduled for T + 3,000) has already fired,
        // while the 10m alert (T + 6,000) and At start (T + 6,600) are still pending.
        time.set(localNow.addingTimeInterval(3_060))

        // Now serverClock corrects back to offset = 0, moving projected local times +600s later:
        // - 60m alert's projected local time becomes T + 3,600 (> now = T + 3,060),
        //   but it ALREADY fired at T + 3,000 -> MUST NOT refire!
        // - 10m alert and At start are still pending -> MUST be rescheduled to T + 6,600 and T + 7,200.
        store.syncScheduledRankedWarNotifications(wars: [war], myFactionId: nil, serverClock: .synchronized)
        XCTAssertEqual(notifier.scheduledEntries.count, 8)
        let afterFiredRescheduled = Dictionary(
            uniqueKeysWithValues: notifier.scheduledEntries.suffix(2).map { ($0.identifier, $0) }
        )
        XCTAssertNil(afterFiredRescheduled[lead60ID])
        XCTAssertEqual(afterFiredRescheduled[lead10ID]?.date, localNow.addingTimeInterval(6_600))
        XCTAssertEqual(afterFiredRescheduled[startID]?.date, localNow.addingTimeInterval(7_200))

        // Even after a subsequent sync or app restart with a further clock shift (-300s),
        // the already-fired 60m alert (now pruned from scheduledRankedWarAlerts) still does not refire.
        let restartedNotifier = RecordingNotifier()
        let restartedStore = NotificationSettingsStore(
            defaults: defaults,
            notifier: restartedNotifier,
            time: time,
            calendar: calendar
        )
        restartedStore.syncScheduledRankedWarNotifications(
            wars: [war],
            myFactionId: nil,
            serverClock: ServerClock(offset: -300)
        )
        XCTAssertEqual(restartedNotifier.scheduledEntries.count, 2)
        XCTAssertFalse(restartedNotifier.scheduled.contains(lead60ID))
        XCTAssertEqual(Set(restartedNotifier.scheduled), [lead10ID, startID])
    }

    func testSyncScheduledRankedWarNotificationsRespectsMasterMuteAndQuietHours() {
        let defaults = UserDefaults.createMockDefaults()
        let notifier = RecordingNotifier()
        // 2026-06-15 21:00:00 UTC
        let localNow = Date(timeIntervalSince1970: 1_781_557_200)
        let time = MutableTimeSource(localNow)
        let serverClock = ServerClock.synchronized
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let store = NotificationSettingsStore(
            defaults: defaults,
            notifier: notifier,
            time: time,
            calendar: calendar
        )
        // Quiet hours 22:00 - 07:00 UTC
        store.alertPreferences.quietHoursEnabled = true
        store.alertPreferences.quietHoursStartMinutes = 22 * 60
        store.alertPreferences.quietHoursEndMinutes = 7 * 60
        store.alertPreferences.rankedWarLeadMinutes = [60, 30]

        // War starts at 22:45 UTC:
        // - 60m lead fires at 21:45 UTC (outside quiet hours -> scheduled)
        // - 30m lead fires at 22:15 UTC (inside quiet hours -> suppressed)
        let war = RankedWar(
            id: 9002,
            start: Int(localNow.timeIntervalSince1970) + 105 * 60,
            end: 0,
            target: 1_000,
            winner: nil,
            factions: []
        )

        store.syncScheduledRankedWarNotifications(wars: [war], myFactionId: nil, serverClock: serverClock)
        XCTAssertEqual(
            notifier.scheduled,
            [NotificationSettingsStore.rankedWarStartingNotificationIdentifier(warID: 9002, leadMinutes: 60)]
        )

        // Turning masterEnabled off cancels the scheduled notification.
        store.alertPreferences.masterEnabled = false
        store.syncScheduledRankedWarNotifications(wars: [war], myFactionId: nil, serverClock: serverClock)
        XCTAssertEqual(
            notifier.cancelled.last,
            [NotificationSettingsStore.rankedWarStartingNotificationIdentifier(warID: 9002, leadMinutes: 60)]
        )
    }

    func testRankedWarLiveScoreAccessibilityLabel_combinesMatchupScoreAndLeadStatus() {
        let leadingMine = RankedWarFaction(id: 1, name: "Alpha", score: 1_500, chain: nil)
        let leadingOpp = RankedWarFaction(id: 2, name: "Bravo", score: 1_100, chain: nil)
        XCTAssertEqual(
            RankedWarView.liveScoreAccessibilityLabel(mine: leadingMine, opponent: leadingOpp, lead: 400),
            "Ranked War, Alpha against Bravo, 1,500 to 1,100, Leading by 400"
        )

        let tiedMine = RankedWarFaction(id: 1, name: "Alpha", score: 1_100, chain: nil)
        XCTAssertEqual(
            RankedWarView.liveScoreAccessibilityLabel(mine: tiedMine, opponent: leadingOpp, lead: 0),
            "Ranked War, Alpha against Bravo, 1,100 to 1,100, Leading by 0"
        )

        let trailingMine = RankedWarFaction(id: 1, name: "Alpha", score: 900, chain: nil)
        let trailingOpp = RankedWarFaction(id: 2, name: "Bravo", score: 1_250, chain: nil)
        XCTAssertEqual(
            RankedWarView.liveScoreAccessibilityLabel(mine: trailingMine, opponent: trailingOpp, lead: -350),
            "Ranked War, Alpha against Bravo, 900 to 1,250, Behind by 350"
        )
    }

    private func makeService() -> (FactionStore, MockNetworkSession) {
        (FactionStore(), MockNetworkSession())
    }

    private func endpoint(_ path: String) -> URL {
        URL(string: "https://api.torn.com/\(path)")!
    }
}
