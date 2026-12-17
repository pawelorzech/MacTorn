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
}

private extension ForeignStockProvider {
    var hostLabel: String {
        switch self {
        case .yata: return "yata.yt"
        case .prometheus: return "prombot.co.uk"
        }
    }
}
