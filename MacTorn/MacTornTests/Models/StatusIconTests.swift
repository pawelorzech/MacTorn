import XCTest
@testable import MacTorn

final class StatusIconTests: XCTestCase {

    // MARK: - TornEndpoint Capability Filtering

    func testUserFastIncludesIconsWhenGrantedAndOmitsWhenRestricted() throws {
        let fast = try XCTUnwrap(TornEndpointRegistry.endpoint(id: "user.fast"))
        XCTAssertTrue(fast.selections.contains("icons"))

        let fullURL = try XCTUnwrap(fast.url(key: "valid_key", granted: Set(fast.selections)))
        let fullSelections = try XCTUnwrap(
            URLComponents(url: fullURL, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "selections" })?.value
        ).split(separator: ",").map(String.init)
        XCTAssertTrue(fullSelections.contains("icons"))

        let restrictedGranted = Set(fast.selections.filter { $0 != "icons" })
        let restrictedURL = try XCTUnwrap(fast.url(key: "valid_key", granted: restrictedGranted))
        let restrictedSelections = try XCTUnwrap(
            URLComponents(url: restrictedURL, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "selections" })?.value
        ).split(separator: ",").map(String.init)
        XCTAssertFalse(restrictedSelections.contains("icons"))
        XCTAssertTrue(restrictedSelections.contains("bars"))
    }

    // MARK: - TornResponse Decoding & Equality

    func testTornResponseDecodesIconsWhenPresentEmptyOrAbsent() throws {
        let presentData = Data(#"""
        {
            "name": "Chedburn",
            "player_id": 1,
            "icons": {
                "icon58": "Drug Addiction - Moderately addicted (-4% to battle stats)",
                "icon68": "Reading Book - Ugly Energy (12 days left)"
            }
        }
        """#.utf8)
        let present = try JSONDecoder().decode(TornResponse.self, from: presentData)
        XCTAssertEqual(
            present.icons,
            [
                "icon58": "Drug Addiction - Moderately addicted (-4% to battle stats)",
                "icon68": "Reading Book - Ugly Energy (12 days left)",
            ]
        )

        let emptyData = Data(#"{"name": "Chedburn", "icons": {}}"#.utf8)
        let empty = try JSONDecoder().decode(TornResponse.self, from: emptyData)
        XCTAssertEqual(empty.icons, [:])

        let absentData = Data(#"{"name": "Chedburn"}"#.utf8)
        let absent = try JSONDecoder().decode(TornResponse.self, from: absentData)
        XCTAssertNil(absent.icons)

        let nullData = Data(#"{"name": "Chedburn", "icons": null}"#.utf8)
        let nullIcons = try JSONDecoder().decode(TornResponse.self, from: nullData)
        XCTAssertNil(nullIcons.icons)
    }

    func testMalformedIconsPayloadDropsIconsAndKeepsTheSnapshot() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        for shape in [#""not-an-object""#, "[]", #"{"icon3": 7}"#] {
            let data = Data(#"{"name": "Chedburn", "icons": \#(shape)}"#.utf8)
            let result = await service.parseSnapshot(
                data: data,
                requestedSelections: ["basic", "icons"],
                grantedSelections: ["basic", "icons"]
            )
            guard case .success(let payload, _) = result else {
                return XCTFail("Expected .success for icons \(shape), got \(result)")
            }
            XCTAssertEqual(payload.snapshot.name, "Chedburn")
            XCTAssertNil(payload.snapshot.icons)
        }
    }

    func testUserSnapshotContractAcceptsIconsOnlyWhenGranted() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        let iconsOnlyData = Data(#"{"icons": {"icon3": "Donator"}}"#.utf8)
        let result = await service.parseSnapshot(
            data: iconsOnlyData,
            requestedSelections: ["basic", "bars", "icons"],
            grantedSelections: ["icons"]
        )
        guard case .success(let payload, _) = result else {
            return XCTFail("Expected .success for icons-only snapshot, got \(result)")
        }
        XCTAssertEqual(payload.snapshot.icons, ["icon3": "Donator"])
    }

    func testEqualsIgnoringTimestampsComparesIcons() {
        let base = TornResponse(
            name: "Tester", playerId: 1, energy: nil, nerve: nil, life: nil, happy: nil,
            cooldowns: nil, travel: nil, status: nil, events: nil,
            icons: ["icon58": "Drug Addiction"],
            serverTimestamp: 1_700_000_000, legacyTimestamp: nil
        )
        let sameWithNewTimestamp = TornResponse(
            name: "Tester", playerId: 1, energy: nil, nerve: nil, life: nil, happy: nil,
            cooldowns: nil, travel: nil, status: nil, events: nil,
            icons: ["icon58": "Drug Addiction"],
            serverTimestamp: 1_700_000_030, legacyTimestamp: nil
        )
        let changedIcons = TornResponse(
            name: "Tester", playerId: 1, energy: nil, nerve: nil, life: nil, happy: nil,
            cooldowns: nil, travel: nil, status: nil, events: nil,
            icons: ["icon59": "Drug Addiction - Heavily addicted"],
            serverTimestamp: 1_700_000_000, legacyTimestamp: nil
        )
        XCTAssertTrue(base.equalsIgnoringTimestamps(sameWithNewTimestamp))
        XCTAssertFalse(base.equalsIgnoringTimestamps(changedIcons))
    }

    // MARK: - Catalog Mapping & Unknown Fallback

    func testCatalogMapsKeyTornStatusIcons() {
        for id in 57...61 {
            let def = StatusIconCatalog.definition(for: "icon\(id)")
            XCTAssertEqual(def.tone, .alert, "icon\(id) addiction must be .alert")
            XCTAssertEqual(def.category, .health)
            XCTAssertEqual(def.destination, TornLink.travelAgency)
            XCTAssertEqual(def.systemImage, "syringe.fill")
        }

        for id in 63...67 {
            let def = StatusIconCatalog.definition(for: "icon\(id)")
            XCTAssertEqual(def.tone, .alert, "icon\(id) radiation must be .alert")
            XCTAssertEqual(def.category, .health)
            XCTAssertEqual(def.destination, TornLink.items)
        }

        let book = StatusIconCatalog.definition(for: "icon68")
        XCTAssertEqual(book.tone, .counting)
        XCTAssertEqual(book.category, .activities)
        XCTAssertEqual(book.destination, TornLink.items)
        XCTAssertEqual(book.systemImage, "book.fill")

        for id in 78...80 {
            let def = StatusIconCatalog.definition(for: "icon\(id)")
            XCTAssertEqual(def.tone, .alert, "icon\(id) upkeep must be .alert")
            XCTAssertEqual(def.category, .financial)
            XCTAssertEqual(def.destination, TornLink.properties)
        }

        let dividend = StatusIconCatalog.definition(for: "icon84")
        XCTAssertEqual(dividend.tone, .ready)
        XCTAssertEqual(dividend.category, .financial)
        XCTAssertEqual(dividend.destination, TornLink.stocks)

        for id in 31...33 {
            let def = StatusIconCatalog.definition(for: "icon\(id)")
            XCTAssertEqual(def.tone, .alert, "icon\(id) financial warning must be .alert")
            XCTAssertEqual(def.category, .financial)
        }

        for id in 75...76 {
            let def = StatusIconCatalog.definition(for: "icon\(id)")
            XCTAssertEqual(def.tone, .alert, "icon\(id) war must be .alert")
            XCTAssertEqual(def.destination, TornLink.factionWars)
        }
    }

    func testUnknownFutureIconFallsBackToNeutralSymbolAndHomeLink() {
        let def = StatusIconCatalog.definition(for: "icon999")
        XCTAssertEqual(def, StatusIconCatalog.fallback)
        XCTAssertEqual(def.tone, .idle)
        XCTAssertEqual(def.category, .other)
        XCTAssertEqual(def.destination, TornLink.home)
        XCTAssertEqual(def.systemImage, "info.circle")

        let resolved = StatusIconCatalog.resolve(icons: ["icon999": "Future Event - Active"])
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(resolved[0].description, "Future Event - Active")
        XCTAssertEqual(resolved[0].destination, TornLink.home)
        XCTAssertEqual(resolved[0].tone, .idle)
    }

    // MARK: - Urgency Sorting & Category Filtering

    func testResolveSortsByUrgencyThenNumericKey() {
        let icons: [String: String] = [
            "icon6": "Male",                                    // .idle
            "icon84": "Dividend Ready - Collect now",           // .ready
            "icon68": "Reading Book - Ugly Energy",             // .counting
            "icon78": "Upkeep Due - Private Island",            // .alert (78)
            "icon58": "Drug Addiction - Moderately addicted",   // .alert (58)
            "icon63": "Radiation Poisoning",                    // .alert (63)
            "icon3": "Donator",                                 // .ready (3)
            "icon40": "Booster Cooldown",                       // .counting (40)
        ]

        let resolved = StatusIconCatalog.resolve(icons: icons)
        XCTAssertEqual(
            resolved.map(\.id),
            ["icon58", "icon63", "icon78", "icon40", "icon68", "icon3", "icon84", "icon6"]
        )
        XCTAssertEqual(
            resolved.map(\.tone),
            [.alert, .alert, .alert, .counting, .counting, .ready, .ready, .idle]
        )
    }

    func testResolveFiltersHiddenCategoriesAndReturnsEmptyWhenAllHidden() {
        let icons: [String: String] = [
            "icon6": "Male",
            "icon3": "Donator",
            "icon27": "Company - Director",
            "icon58": "Drug Addiction - Moderately addicted",
            "icon68": "Reading Book",
        ]

        let filtered = StatusIconCatalog.resolve(
            icons: icons,
            hiddenCategories: [.account, .membership]
        )
        XCTAssertEqual(filtered.map(\.id), ["icon58", "icon68"])

        let allHidden = StatusIconCatalog.resolve(
            icons: icons,
            hiddenCategories: Set(StatusIconCategory.allCases)
        )
        XCTAssertTrue(allHidden.isEmpty)

        XCTAssertTrue(StatusIconCatalog.resolve(icons: nil).isEmpty)
        XCTAssertTrue(StatusIconCatalog.resolve(icons: [:]).isEmpty)
    }

    // MARK: - Addiction Tier Extraction

    func testAddictionTierExtractionCoversIcon57ThroughIcon61AndAbsence() {
        XCTAssertNil(StatusIconCatalog.addictionTier(from: nil))
        XCTAssertNil(StatusIconCatalog.addictionTier(from: [:]))
        XCTAssertNil(StatusIconCatalog.addictionTier(from: ["icon3": "Donator", "icon68": "Reading Book"]))

        let expected: [(String, AddictionTier, String)] = [
            ("icon57", .mild, "Mild (-1% to -4%)"),
            ("icon58", .moderate, "Moderate (-5% to -10%)"),
            ("icon59", .heavy, "Heavy (-11% to -20%)"),
            ("icon60", .severe, "Severe (-21% to -30%)"),
            ("icon61", .extreme, "Extreme (-30%+)"),
        ]
        for (key, tier, displayLabel) in expected {
            let extracted = StatusIconCatalog.addictionTier(from: [key: "Drug Addiction"])
            XCTAssertEqual(extracted, tier)
            XCTAssertEqual(extracted?.displayLabel, displayLabel)
            XCTAssertEqual(extracted?.iconKey, key)
        }

        // Highest severity wins if multiple addiction icon keys are ever present.
        let highest = StatusIconCatalog.addictionTier(from: [
            "icon57": "Drug Addiction - Mild",
            "icon60": "Drug Addiction - Severe",
        ])
        XCTAssertEqual(highest, .severe)
        XCTAssertLessThan(AddictionTier.mild, AddictionTier.extreme)
    }
}
