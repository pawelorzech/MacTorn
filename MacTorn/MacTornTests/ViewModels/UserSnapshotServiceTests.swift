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
            guard case .httpError(let activity, _) = try await TornAPIClient.loadJSON(from: url, session: mock, decode: UserSnapshotService.decodeActivity),
                  case .httpError(let user, _) = try await TornAPIClient.loadJSON(from: url, session: mock, decode: UserSnapshotService.decodeUserV2(requested: userV2Selections(url))),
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

        let result = try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com/user")!, session: mock, decode: UserSnapshotService.decodeActivity)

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

        let result = try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com/user")!, session: mock, decode: UserSnapshotService.decodeActivity)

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

        let result = try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com/user")!, session: mock, decode: UserSnapshotService.decodeActivity)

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

        let result = try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com/v2/user")!, session: mock, decode: UserSnapshotService.decodeUserV2(requested: userV2Selections(URL(string: "https://api.torn.com/v2/user")!)))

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

        let result = try await TornAPIClient.loadJSON(from: url, session: mock, decode: UserSnapshotService.decodeUserV2(requested: userV2Selections(url)))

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
        let result = try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com/v2/user?selections=organizedcrime,refills,notifications")!, session: mock, decode: UserSnapshotService.decodeUserV2(requested: userV2Selections(URL(string: "https://api.torn.com/v2/user?selections=organizedcrime,refills,notifications")!)))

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

        let result = try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com/v2/user?selections=bounties")!, session: mock, decode: UserSnapshotService.decodeUserV2(requested: userV2Selections(URL(string: "https://api.torn.com/v2/user?selections=bounties")!)))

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

        let result = try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com/user")!, session: mock, decode: UserSnapshotService.decodeActivity)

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
}
