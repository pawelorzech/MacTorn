import XCTest
@testable import MacTorn

private final class ForeignStockMockSession: NetworkSession, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedRequests: [URLRequest] = []
    private var handlers: [String: (URLRequest) async throws -> (Data, URLResponse)] = [:]

    func setResponse(for host: String, statusCode: Int = 200, body: Data) {
        lock.withLock {
            handlers[host] = { request in
                let response = HTTPURLResponse(
                    url: request.url ?? URL(string: "https://\(host)")!,
                    statusCode: statusCode,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (body, response)
            }
        }
    }

    func setError(for host: String, error: Error) {
        lock.withLock {
            handlers[host] = { _ in throw error }
        }
    }

    func setHandler(for host: String, handler: @escaping (URLRequest) async throws -> (Data, URLResponse)) {
        lock.withLock {
            handlers[host] = handler
        }
    }

    var requests: [URLRequest] {
        lock.withLock { recordedRequests }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let handler = lock.withLock { () -> ((URLRequest) async throws -> (Data, URLResponse))? in
            recordedRequests.append(request)
            let host = request.url?.host ?? ""
            return handlers[host]
        }
        guard let handler else {
            throw MockNetworkError.connectionFailed
        }
        return try await handler(request)
    }
}

@MainActor
final class ForeignStockTests: XCTestCase {

    private static let sampleYATAPayload = Data("""
    {
      "stocks": {
        "mex": {
          "update": 1700000000,
          "stocks": [
            {"id": 258, "name": "Jaguar Plushie", "quantity": 120, "cost": 10000},
            {"id": 260, "name": "Dahlia", "quantity": 0, "cost": 300}
          ]
        },
        "uae": {
          "update": 1700000060,
          "stocks": [
            {"id": 384, "name": "Camel Plushie", "quantity": 45, "cost": 14000}
          ]
        },
        "sou": {
          "update": 1699999900,
          "stocks": [
            {"id": 206, "name": "Xanax", "quantity": 18, "cost": 750000}
          ]
        }
      },
      "timestamp": 1700000100
    }
    """.utf8)

    private static let samplePrometheusPayload = Data("""
    {
      "stocks": {
        "jap": {
          "update": 1700000120,
          "stocks": [
            {"id": 277, "name": "Cherry Blossom", "quantity": 250, "cost": 500}
          ]
        }
      }
    }
    """.utf8)

    // MARK: - Feed Decoding & Validation

    func testDecodesYATAPayloadWithAllFieldsAndCountryTimestamps() throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_700_000_200)
        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: fetchedAt)
        )

        XCTAssertEqual(snapshot.provider, .yata)
        XCTAssertEqual(snapshot.fetchedAt, fetchedAt)
        XCTAssertEqual(snapshot.entries.count, 4)
        XCTAssertEqual(snapshot.countryUpdatedAt[.mexico], 1_700_000_000)
        XCTAssertEqual(snapshot.countryUpdatedAt[.uae], 1_700_000_060)
        XCTAssertEqual(snapshot.countryUpdatedAt[.southAfrica], 1_699_999_900)

        let jaguar = try XCTUnwrap(snapshot.entries.first { $0.itemId == 258 })
        XCTAssertEqual(jaguar.name, "Jaguar Plushie")
        XCTAssertEqual(jaguar.country, .mexico)
        XCTAssertEqual(jaguar.quantity, 120)
        XCTAssertEqual(jaguar.buyPrice, 10_000)
        XCTAssertEqual(jaguar.updatedAt, 1_700_000_000)
    }

    func testAllElevenDestinationsMapFromFeedCodes() {
        let codes: [(String, TornDestination)] = [
            ("mex", .mexico),
            ("cay", .caymanIslands),
            ("can", .canada),
            ("haw", .hawaii),
            ("uni", .unitedKingdom),
            ("arg", .argentina),
            ("swi", .switzerland),
            ("jap", .japan),
            ("chi", .china),
            ("uae", .uae),
            ("sou", .southAfrica),
        ]
        for (code, expected) in codes {
            XCTAssertEqual(TornDestination.fromFeedCode(code), expected, "code \(code) should map to \(expected)")
        }
    }

    func testBoundsAndRejectsMalformedThirdPartyValues() throws {
        let hostilePayload = Data("""
        {
          "stocks": {
            "mex": {
              "update": 999999999999,
              "stocks": [
                {"id": 1, "name": "Valid Clamped", "quantity": 999999999, "cost": 500},
                {"id": 2, "name": "Negative Quantity", "quantity": -25, "cost": 500},
                {"id": 3, "name": "Negative Price", "quantity": 10, "cost": -100},
                {"id": 4, "name": "Overflow Price", "quantity": 10, "cost": 999999999999999},
                {"id": 5, "name": "   ", "quantity": 10, "cost": 100},
                {"id": -1, "name": "Bad ID", "quantity": 10, "cost": 100},
                {"id": 6, "name": "Bool Quantity", "quantity": true, "cost": 100}
              ]
            }
          }
        }
        """.utf8)

        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: hostilePayload, provider: .yata, fetchedAt: Date())
        )

        XCTAssertEqual(snapshot.entries.count, 2)
        let clamped = try XCTUnwrap(snapshot.entries.first { $0.itemId == 1 })
        XCTAssertEqual(clamped.quantity, ForeignStockLimits.maxQuantity)
        XCTAssertEqual(clamped.updatedAt, 0, "absurd timestamps must be clamped to 0")

        let negQty = try XCTUnwrap(snapshot.entries.first { $0.itemId == 2 })
        XCTAssertEqual(negQty.quantity, 0, "negative quantities must clamp to 0")
    }

    // MARK: - Opt-in & Security Guardrails

    func testDisabledByDefaultAndMakesZeroThirdPartyCalls() async {
        let session = ForeignStockMockSession()
        session.setResponse(for: ForeignStockProvider.yata.hostLabel, body: Self.sampleYATAPayload)
        let store = ForeignStockStore(
            session: session,
            defaults: .createMockDefaults(),
            time: MutableTimeSource()
        )

        XCTAssertFalse(store.isEnabled)
        await store.refreshIfDue(isConnected: true)
        store.refreshManually(isConnected: true)
        await store.fetchTask?.value

        XCTAssertTrue(session.requests.isEmpty, "disabled live stocks must make zero third-party requests")
        XCTAssertNil(store.snapshot)
    }

    func testRequestsNeverSendAPIKeyOrAuthorizationHeader() async throws {
        let session = ForeignStockMockSession()
        session.setResponse(for: ForeignStockProvider.yata.hostLabel, body: Self.sampleYATAPayload)
        let defaults = UserDefaults.createMockDefaults()
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: MutableTimeSource()
        )
        app.apiKey = "SUPER_SECRET_TORN_KEY_12345"

        app.foreignStocks.setEnabled(true)
        await app.foreignStocks.refreshIfDue(isConnected: true)

        let request = try XCTUnwrap(session.requests.first)
        XCTAssertEqual(request.url, ForeignStockProvider.yata.url)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let urlString = request.url?.absoluteString ?? ""
        XCTAssertFalse(urlString.contains("SUPER_SECRET_TORN_KEY_12345"))
        XCTAssertFalse(urlString.contains("key="))
        for (_, headerValue) in request.allHTTPHeaderFields ?? [:] {
            XCTAssertFalse(headerValue.contains("SUPER_SECRET_TORN_KEY_12345"))
        }
    }

    func testDisablingCancelsInFlightRequestImmediately() async {
        let session = ForeignStockMockSession()
        let started = expectation(description: "request started")
        session.setHandler(for: ForeignStockProvider.yata.hostLabel) { _ in
            started.fulfill()
            try await Task.sleep(for: .seconds(5))
            return (Self.sampleYATAPayload, HTTPURLResponse(
                url: ForeignStockProvider.yata.url, statusCode: 200, httpVersion: nil, headerFields: nil
            )!)
        }
        let store = ForeignStockStore(
            session: session,
            defaults: .createMockDefaults(),
            time: MutableTimeSource()
        )
        store.setEnabled(true)
        store.refreshManually(isConnected: true)
        await fulfillment(of: [started], timeout: 2)

        store.setEnabled(false)
        XCTAssertFalse(store.isEnabled)
        XCTAssertFalse(store.isLoading)
        XCTAssertNil(store.snapshot)
    }

    // MARK: - Fallback Ordering & Cooldown

    func testFallsBackToSecondaryProviderWhenPrimaryFails() async throws {
        let session = ForeignStockMockSession()
        session.setResponse(for: ForeignStockProvider.yata.hostLabel, statusCode: 503, body: Data())
        session.setResponse(for: ForeignStockProvider.prometheus.hostLabel, statusCode: 200, body: Self.samplePrometheusPayload)

        let store = ForeignStockStore(
            session: session,
            defaults: .createMockDefaults(),
            time: MutableTimeSource()
        )
        store.setEnabled(true)
        await store.refreshIfDue(isConnected: true)

        XCTAssertEqual(session.requests.map { $0.url?.host }, [
            ForeignStockProvider.yata.hostLabel,
            ForeignStockProvider.prometheus.hostLabel,
        ])
        let snapshot = try XCTUnwrap(store.snapshot)
        XCTAssertEqual(snapshot.provider, .prometheus)
        XCTAssertEqual(snapshot.entries.first?.name, "Cherry Blossom")
        XCTAssertEqual(store.statusNotice, "YATA unavailable; showing Prometheus.")
    }

    func testAllProvidersFailingRetainsLastValidSnapshotAndShowsNotice() async throws {
        let session = ForeignStockMockSession()
        session.setResponse(for: ForeignStockProvider.yata.hostLabel, body: Self.sampleYATAPayload)
        let clock = MutableTimeSource()
        let store = ForeignStockStore(
            session: session,
            defaults: .createMockDefaults(),
            time: clock
        )
        store.setEnabled(true)
        await store.refreshIfDue(isConnected: true)
        let initialSnapshot = try XCTUnwrap(store.snapshot)

        // Advance past cooldown and fail all providers.
        clock.advance(ForeignStockStore.minimumRefreshCooldown)
        session.setError(for: ForeignStockProvider.yata.hostLabel, error: MockNetworkError.connectionFailed)
        session.setError(for: ForeignStockProvider.prometheus.hostLabel, error: MockNetworkError.connectionFailed)

        await store.refreshIfDue(isConnected: true)

        XCTAssertEqual(store.snapshot, initialSnapshot, "last valid snapshot must be retained when all providers fail")
        XCTAssertNotNil(store.statusNotice)
        XCTAssertTrue(store.statusNotice?.contains("last valid snapshot") == true)
    }

    func testCooldownBlocksRapidRefetchesUntilSixtySecondsElapse() async {
        let session = ForeignStockMockSession()
        session.setResponse(for: ForeignStockProvider.yata.hostLabel, body: Self.sampleYATAPayload)
        let clock = MutableTimeSource()
        let store = ForeignStockStore(
            session: session,
            defaults: .createMockDefaults(),
            time: clock
        )
        store.setEnabled(true)

        await store.refreshIfDue(isConnected: true)
        XCTAssertEqual(session.requests.count, 1)
        XCTAssertFalse(store.canRefreshNow)

        clock.advance(30)
        await store.refreshIfDue(isConnected: true)
        store.refreshManually(isConnected: true)
        await store.fetchTask?.value
        XCTAssertEqual(session.requests.count, 1, "requests within 60s cooldown must be skipped")

        clock.advance(30)
        XCTAssertTrue(store.canRefreshNow)
        await store.refreshIfDue(isConnected: true)
        XCTAssertEqual(session.requests.count, 2)
    }

    // MARK: - Capacity, Profit Math, Filtering & Sorting

    func testCapacityPersistsAndClampsToValidRange() {
        let defaults = UserDefaults.createMockDefaults()
        let store = ForeignStockStore(session: ForeignStockMockSession(), defaults: defaults, time: MutableTimeSource())
        XCTAssertEqual(store.travelCapacity, ForeignStockLimits.defaultCapacity)

        store.travelCapacity = 25
        XCTAssertEqual(store.travelCapacity, 25)
        XCTAssertEqual(defaults.integer(forKey: StoredPreference.travelItemCapacity), 25)

        store.travelCapacity = 99
        XCTAssertEqual(store.travelCapacity, ForeignStockLimits.maxCapacity)

        store.travelCapacity = 0
        XCTAssertEqual(store.travelCapacity, ForeignStockLimits.minCapacity)

        let reloaded = ForeignStockStore(session: ForeignStockMockSession(), defaults: defaults, time: MutableTimeSource())
        XCTAssertEqual(reloaded.travelCapacity, ForeignStockLimits.minCapacity)
    }

    func testProfitPerTripAndProfitPerHourForStandardAndAirstripFlights() throws {
        // Mexico: standard one-way = 24m (round trip 48m), airstrip one-way = 17m (round trip 34m).
        let entry = ForeignStockEntry(
            itemId: 258,
            name: "Jaguar Plushie",
            country: .mexico,
            quantity: 120,
            buyPrice: 10_000,
            updatedAt: 1_700_000_000
        )

        let standardRow = ForeignStockProfitRow(
            entry: entry,
            itemType: .plushie,
            marketPrice: 20_000,
            marketPriceSource: .catalog,
            capacity: 20,
            flightMethod: .standard
        )
        XCTAssertEqual(standardRow.profitPerItem, 10_000)
        XCTAssertEqual(standardRow.profitPerTrip, 200_000)
        XCTAssertEqual(standardRow.roundTripMinutes, 48)
        // 200,000 * 60 / 48 = 250,000
        XCTAssertEqual(standardRow.profitPerHour, 250_000)

        let airstripRow = ForeignStockProfitRow(
            entry: entry,
            itemType: .plushie,
            marketPrice: 20_000,
            marketPriceSource: .catalog,
            capacity: 20,
            flightMethod: .airstrip
        )
        XCTAssertEqual(airstripRow.profitPerTrip, 200_000)
        XCTAssertEqual(airstripRow.roundTripMinutes, 34)
        // 200,000 * 60 / 34 = 352,941.176... -> 352,941
        XCTAssertEqual(airstripRow.profitPerHour, 352_941)
    }

    func testProfitPerTripAndProfitPerHourForWLTAndBusinessClassFlights() throws {
        // Mexico: WLT one-way = 12m (24m RT), Business Class one-way = 7m (14m RT).
        let mexicoEntry = ForeignStockEntry(
            itemId: 258,
            name: "Jaguar Plushie",
            country: .mexico,
            quantity: 120,
            buyPrice: 10_000,
            updatedAt: 1_700_000_000
        )

        let wltMexico = ForeignStockProfitRow(
            entry: mexicoEntry,
            itemType: .plushie,
            marketPrice: 20_000,
            marketPriceSource: .catalog,
            capacity: 20,
            flightMethod: .wlt
        )
        XCTAssertEqual(wltMexico.profitPerTrip, 200_000)
        XCTAssertEqual(wltMexico.roundTripMinutes, 24)
        // 200,000 * 60 / 24 = 500,000
        XCTAssertEqual(wltMexico.profitPerHour, 500_000)

        let businessMexico = ForeignStockProfitRow(
            entry: mexicoEntry,
            itemType: .plushie,
            marketPrice: 20_000,
            marketPriceSource: .catalog,
            capacity: 20,
            flightMethod: .businessClass
        )
        XCTAssertEqual(businessMexico.profitPerTrip, 200_000)
        XCTAssertEqual(businessMexico.roundTripMinutes, 14)
        // 200,000 * 60 / 14 = 857,142.857... -> 857,143
        XCTAssertEqual(businessMexico.profitPerHour, 857_143)

        // South Africa: WLT one-way = 141m (282m RT), Business Class one-way = 85m (170m RT).
        let southAfricaEntry = ForeignStockEntry(
            itemId: 281,
            name: "Lion Plushie",
            country: .southAfrica,
            quantity: 50,
            buyPrice: 2_000,
            updatedAt: 1_700_000_000
        )

        let wltSA = ForeignStockProfitRow(
            entry: southAfricaEntry,
            itemType: .plushie,
            marketPrice: 52_000,
            marketPriceSource: .catalog,
            capacity: 20,
            flightMethod: .wlt
        )
        XCTAssertEqual(wltSA.profitPerTrip, 1_000_000)
        XCTAssertEqual(wltSA.roundTripMinutes, 282)
        // 1,000,000 * 60 / 282 = 212,765.957... -> 212,766
        XCTAssertEqual(wltSA.profitPerHour, 212_766)

        let businessSA = ForeignStockProfitRow(
            entry: southAfricaEntry,
            itemType: .plushie,
            marketPrice: 52_000,
            marketPriceSource: .catalog,
            capacity: 20,
            flightMethod: .businessClass
        )
        XCTAssertEqual(businessSA.profitPerTrip, 1_000_000)
        XCTAssertEqual(businessSA.roundTripMinutes, 170)
        // 1,000,000 * 60 / 170 = 352,941.176... -> 352,941
        XCTAssertEqual(businessSA.profitPerHour, 352_941)
    }

    func testWatchlistPriceTakesPriorityOverCatalogPrice() throws {
        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: Date())
        )
        let rows = ForeignStockCatalog.rows(
            from: snapshot,
            catalogPrices: [258: 18_000, 384: 60_000],
            watchlistPrices: [258: 22_000],
            catalogTypes: [258: "Plushie", 384: "Plushie"],
            capacity: 10,
            flightMethod: .standard,
            country: .mexico
        )

        let jaguar = try XCTUnwrap(rows.first { $0.entry.itemId == 258 })
        XCTAssertEqual(jaguar.marketPrice, 22_000)
        XCTAssertEqual(jaguar.marketPriceSource, .watchlist)
        XCTAssertEqual(jaguar.profitPerItem, 12_000)
        XCTAssertEqual(jaguar.profitPerTrip, 120_000)
    }

    func testFilteringAndSortingBehavior() throws {
        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: Date())
        )
        let catalogPrices = [258: 20_000, 260: 3_000, 384: 64_000, 206: 830_000]
        let catalogTypes = [258: "Plushie", 260: "Flower", 384: "Plushie", 206: "Drug"]

        // In-stock filter excludes Dahlia (quantity == 0)
        let inStock = ForeignStockCatalog.rows(
            from: snapshot,
            catalogPrices: catalogPrices,
            watchlistPrices: [:],
            catalogTypes: catalogTypes,
            capacity: 10,
            flightMethod: .standard,
            inStockOnly: true
        )
        XCTAssertEqual(inStock.count, 3)
        XCTAssertFalse(inStock.contains { $0.entry.itemId == 260 })

        // Type filter for plushies
        let plushies = ForeignStockCatalog.rows(
            from: snapshot,
            catalogPrices: catalogPrices,
            watchlistPrices: [:],
            catalogTypes: catalogTypes,
            capacity: 10,
            flightMethod: .standard,
            itemType: .plushie,
            sort: .profitPerTrip
        )
        XCTAssertEqual(plushies.map(\.entry.itemId), [384, 258])

        // Sort by stock quantity
        let byStock = ForeignStockCatalog.rows(
            from: snapshot,
            catalogPrices: catalogPrices,
            watchlistPrices: [:],
            catalogTypes: catalogTypes,
            capacity: 10,
            flightMethod: .standard,
            sort: .quantity
        )
        XCTAssertEqual(byStock.map(\.entry.itemId), [258, 384, 206, 260])

        // Sort by update age (newest timestamp first)
        let byUpdated = ForeignStockCatalog.rows(
            from: snapshot,
            catalogPrices: catalogPrices,
            watchlistPrices: [:],
            catalogTypes: catalogTypes,
            capacity: 10,
            flightMethod: .standard,
            sort: .updateAge
        )
        XCTAssertEqual(byUpdated.first?.entry.country, .uae)
        XCTAssertEqual(byUpdated.last?.entry.country, .southAfrica)
    }

    func testPlushiesAndFlowersCategoryMatchesBothPlushiesAndFlowers() throws {
        XCTAssertTrue(ForeignStockItemType.all.matches(.plushie))
        XCTAssertTrue(ForeignStockItemType.all.matches(.flower))
        XCTAssertTrue(ForeignStockItemType.all.matches(.drug))

        XCTAssertTrue(ForeignStockItemType.plushiesAndFlowers.matches(.plushie))
        XCTAssertTrue(ForeignStockItemType.plushiesAndFlowers.matches(.flower))
        XCTAssertFalse(ForeignStockItemType.plushiesAndFlowers.matches(.drug))
        XCTAssertFalse(ForeignStockItemType.plushiesAndFlowers.matches(.weapon))
        XCTAssertFalse(ForeignStockItemType.plushiesAndFlowers.matches(.armor))
        XCTAssertFalse(ForeignStockItemType.plushiesAndFlowers.matches(.other))

        XCTAssertTrue(ForeignStockItemType.plushie.matches(.plushie))
        XCTAssertFalse(ForeignStockItemType.plushie.matches(.flower))

        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: Date())
        )
        let catalogPrices = [258: 20_000, 260: 3_000, 384: 64_000, 206: 830_000]
        let catalogTypes = [258: "Plushie", 260: "Flower", 384: "Plushie", 206: "Drug"]

        let combined = ForeignStockCatalog.rows(
            from: snapshot,
            catalogPrices: catalogPrices,
            watchlistPrices: [:],
            catalogTypes: catalogTypes,
            capacity: 10,
            flightMethod: .standard,
            itemType: .plushiesAndFlowers,
            sort: .quantity
        )
        XCTAssertEqual(combined.map(\.entry.itemId), [258, 384, 260])

        let inStockCombined = ForeignStockCatalog.rows(
            from: snapshot,
            catalogPrices: catalogPrices,
            watchlistPrices: [:],
            catalogTypes: catalogTypes,
            capacity: 10,
            flightMethod: .standard,
            itemType: .plushiesAndFlowers,
            inStockOnly: true,
            sort: .quantity
        )
        XCTAssertEqual(inStockCombined.map(\.entry.itemId), [258, 384])

        // Orphaned watch rules also respect the combined Plushies & Flowers category.
        let orphanedRules = [
            ForeignStockWatchRule(country: .japan, itemId: 277, itemName: "Cherry Blossom"),
            ForeignStockWatchRule(country: .canada, itemId: 261, itemName: "Wolverine Plushie"),
            ForeignStockWatchRule(country: .switzerland, itemId: 196, itemName: "Cannabis"),
        ]
        let query = ForeignStockFilterQuery(
            capacity: 10,
            flightMethod: .standard,
            itemType: .plushiesAndFlowers,
            watchedOnly: true,
            watchedRuleIDs: Set(orphanedRules.map(\.id))
        )
        let matchingOrphans = ForeignStockCatalog.orphanedWatchRules(
            from: orphanedRules,
            snapshot: snapshot,
            catalogTypes: [277: "Flower", 261: "Plushie", 196: "Drug"],
            query: query
        )
        XCTAssertEqual(matchingOrphans.map(\.itemId), [277, 261])
    }

    // MARK: - Off-MainActor Classification, Sorting, Debounce & Cold-Cache Hydration

    func testCoordinatorMatchesDirectRowsAcrossAllFiltersSortsAndPriceSources() async throws {
        let entries: [ForeignStockEntry] = [
            ForeignStockEntry(itemId: 258, name: "Jaguar Plushie", country: .mexico, quantity: 120, buyPrice: 10_000, updatedAt: 1_700_000_000),
            ForeignStockEntry(itemId: 260, name: "Dahlia", country: .mexico, quantity: 0, buyPrice: 300, updatedAt: 1_700_000_000),
            ForeignStockEntry(itemId: 384, name: "Camel Plushie", country: .uae, quantity: 45, buyPrice: 14_000, updatedAt: 1_700_000_060),
            ForeignStockEntry(itemId: 206, name: "Xanax", country: .southAfrica, quantity: 18, buyPrice: 750_000, updatedAt: 1_699_999_900),
            ForeignStockEntry(itemId: 500, name: "Katana", country: .japan, quantity: 18, buyPrice: 50_000, updatedAt: 1_700_000_060),
            ForeignStockEntry(itemId: 501, name: "Kevlar Vest", country: .switzerland, quantity: 10, buyPrice: 40_000, updatedAt: 1_700_000_030),
            ForeignStockEntry(itemId: 502, name: "Unpriced Souvenir", country: .canada, quantity: 10, buyPrice: 1_000, updatedAt: 1_700_000_030),
        ]
        let snapshot = ForeignStockSnapshot(
            provider: .yata,
            fetchedAt: Date(timeIntervalSince1970: 1_700_000_200),
            entries: entries,
            countryUpdatedAt: [.mexico: 1_700_000_000, .uae: 1_700_000_060, .southAfrica: 1_699_999_900]
        )
        let catalogPrices = [258: 18_000, 260: 3_000, 384: 64_000, 206: 830_000, 500: 75_000, 501: 60_000]
        let watchlistPrices = [258: 22_000, 500: 80_000]
        let catalogTypes = [258: "Plushie", 260: "Flower", 384: "Plushie", 206: "Drug", 500: "Melee", 501: "Defensive"]
        let lookups = ItemCatalogLookups(prices: catalogPrices, types: catalogTypes)

        let coordinator = ForeignStockRowCoordinator(searchDebounceDuration: .zero)

        let queries: [ForeignStockFilterQuery] = [
            ForeignStockFilterQuery(capacity: 10, flightMethod: .standard, country: nil, search: "", itemType: .all, inStockOnly: false, sort: .profitPerHour),
            ForeignStockFilterQuery(capacity: 20, flightMethod: .airstrip, country: nil, search: "", itemType: .plushiesAndFlowers, inStockOnly: false, sort: .profitPerHour),
            ForeignStockFilterQuery(capacity: 20, flightMethod: .airstrip, country: nil, search: "", itemType: .all, inStockOnly: true, sort: .profitPerTrip),
            ForeignStockFilterQuery(capacity: 15, flightMethod: .standard, country: .mexico, search: "jag", itemType: .plushie, inStockOnly: false, sort: .quantity),
            ForeignStockFilterQuery(capacity: 10, flightMethod: .airstrip, country: nil, search: "japan", itemType: .weapon, inStockOnly: true, sort: .updateAge),
            ForeignStockFilterQuery(capacity: 10, flightMethod: .standard, country: nil, search: "", itemType: .armor, inStockOnly: false, sort: .profitPerHour),
            ForeignStockFilterQuery(capacity: 10, flightMethod: .airstrip, country: nil, search: "", itemType: .other, inStockOnly: false, sort: .profitPerHour),
        ]

        for query in queries {
            let expected = ForeignStockCatalog.rows(
                from: snapshot,
                catalogPrices: catalogPrices,
                watchlistPrices: watchlistPrices,
                catalogTypes: catalogTypes,
                capacity: query.capacity,
                flightMethod: query.flightMethod,
                country: query.country,
                search: query.search,
                itemType: query.itemType,
                inStockOnly: query.inStockOnly,
                sort: query.sort
            )

            coordinator.schedule(
                snapshot: snapshot,
                catalogLookups: lookups,
                watchlistPrices: watchlistPrices,
                query: query,
                debounced: false
            )
            await coordinator.computeTask?.value

            XCTAssertEqual(coordinator.rows, expected, "Coordinator rows must match direct rows for query \(query)")
        }
    }

    func testCoordinatorPreClassifiesOncePerSnapshotAndCatalogTypesUpdate() async throws {
        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: Date())
        )
        let recorder = ComputationRecorder()
        let coordinator = ForeignStockRowCoordinator(searchDebounceDuration: .zero) { input in
            await recorder.record(hadPreclassified: input.preclassifiedEntries != nil, search: input.query.search)
            return await ForeignStockRowCoordinator.defaultWorker(input)
        }

        let lookups = ItemCatalogLookups(
            prices: [258: 20_000, 384: 64_000],
            types: [258: "Plushie", 384: "Plushie"]
        )

        // Initial compute classifies entries once.
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: lookups,
            watchlistPrices: [:],
            query: ForeignStockFilterQuery(search: ""),
            debounced: false
        )
        await coordinator.computeTask?.value

        // Subsequent search, filter, sort, and watchlist updates reuse pre-classified entries.
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: lookups,
            watchlistPrices: [258: 25_000],
            query: ForeignStockFilterQuery(capacity: 20, search: "plushie", inStockOnly: true, sort: .profitPerTrip),
            debounced: false
        )
        await coordinator.computeTask?.value

        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: lookups,
            watchlistPrices: [258: 25_000],
            query: ForeignStockFilterQuery(capacity: 20, search: "camel", inStockOnly: true, sort: .quantity),
            debounced: false
        )
        await coordinator.computeTask?.value

        // Updating catalog types invalidates classification once.
        let updatedLookups = ItemCatalogLookups(
            prices: lookups.prices,
            types: [258: "Plushie", 384: "Plushie", 206: "Drug"]
        )
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: updatedLookups,
            watchlistPrices: [258: 25_000],
            query: ForeignStockFilterQuery(capacity: 20, search: "", inStockOnly: false, sort: .profitPerHour),
            debounced: false
        )
        await coordinator.computeTask?.value

        let events = await recorder.events
        XCTAssertEqual(events.map(\.hadPreclassified), [false, true, true, false])
    }

    func testRapidSearchDebouncesAndNeverPublishesStaleOutOfOrderResults() async throws {
        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: Date())
        )
        let lookups = ItemCatalogLookups(
            prices: [258: 20_000, 384: 64_000],
            types: [258: "Plushie", 384: "Plushie"]
        )

        // 1. Rapid debounced keystrokes coalesce into a single background computation.
        let debounceRecorder = ComputationRecorder()
        let debouncedCoordinator = ForeignStockRowCoordinator(searchDebounceDuration: .milliseconds(60)) { input in
            await debounceRecorder.record(hadPreclassified: input.preclassifiedEntries != nil, search: input.query.search)
            return await ForeignStockRowCoordinator.defaultWorker(input)
        }

        debouncedCoordinator.schedule(
            snapshot: snapshot,
            catalogLookups: lookups,
            watchlistPrices: [:],
            query: ForeignStockFilterQuery(search: "j"),
            debounced: true
        )
        debouncedCoordinator.schedule(
            snapshot: snapshot,
            catalogLookups: lookups,
            watchlistPrices: [:],
            query: ForeignStockFilterQuery(search: "ja"),
            debounced: true
        )
        debouncedCoordinator.schedule(
            snapshot: snapshot,
            catalogLookups: lookups,
            watchlistPrices: [:],
            query: ForeignStockFilterQuery(search: "jag"),
            debounced: true
        )
        await debouncedCoordinator.computeTask?.value

        let debouncedEvents = await debounceRecorder.events
        XCTAssertEqual(debouncedEvents.map(\.search), ["jag"])
        XCTAssertEqual(debouncedCoordinator.rows.map(\.entry.itemId), [258])

        // 2. Out-of-order completion from an older generation must never overwrite newer rows.
        let gate = SuspendedWorkerGate()
        let orderedCoordinator = ForeignStockRowCoordinator(searchDebounceDuration: .zero) { input in
            if input.query.search == "jag" {
                await gate.waitForRelease()
            }
            return await ForeignStockRowCoordinator.defaultWorker(input)
        }

        orderedCoordinator.schedule(
            snapshot: snapshot,
            catalogLookups: lookups,
            watchlistPrices: [:],
            query: ForeignStockFilterQuery(search: "jag"),
            debounced: false
        )
        let staleTask = orderedCoordinator.computeTask
        await gate.waitUntilEntered()

        orderedCoordinator.schedule(
            snapshot: snapshot,
            catalogLookups: lookups,
            watchlistPrices: [:],
            query: ForeignStockFilterQuery(search: "camel"),
            debounced: false
        )
        await orderedCoordinator.computeTask?.value
        XCTAssertEqual(orderedCoordinator.rows.map(\.entry.itemId), [384])

        // Allow the superseded "jag" worker to finish and confirm it cannot overwrite "camel".
        await gate.release()
        await staleTask?.value
        XCTAssertEqual(orderedCoordinator.rows.map(\.entry.itemId), [384])
    }

    func testColdCatalogCacheHydratesOffMainActorWithoutSyncDecodeAndRefreshesProfits() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacTornForeignStockTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: cacheDir)
        }
        let cacheURL = cacheDir.appendingPathComponent("item-catalog-cache.json", isDirectory: false)
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: MutableTimeSource(),
            itemCatalogCacheURL: cacheURL
        )
        XCTAssertTrue(app.companion.shops.isEmpty)
        XCTAssertTrue(app.addToWatchlist(itemId: 258, name: "Jaguar Plushie"))
        app.watchlist.items[0].lowestPrice = 22_000

        // Seed a cold item-catalog-cache.json after init and hold the off-MainActor decoder open.
        let coldCatalog: [Int: CachedCatalogItem] = [
            258: CachedCatalogItem(name: "Jaguar Plushie", marketPrice: 18_000, shops: [], type: "Plushie"),
            384: CachedCatalogItem(name: "Camel Plushie", marketPrice: 64_000, shops: [], type: "Plushie"),
            206: CachedCatalogItem(name: "Xanax", marketPrice: 830_000, shops: [], type: "Drug"),
        ]
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(coldCatalog).write(to: cacheURL, options: .atomic)
        defaults.set(Date().timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        let decodeGate = SuspendedCatalogHydrationGate()
        app.itemCatalogCacheDecoder = { data in
            await decodeGate.decode(data)
        }

        // Opening ForeignStockPanel triggers background hydration with zero synchronous decode.
        app.ensureItemCatalogCacheHydratedIfNeeded()
        XCTAssertTrue(app.isHydratingItemCatalogCache)
        XCTAssertTrue(app.itemCatalogLookups.isEmpty)
        XCTAssertNil(app.cachedShopCatalog, "cold open must never synchronously build cachedShopCatalog")
        await decodeGate.waitUntilStarted()

        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: Date())
        )
        let coordinator = ForeignStockRowCoordinator(searchDebounceDuration: .zero)
        let query = ForeignStockFilterQuery(capacity: 10, flightMethod: .standard, sort: .profitPerTrip)

        // Immediate render uses watchlist prices and name-based types while catalog hydrates.
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: app.itemCatalogLookups,
            watchlistPrices: app.watchlist.lowestPricesByItemID,
            query: query,
            debounced: false
        )
        await coordinator.computeTask?.value

        let initialJaguar = try XCTUnwrap(coordinator.rows.first { $0.entry.itemId == 258 })
        XCTAssertEqual(initialJaguar.marketPrice, 22_000)
        XCTAssertEqual(initialJaguar.marketPriceSource, .watchlist)
        XCTAssertEqual(initialJaguar.itemType, .plushie)
        let initialCamel = try XCTUnwrap(coordinator.rows.first { $0.entry.itemId == 384 })
        XCTAssertNil(initialCamel.marketPrice)
        XCTAssertEqual(initialCamel.marketPriceSource, .unavailable)

        // Complete background hydration and confirm profits refresh automatically without building shops.
        await decodeGate.resume()
        await app.itemCatalogHydrationTask?.value
        XCTAssertFalse(app.isHydratingItemCatalogCache)
        XCTAssertNil(app.cachedShopCatalog)
        XCTAssertEqual(app.itemCatalogLookups.prices[384], 64_000)
        XCTAssertEqual(app.itemCatalogLookups.types[206], "Drug")

        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: app.itemCatalogLookups,
            watchlistPrices: app.watchlist.lowestPricesByItemID,
            query: query,
            debounced: false
        )
        await coordinator.computeTask?.value

        let hydratedCamel = try XCTUnwrap(coordinator.rows.first { $0.entry.itemId == 384 })
        XCTAssertEqual(hydratedCamel.marketPrice, 64_000)
        XCTAssertEqual(hydratedCamel.marketPriceSource, .catalog)
        XCTAssertEqual(hydratedCamel.profitPerTrip, 500_000)
    }

    func testUnrelatedTimeAndAppStateUpdatesDoNotTriggerRecomputation() async throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            time: clock
        )
        XCTAssertTrue(app.addToWatchlist(itemId: 258, name: "Jaguar Plushie"))
        app.watchlist.items[0].lowestPrice = 22_000

        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: clock.now)
        )
        let recorder = ComputationRecorder()
        let coordinator = ForeignStockRowCoordinator(searchDebounceDuration: .zero) { input in
            await recorder.record(hadPreclassified: input.preclassifiedEntries != nil, search: input.query.search)
            return await ForeignStockRowCoordinator.defaultWorker(input)
        }
        let query = ForeignStockFilterQuery()

        func currentTokens() -> ForeignStockRowCoordinator.VersionTokens {
            ForeignStockRowCoordinator.VersionTokens(
                snapshotVersion: app.foreignStocks.snapshotVersion,
                catalogLookupsVersion: app.itemCatalogLookupsVersion,
                watchlistPricesVersion: app.watchlist.lowestPricesVersion
            )
        }

        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: app.itemCatalogLookups,
            watchlistPrices: app.watchlist.lowestPricesByItemID,
            query: query,
            versionTokens: currentTokens(),
            debounced: false
        )
        await coordinator.computeTask?.value
        let initialCount = await recorder.events.count
        XCTAssertEqual(initialCount, 1)

        // Simulate time.now ticks and unrelated AppState/watchlist metadata updates.
        let initialWatchlistVersion = app.watchlist.lowestPricesVersion
        let initialCatalogVersion = app.itemCatalogLookupsVersion
        for _ in 0..<5 {
            clock.advance(1)
            app.errorMsg = "tick-\(clock.now.timeIntervalSince1970)"
            app.watchlist.items[0].lastFetchedAt = clock.now
            coordinator.schedule(
                snapshot: snapshot,
                catalogLookups: app.itemCatalogLookups,
                watchlistPrices: app.watchlist.lowestPricesByItemID,
                query: query,
                versionTokens: currentTokens(),
                debounced: false
            )
        }
        await coordinator.computeTask?.value

        XCTAssertEqual(app.watchlist.lowestPricesVersion, initialWatchlistVersion)
        XCTAssertEqual(app.itemCatalogLookupsVersion, initialCatalogVersion)
        let finalCount = await recorder.events.count
        XCTAssertEqual(finalCount, 1, "Unrelated time ticks and state updates must not recompute rows")
    }

    func testTwoThousandEntryPrecomputedReadBenchmarkOutperformsSynchronousRebuild() async throws {
        let count = ForeignStockLimits.maxEntries
        let destinations = TornDestination.allCases
        var entries: [ForeignStockEntry] = []
        entries.reserveCapacity(count)
        var catalogPrices: [Int: Int] = [:]
        var catalogTypes: [Int: String] = [:]
        catalogPrices.reserveCapacity(count)
        catalogTypes.reserveCapacity(count)

        let typeCycle = ["Plushie", "Flower", "Drug", "Melee", "Defensive", "Other"]
        for i in 1...count {
            let country = destinations[i % destinations.count]
            entries.append(ForeignStockEntry(
                itemId: i,
                name: "Foreign Item \(count - i + 1)",
                country: country,
                quantity: (i * 17) % 500,
                buyPrice: 1_000 + (i % 50) * 500,
                updatedAt: 1_700_000_000 + (i % 1_000)
            ))
            catalogPrices[i] = 5_000 + (i % 100) * 1_000
            catalogTypes[i] = typeCycle[i % typeCycle.count]
        }

        let snapshot = ForeignStockSnapshot(
            provider: .yata,
            fetchedAt: Date(timeIntervalSince1970: 1_700_000_500),
            entries: entries,
            countryUpdatedAt: [:]
        )
        let lookups = ItemCatalogLookups(prices: catalogPrices, types: catalogTypes)
        let query = ForeignStockFilterQuery(capacity: 20, flightMethod: .airstrip, sort: .profitPerHour)

        let coordinator = ForeignStockRowCoordinator(searchDebounceDuration: .zero)
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: lookups,
            watchlistPrices: [1: 99_000],
            query: query,
            debounced: false
        )
        await coordinator.computeTask?.value
        XCTAssertEqual(coordinator.rows.count, count)

        // Compare synchronous MainActor rebuild (old render path) vs reading precomputed coordinator.rows.
        let clock = ContinuousClock()
        let syncStart = clock.now
        let syncRows = ForeignStockCatalog.rows(
            from: snapshot,
            catalogPrices: catalogPrices,
            watchlistPrices: [1: 99_000],
            catalogTypes: catalogTypes,
            capacity: query.capacity,
            flightMethod: query.flightMethod,
            sort: query.sort
        )
        let syncDuration = clock.now - syncStart

        let precomputedStart = clock.now
        let precomputedRows = coordinator.rows
        let precomputedDuration = clock.now - precomputedStart

        XCTAssertEqual(precomputedRows, syncRows)
        XCTAssertLessThan(
            precomputedDuration,
            syncDuration,
            "Reading precomputed rows (\(precomputedDuration)) must be faster than synchronous 2,000-entry sort (\(syncDuration))"
        )
    }

    // MARK: - Watch Rules, Background Polling & Restock Alerts

    func testWatchRuleTolerantDecodingAndClamping() throws {
        let minimal = Data(#"{"country":"South Africa","itemId":206}"#.utf8)
        let decodedMinimal = try JSONDecoder().decode(ForeignStockWatchRule.self, from: minimal)
        XCTAssertEqual(decodedMinimal.country, .southAfrica)
        XCTAssertEqual(decodedMinimal.itemId, 206)
        XCTAssertEqual(decodedMinimal.itemName, "Item #206")
        XCTAssertEqual(decodedMinimal.minimumQuantity, 1)
        XCTAssertTrue(decodedMinimal.enabled)
        XCTAssertEqual(decodedMinimal.id, "South Africa:206")

        let feedCodeAndOutOfBounds = Data(#"{"country":"sou","itemId":206,"itemName":"  ","minimumQuantity":0,"enabled":false}"#.utf8)
        let decodedClampedLow = try JSONDecoder().decode(ForeignStockWatchRule.self, from: feedCodeAndOutOfBounds)
        XCTAssertEqual(decodedClampedLow.country, .southAfrica)
        XCTAssertEqual(decodedClampedLow.itemName, "Item #206")
        XCTAssertEqual(decodedClampedLow.minimumQuantity, ForeignStockLimits.minWatchQuantity)
        XCTAssertFalse(decodedClampedLow.enabled)

        let overflowQty = Data(#"{"country":"UAE","itemId":384,"itemName":"Camel Plushie","minimumQuantity":9999999}"#.utf8)
        let decodedClampedHigh = try JSONDecoder().decode(ForeignStockWatchRule.self, from: overflowQty)
        XCTAssertEqual(decodedClampedHigh.minimumQuantity, ForeignStockLimits.maxQuantity)

        let badCountry = Data(#"{"country":"Atlantis","itemId":206}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(ForeignStockWatchRule.self, from: badCountry))

        let badItemId = Data(#"{"country":"UAE","itemId":0}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(ForeignStockWatchRule.self, from: badItemId))
    }

    func testWatchRulesCRUDAndPersistenceAcrossStoreRelaunch() {
        let defaults = UserDefaults.createMockDefaults()
        let store = ForeignStockStore(session: ForeignStockMockSession(), defaults: defaults, time: MutableTimeSource())
        XCTAssertTrue(store.watchRules.isEmpty)
        XCTAssertFalse(store.hasActiveWatchRules)

        let added = store.addWatchRule(country: .southAfrica, itemId: 206, itemName: "Xanax")
        XCTAssertEqual(added.minimumQuantity, 1)
        XCTAssertTrue(added.enabled)
        XCTAssertTrue(store.hasActiveWatchRules)
        XCTAssertEqual(store.watchRule(id: added.id), added)

        store.updateWatchRule(id: added.id, minimumQuantity: 100)
        XCTAssertEqual(store.watchRule(id: added.id)?.minimumQuantity, 100)

        store.updateWatchRule(id: added.id, enabled: false)
        XCTAssertFalse(store.hasActiveWatchRules)

        let reloaded = ForeignStockStore(session: ForeignStockMockSession(), defaults: defaults, time: MutableTimeSource())
        XCTAssertEqual(reloaded.watchRules.count, 1)
        XCTAssertEqual(reloaded.watchRule(id: added.id)?.minimumQuantity, 100)
        XCTAssertEqual(reloaded.watchRule(id: added.id)?.enabled, false)
        XCTAssertFalse(reloaded.hasActiveWatchRules)

        reloaded.removeWatchRule(id: added.id)
        XCTAssertTrue(reloaded.watchRules.isEmpty)
        let afterRemoval = ForeignStockStore(session: ForeignStockMockSession(), defaults: defaults, time: MutableTimeSource())
        XCTAssertTrue(afterRemoval.watchRules.isEmpty)
    }

    func testWatchedOnlyFilterInCatalogAndCoordinator() async throws {
        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: Date())
        )
        let xanaxID = ForeignStockWatchRule.makeID(country: .southAfrica, itemId: 206)
        let watchedRows = ForeignStockCatalog.rows(
            from: snapshot,
            catalogPrices: [206: 830_000, 258: 20_000],
            watchlistPrices: [:],
            catalogTypes: [206: "Drug", 258: "Plushie"],
            capacity: 10,
            flightMethod: .standard,
            watchedOnly: true,
            watchedRuleIDs: [xanaxID]
        )
        XCTAssertEqual(watchedRows.map(\.id), [xanaxID])

        let coordinator = ForeignStockRowCoordinator(searchDebounceDuration: .zero)
        let query = ForeignStockFilterQuery(
            watchedOnly: true,
            watchedRuleIDs: [xanaxID]
        )
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: ItemCatalogLookups(prices: [206: 830_000], types: [206: "Drug"]),
            watchlistPrices: [:],
            query: query,
            debounced: false
        )
        await coordinator.computeTask?.value
        XCTAssertEqual(coordinator.rows.map(\.id), [xanaxID])
    }

    func testBackgroundPollingLifecycleAndCancelsInFlightFetchWhenDisabled() async {
        let session = ForeignStockMockSession()
        let started = expectation(description: "background fetch started")
        session.setHandler(for: ForeignStockProvider.yata.hostLabel) { _ in
            started.fulfill()
            try await Task.sleep(for: .seconds(5))
            return (Self.sampleYATAPayload, HTTPURLResponse(
                url: ForeignStockProvider.yata.url, statusCode: 200, httpVersion: nil, headerFields: nil
            )!)
        }

        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            time: MutableTimeSource()
        )
        defer { app.stopPolling() }

        // Polling active, but live foreign stocks disabled -> timer must stay off.
        app.installPollingTimer()
        XCTAssertFalse(app.foreignStockTimer.isRunning)
        XCTAssertTrue(session.requests.isEmpty)

        // Enabling live foreign stocks with zero watch rules -> timer stays off.
        app.foreignStocks.setEnabled(true)
        XCTAssertFalse(app.foreignStockTimer.isRunning)
        XCTAssertTrue(session.requests.isEmpty)

        // Adding a watch rule starts the background timer at a 5-minute (300 s) cadence.
        let rule = app.foreignStocks.addWatchRule(country: .southAfrica, itemId: 206, itemName: "Xanax", minimumQuantity: 100)
        XCTAssertTrue(app.foreignStockTimer.isRunning)
        XCTAssertEqual(app.foreignStockTimer.interval, AppState.foreignStockPollInterval)

        // Trigger a background fetch and verify disabling all rules stops timer & cancels fetch.
        app.refreshForeignStocksInBackground()
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(app.foreignStocks.isLoading)

        app.foreignStocks.updateWatchRule(id: rule.id, enabled: false)
        XCTAssertFalse(app.foreignStockTimer.isRunning)
        XCTAssertFalse(app.foreignStocks.isLoading)
        XCTAssertNil(app.foreignStocks.fetchTask)

        // Re-enabling starts timer again; turning off live foreign stocks stops it immediately.
        app.foreignStocks.updateWatchRule(id: rule.id, enabled: true)
        XCTAssertTrue(app.foreignStockTimer.isRunning)
        app.foreignStocks.setEnabled(false)
        XCTAssertFalse(app.foreignStockTimer.isRunning)
    }

    func testBackgroundPollingIntervalIs300Seconds() {
        XCTAssertEqual(AppState.foreignStockPollInterval, 300)
        XCTAssertEqual(ForeignStockStore.minimumRefreshCooldown, 60)

        let app = AppState(
            session: ForeignStockMockSession(),
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            time: MutableTimeSource()
        )
        defer { app.stopPolling() }

        app.installPollingTimer()
        app.foreignStocks.setEnabled(true)
        app.foreignStocks.addWatchRule(country: .southAfrica, itemId: 206, itemName: "Xanax", minimumQuantity: 100)

        XCTAssertTrue(app.foreignStockTimer.isRunning)
        XCTAssertEqual(app.foreignStockTimer.interval, 300)
    }

    func testRestockAlertSeedsSilentlyFiresOnRisingEdgeDeduplicatesAndRearms() async {
        let session = ForeignStockMockSession()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let notifier = RecordingNotifier()
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            time: clock,
            notifier: notifier
        )
        defer { app.stopPolling() }

        app.foreignStocks.setEnabled(true)
        app.foreignStocks.addWatchRule(country: .southAfrica, itemId: 206, itemName: "Xanax", minimumQuantity: 100)
        app.foreignStocks.addWatchRule(country: .uae, itemId: 384, itemName: "Camel Plushie", minimumQuantity: 50)

        // Poll 1 (launch): Xanax already above threshold (142), Camel Plushie out of stock (0).
        // Both seed silently with zero banners.
        session.setResponse(
            for: ForeignStockProvider.yata.hostLabel,
            body: Self.makeYATAPayload(xanaxQty: 142, camelQty: 0, timestamp: 1_700_000_000)
        )
        await app.foreignStocks.refreshIfDue(isConnected: true)
        XCTAssertTrue(notifier.sent.isEmpty, "initial poll must seed existing in-stock states silently")

        // Poll 2 (+60s): Xanax stays >= 100 (no alert), Camel Plushie rises 0 -> 60 (fires once).
        clock.advance(ForeignStockStore.minimumRefreshCooldown)
        session.setResponse(
            for: ForeignStockProvider.yata.hostLabel,
            body: Self.makeYATAPayload(xanaxQty: 142, camelQty: 60, timestamp: 1_700_000_060)
        )
        await app.foreignStocks.refreshIfDue(isConnected: true)
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent[0].type, .foreignStockRestock)
        XCTAssertEqual(notifier.sent[0].title, "Restock Alert: Camel Plushie")
        XCTAssertTrue(notifier.sent[0].body.contains("UAE"))
        XCTAssertTrue(notifier.sent[0].body.contains("60"))

        // Poll 3 (+60s): Camel Plushie remains above threshold (75) -> zero duplicate banners.
        clock.advance(ForeignStockStore.minimumRefreshCooldown)
        session.setResponse(
            for: ForeignStockProvider.yata.hostLabel,
            body: Self.makeYATAPayload(xanaxQty: 142, camelQty: 75, timestamp: 1_700_000_120)
        )
        await app.foreignStocks.refreshIfDue(isConnected: true)
        XCTAssertEqual(notifier.sent.count, 1, "staying above threshold must not produce duplicate alerts")

        // Poll 4 (+60s): Camel Plushie drops below threshold (20) -> re-arms latch silently.
        clock.advance(ForeignStockStore.minimumRefreshCooldown)
        session.setResponse(
            for: ForeignStockProvider.yata.hostLabel,
            body: Self.makeYATAPayload(xanaxQty: 142, camelQty: 20, timestamp: 1_700_000_180)
        )
        await app.foreignStocks.refreshIfDue(isConnected: true)
        XCTAssertEqual(notifier.sent.count, 1)

        // Poll 5 (+60s): Camel Plushie crosses threshold again (50) -> fires again.
        clock.advance(ForeignStockStore.minimumRefreshCooldown)
        session.setResponse(
            for: ForeignStockProvider.yata.hostLabel,
            body: Self.makeYATAPayload(xanaxQty: 142, camelQty: 50, timestamp: 1_700_000_240)
        )
        await app.foreignStocks.refreshIfDue(isConnected: true)
        XCTAssertEqual(notifier.sent.count, 2)
        XCTAssertEqual(notifier.sent[1].title, "Restock Alert: Camel Plushie")
    }

    func testMissingWatchRowDoesNotRearmRestockAlert() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let notifier = RecordingNotifier()
        let app = AppState(
            session: ForeignStockMockSession(),
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            time: MutableTimeSource(now),
            notifier: notifier
        )
        defer { app.stopPolling() }

        app.foreignStocks.addWatchRule(country: .southAfrica, itemId: 206, itemName: "Xanax", minimumQuantity: 100)
        let inStock = try XCTUnwrap(ForeignStockFeedParser.parse(
            data: Self.makeYATAPayload(xanaxQty: 142, camelQty: 10, timestamp: 1_700_000_000),
            provider: .yata,
            fetchedAt: now
        ))
        XCTAssertNotNil(inStock.countryUpdatedAt[.southAfrica])
        let omitted = ForeignStockSnapshot(
            provider: inStock.provider,
            fetchedAt: now,
            entries: inStock.entries.filter { $0.itemId != 206 },
            countryUpdatedAt: inStock.countryUpdatedAt
        )

        app.evaluateForeignStockRestockAlerts(for: inStock)
        app.evaluateForeignStockRestockAlerts(for: omitted)
        app.evaluateForeignStockRestockAlerts(for: inStock)
        XCTAssertTrue(notifier.sent.isEmpty, "A missing row must not create a false restock")
    }

    func testSimultaneousRestocksCollapseIntoSingleSummaryBanner() async {
        let session = ForeignStockMockSession()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let notifier = RecordingNotifier()
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            time: clock,
            notifier: notifier
        )
        defer { app.stopPolling() }

        app.foreignStocks.setEnabled(true)
        app.foreignStocks.addWatchRule(country: .southAfrica, itemId: 206, itemName: "Xanax", minimumQuantity: 100)
        app.foreignStocks.addWatchRule(country: .uae, itemId: 384, itemName: "Camel Plushie", minimumQuantity: 50)

        // Seed both below threshold.
        session.setResponse(
            for: ForeignStockProvider.yata.hostLabel,
            body: Self.makeYATAPayload(xanaxQty: 0, camelQty: 0, timestamp: 1_700_000_000)
        )
        await app.foreignStocks.refreshIfDue(isConnected: true)
        XCTAssertTrue(notifier.sent.isEmpty)

        // Both restock in the same poll -> single summary banner.
        clock.advance(ForeignStockStore.minimumRefreshCooldown)
        session.setResponse(
            for: ForeignStockProvider.yata.hostLabel,
            body: Self.makeYATAPayload(xanaxQty: 142, camelQty: 60, timestamp: 1_700_000_060)
        )
        await app.foreignStocks.refreshIfDue(isConnected: true)
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent[0].type, .foreignStockRestock)
        XCTAssertEqual(notifier.sent[0].title, "2 foreign stock restocks")
        XCTAssertTrue(notifier.sent[0].body.contains("Xanax"))
        XCTAssertTrue(notifier.sent[0].body.contains("Camel Plushie"))
    }

    func testForeignStockRestockNotificationTypeLinksToTravelAgencyAndHonoursPreference() async {
        XCTAssertEqual(NotificationType.foreignStockRestock.url, TornLink.travelAgency)

        let session = ForeignStockMockSession()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let notifier = RecordingNotifier()
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            time: clock,
            notifier: notifier
        )
        defer { app.stopPolling() }

        app.alertPreferences.foreignStockRestockEnabled = false
        app.foreignStocks.setEnabled(true)
        app.foreignStocks.addWatchRule(country: .southAfrica, itemId: 206, itemName: "Xanax", minimumQuantity: 100)

        session.setResponse(
            for: ForeignStockProvider.yata.hostLabel,
            body: Self.makeYATAPayload(xanaxQty: 0, camelQty: 0, timestamp: 1_700_000_000)
        )
        await app.foreignStocks.refreshIfDue(isConnected: true)

        clock.advance(ForeignStockStore.minimumRefreshCooldown)
        session.setResponse(
            for: ForeignStockProvider.yata.hostLabel,
            body: Self.makeYATAPayload(xanaxQty: 150, camelQty: 0, timestamp: 1_700_000_060)
        )
        await app.foreignStocks.refreshIfDue(isConnected: true)
        XCTAssertTrue(notifier.sent.isEmpty, "disabling foreignStockRestockEnabled must suppress restock banners")
    }

    func testPersistedWatchRulesSkipsCorruptEntriesAndDeduplicatesByID() throws {
        let defaults = UserDefaults.createMockDefaults()
        let mixedPayload = Data("""
        [
          {"country":"South Africa","itemId":206,"itemName":"Xanax","minimumQuantity":50,"enabled":true},
          {"country":"Atlantis","itemId":999,"itemName":"Trident","minimumQuantity":10,"enabled":true},
          {"country":"UAE","itemId":0,"itemName":"Invalid ID","minimumQuantity":5,"enabled":true},
          {"country":"sou","itemId":206,"itemName":"Xanax","minimumQuantity":75,"enabled":true}
        ]
        """.utf8)
        defaults.set(mixedPayload, forKey: StoredPreference.foreignStockWatchRules)

        let store = ForeignStockStore(
            session: ForeignStockMockSession(),
            defaults: defaults,
            time: MutableTimeSource()
        )
        XCTAssertEqual(store.watchRules.count, 1)
        let loaded = try XCTUnwrap(store.watchRules.first)
        XCTAssertEqual(loaded.country, .southAfrica)
        XCTAssertEqual(loaded.itemId, 206)
        XCTAssertEqual(loaded.itemName, "Xanax")
        XCTAssertEqual(loaded.minimumQuantity, 75)
        XCTAssertTrue(loaded.enabled)

        // Adding another rule persists alongside the valid loaded rule.
        store.addWatchRule(country: .uae, itemId: 384, itemName: "Camel Plushie", minimumQuantity: 25)
        let reloaded = ForeignStockStore(
            session: ForeignStockMockSession(),
            defaults: defaults,
            time: MutableTimeSource()
        )
        XCTAssertEqual(reloaded.watchRules.count, 2)
        XCTAssertNotNil(reloaded.watchRule(id: ForeignStockWatchRule.makeID(country: .southAfrica, itemId: 206)))
        XCTAssertNotNil(reloaded.watchRule(id: ForeignStockWatchRule.makeID(country: .uae, itemId: 384)))

        // Top-level non-array corrupt JSON still backs up to `.unreadable` and loads empty.
        let corruptDefaults = UserDefaults.createMockDefaults()
        let corruptData = Data("not-json".utf8)
        corruptDefaults.set(corruptData, forKey: StoredPreference.foreignStockWatchRules)
        let corruptStore = ForeignStockStore(
            session: ForeignStockMockSession(),
            defaults: corruptDefaults,
            time: MutableTimeSource()
        )
        XCTAssertTrue(corruptStore.watchRules.isEmpty)
        XCTAssertEqual(
            corruptDefaults.data(forKey: "\(StoredPreference.foreignStockWatchRules).unreadable"),
            corruptData
        )
    }

    func testOrphanedWatchRuleVisibleAndRemovableInWatchedOnlyModeAndStopsPolling() async throws {
        let session = ForeignStockMockSession()
        session.setResponse(for: ForeignStockProvider.yata.hostLabel, body: Self.sampleYATAPayload)
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            time: MutableTimeSource()
        )
        defer { app.stopPolling() }

        app.installPollingTimer()
        app.foreignStocks.setEnabled(true)
        await app.foreignStocks.refreshIfDue(isConnected: true)
        let snapshot = try XCTUnwrap(app.foreignStocks.snapshot)

        // Add a watch rule for an item absent from the current snapshot.
        let orphan = app.foreignStocks.addWatchRule(
            country: .japan,
            itemId: 9999,
            itemName: "Retired Souvenir",
            minimumQuantity: 10
        )
        XCTAssertTrue(app.foreignStockTimer.isRunning)

        let watchedQuery = ForeignStockFilterQuery(
            watchedOnly: true,
            watchedRuleIDs: app.foreignStocks.watchedRuleIDs
        )
        let snapshotRows = ForeignStockCatalog.rows(
            from: snapshot,
            catalogPrices: [:],
            watchlistPrices: [:],
            catalogTypes: [:],
            capacity: 10,
            flightMethod: .standard,
            watchedOnly: true,
            watchedRuleIDs: app.foreignStocks.watchedRuleIDs
        )
        XCTAssertTrue(snapshotRows.isEmpty)

        // Orphaned rule is surfaced in watched-only mode and hidden when watchedOnly is false.
        let orphanedInWatched = ForeignStockCatalog.orphanedWatchRules(
            from: app.foreignStocks.watchRules,
            snapshot: snapshot,
            query: watchedQuery
        )
        XCTAssertEqual(orphanedInWatched, [orphan])
        XCTAssertTrue(
            ForeignStockCatalog.orphanedWatchRules(
                from: app.foreignStocks.watchRules,
                snapshot: snapshot,
                query: ForeignStockFilterQuery(watchedOnly: false)
            ).isEmpty
        )

        // Country and search filters apply to orphaned rules as well.
        XCTAssertEqual(
            ForeignStockCatalog.orphanedWatchRules(
                from: app.foreignStocks.watchRules,
                snapshot: snapshot,
                query: ForeignStockFilterQuery(country: .japan, search: "retired", watchedOnly: true)
            ),
            [orphan]
        )
        XCTAssertTrue(
            ForeignStockCatalog.orphanedWatchRules(
                from: app.foreignStocks.watchRules,
                snapshot: snapshot,
                query: ForeignStockFilterQuery(country: .mexico, watchedOnly: true)
            ).isEmpty
        )

        // Removing the orphaned rule stops background polling immediately.
        app.foreignStocks.removeWatchRule(id: orphan.id)
        XCTAssertTrue(app.foreignStocks.watchRules.isEmpty)
        XCTAssertTrue(
            ForeignStockCatalog.orphanedWatchRules(
                from: app.foreignStocks.watchRules,
                snapshot: snapshot,
                query: watchedQuery
            ).isEmpty
        )
        XCTAssertFalse(app.foreignStockTimer.isRunning)
    }

    func testBackgroundPollingStopsWhenRestockAlertPreferenceOrMasterDisabled() {
        let app = AppState(
            session: ForeignStockMockSession(),
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            time: MutableTimeSource()
        )
        defer { app.stopPolling() }

        app.installPollingTimer()
        app.foreignStocks.setEnabled(true)
        app.foreignStocks.addWatchRule(country: .southAfrica, itemId: 206, itemName: "Xanax", minimumQuantity: 100)
        XCTAssertTrue(app.foreignStockTimer.isRunning)

        app.alertPreferences.foreignStockRestockEnabled = false
        XCTAssertFalse(app.foreignStockTimer.isRunning)

        app.alertPreferences.foreignStockRestockEnabled = true
        XCTAssertTrue(app.foreignStockTimer.isRunning)

        app.alertPreferences.masterEnabled = false
        XCTAssertFalse(app.foreignStockTimer.isRunning)

        app.alertPreferences.masterEnabled = true
        XCTAssertTrue(app.foreignStockTimer.isRunning)
    }

    func testDisablingAlertsOrRemovingLastWatchDoesNotCancelInFlightPanelRefresh() async {
        let session = ForeignStockMockSession()
        let initialLoadGate = SuspendedWorkerGate()
        let manualRefreshGate = SuspendedWorkerGate()
        let initialPayload = Self.makeYATAPayload(xanaxQty: 142, camelQty: 20, timestamp: 1_700_000_000)
        let manualPayload = Self.makeYATAPayload(xanaxQty: 180, camelQty: 30, timestamp: 1_700_000_060)
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let notifier = RecordingNotifier()
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            time: clock,
            notifier: notifier
        )
        defer { app.stopPolling() }

        app.installPollingTimer()
        app.foreignStocks.setEnabled(true)
        let rule = app.foreignStocks.addWatchRule(
            country: .southAfrica,
            itemId: 206,
            itemName: "Xanax",
            minimumQuantity: 100
        )
        XCTAssertTrue(app.foreignStockTimer.isRunning)

        // 1. Panel initial load (`refreshIfDue`) in flight: disabling restock alerts stops polling
        //    without aborting the foreground load.
        session.setHandler(for: ForeignStockProvider.yata.hostLabel) { _ in
            await initialLoadGate.waitForRelease()
            return (initialPayload, HTTPURLResponse(
                url: ForeignStockProvider.yata.url, statusCode: 200, httpVersion: nil, headerFields: nil
            )!)
        }

        let panelLoadTask = Task { @MainActor in
            await app.foreignStocks.refreshIfDue(isConnected: true)
        }
        await initialLoadGate.waitUntilEntered()
        XCTAssertTrue(app.foreignStocks.isLoading)
        XCTAssertEqual(app.foreignStocks.activeFetchOrigin, .foreground)

        app.alertPreferences.foreignStockRestockEnabled = false
        XCTAssertFalse(app.foreignStockTimer.isRunning)
        XCTAssertTrue(app.foreignStocks.isLoading, "disabling restock alerts must not abort a panel load")
        XCTAssertNotNil(app.foreignStocks.fetchTask)

        await initialLoadGate.release()
        await panelLoadTask.value
        XCTAssertFalse(app.foreignStocks.isLoading)
        XCTAssertNil(app.foreignStocks.activeFetchOrigin)
        XCTAssertEqual(app.foreignStocks.snapshot?.entries.first(where: { $0.itemId == 206 })?.quantity, 142)

        // 2. Panel manual refresh (`refreshManually`) in flight: removing the last watch rule stops
        //    polling without aborting the manual refresh.
        app.alertPreferences.foreignStockRestockEnabled = true
        XCTAssertTrue(app.foreignStockTimer.isRunning)
        clock.advance(ForeignStockStore.minimumRefreshCooldown)

        session.setHandler(for: ForeignStockProvider.yata.hostLabel) { _ in
            await manualRefreshGate.waitForRelease()
            return (manualPayload, HTTPURLResponse(
                url: ForeignStockProvider.yata.url, statusCode: 200, httpVersion: nil, headerFields: nil
            )!)
        }

        app.foreignStocks.refreshManually(isConnected: true)
        await manualRefreshGate.waitUntilEntered()
        XCTAssertTrue(app.foreignStocks.isLoading)
        XCTAssertEqual(app.foreignStocks.activeFetchOrigin, .foreground)

        app.foreignStocks.removeWatchRule(id: rule.id)
        XCTAssertFalse(app.foreignStockTimer.isRunning)
        XCTAssertTrue(app.foreignStocks.isLoading, "removing the last watch rule must not abort a manual refresh")
        XCTAssertNotNil(app.foreignStocks.fetchTask)

        await manualRefreshGate.release()
        await app.foreignStocks.fetchTask?.value
        XCTAssertFalse(app.foreignStocks.isLoading)
        XCTAssertNil(app.foreignStocks.activeFetchOrigin)
        XCTAssertEqual(app.foreignStocks.snapshot?.entries.first(where: { $0.itemId == 206 })?.quantity, 180)
        XCTAssertTrue(notifier.sent.isEmpty)
    }

    // MARK: - Inline Watch Editor Validation, Presets, Mute State & Undo Restore

    func testBoundedIntegerInputValidatesWatchQuantityRange() {
        let range = ForeignStockLimits.minWatchQuantity...ForeignStockLimits.maxQuantity

        XCTAssertEqual(BoundedIntegerInput.value(from: "1", in: range), 1)
        XCTAssertNil(BoundedIntegerInput.errorMessage(for: "1", in: range))

        XCTAssertEqual(BoundedIntegerInput.value(from: "250", in: range), 250)
        XCTAssertNil(BoundedIntegerInput.errorMessage(for: "250", in: range))

        XCTAssertEqual(BoundedIntegerInput.value(from: "  250  ", in: range), 250)
        XCTAssertNil(BoundedIntegerInput.errorMessage(for: "  250  ", in: range))

        XCTAssertEqual(BoundedIntegerInput.value(from: "1000000", in: range), ForeignStockLimits.maxQuantity)
        XCTAssertNil(BoundedIntegerInput.errorMessage(for: "1000000", in: range))

        XCTAssertNil(BoundedIntegerInput.value(from: "", in: range))
        XCTAssertEqual(BoundedIntegerInput.errorMessage(for: "", in: range), "Enter a quantity.")

        XCTAssertNil(BoundedIntegerInput.value(from: "   ", in: range))
        XCTAssertEqual(BoundedIntegerInput.errorMessage(for: "   ", in: range), "Enter a quantity.")

        XCTAssertNil(BoundedIntegerInput.value(from: "0", in: range))
        XCTAssertEqual(BoundedIntegerInput.errorMessage(for: "0", in: range), "Quantity must be at least 1.")

        XCTAssertNil(BoundedIntegerInput.value(from: "-5", in: range))
        XCTAssertEqual(BoundedIntegerInput.errorMessage(for: "-5", in: range), "Quantity must be at least 1.")

        XCTAssertNil(BoundedIntegerInput.value(from: "-99999999999999999999999999", in: range))
        XCTAssertEqual(
            BoundedIntegerInput.errorMessage(for: "-99999999999999999999999999", in: range),
            "Quantity must be at least 1."
        )

        XCTAssertNil(BoundedIntegerInput.value(from: "1000001", in: range))
        XCTAssertNotNil(BoundedIntegerInput.errorMessage(for: "1000001", in: range))

        XCTAssertNil(BoundedIntegerInput.value(from: "99999999999999999999999999", in: range))
        XCTAssertNotNil(BoundedIntegerInput.errorMessage(for: "99999999999999999999999999", in: range))

        for invalid in ["abc", "12.5", "+250", "1,000"] {
            XCTAssertNil(BoundedIntegerInput.value(from: invalid, in: range), "expected \(invalid) to be rejected")
            XCTAssertEqual(BoundedIntegerInput.errorMessage(for: invalid, in: range), "Enter a whole number.")
        }
    }

    func testWatchQuantityPresetsDeduplicateAndSortWithTravelCapacity() {
        let standard = ForeignStockLimits.watchQuantityPresets(travelCapacity: 10)
        XCTAssertEqual(standard.map(\.quantity), [1, 10, 50, 100])
        XCTAssertEqual(standard[1].title, "Cap (10)")

        let singleCapacity = ForeignStockLimits.watchQuantityPresets(travelCapacity: 1)
        XCTAssertEqual(singleCapacity.map(\.quantity), [1, 50, 100])

        let clampedCapacity = ForeignStockLimits.watchQuantityPresets(travelCapacity: 99)
        XCTAssertEqual(clampedCapacity.map(\.quantity), [1, ForeignStockLimits.maxCapacity, 50, 100])
        XCTAssertEqual(clampedCapacity[1].title, "Cap (\(ForeignStockLimits.maxCapacity))")
    }

    func testForeignStockAlertDeliveryStateReflectsPreferencesAndReenablingResumesPolling() {
        let app = AppState(
            session: ForeignStockMockSession(),
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            time: MutableTimeSource()
        )
        app.apiKey = "valid_key"
        app.startPolling()
        app.foreignStocks.setEnabled(true)
        app.foreignStocks.addWatchRule(country: .southAfrica, itemId: 206, itemName: "Xanax", minimumQuantity: 250)

        XCTAssertEqual(app.foreignStockAlertDeliveryState, .active)
        XCTAssertFalse(app.foreignStockAlertDeliveryState.isMuted)
        XCTAssertTrue(app.foreignStockTimer.isRunning)

        app.alertPreferences.foreignStockRestockEnabled = false
        XCTAssertEqual(app.foreignStockAlertDeliveryState, .restockAlertsDisabled)
        XCTAssertTrue(app.foreignStockAlertDeliveryState.isMuted)
        XCTAssertFalse(app.foreignStockTimer.isRunning)

        app.alertPreferences.masterEnabled = false
        XCTAssertEqual(app.foreignStockAlertDeliveryState, .masterNotificationsDisabled)
        XCTAssertTrue(app.foreignStockAlertDeliveryState.isMuted)
        XCTAssertFalse(app.foreignStockTimer.isRunning)

        // Re-enabling master reveals the still-disabled restock toggle until it is also enabled.
        app.alertPreferences.masterEnabled = true
        XCTAssertEqual(app.foreignStockAlertDeliveryState, .restockAlertsDisabled)
        XCTAssertFalse(app.foreignStockTimer.isRunning)

        app.alertPreferences.foreignStockRestockEnabled = true
        XCTAssertEqual(app.foreignStockAlertDeliveryState, .active)
        XCTAssertFalse(app.foreignStockAlertDeliveryState.isMuted)
        XCTAssertTrue(app.foreignStockTimer.isRunning)
    }

    func testRestoreWatchRuleReinsertsAtOriginalIndexPersistsAndReseedsLatchAndPolling() async {
        let session = ForeignStockMockSession()
        let notifier = RecordingNotifier()
        let defaults = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: clock,
            notifier: notifier
        )
        app.apiKey = "valid_key"
        app.startPolling()
        app.foreignStocks.setEnabled(true)

        // Load a snapshot where Xanax is already above 250.
        session.setResponse(
            for: ForeignStockProvider.yata.hostLabel,
            body: Self.makeYATAPayload(xanaxQty: 300, camelQty: 10, timestamp: 1_700_000_000)
        )
        await app.foreignStocks.refreshIfDue(isConnected: true)

        let first = app.foreignStocks.addWatchRule(
            country: .mexico, itemId: 258, itemName: "Jaguar Plushie", minimumQuantity: 10, enabled: false
        )
        let middle = app.foreignStocks.addWatchRule(
            country: .southAfrica, itemId: 206, itemName: "Xanax", minimumQuantity: 250, enabled: true
        )
        let last = app.foreignStocks.addWatchRule(
            country: .uae, itemId: 384, itemName: "Camel Plushie", minimumQuantity: 50, enabled: false
        )
        XCTAssertEqual(app.foreignStocks.watchRules.map(\.id), [first.id, middle.id, last.id])
        XCTAssertTrue(app.foreignStockTimer.isRunning)

        // Removing the only active rule stops background polling.
        app.foreignStocks.removeWatchRule(id: middle.id)
        XCTAssertEqual(app.foreignStocks.watchRules.map(\.id), [first.id, last.id])
        XCTAssertFalse(app.foreignStockTimer.isRunning)

        // Undoing restores the exact rule at index 1, persists it, re-seeds the latch, and resumes polling.
        XCTAssertTrue(app.foreignStocks.restoreWatchRule(middle, at: 1))
        XCTAssertEqual(app.foreignStocks.watchRules, [first, middle, last])
        XCTAssertEqual(app.foreignStocks.watchRule(id: middle.id), middle)
        XCTAssertTrue(app.foreignStocks.watchedRuleIDs.contains(middle.id))
        XCTAssertTrue(app.foreignStockTimer.isRunning)

        // Duplicate restore is ignored cleanly.
        XCTAssertFalse(app.foreignStocks.restoreWatchRule(middle, at: 1))
        XCTAssertEqual(app.foreignStocks.watchRules.count, 3)

        // Persistence round-trip preserves order, threshold, and enabled state.
        let reloaded = ForeignStockStore(session: session, defaults: defaults, time: clock)
        XCTAssertEqual(reloaded.watchRules, [first, middle, last])

        // Rising-edge latch was re-seeded on restore: staying at 300 stays silent, dropping and restocking fires.
        clock.advance(ForeignStockStore.minimumRefreshCooldown)
        await app.foreignStocks.refreshIfDue(isConnected: true)
        XCTAssertTrue(notifier.sent.isEmpty, "restored rule already above threshold should not fire immediately")

        clock.advance(ForeignStockStore.minimumRefreshCooldown)
        session.setResponse(
            for: ForeignStockProvider.yata.hostLabel,
            body: Self.makeYATAPayload(xanaxQty: 100, camelQty: 10, timestamp: 1_700_000_120)
        )
        await app.foreignStocks.refreshIfDue(isConnected: true)
        XCTAssertTrue(notifier.sent.isEmpty)

        clock.advance(ForeignStockStore.minimumRefreshCooldown)
        session.setResponse(
            for: ForeignStockProvider.yata.hostLabel,
            body: Self.makeYATAPayload(xanaxQty: 260, camelQty: 10, timestamp: 1_700_000_240)
        )
        await app.foreignStocks.refreshIfDue(isConnected: true)
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent.first?.type, .foreignStockRestock)
    }

    func testWatchRuleLookupIndexesStaySyncedAcrossCRUDAndReload() {
        let defaults = UserDefaults.createMockDefaults()
        let store = ForeignStockStore(
            session: ForeignStockMockSession(),
            defaults: defaults,
            time: MutableTimeSource()
        )
        XCTAssertTrue(store.watchRulesByID.isEmpty)
        XCTAssertTrue(store.watchedRuleIDs.isEmpty)
        XCTAssertNil(store.watchRule(id: "South Africa:206"))

        // Add two rules.
        let xanax = store.addWatchRule(country: .southAfrica, itemId: 206, itemName: "Xanax", minimumQuantity: 50)
        let camel = store.addWatchRule(country: .uae, itemId: 384, itemName: "Camel Plushie", minimumQuantity: 25)
        XCTAssertEqual(store.watchedRuleIDs, [xanax.id, camel.id])
        XCTAssertEqual(store.watchRulesByID[xanax.id], xanax)
        XCTAssertEqual(store.watchRulesByID[camel.id], camel)
        XCTAssertEqual(store.watchRule(id: xanax.id), xanax)
        let xanaxEntry = ForeignStockEntry(
            itemId: 206,
            name: "Xanax",
            country: .southAfrica,
            quantity: 100,
            buyPrice: 740_000,
            updatedAt: 1_700_000_000
        )
        XCTAssertEqual(store.watchRule(for: xanaxEntry), xanax)

        // Upsert via addWatchRule updates index in place without duplicating IDs.
        let upserted = store.addWatchRule(country: .southAfrica, itemId: 206, itemName: "Xanax", minimumQuantity: 120)
        XCTAssertEqual(store.watchRules.count, 2)
        XCTAssertEqual(store.watchedRuleIDs, [xanax.id, camel.id])
        XCTAssertEqual(store.watchRule(id: xanax.id), upserted)
        XCTAssertEqual(store.watchRulesByID[xanax.id]?.minimumQuantity, 120)

        // Update fields keeps both indexes synchronized.
        store.updateWatchRule(id: camel.id, minimumQuantity: 75, enabled: false, itemName: "Camel Plushie Deluxe")
        XCTAssertEqual(store.watchRule(id: camel.id)?.minimumQuantity, 75)
        XCTAssertEqual(store.watchRule(id: camel.id)?.enabled, false)
        XCTAssertEqual(store.watchRule(id: camel.id)?.itemName, "Camel Plushie Deluxe")
        XCTAssertEqual(store.watchRulesByID[camel.id], store.watchRule(id: camel.id))
        XCTAssertEqual(store.watchedRuleIDs, [xanax.id, camel.id])

        // Reloading from UserDefaults populates cached indexes immediately.
        let reloaded = ForeignStockStore(
            session: ForeignStockMockSession(),
            defaults: defaults,
            time: MutableTimeSource()
        )
        XCTAssertEqual(reloaded.watchedRuleIDs, [xanax.id, camel.id])
        XCTAssertEqual(reloaded.watchRule(id: xanax.id)?.minimumQuantity, 120)
        XCTAssertEqual(reloaded.watchRule(id: camel.id)?.enabled, false)
        XCTAssertEqual(reloaded.watchRule(id: camel.id)?.itemName, "Camel Plushie Deluxe")

        // Removing rules removes them from both indexes.
        reloaded.removeWatchRule(id: xanax.id)
        XCTAssertNil(reloaded.watchRule(id: xanax.id))
        XCTAssertNil(reloaded.watchRulesByID[xanax.id])
        XCTAssertEqual(reloaded.watchedRuleIDs, [camel.id])

        reloaded.removeWatchRule(id: camel.id)
        XCTAssertTrue(reloaded.watchRulesByID.isEmpty)
        XCTAssertTrue(reloaded.watchedRuleIDs.isEmpty)
        XCTAssertNil(reloaded.watchRule(id: camel.id))
    }

    func testCoordinatorComputesOrphanedWatchRulesForPresentAndNilSnapshotsWithoutTimerRecompute() async throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let store = ForeignStockStore(
            session: ForeignStockMockSession(),
            defaults: .createMockDefaults(),
            time: clock
        )
        let lookups = ItemCatalogLookups(prices: [206: 830_000], types: [206: "Drug"])
        let presentRule = store.addWatchRule(country: .southAfrica, itemId: 206, itemName: "Xanax", minimumQuantity: 50)
        let orphanRule = store.addWatchRule(country: .japan, itemId: 9999, itemName: "Retired Souvenir", minimumQuantity: 10)

        let recorder = OrphanComputationRecorder()
        let coordinator = ForeignStockRowCoordinator(searchDebounceDuration: .zero) { input in
            await recorder.record(
                hadSnapshot: input.snapshot != nil,
                hadPreclassified: input.preclassifiedEntries != nil,
                hadCachedSnapshotEntryIDs: input.snapshotEntryIDs != nil,
                search: input.query.search
            )
            return await ForeignStockRowCoordinator.defaultWorker(input)
        }

        func makeTokens(snapshotVersion: UInt, watchedOnly: Bool) -> ForeignStockRowCoordinator.VersionTokens {
            ForeignStockRowCoordinator.VersionTokens(
                snapshotVersion: snapshotVersion,
                catalogLookupsVersion: 1,
                watchlistPricesVersion: 1,
                watchRulesVersion: watchedOnly ? store.watchRulesVersion : 0
            )
        }

        // 1. Nil snapshot + watchedOnly: orphanedWatchRules still computes off-actor.
        let watchedQuery = ForeignStockFilterQuery(watchedOnly: true, watchedRuleIDs: store.watchedRuleIDs)
        coordinator.schedule(
            snapshot: nil,
            catalogLookups: lookups,
            watchlistPrices: [:],
            watchRules: store.watchRules,
            query: watchedQuery,
            versionTokens: makeTokens(snapshotVersion: 0, watchedOnly: true),
            debounced: false
        )
        await coordinator.computeTask?.value
        XCTAssertTrue(coordinator.rows.isEmpty)
        XCTAssertEqual(coordinator.orphanedWatchRules, [orphanRule, presentRule])

        // Timer ticks with unchanged tokens must not recompute while snapshot is nil.
        for _ in 0..<3 {
            clock.advance(1)
            coordinator.schedule(
                snapshot: nil,
                catalogLookups: lookups,
                watchlistPrices: [:],
                watchRules: store.watchRules,
                query: watchedQuery,
                versionTokens: makeTokens(snapshotVersion: 0, watchedOnly: true),
                debounced: false
            )
        }
        await coordinator.computeTask?.value
        let countAfterNilTicks = await recorder.events.count
        XCTAssertEqual(countAfterNilTicks, 1)

        // Disabling watchedOnly while snapshot is nil clears orphanedWatchRules.
        coordinator.schedule(
            snapshot: nil,
            catalogLookups: lookups,
            watchlistPrices: [:],
            watchRules: [],
            query: ForeignStockFilterQuery(watchedOnly: false),
            versionTokens: makeTokens(snapshotVersion: 0, watchedOnly: false),
            debounced: false
        )
        XCTAssertTrue(coordinator.orphanedWatchRules.isEmpty)

        // 2. Present snapshot + watchedOnly: separates present rows from orphaned rules and caches snapshotEntryIDs.
        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: clock.now)
        )
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: lookups,
            watchlistPrices: [:],
            watchRules: store.watchRules,
            query: watchedQuery,
            versionTokens: makeTokens(snapshotVersion: 1, watchedOnly: true),
            debounced: false
        )
        await coordinator.computeTask?.value
        XCTAssertEqual(coordinator.rows.map(\.id), [presentRule.id])
        XCTAssertEqual(coordinator.orphanedWatchRules, [orphanRule])

        // Search and watch-rule edits on the same snapshot reuse cached classified entries and snapshotEntryIDs.
        store.updateWatchRule(id: orphanRule.id, minimumQuantity: 25)
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: lookups,
            watchlistPrices: [:],
            watchRules: store.watchRules,
            query: ForeignStockFilterQuery(search: "retired", watchedOnly: true, watchedRuleIDs: store.watchedRuleIDs),
            versionTokens: makeTokens(snapshotVersion: 1, watchedOnly: true),
            debounced: false
        )
        await coordinator.computeTask?.value
        XCTAssertTrue(coordinator.rows.isEmpty)
        XCTAssertEqual(coordinator.orphanedWatchRules.count, 1)
        XCTAssertEqual(coordinator.orphanedWatchRules.first?.minimumQuantity, 25)

        // Repeated timer ticks with unchanged tokens do not recompute.
        for _ in 0..<3 {
            clock.advance(1)
            coordinator.schedule(
                snapshot: snapshot,
                catalogLookups: lookups,
                watchlistPrices: [:],
                watchRules: store.watchRules,
                query: ForeignStockFilterQuery(search: "retired", watchedOnly: true, watchedRuleIDs: store.watchedRuleIDs),
                versionTokens: makeTokens(snapshotVersion: 1, watchedOnly: true),
                debounced: false
            )
        }
        await coordinator.computeTask?.value

        let events = await recorder.events
        XCTAssertEqual(events.count, 3)
        XCTAssertEqual(events.map(\.hadSnapshot), [false, true, true])
        XCTAssertEqual(events.map(\.hadPreclassified), [false, false, true])
        XCTAssertEqual(events.map(\.hadCachedSnapshotEntryIDs), [false, false, true])
    }

    func testTwoThousandEntryWatchRuleLookupAndOrphanedReadBenchmark() async {
        let count = ForeignStockLimits.maxEntries
        let destinations = TornDestination.allCases
        var entries: [ForeignStockEntry] = []
        entries.reserveCapacity(count)
        var catalogPrices: [Int: Int] = [:]
        var catalogTypes: [Int: String] = [:]
        catalogPrices.reserveCapacity(count)
        catalogTypes.reserveCapacity(count)

        for i in 1...count {
            let country = destinations[i % destinations.count]
            entries.append(ForeignStockEntry(
                itemId: i,
                name: "Foreign Item \(i)",
                country: country,
                quantity: (i * 13) % 500,
                buyPrice: 1_000 + (i % 50) * 500,
                updatedAt: 1_700_000_000 + (i % 1_000)
            ))
            catalogPrices[i] = 5_000 + (i % 100) * 1_000
            catalogTypes[i] = "Plushie"
        }

        let store = ForeignStockStore(
            session: ForeignStockMockSession(),
            defaults: .createMockDefaults(),
            time: MutableTimeSource()
        )
        // Seed 100 watched rules (80 present, 20 orphaned).
        for i in 1...80 {
            let entry = entries[i * 10]
            store.addWatchRule(country: entry.country, itemId: entry.itemId, itemName: entry.name)
        }
        for i in 1...20 {
            store.addWatchRule(country: .japan, itemId: count + i, itemName: "Orphan Item \(i)")
        }
        XCTAssertEqual(store.watchedRuleIDs, Set(store.watchRules.map(\.id)))

        let snapshot = ForeignStockSnapshot(
            provider: .yata,
            fetchedAt: Date(timeIntervalSince1970: 1_700_000_500),
            entries: entries,
            countryUpdatedAt: [:]
        )
        let lookups = ItemCatalogLookups(prices: catalogPrices, types: catalogTypes)
        let query = ForeignStockFilterQuery(watchedOnly: true, watchedRuleIDs: store.watchedRuleIDs)

        let coordinator = ForeignStockRowCoordinator(searchDebounceDuration: .zero)
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: lookups,
            watchlistPrices: [:],
            watchRules: store.watchRules,
            query: query,
            debounced: false
        )
        await coordinator.computeTask?.value
        XCTAssertEqual(coordinator.orphanedWatchRules.count, 20)

        let clock = ContinuousClock()

        // 1. Precomputed coordinator.orphanedWatchRules read vs synchronous 2,000-entry rebuild.
        let syncOrphanStart = clock.now
        let syncOrphans = ForeignStockCatalog.orphanedWatchRules(
            from: store.watchRules,
            snapshot: snapshot,
            catalogTypes: catalogTypes,
            query: query
        )
        let syncOrphanDuration = clock.now - syncOrphanStart

        let precomputedOrphanStart = clock.now
        let precomputedOrphans = coordinator.orphanedWatchRules
        let precomputedOrphanDuration = clock.now - precomputedOrphanStart

        XCTAssertEqual(precomputedOrphans, syncOrphans)
        XCTAssertLessThan(
            precomputedOrphanDuration,
            syncOrphanDuration,
            "Reading precomputed orphanedWatchRules (\(precomputedOrphanDuration)) must be faster than synchronous 2,000-entry orphaned scan (\(syncOrphanDuration))"
        )

        // 2. Indexed O(1) watchRule(id:) lookup vs O(W) linear scan across 2,000 entries.
        let rulesSnapshot = store.watchRules
        let linearStart = clock.now
        var linearHits = 0
        for entry in entries {
            let entryID = entry.id
            if rulesSnapshot.first(where: { $0.id == entryID }) != nil {
                linearHits += 1
            }
        }
        let linearDuration = clock.now - linearStart

        let indexedStart = clock.now
        var indexedHits = 0
        for entry in entries {
            if store.watchRule(for: entry) != nil {
                indexedHits += 1
            }
        }
        let indexedDuration = clock.now - indexedStart

        XCTAssertEqual(indexedHits, linearHits)
        XCTAssertEqual(indexedHits, 80)
        XCTAssertLessThan(
            indexedDuration,
            linearDuration,
            "Indexed watchRule(for:) lookups (\(indexedDuration)) must be faster than linear scans (\(linearDuration))"
        )
    }

    private static func makeYATAPayload(xanaxQty: Int, camelQty: Int, timestamp: Int) -> Data {
        Data("""
        {
          "stocks": {
            "sou": {
              "update": \(timestamp),
              "stocks": [
                {"id": 206, "name": "Xanax", "quantity": \(xanaxQty), "cost": 740000}
              ]
            },
            "uae": {
              "update": \(timestamp),
              "stocks": [
                {"id": 384, "name": "Camel Plushie", "quantity": \(camelQty), "cost": 14000}
              ]
            }
          },
          "timestamp": \(timestamp)
        }
        """.utf8)
    }

    func testPostForeignStockRestockAlertsFormatsZeroSingleAndMultiAlertBatches() {
        let notifier = RecordingNotifier()
        let state = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            notifier: notifier
        )

        func makeAlert(country: TornDestination, id: Int, name: String, quantity: Int, buyPrice: Int) -> ForeignStockRestockAlert {
            let rule = ForeignStockWatchRule(
                country: country,
                itemId: id,
                itemName: name,
                minimumQuantity: 10,
                enabled: true
            )
            let entry = ForeignStockEntry(
                itemId: id,
                name: name,
                country: country,
                quantity: quantity,
                buyPrice: buyPrice,
                updatedAt: 1_700_000_000
            )
            return ForeignStockRestockAlert(rule: rule, entry: entry)
        }

        let alerts = [
            makeAlert(country: .mexico, id: 258, name: "Jaguar Plushie", quantity: 120, buyPrice: 10_000),
            makeAlert(country: .uae, id: 384, name: "Camel Plushie", quantity: 45, buyPrice: 14_000),
            makeAlert(country: .southAfrica, id: 206, name: "Xanax", quantity: 18, buyPrice: 750_000),
            makeAlert(country: .japan, id: 277, name: "Cherry Blossom", quantity: 250, buyPrice: 500),
        ]

        state.postForeignStockRestockAlerts([])
        XCTAssertTrue(notifier.sent.isEmpty)

        state.postForeignStockRestockAlerts([alerts[0]])
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent.last?.title, "Restock Alert: Jaguar Plushie")
        XCTAssertEqual(
            notifier.sent.last?.body,
            "\(TornDestination.mexico.rawValue) has \(TornFormatter.formatNumber(120)) in stock (Buy \(TornFormatter.formatMoney(10_000)))"
        )
        XCTAssertEqual(notifier.sent.last?.type, .foreignStockRestock)

        state.postForeignStockRestockAlerts(Array(alerts.prefix(2)))
        XCTAssertEqual(notifier.sent.last?.title, "2 foreign stock restocks")
        XCTAssertEqual(
            notifier.sent.last?.body,
            "Jaguar Plushie (\(TornDestination.mexico.rawValue)), Camel Plushie (\(TornDestination.uae.rawValue))"
        )

        state.postForeignStockRestockAlerts(Array(alerts.prefix(3)))
        XCTAssertEqual(notifier.sent.last?.title, "3 foreign stock restocks")
        XCTAssertEqual(
            notifier.sent.last?.body,
            "Jaguar Plushie (\(TornDestination.mexico.rawValue)), Camel Plushie (\(TornDestination.uae.rawValue)), Xanax (\(TornDestination.southAfrica.rawValue))"
        )

        state.postForeignStockRestockAlerts(alerts)
        XCTAssertEqual(notifier.sent.last?.title, "4 foreign stock restocks")
        XCTAssertEqual(
            notifier.sent.last?.body,
            "Jaguar Plushie (\(TornDestination.mexico.rawValue)), Camel Plushie (\(TornDestination.uae.rawValue)), Xanax (\(TornDestination.southAfrica.rawValue)) +1 more"
        )
    }

    // MARK: - Fits Timer Window Filter

    func testFitsTimerWindowFiltersOutConflictingDestinationsAndPreservesAllWhenDisabled() throws {
        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: Date())
        )
        // sampleYATAPayload contains Mexico (2 items: 258, 260), UAE (384), South Africa (206).
        // Under airstrip: Mexico RT = 34m, UAE RT = 360m, South Africa RT = 394m.
        let now = 1_700_000_000
        var timerSnapshot = NextActionSnapshot(now: now)
        timerSnapshot.drugReadyAt = now + 60 * 60 // 60m: Mexico fits, UAE & South Africa conflict

        let conflicting = Set(
            TravelConflictEvaluator.summariesByDestination(
                method: .airstrip,
                snapshot: timerSnapshot
            ).keys
        )
        XCTAssertFalse(conflicting.contains(.mexico))
        XCTAssertTrue(conflicting.contains(.uae))
        XCTAssertTrue(conflicting.contains(.southAfrica))

        let catalogPrices = [258: 20_000, 260: 3_000, 384: 64_000, 206: 830_000]
        let catalogTypes = [258: "Plushie", 260: "Flower", 384: "Plushie", 206: "Drug"]

        let filtered = ForeignStockCatalog.rows(
            from: snapshot,
            catalogPrices: catalogPrices,
            watchlistPrices: [:],
            catalogTypes: catalogTypes,
            capacity: 10,
            flightMethod: .airstrip,
            fitsTimerWindow: true,
            conflictingDestinations: conflicting
        )
        XCTAssertEqual(Set(filtered.map(\.entry.country)), [.mexico])
        XCTAssertEqual(Set(filtered.map(\.entry.itemId)), [258, 260])

        // Disabled preserves all rows even when conflictingDestinations is populated
        let unfiltered = ForeignStockCatalog.rows(
            from: snapshot,
            catalogPrices: catalogPrices,
            watchlistPrices: [:],
            catalogTypes: catalogTypes,
            capacity: 10,
            flightMethod: .airstrip,
            fitsTimerWindow: false,
            conflictingDestinations: conflicting
        )
        XCTAssertEqual(unfiltered.count, 4)
        XCTAssertEqual(Set(unfiltered.map(\.entry.country)), [.mexico, .uae, .southAfrica])
    }

    func testFitsTimerWindowWithNoDeadlinesPreservesAllRowsAndCoordinatorAppliesFilter() async throws {
        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: Date())
        )
        let catalogLookups = ItemCatalogLookups(
            prices: [258: 20_000, 260: 3_000, 384: 64_000, 206: 830_000],
            types: [258: "Plushie", 260: "Flower", 384: "Plushie", 206: "Drug"]
        )
        let coordinator = ForeignStockRowCoordinator(searchDebounceDuration: .zero)

        // No active deadlines -> empty conflictingDestinations -> all 4 rows preserved
        let noDeadlinesQuery = ForeignStockFilterQuery(
            capacity: 10,
            flightMethod: .standard,
            fitsTimerWindow: true,
            conflictingDestinations: []
        )
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: catalogLookups,
            watchlistPrices: [:],
            query: noDeadlinesQuery,
            debounced: false
        )
        await coordinator.computeTask?.value
        XCTAssertEqual(coordinator.rows.count, 4)

        // Deadline in 10m conflicts with every destination -> 0 rows and orphaned rules filtered
        let orphanedMexico = ForeignStockWatchRule(country: .mexico, itemId: 999, itemName: "Orphan Mexico")
        let orphanedJapan = ForeignStockWatchRule(country: .japan, itemId: 998, itemName: "Orphan Japan")
        let allConflictingQuery = ForeignStockFilterQuery(
            capacity: 10,
            flightMethod: .airstrip,
            watchedOnly: true,
            watchedRuleIDs: [orphanedMexico.id, orphanedJapan.id],
            fitsTimerWindow: true,
            conflictingDestinations: Set(TornDestination.allCases)
        )
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: catalogLookups,
            watchlistPrices: [:],
            watchRules: [orphanedMexico, orphanedJapan],
            query: allConflictingQuery,
            debounced: false
        )
        await coordinator.computeTask?.value
        XCTAssertTrue(coordinator.rows.isEmpty)
        XCTAssertTrue(coordinator.orphanedWatchRules.isEmpty)
    }

    func testTimerFilterIsBlamedOnlyWhenItActuallyHidesMatches() throws {
        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: Date())
        )
        var query = ForeignStockFilterQuery(
            capacity: 10,
            flightMethod: .standard,
            fitsTimerWindow: true,
            conflictingDestinations: Set(TornDestination.allCases)
        )
        func hidesMatches(_ watchRules: [ForeignStockWatchRule] = []) -> Bool {
            ForeignStockCatalog.timerFilterHidesMatches(
                from: snapshot, catalogTypes: [:], watchRules: watchRules, query: query
            )
        }

        XCTAssertTrue(hidesMatches())

        // A search that matches nothing is empty because of the search, not the timers.
        query.search = "no such item"
        XCTAssertFalse(hidesMatches())

        // An orphaned watch rule is a match the timer filter hides too.
        let orphan = ForeignStockWatchRule(country: .japan, itemId: 998, itemName: "Orphan Japan")
        query.search = "Orphan"
        query.watchedOnly = true
        query.watchedRuleIDs = [orphan.id]
        XCTAssertTrue(hidesMatches([orphan]))

        query.fitsTimerWindow = false
        XCTAssertFalse(hidesMatches([orphan]))
    }

    func testPreclassifiedTimerFilterHidesMatchesMatchesSnapshotOverloadAndNilSnapshotOrphans() throws {
        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: Date())
        )
        let catalogTypes = [258: "Plushie", 260: "Flower", 384: "Plushie", 206: "Drug"]
        let classified = ForeignStockCatalog.classifyEntries(from: snapshot, catalogTypes: catalogTypes)
        let entryIDs = Set(snapshot.entries.map(\.id))
        let orphan = ForeignStockWatchRule(country: .japan, itemId: 998, itemName: "Orphan Japan")

        let queries: [ForeignStockFilterQuery] = [
            ForeignStockFilterQuery(
                capacity: 10,
                flightMethod: .standard,
                fitsTimerWindow: true,
                conflictingDestinations: Set(TornDestination.allCases)
            ),
            ForeignStockFilterQuery(
                capacity: 10,
                flightMethod: .standard,
                search: "no such item",
                fitsTimerWindow: true,
                conflictingDestinations: Set(TornDestination.allCases)
            ),
            ForeignStockFilterQuery(
                capacity: 10,
                flightMethod: .standard,
                search: "Orphan",
                watchedOnly: true,
                watchedRuleIDs: [orphan.id],
                fitsTimerWindow: true,
                conflictingDestinations: Set(TornDestination.allCases)
            ),
            ForeignStockFilterQuery(
                capacity: 10,
                flightMethod: .standard,
                fitsTimerWindow: false,
                conflictingDestinations: Set(TornDestination.allCases)
            ),
        ]

        for query in queries {
            let expected = ForeignStockCatalog.timerFilterHidesMatches(
                from: snapshot,
                catalogTypes: catalogTypes,
                watchRules: [orphan],
                query: query
            )
            let actual = ForeignStockCatalog.timerFilterHidesMatches(
                from: classified,
                snapshotEntryIDs: entryIDs,
                catalogTypes: catalogTypes,
                watchRules: [orphan],
                query: query
            )
            XCTAssertEqual(actual, expected)
        }

        // Nil snapshot (empty classified entries) with watchedOnly still checks watchRules.
        let nilSnapshotQuery = ForeignStockFilterQuery(
            capacity: 10,
            flightMethod: .standard,
            watchedOnly: true,
            watchedRuleIDs: [orphan.id],
            fitsTimerWindow: true,
            conflictingDestinations: [.japan]
        )
        XCTAssertTrue(
            ForeignStockCatalog.timerFilterHidesMatches(
                from: [],
                snapshotEntryIDs: nil,
                catalogTypes: catalogTypes,
                watchRules: [orphan],
                query: nilSnapshotQuery
            )
        )
    }

    func testCoordinatorTimerFilterHidesMatchesTracksHiddenEntriesOrphansNonMatchingSearchAndClear() async throws {
        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: Date())
        )
        let catalogLookups = ItemCatalogLookups(
            prices: [258: 20_000, 260: 3_000, 384: 64_000, 206: 830_000],
            types: [258: "Plushie", 260: "Flower", 384: "Plushie", 206: "Drug"]
        )
        let coordinator = ForeignStockRowCoordinator(searchDebounceDuration: .zero)

        // 1. All matching entries hidden by timer filter -> timerFilterHidesMatches is true.
        let hiddenEntriesQuery = ForeignStockFilterQuery(
            capacity: 10,
            flightMethod: .standard,
            fitsTimerWindow: true,
            conflictingDestinations: Set(TornDestination.allCases)
        )
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: catalogLookups,
            watchlistPrices: [:],
            query: hiddenEntriesQuery,
            debounced: false
        )
        await coordinator.computeTask?.value
        XCTAssertTrue(coordinator.rows.isEmpty)
        XCTAssertTrue(coordinator.orphanedWatchRules.isEmpty)
        XCTAssertTrue(coordinator.timerFilterHidesMatches)

        // 2. Non-matching search -> empty due to search, not timer filter.
        var noMatchQuery = hiddenEntriesQuery
        noMatchQuery.search = "nonexistent item"
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: catalogLookups,
            watchlistPrices: [:],
            query: noMatchQuery,
            debounced: false
        )
        await coordinator.computeTask?.value
        XCTAssertTrue(coordinator.rows.isEmpty)
        XCTAssertFalse(coordinator.timerFilterHidesMatches)

        // 3. Partial conflict leaving visible rows -> timerFilterHidesMatches is false.
        let partialConflictQuery = ForeignStockFilterQuery(
            capacity: 10,
            flightMethod: .airstrip,
            fitsTimerWindow: true,
            conflictingDestinations: [.uae, .southAfrica]
        )
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: catalogLookups,
            watchlistPrices: [:],
            query: partialConflictQuery,
            debounced: false
        )
        await coordinator.computeTask?.value
        XCTAssertEqual(coordinator.rows.count, 2)
        XCTAssertFalse(coordinator.timerFilterHidesMatches)

        // 4. Hidden orphaned watch rule with snapshot present -> timerFilterHidesMatches is true.
        let orphan = ForeignStockWatchRule(country: .japan, itemId: 998, itemName: "Orphan Japan")
        let hiddenOrphanQuery = ForeignStockFilterQuery(
            capacity: 10,
            flightMethod: .standard,
            search: "Orphan",
            watchedOnly: true,
            watchedRuleIDs: [orphan.id],
            fitsTimerWindow: true,
            conflictingDestinations: [.japan]
        )
        coordinator.schedule(
            snapshot: snapshot,
            catalogLookups: catalogLookups,
            watchlistPrices: [:],
            watchRules: [orphan],
            query: hiddenOrphanQuery,
            debounced: false
        )
        await coordinator.computeTask?.value
        XCTAssertTrue(coordinator.rows.isEmpty)
        XCTAssertTrue(coordinator.orphanedWatchRules.isEmpty)
        XCTAssertTrue(coordinator.timerFilterHidesMatches)

        // 5. Hidden orphaned watch rule with nil snapshot and watchedOnly -> timerFilterHidesMatches is true.
        coordinator.schedule(
            snapshot: nil,
            catalogLookups: catalogLookups,
            watchlistPrices: [:],
            watchRules: [orphan],
            query: hiddenOrphanQuery,
            debounced: false
        )
        await coordinator.computeTask?.value
        XCTAssertTrue(coordinator.rows.isEmpty)
        XCTAssertTrue(coordinator.orphanedWatchRules.isEmpty)
        XCTAssertTrue(coordinator.timerFilterHidesMatches)

        // 6. clear() (triggered by nil snapshot without watchedOnly) resets timerFilterHidesMatches to false.
        coordinator.schedule(
            snapshot: nil,
            catalogLookups: catalogLookups,
            watchlistPrices: [:],
            watchRules: [],
            query: hiddenEntriesQuery,
            debounced: false
        )
        XCTAssertFalse(coordinator.timerFilterHidesMatches)
        XCTAssertFalse(coordinator.hasComputedRows)
    }

    func testTimerConflictStateDistinguishesUnavailableNoDeadlinesAndActive() throws {
        let unavailable = ForeignStockPanel.TimerConflictState.unavailable
        XCTAssertFalse(unavailable.isAvailable)
        XCTAssertFalse(unavailable.hasActiveDeadlines)
        XCTAssertTrue(unavailable.summaries.isEmpty)
        XCTAssertEqual(unavailable.toggleHelpText, "Timer filtering applies only while in Torn.")
        XCTAssertEqual(unavailable.toggleAccessibilityHint, "Timer filtering applies only while in Torn")

        let noDeadlines = ForeignStockPanel.TimerConflictState.noActiveDeadlines
        XCTAssertTrue(noDeadlines.isAvailable)
        XCTAssertFalse(noDeadlines.hasActiveDeadlines)
        XCTAssertTrue(noDeadlines.summaries.isEmpty)
        XCTAssertEqual(
            noDeadlines.toggleHelpText,
            "No active bar, cooldown, OC, or Ranked War timers right now."
        )
        XCTAssertEqual(
            noDeadlines.toggleAccessibilityHint,
            "No active bar, cooldown, Organized Crime, or Ranked War timers right now"
        )

        let now = 1_700_000_000
        var snapshot = NextActionSnapshot(now: now)
        snapshot.drugReadyAt = now + 30 * 60
        let summary = try XCTUnwrap(
            TravelConflictEvaluator.summariesByDestination(method: .standard, snapshot: snapshot)[.mexico]
        )
        let active = ForeignStockPanel.TimerConflictState.active([.mexico: summary])
        XCTAssertTrue(active.isAvailable)
        XCTAssertTrue(active.hasActiveDeadlines)
        XCTAssertEqual(active.summaries[.mexico], summary)
        XCTAssertEqual(
            active.toggleHelpText,
            "Hide flights whose round trip overlaps an active bar, cooldown, OC, or Ranked War timer."
        )
        XCTAssertEqual(
            active.toggleAccessibilityHint,
            "Hides destinations whose round-trip flight overlaps an active bar, cooldown, Organized Crime, or Ranked War timer"
        )
    }

    func testSecondaryFilterCountExcludesTimerFilterWhenAwayFromTorn() {
        XCTAssertEqual(
            ForeignStockPanel.secondaryFilterCount(
                selectedCountry: nil,
                selectedItemType: .all,
                inStockOnly: false,
                watchedOnly: false,
                fitsTimerWindow: true,
                isTimerFilterAvailable: true
            ),
            1
        )
        XCTAssertEqual(
            ForeignStockPanel.secondaryFilterCount(
                selectedCountry: nil,
                selectedItemType: .all,
                inStockOnly: false,
                watchedOnly: false,
                fitsTimerWindow: true,
                isTimerFilterAvailable: false
            ),
            0
        )
        XCTAssertEqual(
            ForeignStockPanel.secondaryFilterCount(
                selectedCountry: .mexico,
                selectedItemType: .plushie,
                inStockOnly: true,
                watchedOnly: true,
                fitsTimerWindow: true,
                isTimerFilterAvailable: false
            ),
            4
        )
    }

    func testClearingFiltersResetsTimerFilterInTornAndPreservesItAbroad() {
        let activeFilters = ForeignStockFilterPreferences(
            itemType: .plushie,
            inStockOnly: true,
            watchedOnly: true,
            fitsTimerWindow: true,
            sort: .profitPerTrip
        )

        let clearedInTorn = ForeignStockPanel.clearingFilters(
            activeFilters,
            isTimerFilterAvailable: true
        )
        XCTAssertEqual(
            clearedInTorn,
            ForeignStockFilterPreferences(
                itemType: .all,
                inStockOnly: false,
                watchedOnly: false,
                fitsTimerWindow: false,
                sort: .profitPerTrip
            )
        )

        let clearedAbroad = ForeignStockPanel.clearingFilters(
            activeFilters,
            isTimerFilterAvailable: false
        )
        XCTAssertEqual(
            clearedAbroad,
            ForeignStockFilterPreferences(
                itemType: .all,
                inStockOnly: false,
                watchedOnly: false,
                fitsTimerWindow: true,
                sort: .profitPerTrip
            )
        )

        XCTAssertEqual(
            ForeignStockPanel.secondaryFilterCount(
                selectedCountry: nil,
                selectedItemType: clearedAbroad.itemType,
                inStockOnly: clearedAbroad.inStockOnly,
                watchedOnly: clearedAbroad.watchedOnly,
                fitsTimerWindow: clearedAbroad.fitsTimerWindow,
                isTimerFilterAvailable: false
            ),
            0
        )
        XCTAssertEqual(
            ForeignStockPanel.secondaryFilterCount(
                selectedCountry: nil,
                selectedItemType: clearedAbroad.itemType,
                inStockOnly: clearedAbroad.inStockOnly,
                watchedOnly: clearedAbroad.watchedOnly,
                fitsTimerWindow: clearedAbroad.fitsTimerWindow,
                isTimerFilterAvailable: true
            ),
            1
        )
    }

    func testFlightMethodPickerMetadataMatchesTravelViewContract() {
        XCTAssertEqual(FlightMethodPicker.accessibilityLabelText, "Flight time estimate method")
        XCTAssertEqual(
            FlightMethodPicker.helpText,
            "Airstrip requires the Private Island Airstrip upgrade and a hired pilot; WLT Private Jet requires the Wind Lines Travel stock benefit block; Business Class requires a Business Class Ticket."
        )
        XCTAssertEqual(
            TornDestination.FlightMethod.allCases.map(\.rawValue),
            ["Standard", "Airstrip + pilot", "WLT Private Jet", "Business Class"]
        )
    }

    func testFilterToggleAccessibilityHintMentionsFlightMethodWhenCollapsed() {
        XCTAssertEqual(
            ForeignStockPanel.filterToggleAccessibilityHint(isExpanded: false),
            "Shows capacity, flight method, country, type, stock, timer window, and sort filters"
        )
        XCTAssertEqual(
            ForeignStockPanel.filterToggleAccessibilityHint(isExpanded: true),
            "Hides secondary foreign stock filters"
        )
    }

    func testFootnoteUpdatesForAllFlightMethods() {
        for method in TornDestination.FlightMethod.allCases {
            let note = ForeignStockPanel.footnote(
                provider: .yata,
                capacity: 20,
                flightMethod: method
            )
            XCTAssertEqual(
                note,
                "Source: YATA. Profit assumes 20 items and \(method.rawValue.lowercased()) round-trip times using watchlist or catalog market prices."
            )
        }

        let singularNote = ForeignStockPanel.footnote(
            provider: .prometheus,
            capacity: 1,
            flightMethod: .wlt
        )
        XCTAssertEqual(
            singularNote,
            "Source: Prometheus. Profit assumes 1 item and wlt private jet round-trip times using watchlist or catalog market prices."
        )
    }

    func testCoordinatorRecomputesProfitPerHourWhenFlightMethodChanges() async throws {
        let snapshot = try XCTUnwrap(
            ForeignStockFeedParser.parse(data: Self.sampleYATAPayload, provider: .yata, fetchedAt: Date())
        )
        let lookups = ItemCatalogLookups(
            prices: [258: 20_000],
            types: [258: "Plushie"]
        )
        let coordinator = ForeignStockRowCoordinator(searchDebounceDuration: .zero)
        let tokens = ForeignStockRowCoordinator.VersionTokens(
            snapshotVersion: 1,
            catalogLookupsVersion: 1,
            watchlistPricesVersion: 1
        )

        let expectedByMethod: [(TornDestination.FlightMethod, Int, Int)] = [
            (.standard, 48, 250_000),
            (.airstrip, 34, 352_941),
            (.wlt, 24, 500_000),
            (.businessClass, 14, 857_143),
        ]

        for (method, expectedRoundTrip, expectedHourly) in expectedByMethod {
            coordinator.schedule(
                snapshot: snapshot,
                catalogLookups: lookups,
                watchlistPrices: [:],
                query: ForeignStockFilterQuery(
                    capacity: 20,
                    flightMethod: method,
                    country: .mexico,
                    inStockOnly: true
                ),
                versionTokens: tokens,
                debounced: false
            )
            await coordinator.computeTask?.value

            let jaguar = try XCTUnwrap(coordinator.rows.first { $0.entry.itemId == 258 })
            XCTAssertEqual(jaguar.roundTripMinutes, expectedRoundTrip, "round trip mismatch for \(method)")
            XCTAssertEqual(jaguar.profitPerHour, expectedHourly, "hourly profit mismatch for \(method)")
        }
    }

    func testClearingFiltersLeavesTravelFlightMethodUnchanged() {
        let defaults = UserDefaults.createMockDefaults()
        let preferences = PreferencesStore(defaults: defaults)
        preferences.travelFlightMethod = .wlt
        preferences.foreignStockFilters = ForeignStockFilterPreferences(
            itemType: .plushie,
            inStockOnly: true,
            watchedOnly: true,
            fitsTimerWindow: true,
            sort: .profitPerTrip
        )

        preferences.foreignStockFilters = ForeignStockPanel.clearingFilters(
            preferences.foreignStockFilters,
            isTimerFilterAvailable: false
        )

        XCTAssertEqual(preferences.travelFlightMethod, .wlt)
        XCTAssertEqual(
            defaults.string(forKey: StoredPreference.travelFlightMethod),
            TornDestination.FlightMethod.wlt.rawValue
        )
    }

    // MARK: - Watch Rule Undo & VoiceOver Announcements

    func testRemovedForeignStockWatchRuleFormatsMessageAndAnnouncements() {
        let rule = ForeignStockWatchRule(
            country: .mexico,
            itemId: 258,
            itemName: "Jaguar Plushie",
            minimumQuantity: 25,
            enabled: true
        )
        let pending = RemovedForeignStockWatchRule(rule: rule, index: 2)

        XCTAssertEqual(pending.message, "Jaguar Plushie (Mexico) watch removed")
        XCTAssertEqual(pending.scheduleAnnouncement, "Jaguar Plushie (Mexico) watch removed. Undo available.")
        XCTAssertEqual(pending.restoreAnnouncement, "Jaguar Plushie (Mexico) watch restored.")
    }

    func testUndoControllerSchedulesAndRestoresForeignStockWatchRuleWithAnnouncements() {
        let store = ForeignStockStore(
            session: ForeignStockMockSession(),
            defaults: .createMockDefaults(),
            time: MutableTimeSource()
        )
        let first = store.addWatchRule(
            country: .mexico, itemId: 258, itemName: "Jaguar Plushie", minimumQuantity: 10, enabled: true
        )
        let second = store.addWatchRule(
            country: .southAfrica, itemId: 206, itemName: "Xanax", minimumQuantity: 50, enabled: true
        )
        let third = store.addWatchRule(
            country: .uae, itemId: 384, itemName: "Camel Plushie", minimumQuantity: 20, enabled: false
        )

        var announcements: [String] = []
        let undo = UndoController<RemovedForeignStockWatchRule>(window: .seconds(60)) { message in
            announcements.append(message)
        }

        let pending = RemovedForeignStockWatchRule(rule: second, index: 1)
        undo.schedule(
            pending,
            reduceMotion: true,
            announcement: pending.scheduleAnnouncement
        ) {
            store.removeWatchRule(id: second.id)
        }

        XCTAssertEqual(undo.pending, pending)
        XCTAssertEqual(store.watchRules, [first, third])
        XCTAssertEqual(announcements, [
            "Xanax (South Africa) watch removed. Undo available."
        ])

        undo.undo(
            reduceMotion: true,
            announcement: { $0.restoreAnnouncement }
        ) { removed in
            store.restoreWatchRule(removed.rule, at: removed.index)
        }

        XCTAssertNil(undo.pending)
        XCTAssertEqual(store.watchRules, [first, second, third])
        XCTAssertEqual(announcements, [
            "Xanax (South Africa) watch removed. Undo available.",
            "Xanax (South Africa) watch restored."
        ])
    }

    func testUndoControllerSecondRemovalReplacesPendingAndResetClearsWithoutAnnouncement() {
        let store = ForeignStockStore(
            session: ForeignStockMockSession(),
            defaults: .createMockDefaults(),
            time: MutableTimeSource()
        )
        let first = store.addWatchRule(
            country: .mexico, itemId: 258, itemName: "Jaguar Plushie", minimumQuantity: 10, enabled: true
        )
        let second = store.addWatchRule(
            country: .uae, itemId: 384, itemName: "Camel Plushie", minimumQuantity: 20, enabled: true
        )

        var announcements: [String] = []
        let undo = UndoController<RemovedForeignStockWatchRule>(window: .seconds(60)) { message in
            announcements.append(message)
        }

        let firstPending = RemovedForeignStockWatchRule(rule: first, index: 0)
        undo.schedule(
            firstPending,
            reduceMotion: true,
            announcement: firstPending.scheduleAnnouncement
        ) {
            store.removeWatchRule(id: first.id)
        }

        let secondPending = RemovedForeignStockWatchRule(rule: second, index: 0)
        undo.schedule(
            secondPending,
            reduceMotion: true,
            announcement: secondPending.scheduleAnnouncement
        ) {
            store.removeWatchRule(id: second.id)
        }

        XCTAssertEqual(undo.pending, secondPending)
        XCTAssertTrue(store.watchRules.isEmpty)
        XCTAssertEqual(announcements, [
            "Jaguar Plushie (Mexico) watch removed. Undo available.",
            "Camel Plushie (UAE) watch removed. Undo available."
        ])

        undo.reset()
        XCTAssertNil(undo.pending)
        XCTAssertEqual(announcements.count, 2)
    }

    // MARK: - Travel Load Cost & Cash Check

    func testTotalBuyCostComputesFullLoadAndHandlesMissingMarketPrice() {
        let xanax = ForeignStockEntry(
            itemId: 206,
            name: "Xanax",
            country: .southAfrica,
            quantity: 18,
            buyPrice: 750_000,
            updatedAt: 1_700_000_000
        )

        let withMarket = ForeignStockProfitRow(
            entry: xanax,
            itemType: .drug,
            marketPrice: 838_000,
            marketPriceSource: .catalog,
            capacity: 19,
            flightMethod: .airstrip
        )
        XCTAssertEqual(withMarket.totalBuyCost, 14_250_000)

        let withoutMarket = ForeignStockProfitRow(
            entry: xanax,
            itemType: .drug,
            marketPrice: nil,
            marketPriceSource: .unavailable,
            capacity: 19,
            flightMethod: .airstrip
        )
        XCTAssertNil(withoutMarket.marketPrice)
        XCTAssertEqual(withoutMarket.totalBuyCost, 14_250_000)

        let clampedCapacityRow = ForeignStockProfitRow(
            entry: xanax,
            itemType: .drug,
            marketPrice: 838_000,
            marketPriceSource: .catalog,
            capacity: 0,
            flightMethod: .standard
        )
        XCTAssertEqual(clampedCapacityRow.capacity, ForeignStockLimits.minCapacity)
        XCTAssertEqual(clampedCapacityRow.totalBuyCost, 750_000 * ForeignStockLimits.minCapacity)
    }

    func testTotalBuyCostIsNilForZeroNegativeAndOverflowingBuyPrices() {
        let zeroEntry = ForeignStockEntry(
            itemId: 1,
            name: "Free Item",
            country: .mexico,
            quantity: 10,
            buyPrice: 0,
            updatedAt: 1_700_000_000
        )
        let zeroRow = ForeignStockProfitRow(
            entry: zeroEntry,
            itemType: .other,
            marketPrice: 1_000,
            marketPriceSource: .catalog,
            capacity: 10,
            flightMethod: .standard
        )
        XCTAssertNil(zeroRow.totalBuyCost)
        XCTAssertNil(zeroRow.cashShortfall(cashOnHand: 0))

        let negativeEntry = ForeignStockEntry(
            itemId: 2,
            name: "Negative Item",
            country: .mexico,
            quantity: 10,
            buyPrice: -500,
            updatedAt: 1_700_000_000
        )
        let negativeRow = ForeignStockProfitRow(
            entry: negativeEntry,
            itemType: .other,
            marketPrice: 1_000,
            marketPriceSource: .catalog,
            capacity: 10,
            flightMethod: .standard
        )
        XCTAssertNil(negativeRow.totalBuyCost)
        XCTAssertNil(negativeRow.cashShortfall(cashOnHand: 0))

        let overflowEntry = ForeignStockEntry(
            itemId: 3,
            name: "Overflow Item",
            country: .southAfrica,
            quantity: 5,
            buyPrice: Int.max,
            updatedAt: 1_700_000_000
        )
        let overflowRow = ForeignStockProfitRow(
            entry: overflowEntry,
            itemType: .other,
            marketPrice: nil,
            marketPriceSource: .unavailable,
            capacity: 2,
            flightMethod: .airstrip
        )
        XCTAssertNil(overflowRow.totalBuyCost)
        XCTAssertNil(overflowRow.cashShortfall(cashOnHand: 1_000))
    }

    func testCashShortfallBoundaryCases() {
        let xanax = ForeignStockEntry(
            itemId: 206,
            name: "Xanax",
            country: .southAfrica,
            quantity: 18,
            buyPrice: 750_000,
            updatedAt: 1_700_000_000
        )
        let row = ForeignStockProfitRow(
            entry: xanax,
            itemType: .drug,
            marketPrice: 838_000,
            marketPriceSource: .catalog,
            capacity: 19,
            flightMethod: .airstrip
        )
        XCTAssertEqual(row.totalBuyCost, 14_250_000)

        // Unknown cash (before first poll) must never be treated as $0.
        XCTAssertNil(row.cashShortfall(cashOnHand: nil))
        // Exact match and surplus have no shortfall.
        XCTAssertNil(row.cashShortfall(cashOnHand: 14_250_000))
        XCTAssertNil(row.cashShortfall(cashOnHand: 20_000_000))
        // One dollar short.
        XCTAssertEqual(row.cashShortfall(cashOnHand: 14_249_999), 1)
        // Realistic partial cash.
        XCTAssertEqual(row.cashShortfall(cashOnHand: 420_000), 13_830_000)
        // Zero and negative cash clamp available cash to 0 without overflowing.
        XCTAssertEqual(row.cashShortfall(cashOnHand: 0), 14_250_000)
        XCTAssertEqual(row.cashShortfall(cashOnHand: -1_000), 14_250_000)
        XCTAssertEqual(row.cashShortfall(cashOnHand: Int.min), 14_250_000)
    }

    func testForeignStockPanelPriceLineAndShortfallFormatting() {
        XCTAssertEqual(
            ForeignStockPanel.priceLineText(buyPrice: 750_000, totalBuyCost: 14_250_000, marketPrice: 838_000),
            "Buy $750,000 · Load $14,250,000 · Mkt $838,000"
        )
        XCTAssertEqual(
            ForeignStockPanel.priceLineText(buyPrice: 750_000, totalBuyCost: 14_250_000, marketPrice: nil),
            "Buy $750,000 · Load $14,250,000 · Mkt —"
        )
        XCTAssertEqual(
            ForeignStockPanel.priceLineText(buyPrice: 0, totalBuyCost: nil, marketPrice: 838_000),
            "Buy $0 · Mkt $838,000"
        )
        XCTAssertEqual(
            ForeignStockPanel.cashShortfallText(shortfall: 13_830_000, capacity: 19),
            "Short $13,830,000 for 19 items"
        )
        XCTAssertEqual(
            ForeignStockPanel.cashShortfallText(shortfall: 50_000, capacity: 1),
            "Short $50,000 for 1 item"
        )
    }

    func testAccessibilitySummaryIncludesLoadCostAndShortfallWhenPresent() {
        let xanax = ForeignStockEntry(
            itemId: 206,
            name: "Xanax",
            country: .southAfrica,
            quantity: 18,
            buyPrice: 750_000,
            updatedAt: 1_700_000_000
        )
        let row = ForeignStockProfitRow(
            entry: xanax,
            itemType: .drug,
            marketPrice: 838_000,
            marketPriceSource: .catalog,
            capacity: 19,
            flightMethod: .airstrip
        )

        let withShortfall = ForeignStockPanel.accessibilitySummary(
            for: row,
            ageText: "2m",
            watchRule: nil,
            conflict: nil,
            cashShortfall: 13_830_000
        )
        XCTAssertTrue(withShortfall.contains("buy $750,000, load cost $14,250,000, market $838,000"))
        XCTAssertTrue(withShortfall.contains("short $13,830,000 for 19 items"))

        let withoutShortfall = ForeignStockPanel.accessibilitySummary(
            for: row,
            ageText: "2m",
            watchRule: nil,
            conflict: nil,
            cashShortfall: nil
        )
        XCTAssertTrue(withoutShortfall.contains("load cost $14,250,000"))
        XCTAssertFalse(withoutShortfall.contains("short $"))

        let singularRow = ForeignStockProfitRow(
            entry: xanax,
            itemType: .drug,
            marketPrice: 838_000,
            marketPriceSource: .catalog,
            capacity: 1,
            flightMethod: .airstrip
        )
        let singularSummary = ForeignStockPanel.accessibilitySummary(
            for: singularRow,
            ageText: "2m",
            watchRule: nil,
            conflict: nil,
            cashShortfall: 330_000
        )
        XCTAssertTrue(singularSummary.contains("short $330,000 for 1 item"))
        XCTAssertFalse(singularSummary.contains("1 items"))

        let zeroBuyRow = ForeignStockProfitRow(
            entry: ForeignStockEntry(
                itemId: 1,
                name: "Free Item",
                country: .mexico,
                quantity: 10,
                buyPrice: 0,
                updatedAt: 1_700_000_000
            ),
            itemType: .other,
            marketPrice: nil,
            marketPriceSource: .unavailable,
            capacity: 10,
            flightMethod: .standard
        )
        let zeroBuySummary = ForeignStockPanel.accessibilitySummary(
            for: zeroBuyRow,
            ageText: "1m",
            watchRule: nil,
            conflict: nil,
            cashShortfall: nil
        )
        XCTAssertFalse(zeroBuySummary.contains("load cost"))
        XCTAssertFalse(zeroBuySummary.contains("short $"))
    }
}

private actor ComputationRecorder {
    struct Event: Sendable {
        let hadPreclassified: Bool
        let search: String
    }

    private(set) var events: [Event] = []

    func record(hadPreclassified: Bool, search: String) {
        events.append(Event(hadPreclassified: hadPreclassified, search: search))
    }
}

private actor OrphanComputationRecorder {
    struct Event: Sendable {
        let hadSnapshot: Bool
        let hadPreclassified: Bool
        let hadCachedSnapshotEntryIDs: Bool
        let search: String
    }

    private(set) var events: [Event] = []

    func record(
        hadSnapshot: Bool,
        hadPreclassified: Bool,
        hadCachedSnapshotEntryIDs: Bool,
        search: String
    ) {
        events.append(Event(
            hadSnapshot: hadSnapshot,
            hadPreclassified: hadPreclassified,
            hadCachedSnapshotEntryIDs: hadCachedSnapshotEntryIDs,
            search: search
        ))
    }
}

private actor SuspendedWorkerGate {
    private var entered = false
    private var released = false
    private var enterWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enterWaiter = continuation
        }
    }

    func waitForRelease() async {
        entered = true
        enterWaiter?.resume()
        enterWaiter = nil
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
        }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor SuspendedCatalogHydrationGate {
    private var started = false
    private var resumed = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var resumeContinuation: CheckedContinuation<Void, Never>?

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { continuation in
            startWaiter = continuation
        }
    }

    func decode(_ data: Data) async -> DecodedItemCatalogCache? {
        started = true
        startWaiter?.resume()
        startWaiter = nil
        if !resumed {
            await withCheckedContinuation { continuation in
                resumeContinuation = continuation
            }
        }
        return AppState.decodeItemCatalogCache(from: data)
    }

    func resume() {
        resumed = true
        resumeContinuation?.resume()
        resumeContinuation = nil
    }
}

private extension ForeignStockProvider {
    var hostLabel: String {
        switch self {
        case .yata: return "yata.yt"
        case .prometheus: return "prombot.co.uk"
        }
    }
}
