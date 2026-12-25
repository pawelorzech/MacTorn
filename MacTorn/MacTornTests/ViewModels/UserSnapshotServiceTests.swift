import XCTest
@testable import MacTorn

final class UserSnapshotServiceTests: XCTestCase {
    func testAllOptionalUserSourcesRejectHTTPErrorBodies() async throws {
        for status in [403, 404, 429, 500] {
            let mock = MockNetworkSession()
            mock.setHTTPError(statusCode: status)
            mock.mockData = Data(#"{"events":{},"virus":null,"notifications":{"messages":1,"events":0,"awards":0,"competition":0}}"#.utf8)
            let service = UserSnapshotService(session: mock)
            let url = URL(string: "https://api.torn.com/v2/user")!
            guard case .httpError(let activity, _) = try await TornAPIClient.loadDecodable(UserActivityPayload.self, from: url, session: mock),
                  case .httpError(let user, _) = try await TornAPIClient.loadDecodable(UserV2Payload.self, from: url, session: mock, makeDecoder: UserSnapshotService.makeUserV2Decoder(requested: userV2Selections(url))),
                  case .httpError(let virus, _) = try await TornAPIClient.loadJSON(from: url, session: mock, decode: UserSnapshotService.decodeVirus) else {
                return XCTFail("HTTP errors must not publish plausible bodies")
            }
            XCTAssertEqual(activity, status)
            XCTAssertEqual(user, status)
            XCTAssertEqual(virus, status)
        }
    }

    /// Torn v2 with `X-Http-Status-Codes: true` (the default from 2027-06-01) keeps the error
    /// envelope but changes the status. The envelope must still be classified, not booked as an
    /// edge failure, and a body is never decoded as data.
    func testNon200WithATornEnvelopeIsClassifiedAsTheTornError() async throws {
        let url = URL(string: "https://api.torn.com/v2/key/info")!
        let cases: [(status: Int, body: String, expected: TornErrorClass)] = [
            (401, #"{"error":{"code":2,"error":"Incorrect key"}}"#, .permanentKey),    // literal live body
            (429, #"{"error":{"code":5,"error":"Too many requests"}}"#, .rateLimit),
            (404, #"{"code":33,"error":"No competition"}"#, .notAvailable),          // v2 top-level shape
            (403, #"{"error":{"code":16,"error":"Access level of this key is not high enough"}}"#, .insufficientPermissions),
        ]
        for testCase in cases {
            let mock = MockNetworkSession()
            mock.setHTTPError(statusCode: testCase.status)
            mock.mockData = Data(testCase.body.utf8)
            let result = try await TornAPIClient.loadJSON(from: url, session: mock) { _, _ in
                XCTFail("an error body must never be decoded as data")
                return true
            }
            guard case .apiError(let error, let bytes) = result else {
                return XCTFail("HTTP \(testCase.status) with an envelope must be a Torn error, got \(result)")
            }
            XCTAssertEqual(error.classification, testCase.expected, "HTTP \(testCase.status)")
            XCTAssertEqual(bytes, testCase.body.utf8.count)
        }
    }

    /// An edge page or a JSON body without an integer `code` is not Torn speaking: it stays a
    /// transport failure, so it can never halt a good key.
    func testNon200WithoutAnEnvelopeStaysAnHTTPError() async throws {
        let url = URL(string: "https://api.torn.com/v2/user")!
        let bodies = [
            "<!DOCTYPE html><html><title>Just a moment...</title></html>",
            #"{"error":"Forbidden"}"#,
            #"{"error":{"error":"Incorrect key"}}"#,
            #"{"code":"2","error":"Incorrect key"}"#,
            #"{"code":2,"message":"Unauthorized"}"#,
            #"{"code":2}"#,
            #"{"error":{"code":2}}"#,
            #"{"error":{}}"#,
            #"{"code":true,"error":"x"}"#,
            #"{"error":{"code":2,"error":42}}"#,
            "",
        ]
        for body in bodies {
            let mock = MockNetworkSession()
            mock.setHTTPError(statusCode: 403)
            mock.mockData = Data(body.utf8)
            let result = try await TornAPIClient.loadJSON(from: url, session: mock) { _, _ in true }
            guard case .httpError(403, _) = result else {
                return XCTFail("\(body.prefix(30)) must stay an HTTP failure, got \(result)")
            }
        }
        let nonHTTP = MockNetworkSession(
            mockData: Data(#"{"error":{"code":2,"error":"Incorrect key"}}"#.utf8),
            mockResponse: URLResponse(url: url, mimeType: nil, expectedContentLength: 0, textEncodingName: nil))
        guard case .httpError(0, _) = try await TornAPIClient.loadJSON(from: url, session: nonHTTP, decode: { _, _ in true }) else {
            return XCTFail("a non-HTTP response stays a boundary failure")
        }
    }

    @MainActor
    func testSharedTransportDecodesOutsideMainThread() async throws {
        let mock = MockNetworkSession(mockData: Data("{}".utf8))
        let result = try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com")!, session: mock) { _, _ in
            !Thread.isMainThread
        }
        guard case .success(let offMain, let bytes) = result else { return XCTFail("Expected decoded result") }
        XCTAssertTrue(offMain)
        XCTAssertEqual(bytes, 2)
    }

    func testSharedTransportRejectsNonHTTPResponseAndMalformedJSON() async throws {
        let url = URL(string: "https://api.torn.com")!
        let mock = MockNetworkSession(mockData: Data("{}".utf8),
                                      mockResponse: URLResponse(url: url, mimeType: nil, expectedContentLength: 2, textEncodingName: nil))
        let nonHTTP = try await TornAPIClient.loadJSON(from: url, session: mock) { _, _ in true }
        guard case .httpError(let status, let bytes) = nonHTTP else { return XCTFail("Expected HTTP boundary failure") }
        XCTAssertEqual(status, 0)
        XCTAssertEqual(bytes, 2)
        mock.mockResponse = nil
        mock.mockData = Data("broken".utf8)
        let malformed = try await TornAPIClient.loadJSON(from: url, session: mock) { _, _ in true }
        guard case .malformed(let count) = malformed else { return XCTFail("Expected malformed JSON") }
        XCTAssertEqual(count, 6)
    }

    func testParsesValidSnapshotIntoTypedPayload() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        var json = TornAPIFixtures.validFullResponse()
        json["money_onhand"] = 123
        json["strength"] = 456
        let data = try TornAPIFixtures.toData(json)

        let result = await service.parseSnapshot(
            data: data,
            requestedSelections: ["basic", "bars", "money", "battlestats"],
            grantedSelections: nil
        )

        guard case .success(let payload, let bytes) = result else {
            return XCTFail("Expected a typed snapshot payload")
        }
        XCTAssertEqual(payload.snapshot.name, "TestPlayer")
        XCTAssertEqual(payload.money.cash, 123)
        XCTAssertEqual(payload.battleStats.strength, 456)
        XCTAssertEqual(bytes, data.count)
    }

    func testRejectsEmptySnapshotWithoutPublishingDefaults() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        let data = try TornAPIFixtures.toData([:])

        let result = await service.parseSnapshot(
            data: data,
            requestedSelections: ["basic", "bars"],
            grantedSelections: nil
        )

        guard case .malformed(let bytes) = result else {
            return XCTFail("Expected malformed response")
        }
        XCTAssertEqual(bytes, data.count)
    }

    func testGrantedProfileSelectionDoesNotRequireBars() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        let data = try TornAPIFixtures.toData([
            "name": "ProfileOnly",
            "player_id": 42
        ])

        let result = await service.parseSnapshot(
            data: data,
            requestedSelections: ["basic", "bars"],
            grantedSelections: ["basic"]
        )

        guard case .success(let payload, _) = result else {
            return XCTFail("Expected profile-only payload")
        }
        XCTAssertEqual(payload.snapshot.name, "ProfileOnly")
    }

    func testLoadsActivityThroughInjectedSession() async throws {
        let mock = MockNetworkSession()
        let data = try TornAPIFixtures.toData(TornAPIFixtures.validFullResponse())
        mock.mockData = data
        let service = UserSnapshotService(session: mock)

        let result = try await TornAPIClient.loadDecodable(UserActivityPayload.self, from: URL(string: "https://api.torn.com/user")!, session: mock)

        guard case .success(let payload, let bytes) = result else {
            return XCTFail("Expected activity payload")
        }
        XCTAssertEqual(payload.events?.count, 1)
        XCTAssertEqual(bytes, data.count)
    }

    /// Issue #84: a 200 body that simply omits the row-based selections must report
    /// *absent* (nil) for every field, so `AppState.fetchActivityData`'s `if let`
    /// guards leave the last known events/messages/attacks alone. Reporting `[]`/`0`
    /// here silently wipes the user's event list on any partial response.
    func testActivityBodyWithoutRowSelectionsReportsEveryFieldAsAbsent() async throws {
        let mock = MockNetworkSession()
        mock.mockData = try TornAPIFixtures.toData([:])
        let service = UserSnapshotService(session: mock)

        let result = try await TornAPIClient.loadDecodable(UserActivityPayload.self, from: URL(string: "https://api.torn.com/user")!, session: mock)

        guard case .success(let payload, _) = result else {
            return XCTFail("Expected activity payload")
        }
        XCTAssertNil(payload.events, "A missing \"events\" key must not decode to []")
        XCTAssertNil(payload.recentAttacks, "A missing \"attacks\" key must not decode to []")
    }

    /// The mirror image of the test above: when the keys *are* present but empty, the
    /// endpoint really is saying "zero rows", and that must overwrite stale state.
    func testActivityBodyWithEmptyRowSelectionsReportsZeroRatherThanAbsent() async throws {
        let mock = MockNetworkSession()
        mock.mockData = try TornAPIFixtures.toData([
            "events": [String: Any](),
            "messages": [String: Any](),
            "attacks": [String: Any]()
        ])
        let service = UserSnapshotService(session: mock)

        let result = try await TornAPIClient.loadDecodable(UserActivityPayload.self, from: URL(string: "https://api.torn.com/user")!, session: mock)

        guard case .success(let payload, _) = result else {
            return XCTFail("Expected activity payload")
        }
        XCTAssertEqual(payload.events?.isEmpty, true)
        XCTAssertEqual(payload.recentAttacks?.isEmpty, true)
    }

    func testLoadsUserV2SectionsIndependently() async throws {
        let mock = MockNetworkSession()
        let data = try TornAPIFixtures.toData(
            TornAPIFixtures.userV2Response(
                bounties: [TornAPIFixtures.bountyOnMe()]
            )
        )
        mock.mockData = data
        let service = UserSnapshotService(session: mock)
        let url = URL(string: "https://api.torn.com/v2/user")!

        let result = try await TornAPIClient.loadDecodable(UserV2Payload.self, from: url, session: mock, makeDecoder: UserSnapshotService.makeUserV2Decoder(requested: userV2Selections(url)))

        guard case .success(let payload, let bytes) = result else {
            return XCTFail("Expected v2 payload")
        }
        guard case .replace(let organizedCrime) = payload.organizedCrime,
              case .replace(let bounties) = payload.bounties,
              case .replace = payload.refills,
              case .replace = payload.education else {
            return XCTFail("Expected every requested section to produce an update")
        }
        XCTAssertEqual(organizedCrime?.id, 1_836_033)
        XCTAssertEqual(bounties.count, 1)
        XCTAssertTrue(payload.malformedSelections.isEmpty)
        XCTAssertEqual(bytes, data.count)
    }

    func testUserV2MalformedSectionDoesNotMasqueradeAsEmpty() async throws {
        let mock = MockNetworkSession()
        mock.mockData = try TornAPIFixtures.toData([
            "bounties": [["id": "not-an-integer"]],
            "notifications": ["messages": 2, "events": 3, "awards": 0, "competition": 0],
        ])
        let service = UserSnapshotService(session: mock)
        let url = URL(string: "https://api.torn.com/v2/user?selections=bounties,notifications")!

        let result = try await TornAPIClient.loadDecodable(UserV2Payload.self, from: url, session: mock, makeDecoder: UserSnapshotService.makeUserV2Decoder(requested: userV2Selections(url)))

        guard case .success(let payload, _) = result else {
            return XCTFail("Valid sibling sections should still be publishable")
        }
        guard case .unchanged = payload.bounties,
              case .replace(let notifications) = payload.notifications else {
            return XCTFail("Malformed bounties must preserve last-good while notifications update")
        }
        XCTAssertEqual(notifications.messages, 2)
        XCTAssertEqual(payload.malformedSelections, ["bounties"])
    }

    @MainActor
    func testNestedOrganizedCrimeCode27IsExplicitUnavailableWhileSiblingsUpdate() async throws {
        let mock = MockNetworkSession()
        mock.mockData = try TornAPIFixtures.toData([
            "organizedCrime": ["code": 27, "error": "Must be migrated to organized crimes 2.0."],
            "refills": ["energy": true, "nerve": false, "token": false, "special_count": 0],
            "notifications": ["messages": 4, "events": 1, "awards": 0, "competition": 0]
        ])
        let service = UserSnapshotService(session: mock)
        let url = URL(string: "https://api.torn.com/v2/user?selections=organizedcrime,refills,notifications")!
        let result = try await TornAPIClient.loadDecodable(UserV2Payload.self, from: url, session: mock, makeDecoder: UserSnapshotService.makeUserV2Decoder(requested: userV2Selections(url)))

        guard case .success(let payload, _) = result,
              case .unavailable(let message) = payload.organizedCrime,
              case .replace(let refills) = payload.refills,
              case .replace(let notifications) = payload.notifications else {
            return XCTFail("Code 27 must be a feature state, not malformed JSON")
        }
        XCTAssertEqual(message, "Must be migrated to organized crimes 2.0.")
        XCTAssertTrue(refills.energy)
        XCTAssertEqual(notifications.messages, 4)
        XCTAssertTrue(payload.malformedSelections.isEmpty)

        let state = AppState(session: mock, defaults: .createMockDefaults())
        state.player.organizedCrime = OrganizedCrime2(id: 99, name: "Stale", readyAt: 1)
        state.applyUserV2Payload(payload)
        XCTAssertNil(state.player.organizedCrime)
        XCTAssertEqual(state.player.organizedCrimeUnavailableReason, message)
        XCTAssertEqual(state.player.notificationCounts?.messages, 4)
    }

    func testUserV2ExplicitEmptyArrayClearsLastGoodArray() async throws {
        let mock = MockNetworkSession()
        mock.mockData = try TornAPIFixtures.toData(["bounties": []])
        let service = UserSnapshotService(session: mock)
        let url = URL(string: "https://api.torn.com/v2/user?selections=bounties")!

        let result = try await TornAPIClient.loadDecodable(UserV2Payload.self, from: url, session: mock, makeDecoder: UserSnapshotService.makeUserV2Decoder(requested: userV2Selections(url)))

        guard case .success(let payload, _) = result,
              case .replace(let bounties) = payload.bounties else {
            return XCTFail("An explicit empty array is a real update")
        }
        XCTAssertTrue(bounties.isEmpty)
    }

    func testVirusExplicitNullMeansNotProgramming() async throws {
        let mock = MockNetworkSession()
        mock.mockData = try TornAPIFixtures.toData(["virus": NSNull()])
        let service = UserSnapshotService(session: mock)

        let result = try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com/v2/user/virus")!, session: mock, decode: UserSnapshotService.decodeVirus)

        guard case .success(let virus, _) = result else {
            return XCTFail("Explicit null is Torn's valid idle state")
        }
        XCTAssertNil(virus)
    }

    func testVirusMissingOrMalformedObjectIsRejected() async throws {
        for json: [String: Any] in [[:], ["virus": ["until": "tomorrow"]]] {
            let mock = MockNetworkSession()
            mock.mockData = try TornAPIFixtures.toData(json)
            let service = UserSnapshotService(session: mock)

            let result = try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com/v2/user/virus")!, session: mock, decode: UserSnapshotService.decodeVirus)

            guard case .malformed = result else {
                return XCTFail("Missing/malformed virus must not clear last-good state: \(json)")
            }
        }
    }

    func testReportsTornAPIErrorWithoutDecodingPayload() async throws {
        let mock = MockNetworkSession()
        try mock.setTornAPIError(code: 14, message: "Daily read limit reached")
        let service = UserSnapshotService(session: mock)

        let result = try await TornAPIClient.loadDecodable(UserActivityPayload.self, from: URL(string: "https://api.torn.com/user")!, session: mock)

        guard case .apiError(let error, _) = result else {
            return XCTFail("Expected Torn API error")
        }
        XCTAssertEqual(error.classification, .dailyRowLimit)
    }

    func testParsePropertiesSortsDeterministicallyByPropertyId() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        let data = try TornAPIFixtures.toData([
            "name": "TestPlayer",
            "player_id": 1,
            "bars": [
                "energy": ["current": 10, "maximum": 10],
                "nerve": ["current": 10, "maximum": 10],
                "life": ["current": 10, "maximum": 10],
                "happy": ["current": 10, "maximum": 10]
            ],
            "properties": [
                "100": ["property_id": 100, "property": "Castle", "cost": 500],
                "10": ["property_id": 10, "property": "Shack", "cost": 100],
                "50": ["property_id": 50, "property": "Ranch", "cost": 300]
            ]
        ])

        let result = await service.parseSnapshot(
            data: data,
            requestedSelections: ["basic", "bars", "properties"],
            grantedSelections: nil
        )

        guard case .success(let payload, _) = result, let properties = payload.properties else {
            return XCTFail("Expected properties in payload")
        }
        XCTAssertEqual(properties.map(\.id), [10, 50, 100])
    }

    func testParsePropertiesFallsBackToMapKeyWhenPropertyIdIsMissing() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        let data = try TornAPIFixtures.toData([
            "name": "TestPlayer",
            "player_id": 1,
            "bars": [
                "energy": ["current": 10, "maximum": 10],
                "nerve": ["current": 10, "maximum": 10],
                "life": ["current": 10, "maximum": 10],
                "happy": ["current": 10, "maximum": 10]
            ],
            "properties": [
                "100": ["property": "Castle"],
                "10": ["property": "Shack"]
            ]
        ])

        let result = await service.parseSnapshot(
            data: data,
            requestedSelections: ["basic", "bars", "properties"],
            grantedSelections: nil
        )

        guard case .success(let payload, _) = result, let properties = payload.properties else {
            return XCTFail("Expected properties in payload")
        }
        XCTAssertEqual(properties.map(\.id), [10, 100])
    }

    func testParseStocksSortsDeterministicallyByStockId() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        let data = try TornAPIFixtures.toData([
            "name": "TestPlayer",
            "player_id": 1,
            "bars": [
                "energy": ["current": 10, "maximum": 10],
                "nerve": ["current": 10, "maximum": 10],
                "life": ["current": 10, "maximum": 10],
                "happy": ["current": 10, "maximum": 10]
            ],
            "stocks": [
                "25": ["stock_id": 25, "total_shares": 500],
                "3": ["stock_id": 3, "total_shares": 100],
                "12": ["stock_id": 12, "total_shares": 200]
            ]
        ])

        let result = await service.parseSnapshot(
            data: data,
            requestedSelections: ["basic", "bars", "stocks"],
            grantedSelections: nil
        )

        guard case .success(let payload, _) = result else {
            return XCTFail("Expected stocks in payload")
        }
        XCTAssertEqual(payload.stocks.map(\.stockId), [3, 12, 25])
    }

    func testSinglePassParseSnapshotHandlesErrorsStocksTransactionsAndVaultFallback() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())

        // v1 error envelope
        let v1Err = try TornAPIFixtures.toData(["error": ["code": 2, "error": "Incorrect key"]])
        if case .apiError(let err, _) = await service.parseSnapshot(data: v1Err, requestedSelections: ["basic"], grantedSelections: nil) {
            XCTAssertEqual(err.classification, .permanentKey)
        } else {
            XCTFail("Expected v1 API error")
        }

        // v2 error envelope
        let v2Err = try TornAPIFixtures.toData(["code": 5, "error": "Too many requests"])
        if case .apiError(let err, _) = await service.parseSnapshot(data: v2Err, requestedSelections: ["basic"], grantedSelections: nil) {
            XCTAssertEqual(err.classification, .rateLimit)
        } else {
            XCTFail("Expected v2 API error")
        }

        // Full payload with transactions, vault fallback, rented property and attacks
        let data = try TornAPIFixtures.toData([
            "name": "SinglePass",
            "player_id": 77,
            "money_onhand": 500,
            "money": ["vault": 900],
            "points": 12,
            "donator": 1,
            "cayman_bank": 300,
            "stocks": [
                "10": [
                    "stock_id": 10,
                    "total_shares": 200,
                    "transactions": [
                        "1": ["shares": 100, "bought_price": 50, "time_bought": 1000],
                        "2": ["shares": 100, "bought_price": 60, "time_bought": 2000]
                    ]
                ]
            ],
            "properties": [
                "5": ["property_id": 5, "property": "PI", "cost": 100, "marketprice": 200, "happy": 4500, "rented": ["days_left": 7]]
            ],
            "attacks": [
                "1": ["code": "old", "timestamp_ended": 100],
                "2": ["code": "new", "timestamp_ended": 200]
            ]
        ])
        let res = await service.parseSnapshot(
            data: data,
            requestedSelections: ["basic", "money", "stocks", "properties"],
            grantedSelections: nil
        )
        guard case .success(let payload, _) = res else {
            return XCTFail("Expected parsed snapshot")
        }
        XCTAssertEqual(payload.money.cash, 500)
        XCTAssertEqual(payload.money.vault, 900)
        XCTAssertEqual(payload.money.points, 12)
        XCTAssertEqual(payload.money.tokens, 1)
        XCTAssertEqual(payload.money.cayman, 300)
        XCTAssertEqual(payload.stocks.first?.totalCostBasis, 11_000)
        XCTAssertEqual(payload.properties?.first?.rented, true)
        XCTAssertEqual(payload.properties?.first?.rentDaysLeft, 7)
        XCTAssertEqual(payload.recentAttacks?.map(\.code), ["new", "old"])
    }

    func testDecodeVirusParsesValidPayloadAndRejectsWrongTypes() throws {
        let validJSON: [String: Any] = ["virus": ["item": ["id": 106, "name": "Stealth"], "until": 1_800_000_000]]
        let validData = try TornAPIFixtures.toData(validJSON)
        let decoded = UserSnapshotService.decodeVirus(validData, validJSON)
        XCTAssertEqual(decoded??.itemID, 106)
        XCTAssertEqual(decoded??.name, "Stealth")
        XCTAssertEqual(decoded??.until, 1_800_000_000)

        let badJSON: [String: Any] = ["virus": ["item": ["id": "106", "name": "Stealth"], "until": 1_800_000_000]]
        let badData = try TornAPIFixtures.toData(badJSON)
        XCTAssertNil(UserSnapshotService.decodeVirus(badData, badJSON))
    }

    func testDecodeRacingStatusParsesActiveOpenIdleAndRejectsMalformedPayloads() throws {
        // Active in_progress race preferred over open and finished races, choosing soonest end.
        let activeJSON: [String: Any] = [
            "races": [
                ["id": 1, "title": "Finished Race", "status": "finished", "schedule": ["end": 1_699_999_000]],
                ["id": 2, "title": "Open Race", "status": "open", "schedule": ["start": 1_700_005_000]],
                ["id": 3, "title": "Later Race", "status": "in_progress", "schedule": ["end": 1_700_009_000]],
                ["id": 4, "title": "Mudpit", "status": "in_progress", "schedule": ["end": 1_700_001_800]],
            ],
        ]
        let activeData = try TornAPIFixtures.toData(activeJSON)
        let active = UserSnapshotService.decodeRacingStatus(activeData, activeJSON)
        XCTAssertEqual(active?.activeRace?.id, 4)
        XCTAssertEqual(active?.activeRace?.title, "Mudpit")
        XCTAssertEqual(active?.activeRace?.finishesAt, 1_700_001_800)

        // Open race (no end yet) is active, not idle.
        let openJSON: [String: Any] = [
            "races": [
                ["id": 5, "title": "Waiting", "status": "open", "schedule": ["start": 1_700_002_000, "end": NSNull()]],
            ],
        ]
        let open = UserSnapshotService.decodeRacingStatus(try TornAPIFixtures.toData(openJSON), openJSON)
        XCTAssertEqual(open?.activeRace?.id, 5)
        XCTAssertNil(open?.activeRace?.finishesAt)
        XCTAssertEqual(open?.isIdle, false)

        // Empty array or only finished races => idle.
        let emptyJSON: [String: Any] = ["races": []]
        let empty = UserSnapshotService.decodeRacingStatus(try TornAPIFixtures.toData(emptyJSON), emptyJSON)
        XCTAssertEqual(empty, RacingStatus(activeRace: nil))
        XCTAssertEqual(empty?.isIdle, true)

        let finishedOnlyJSON: [String: Any] = [
            "races": [["id": 6, "title": "Done", "status": "finished", "schedule": ["end": 1_700_000_000]]],
        ]
        let finished = UserSnapshotService.decodeRacingStatus(try TornAPIFixtures.toData(finishedOnlyJSON), finishedOnlyJSON)
        XCTAssertEqual(finished, RacingStatus(activeRace: nil))

        // Missing or malformed contract returns nil to preserve last-good state.
        for bad: [String: Any] in [[:], ["races": "none"], ["races": [["id": "bad", "status": "in_progress"]]]] {
            XCTAssertNil(UserSnapshotService.decodeRacingStatus(try TornAPIFixtures.toData(bad), bad))
        }
    }

    // MARK: - Single-pass Decodable transport (TornAPIClient.loadDecodable & TornRequester)

    private struct AllOptionalProbe: Decodable {
        let name: String?
    }

    private struct OffMainThreadProbe: Decodable {
        let decodedOffMainThread: Bool

        init(from decoder: Decoder) throws {
            _ = try decoder.container(keyedBy: CodingKeys.self)
            decodedOffMainThread = !Thread.isMainThread
        }

        private enum CodingKeys: String, CodingKey {
            case unused
        }
    }

    private final class DecodeCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func increment() {
            lock.lock()
            count += 1
            lock.unlock()
        }

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }

    private static let decodeCounterKey = CodingUserInfoKey(rawValue: "testDecodeCounter")!

    private struct SinglePassProbe: Decodable {
        let id: Int

        private enum CodingKeys: String, CodingKey {
            case id
        }

        init(from decoder: Decoder) throws {
            (decoder.userInfo[UserSnapshotServiceTests.decodeCounterKey] as? DecodeCounter)?.increment()
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(Int.self, forKey: .id)
        }
    }

    func testLoadDecodableClassifiesV1AndV2HTTP200ErrorsForAllOptionalAndLenientModels() async throws {
        let url = URL(string: "https://api.torn.com/v2/user?selections=refills,bounties")!
        let envelopes: [(body: String, expected: TornErrorClass)] = [
            (#"{"error":{"code":2,"error":"Incorrect key"}}"#, .permanentKey),
            (#"{"code":5,"error":"Too many requests"}"#, .rateLimit),
        ]

        for envelope in envelopes {
            let data = Data(envelope.body.utf8)

            let optionalMock = MockNetworkSession(mockData: data)
            let optionalResult = try await TornAPIClient.loadDecodable(AllOptionalProbe.self, from: url, session: optionalMock)
            guard case .apiError(let optionalErr, _) = optionalResult else {
                return XCTFail("All-optional model must not swallow \(envelope.body)")
            }
            XCTAssertEqual(optionalErr.classification, envelope.expected)

            let activityMock = MockNetworkSession(mockData: data)
            let activityResult = try await TornAPIClient.loadDecodable(UserActivityPayload.self, from: url, session: activityMock)
            guard case .apiError(let activityErr, _) = activityResult else {
                return XCTFail("UserActivityPayload must not swallow \(envelope.body)")
            }
            XCTAssertEqual(activityErr.classification, envelope.expected)

            let userV2Mock = MockNetworkSession(mockData: data)
            let userV2Result = try await TornAPIClient.loadDecodable(
                UserV2Payload.self,
                from: url,
                session: userV2Mock,
                makeDecoder: UserSnapshotService.makeUserV2Decoder(requested: ["refills", "bounties"])
            )
            guard case .apiError(let userV2Err, _) = userV2Result else {
                return XCTFail("UserV2Payload must not swallow \(envelope.body)")
            }
            XCTAssertEqual(userV2Err.classification, envelope.expected)
        }
    }

    func testLoadDecodableHandlesNon200EnvelopesEdgeBodiesNonHTTPAndMalformedJSON() async throws {
        let url = URL(string: "https://api.torn.com/v2/user")!

        // Non-200 Torn envelopes
        let errorCases: [(status: Int, body: String, expected: TornErrorClass)] = [
            (401, #"{"error":{"code":2,"error":"Incorrect key"}}"#, .permanentKey),
            (429, #"{"error":{"code":5,"error":"Too many requests"}}"#, .rateLimit),
            (404, #"{"code":33,"error":"No competition"}"#, .notAvailable),
            (403, #"{"error":{"code":16,"error":"Access level of this key is not high enough"}}"#, .insufficientPermissions),
        ]
        for testCase in errorCases {
            let mock = MockNetworkSession()
            mock.setHTTPError(statusCode: testCase.status)
            mock.mockData = Data(testCase.body.utf8)
            let result = try await TornAPIClient.loadDecodable(AllOptionalProbe.self, from: url, session: mock)
            guard case .apiError(let error, let bytes) = result else {
                return XCTFail("HTTP \(testCase.status) with envelope must return .apiError, got \(result)")
            }
            XCTAssertEqual(error.classification, testCase.expected)
            XCTAssertEqual(bytes, testCase.body.utf8.count)
        }

        // Non-200 edge HTML & non-envelope JSON bodies stay .httpError
        let edgeBodies = [
            "<!DOCTYPE html><html><title>Just a moment...</title></html>",
            #"{"error":"Forbidden"}"#,
            #"{"code":"2","error":"Incorrect key"}"#,
            #"{"code":true,"error":"x"}"#,
            "",
        ]
        for body in edgeBodies {
            let mock = MockNetworkSession()
            mock.setHTTPError(statusCode: 403)
            mock.mockData = Data(body.utf8)
            let result = try await TornAPIClient.loadDecodable(AllOptionalProbe.self, from: url, session: mock)
            guard case .httpError(403, _) = result else {
                return XCTFail("Edge body \(body.prefix(30)) must stay .httpError(403), got \(result)")
            }
        }

        // Non-HTTP response
        let nonHTTP = MockNetworkSession(
            mockData: Data("{}".utf8),
            mockResponse: URLResponse(url: url, mimeType: nil, expectedContentLength: 2, textEncodingName: nil)
        )
        guard case .httpError(0, 2) = try await TornAPIClient.loadDecodable(AllOptionalProbe.self, from: url, session: nonHTTP) else {
            return XCTFail("Non-HTTP response must return .httpError(0)")
        }

        // Malformed JSON and non-object JSON
        for badBody in ["broken", "[1,2,3]"] {
            let malformedMock = MockNetworkSession(mockData: Data(badBody.utf8))
            let result = try await TornAPIClient.loadDecodable(AllOptionalProbe.self, from: url, session: malformedMock)
            guard case .malformed(let bytes) = result else {
                return XCTFail("Expected .malformed for \(badBody), got \(result)")
            }
            XCTAssertEqual(bytes, badBody.utf8.count)
        }
    }

    func testLoadDecodableRespectsTaskCancellation() async {
        let mock = MockNetworkSession(mockData: Data(#"{"name":"Ok"}"#.utf8))
        let url = URL(string: "https://api.torn.com/v2/user")!
        let task = Task {
            try await TornAPIClient.loadDecodable(AllOptionalProbe.self, from: url, session: mock)
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError for cancelled loadDecodable task")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    @MainActor
    func testLoadDecodableDecodesOutsideMainThread() async throws {
        let mock = MockNetworkSession(mockData: Data("{}".utf8))
        let result = try await TornAPIClient.loadDecodable(
            OffMainThreadProbe.self,
            from: URL(string: "https://api.torn.com/v2/user")!,
            session: mock
        )
        guard case .success(let probe, let bytes) = result else {
            return XCTFail("Expected decoded probe")
        }
        XCTAssertTrue(probe.decodedOffMainThread)
        XCTAssertEqual(bytes, 2)
    }

    func testUserActivityPayloadSinglePassDecodesEventsNilNullEmptyAndSortedAttacks() async throws {
        let url = URL(string: "https://api.torn.com/user")!

        // Missing events & attacks -> both nil
        let missingMock = MockNetworkSession(mockData: Data("{}".utf8))
        guard case .success(let missing, _) = try await TornAPIClient.loadDecodable(UserActivityPayload.self, from: url, session: missingMock) else {
            return XCTFail("Expected success for empty object")
        }
        XCTAssertNil(missing.events)
        XCTAssertNil(missing.recentAttacks)

        // Explicit null events & attacks -> both nil
        let nullMock = MockNetworkSession(mockData: Data(#"{"events":null,"attacks":null}"#.utf8))
        guard case .success(let explicitNull, _) = try await TornAPIClient.loadDecodable(UserActivityPayload.self, from: url, session: nullMock) else {
            return XCTFail("Expected success for explicit nulls")
        }
        XCTAssertNil(explicitNull.events)
        XCTAssertNil(explicitNull.recentAttacks)

        // Empty objects -> empty arrays (distinct from nil)
        let emptyMock = MockNetworkSession(mockData: Data(#"{"events":{},"attacks":{}}"#.utf8))
        guard case .success(let empty, _) = try await TornAPIClient.loadDecodable(UserActivityPayload.self, from: url, session: emptyMock) else {
            return XCTFail("Expected success for empty objects")
        }
        XCTAssertEqual(empty.events?.isEmpty, true)
        XCTAssertEqual(empty.recentAttacks?.isEmpty, true)

        // Populated events (preserves apiID & descending timestamp) & attacks (sorted by timestampEnded)
        let richData = try TornAPIFixtures.toData([
            "events": [
                "100": ["timestamp": 1_700_000_100, "event": "Older event", "seen": 1],
                "200": ["timestamp": 1_700_000_200, "event": "Newer event", "seen": 0],
            ],
            "attacks": [
                "1": ["code": "atk-old", "timestamp_started": 90, "timestamp_ended": 100, "attacker_id": 1, "defender_id": 2, "result": "Attacked", "respect": 2.5],
                "2": ["code": "atk-new", "timestamp_started": 190, "timestamp_ended": 200, "attacker_id": 2, "defender_id": 1, "result": "Mugged", "respect": 1.25],
                "3": ["timestamp_ended": 300], // missing code -> skipped
            ],
        ])
        let richMock = MockNetworkSession(mockData: richData)
        guard case .success(let rich, let bytes) = try await TornAPIClient.loadDecodable(UserActivityPayload.self, from: url, session: richMock) else {
            return XCTFail("Expected success for populated activity payload")
        }
        XCTAssertEqual(bytes, richData.count)
        XCTAssertEqual(rich.events?.map(\.id), ["200", "100"])
        XCTAssertEqual(rich.recentAttacks?.map(\.code), ["atk-new", "atk-old"])
    }

    func testLoadDecodableParsesPayloadInSinglePassAndDecodesUserV2AndCompanionModels() async throws {
        // Verify single-pass decoding invokes makeDecoder and Value.init(from:) exactly once on 200,
        // and never invokes Value.init(from:) on an error envelope.
        let decoderCount = DecodeCounter()
        let valueCount = DecodeCounter()
        let url = URL(string: "https://api.torn.com/v2/user")!
        let makeDecoder: @Sendable () -> JSONDecoder = {
            decoderCount.increment()
            let decoder = JSONDecoder()
            decoder.userInfo[UserSnapshotServiceTests.decodeCounterKey] = valueCount
            return decoder
        }

        let okMock = MockNetworkSession(mockData: Data(#"{"id":42}"#.utf8))
        guard case .success(let probe, _) = try await TornAPIClient.loadDecodable(
            SinglePassProbe.self, from: url, session: okMock, makeDecoder: makeDecoder
        ) else {
            return XCTFail("Expected probe decode success")
        }
        XCTAssertEqual(probe.id, 42)
        XCTAssertEqual(decoderCount.value, 1, "loadDecodable must construct one JSONDecoder per HTTP 200")
        XCTAssertEqual(valueCount.value, 1, "loadDecodable must decode Value in a single pass")

        let errMock = MockNetworkSession(mockData: Data(#"{"code":5,"error":"Too many requests"}"#.utf8))
        guard case .apiError(let err, _) = try await TornAPIClient.loadDecodable(
            SinglePassProbe.self, from: url, session: errMock, makeDecoder: makeDecoder
        ) else {
            return XCTFail("Expected .apiError on error envelope")
        }
        XCTAssertEqual(err.classification, .rateLimit)
        XCTAssertEqual(valueCount.value, 1, "Value.init(from:) must not run on error envelopes")

        // Verify UserSnapshotService.makeUserV2Decoder through loadDecodable
        let v2Data = try TornAPIFixtures.toData(TornAPIFixtures.userV2Response(bounties: [TornAPIFixtures.bountyOnMe()]))
        let v2Mock = MockNetworkSession(mockData: v2Data)
        let v2URL = URL(string: "https://api.torn.com/v2/user")!
        let v2Result = try await TornAPIClient.loadDecodable(
            UserV2Payload.self,
            from: v2URL,
            session: v2Mock,
            makeDecoder: UserSnapshotService.makeUserV2Decoder(requested: userV2Selections(v2URL))
        )
        guard case .success(let v2Payload, _) = v2Result,
              case .replace(let bounties) = v2Payload.bounties else {
            return XCTFail("Expected UserV2Payload via loadDecodable")
        }
        XCTAssertEqual(bounties.count, 1)

        // Verify CompanionStore model through loadDecodable
        let tradesData = Data(#"{"trades":[{"id":77,"user":{"id":1,"name":"Alice"},"trader":{"id":2,"name":"Bob"},"description":"Xanax","completed_at":null,"expires_at":1700001000,"modified_at":1700000500}]}"#.utf8)
        let tradesMock = MockNetworkSession(mockData: tradesData)
        let tradesResult = try await TornAPIClient.loadDecodable(
            TradesResponse.self,
            from: URL(string: "https://api.torn.com/v2/user/trades")!,
            session: tradesMock
        )
        guard case .success(let trades, _) = tradesResult else {
            return XCTFail("Expected TradesResponse via loadDecodable")
        }
        XCTAssertEqual(trades.trades.map(\.id), [77])
    }

    private final class TestAPIKeyStore: APIKeyStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?

        init(_ value: String? = nil) {
            self.value = value
        }

        func get() -> String? {
            lock.withLock { value }
        }

        @discardableResult func set(_ value: String) -> Bool {
            lock.withLock {
                self.value = value.isEmpty ? nil : value
            }
            return true
        }
    }

    @MainActor
    func testTornRequesterFetchDecodableAndSendDecodablePreserveGatingAndErrors() async {
        let defaults = UserDefaults.createMockDefaults()
        let account = AccountSessionStore(defaults: defaults, credentialStore: TestAPIKeyStore("test-key-123456"), hydrateSynchronously: true)
        let mock = MockNetworkSession(mockData: Data(#"{"trades":[{"id":9,"user":{"id":1,"name":"A"},"trader":{"id":2,"name":"B"},"description":"Test","completed_at":null,"expires_at":100,"modified_at":50}]}"#.utf8))
        let requester = TornRequester(session: mock, time: SystemTimeSource(), account: account)

        // Loaded via fetchDecodable
        let loaded = await requester.fetchDecodable("user.trades", as: TradesResponse.self)
        XCTAssertEqual(loaded.value?.trades.map(\.id), [9])

        // API error via sendDecodable
        mock.mockData = Data(#"{"code":5,"error":"Too many requests"}"#.utf8)
        guard let prepared = requester.prepare("key.info") else {
            return XCTFail("Expected prepared key.info request")
        }
        let failed = await requester.sendDecodable(prepared, as: TornKeyInfo.Response.self)
        guard case .failed(.api(let apiError)) = failed else {
            return XCTFail("Expected .failed(.api) from sendDecodable, got \(failed)")
        }
        XCTAssertEqual(apiError.classification, .rateLimit)

        // Skipped when account has no key
        _ = await account.updateAPIKey("")
        let skipped = await requester.fetchDecodable("user.trades", as: TradesResponse.self)
        guard case .skipped = skipped else {
            return XCTFail("Expected .skipped when key is empty, got \(skipped)")
        }

        // Cancelled task returns .superseded
        _ = await account.updateAPIKey("test-key-123456")
        let cancelledTask = Task { @MainActor in
            await requester.fetchDecodable("user.trades", as: TradesResponse.self)
        }
        cancelledTask.cancel()
        let superseded = await cancelledTask.value
        guard case .superseded = superseded else {
            return XCTFail("Expected .superseded on cancelled fetchDecodable, got \(superseded)")
        }
    }

    // MARK: - Single-pass vs double-pass decode benchmarks

    private static func makeLargeBenchmarkFixtures() throws -> (userV2: Data, activity: Data, stocksV2: Data) {
        let bounties = (1...60).map { idx -> [String: Any] in
            var bounty = TornAPIFixtures.bountyOnMe()
            bounty["id"] = idx
            bounty["reward"] = idx * 100_000
            return bounty
        }
        let userV2 = try TornAPIFixtures.toData(TornAPIFixtures.userV2Response(bounties: bounties))

        var events: [String: Any] = [:]
        var attacks: [String: Any] = [:]
        for idx in 1...100 {
            events["\(idx)"] = [
                "timestamp": 1_700_000_000 + idx,
                "event": "Player\(idx) attacked you and lost.",
                "seen": idx % 2,
            ]
            attacks["\(idx)"] = [
                "code": "atk-\(idx)",
                "timestamp_started": 1_700_000_000 + idx,
                "timestamp_ended": 1_700_000_010 + idx,
                "attacker_id": idx,
                "attacker_name": "Attacker\(idx)",
                "defender_id": 999,
                "defender_name": "Defender",
                "result": "Attacked",
                "respect": 2.15,
            ]
        }
        let activity = try TornAPIFixtures.toData(["events": events, "attacks": attacks])

        let stocks = (1...40).map { idx -> [String: Any] in
            [
                "id": idx,
                "name": "Torn Stock \(idx)",
                "acronym": "TS\(idx)",
                "market": ["price": Double(idx) * 123.45],
                "bonus": [
                    "passive": idx % 2 == 0,
                    "frequency": 7,
                    "requirement": idx * 100_000,
                    "description": "Bonus description for stock \(idx)",
                ],
            ]
        }
        let stocksV2 = try TornAPIFixtures.toData(["stocks": stocks])

        return (userV2, activity, stocksV2)
    }

    func testBenchmarkDoublePassLoadJSONWithJSONDecoder() throws {
        let fixtures = try Self.makeLargeBenchmarkFixtures()
        let v2URL = URL(string: "https://api.torn.com/v2/user")!
        let activityURL = URL(string: "https://api.torn.com/user")!
        let stocksURL = URL(string: "https://api.torn.com/v2/torn/stocks")!
        let makeV2Decoder = UserSnapshotService.makeUserV2Decoder(requested: userV2Selections(v2URL))

        let v2Session = MockNetworkSession(mockData: fixtures.userV2)
        let activitySession = MockNetworkSession(mockData: fixtures.activity)
        let stocksSession = MockNetworkSession(mockData: fixtures.stocksV2)

        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()]) {
            let semaphore = DispatchSemaphore(value: 0)
            Task.detached {
                for _ in 0..<500 {
                    _ = try? await TornAPIClient.loadJSON(from: v2URL, session: v2Session) { data, _ in
                        try? makeV2Decoder().decode(UserV2Payload.self, from: data)
                    }
                    _ = try? await TornAPIClient.loadJSON(from: activityURL, session: activitySession) { data, _ in
                        try? JSONDecoder().decode(UserActivityPayload.self, from: data)
                    }
                    _ = try? await TornAPIClient.loadJSON(from: stocksURL, session: stocksSession) { data, _ in
                        try? JSONDecoder().decode(StockReferencesResponse.self, from: data)
                    }
                }
                semaphore.signal()
            }
            semaphore.wait()
        }
    }

    func testBenchmarkSinglePassLoadDecodable() throws {
        let fixtures = try Self.makeLargeBenchmarkFixtures()
        let v2URL = URL(string: "https://api.torn.com/v2/user")!
        let activityURL = URL(string: "https://api.torn.com/user")!
        let stocksURL = URL(string: "https://api.torn.com/v2/torn/stocks")!
        let makeV2Decoder = UserSnapshotService.makeUserV2Decoder(requested: userV2Selections(v2URL))

        let v2Session = MockNetworkSession(mockData: fixtures.userV2)
        let activitySession = MockNetworkSession(mockData: fixtures.activity)
        let stocksSession = MockNetworkSession(mockData: fixtures.stocksV2)

        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()]) {
            let semaphore = DispatchSemaphore(value: 0)
            Task.detached {
                for _ in 0..<500 {
                    _ = try? await TornAPIClient.loadDecodable(
                        UserV2Payload.self, from: v2URL, session: v2Session, makeDecoder: makeV2Decoder
                    )
                    _ = try? await TornAPIClient.loadDecodable(
                        UserActivityPayload.self, from: activityURL, session: activitySession
                    )
                    _ = try? await TornAPIClient.loadDecodable(
                        StockReferencesResponse.self, from: stocksURL, session: stocksSession
                    )
                }
                semaphore.signal()
            }
            semaphore.wait()
        }
    }

    // MARK: - user.slow decoding & payload-split measurements

    func testUserSlowPayloadDecodesAllSectionsAndPreservesMissingOrMalformedSections() async throws {
        let url = URL(string: "https://api.torn.com/user/?selections=profile,battlestats,properties,stocks")!

        // 1. Full user.slow response decodes job, battleStats, sorted properties, and sorted stocks.
        let fullData = try TornAPIFixtures.toData([
            "job": [
                "job": "Employee",
                "position": "Analyst",
                "company_id": 4321,
                "company_name": "Acme Corp",
                "company_type": 35,
                "rating": 8,
            ],
            "strength": 100_000,
            "defense": 200_000,
            "speed": 300_000,
            "dexterity": 400_000,
            "properties": [
                "20": ["property_id": 20, "property": "Castle", "status": "Owned by them", "cost": 500, "marketprice": 700, "happy": 2500],
                "10": ["property_id": 10, "property": "Private Island", "status": "Rented from Bob", "cost": 0, "marketprice": 1_000, "happy": 4525, "rented": ["days_left": 3]],
            ],
            "stocks": [
                "25": ["stock_id": 25, "total_shares": 500],
                "3": ["stock_id": 3, "total_shares": 100, "transactions": ["1": ["shares": 100, "bought_price": 50, "time_bought": 1000]]],
            ],
        ])
        let fullMock = MockNetworkSession(mockData: fullData)
        guard case .success(let full, let bytes) = try await TornAPIClient.loadDecodable(UserSlowPayload.self, from: url, session: fullMock) else {
            return XCTFail("Expected decoded UserSlowPayload")
        }
        XCTAssertEqual(bytes, fullData.count)
        XCTAssertEqual(full.job?.companyId, 4321)
        XCTAssertEqual(full.job?.displayCompanyName, "Acme Corp")
        XCTAssertEqual(full.job?.displayPosition, "Analyst")
        XCTAssertEqual(full.battleStats, BattleStats(strength: 100_000, defense: 200_000, speed: 300_000, dexterity: 400_000))
        XCTAssertEqual(full.properties?.map(\.id), [10, 20])
        XCTAssertEqual(full.properties?.first?.rentDaysLeft, 3)
        XCTAssertEqual(full.stocks?.map(\.stockId), [3, 25])
        XCTAssertEqual(full.stocks?.first?.totalCostBasis, 5_000)

        // 2. Partial response (e.g. narrowed to profile only) leaves absent sections nil.
        let partialData = try TornAPIFixtures.toData([
            "job": ["job": "None", "position": "None", "company_id": 0],
        ])
        let partialMock = MockNetworkSession(mockData: partialData)
        guard case .success(let partial, _) = try await TornAPIClient.loadDecodable(UserSlowPayload.self, from: url, session: partialMock) else {
            return XCTFail("Expected partial UserSlowPayload")
        }
        XCTAssertNotNil(partial.job)
        XCTAssertEqual(partial.job?.isEmployed, false)
        XCTAssertNil(partial.battleStats)
        XCTAssertNil(partial.properties)
        XCTAssertNil(partial.stocks)

        // 3. Explicit nulls and malformed sections decode to nil so prior state is preserved.
        let malformedData = try TornAPIFixtures.toData([
            "job": ["unexpected"],
            "strength": "bad",
            "properties": NSNull(),
            "stocks": ["1": "not-an-object"],
        ])
        let malformedMock = MockNetworkSession(mockData: malformedData)
        guard case .success(let malformed, _) = try await TornAPIClient.loadDecodable(UserSlowPayload.self, from: url, session: malformedMock) else {
            return XCTFail("Expected lenient UserSlowPayload with nil sections")
        }
        XCTAssertNil(malformed.job)
        XCTAssertNil(malformed.battleStats)
        XCTAssertNil(malformed.properties)
        XCTAssertNil(malformed.stocks)

        // 4. Explicit empty objects `{}` clear properties and stocks cleanly.
        let emptyAssetsMock = MockNetworkSession(mockData: Data(#"{"properties":{},"stocks":{}}"#.utf8))
        guard case .success(let emptyAssets, _) = try await TornAPIClient.loadDecodable(UserSlowPayload.self, from: url, session: emptyAssetsMock) else {
            return XCTFail("Expected empty-asset UserSlowPayload")
        }
        XCTAssertNil(emptyAssets.job)
        XCTAssertNil(emptyAssets.battleStats)
        XCTAssertEqual(emptyAssets.properties, [])
        XCTAssertEqual(emptyAssets.stocks, [])
    }

    func testUserFastOmitSlowSelectionsLeavesHasBattleStatsAndHasStocksFalse() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        let fastOnlyData = try TornAPIFixtures.toData([
            "name": "FastOnly",
            "player_id": 42,
            "server_time": 1_700_000_000,
            "energy": ["current": 100, "maximum": 150],
            "nerve": ["current": 50, "maximum": 60],
            "life": ["current": 5000, "maximum": 5000],
            "happy": ["current": 4000, "maximum": 5000],
            "cooldowns": ["drug": 0, "medical": 0, "booster": 0],
            "travel": ["destination": "Torn", "timestamp": 0, "departed": 0, "time_left": 0],
            "money_onhand": 250_000,
            "points": 15,
            "icons": ["icon1": "Online"],
        ])

        let result = await service.parseSnapshot(
            data: fastOnlyData,
            requestedSelections: TornEndpointRegistry.endpoint(id: "user.fast")?.selections ?? [],
            grantedSelections: nil
        )
        guard case .success(let payload, _) = result else {
            return XCTFail("Expected fast-only snapshot payload")
        }
        XCTAssertEqual(payload.snapshot.name, "FastOnly")
        XCTAssertEqual(payload.money.cash, 250_000)
        XCTAssertFalse(payload.hasBattleStats)
        XCTAssertFalse(payload.hasStocks)
        XCTAssertNil(payload.properties)
        XCTAssertNil(payload.snapshot.job)
    }

    /// Deterministic before-vs-after measurement of `user.fast` response bytes, decode
    /// duration, and daily slow-selection decode count after splitting `user.slow`.
    func testUserSlowSplitReducesFastPayloadBytesDecodeDurationAndDailySlowDecodes() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        let fastOnlyJSON: [String: Any] = [
            "name": "BenchPlayer",
            "player_id": 42,
            "server_time": 1_700_000_000,
            "energy": ["current": 100, "maximum": 150, "increment": 5, "interval": 300, "ticktime": 60, "fulltime": 600],
            "nerve": ["current": 50, "maximum": 60, "increment": 1, "interval": 300, "ticktime": 120, "fulltime": 1800],
            "life": ["current": 7500, "maximum": 7500, "increment": 100, "interval": 300, "ticktime": 0, "fulltime": 0],
            "happy": ["current": 5000, "maximum": 10000, "increment": 50, "interval": 300, "ticktime": 100, "fulltime": 30000],
            "cooldowns": ["drug": 0, "medical": 0, "booster": 0],
            "travel": ["destination": "Torn", "timestamp": 0, "departed": 0, "time_left": 0],
            "status": ["description": "Okay", "details": "", "state": "Okay", "until": 0],
            "money_onhand": 1_250_000,
            "vault_amount": 5_000_000,
            "points": 50,
            "cayman_bank": 10_000_000,
            "icons": ["icon1": "Online", "icon3": "Donator"],
        ]

        var combinedJSON = fastOnlyJSON
        combinedJSON["job"] = [
            "job": "Employee", "position": "Director", "company_id": 4321,
            "company_name": "Bench Corp", "company_type": 35, "rating": 10,
        ]
        combinedJSON["strength"] = 500_000_000
        combinedJSON["defense"] = 450_000_000
        combinedJSON["speed"] = 480_000_000
        combinedJSON["dexterity"] = 470_000_000
        combinedJSON["properties"] = Dictionary(
            uniqueKeysWithValues: (1...12).map { id in
                (
                    String(id),
                    [
                        "property_id": id,
                        "property": "Private Island",
                        "status": "Owned by them",
                        "cost": 500_000_000,
                        "marketprice": 1_050_000_000,
                        "happy": 4525,
                        "rented": ["days_left": id],
                    ] as [String: Any]
                )
            }
        )
        combinedJSON["stocks"] = Dictionary(
            uniqueKeysWithValues: (1...24).map { stockID in
                let transactions = Dictionary(
                    uniqueKeysWithValues: (1...6).map { tx in
                        (String(tx), ["shares": 10_000 * tx, "bought_price": 150 + tx, "time_bought": 1_700_000_000 + tx * 100])
                    }
                )
                return (
                    String(stockID),
                    ["stock_id": stockID, "total_shares": 210_000, "transactions": transactions] as [String: Any]
                )
            }
        )

        let combinedData = try TornAPIFixtures.toData(combinedJSON)
        let fastOnlyData = try TornAPIFixtures.toData(fastOnlyJSON)

        // 1. Payload size drops substantially when slow selections move to user.slow.
        XCTAssertLessThan(fastOnlyData.count, combinedData.count / 4)

        // 2. Decode duration per fast tick drops.
        let iterations = 50
        let legacySelections = ["basic", "bars", "cooldowns", "travel", "profile", "money", "battlestats", "properties", "stocks", "icons"]
        let fastSelections = TornEndpointRegistry.endpoint(id: "user.fast")?.selections ?? []

        let combinedStart = ContinuousClock.now
        for _ in 0..<iterations {
            _ = await service.parseSnapshot(data: combinedData, requestedSelections: legacySelections, grantedSelections: nil)
        }
        let combinedDuration = combinedStart.duration(to: .now)

        let fastStart = ContinuousClock.now
        for _ in 0..<iterations {
            _ = await service.parseSnapshot(data: fastOnlyData, requestedSelections: fastSelections, grantedSelections: nil)
        }
        let fastDuration = fastStart.duration(to: .now)
        XCTAssertLessThan(fastDuration, combinedDuration)

        // 3. Daily slow-selection decode count drops from 2,880-5,760/day to at most 288/day.
        let slowInterval = try XCTUnwrap(TornEndpointRegistry.endpoint(id: "user.slow")?.minimumInterval)
        let dailySlowDecodes = Int(86_400 / slowInterval)
        XCTAssertLessThanOrEqual(dailySlowDecodes, 288)
        XCTAssertLessThan(dailySlowDecodes, 86_400 / 30)
    }
}
