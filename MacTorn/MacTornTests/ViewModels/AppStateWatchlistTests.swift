import AppKit
import SwiftUI
import XCTest
@testable import MacTorn

@MainActor
final class AppStateWatchlistTests: XCTestCase {

    var mockSession: MockNetworkSession!
    var appState: AppState!
    var testDefaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        testDefaults = .createMockDefaults()
        mockSession = MockNetworkSession()
        appState = AppState(session: mockSession, defaults: testDefaults)
        // Clear watchlist
        testDefaults.removeObject(forKey: "watchlist")
        appState.watchlist.items = []
    }

    override func tearDown() async throws {
        appState.stopPolling()
        appState = nil
        mockSession = nil
        testDefaults.removeObject(forKey: "watchlist")
        try await super.tearDown()
    }

    // MARK: - Add Item Tests

    func testAddToWatchlist_fetchesPriceImmediately() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: TornAPIFixtures.marketItemSuccess)

        appState.addToWatchlist(itemId: 123, name: "Xanax")

        // Wait for price fetch
        try await Task.sleep(for: .milliseconds(500))

        // Should have made a request to fetch price
        XCTAssertTrue(mockSession.requestedURLs.contains { $0.absoluteString.contains("123") })
    }

    // MARK: - Remove Item Tests

    func testPositiveIntegerInput_acceptsOnlyPositiveInts() {
        XCTAssertEqual(PositiveIntegerInput.value(from: " 42 "), 42)
        XCTAssertNil(PositiveIntegerInput.value(from: ""))
        XCTAssertNil(PositiveIntegerInput.value(from: "0"))
        XCTAssertNil(PositiveIntegerInput.value(from: "-1"))
        XCTAssertNil(PositiveIntegerInput.value(from: "1.5"))
        XCTAssertNil(PositiveIntegerInput.value(from: "abc"))
    }

    func testTornPriceInput_acceptsTornFormattedPricesAndShorthand() {
        XCTAssertEqual(TornPriceInput.value(from: "$1,500,000"), 1_500_000)
        XCTAssertEqual(TornPriceInput.value(from: "1,500,000"), 1_500_000)
        XCTAssertEqual(TornPriceInput.value(from: "1.5m"), 1_500_000)
        XCTAssertEqual(TornPriceInput.value(from: "1.5M"), 1_500_000)
        XCTAssertEqual(TornPriceInput.value(from: "500k"), 500_000)
        XCTAssertEqual(TornPriceInput.value(from: "$800k"), 800_000)
        XCTAssertEqual(TornPriceInput.value(from: "$ 1 250 000 "), 1_250_000)
        XCTAssertEqual(TornPriceInput.value(from: "2.5b"), 2_500_000_000)
        XCTAssertEqual(TornPriceInput.value(from: "0.5k"), 500)
        XCTAssertEqual(TornPriceInput.value(from: "1.5000m"), 1_500_000)
        XCTAssertEqual(TornPriceInput.value(from: " 42 "), 42)
    }

    func testTornPriceInput_rejectsZeroNegativeDecimalAndInvalidInputs() {
        for rejected in ["", "   ", "0", "$0", "0k", "0.0m", "-1", "-$500", "$-500", "-1.5m", "1.5", "1.5555k", "abc", "$", "k", "$$500", "1.2.3m", "500kk"] {
            XCTAssertNil(TornPriceInput.value(from: rejected), "Expected nil for '\(rejected)'")
        }

        XCTAssertEqual(TornPriceInput.errorMessage(for: ""), "Enter a price.")
        XCTAssertEqual(TornPriceInput.errorMessage(for: "0"), "Price must be greater than zero.")
        XCTAssertEqual(TornPriceInput.errorMessage(for: "-$500"), "Price must be greater than zero.")
        XCTAssertEqual(TornPriceInput.errorMessage(for: "$-500"), "Price must be greater than zero.")
        XCTAssertEqual(TornPriceInput.errorMessage(for: "-1.5m"), "Price must be greater than zero.")
        XCTAssertEqual(TornPriceInput.errorMessage(for: "1.5"), "Enter a whole number or shorthand like 800k or 1.5m.")
        XCTAssertEqual(TornPriceInput.errorMessage(for: "abc"), "Enter a whole number or shorthand like 800k or 1.5m.")
        XCTAssertNil(TornPriceInput.errorMessage(for: "$800k"))
    }

    func testTornPriceInput_discountedPricePresets() {
        XCTAssertEqual(TornPriceInput.discountedPrice(from: 1_000_000, percentOff: 5), 950_000)
        XCTAssertEqual(TornPriceInput.discountedPrice(from: 1_000_000, percentOff: 10), 900_000)
        XCTAssertEqual(TornPriceInput.discountedPrice(from: 1_000_000, percentOff: 15), 850_000)
        XCTAssertEqual(TornPriceInput.discountedPrice(from: 1, percentOff: 15), 1)
        XCTAssertNil(TornPriceInput.discountedPrice(from: 0, percentOff: 10))
        XCTAssertNil(TornPriceInput.discountedPrice(from: -100, percentOff: 10))
        XCTAssertNil(TornPriceInput.discountedPrice(from: 1_000, percentOff: 0))
        XCTAssertNil(TornPriceInput.discountedPrice(from: 1_000, percentOff: 100))
    }

    func testAddToWatchlist_withOptionalPriceThresholdArmsAlertImmediately() async {
        XCTAssertTrue(appState.addToWatchlist(itemId: 206, name: "Xanax", priceThreshold: 800_000))
        XCTAssertEqual(appState.watchlist.items.first?.id, 206)
        XCTAssertEqual(appState.watchlist.items.first?.priceThreshold, 800_000)

        let reloaded = AppState(session: mockSession, defaults: testDefaults)
        await reloaded.waitForHydration()
        XCTAssertEqual(reloaded.watchlist.items.first?.priceThreshold, 800_000)
    }

    func testAddToWatchlistByInput_withPriceThresholdPersistsThreshold() {
        XCTAssertEqual(appState.addToWatchlist(input: "206", priceThreshold: 750_000), .added(itemId: 206))
        XCTAssertEqual(appState.watchlist.items.first?.priceThreshold, 750_000)
    }

    func testAddToWatchlist_rejectsNonPositivePriceThreshold() {
        XCTAssertFalse(appState.addToWatchlist(itemId: 206, name: "Xanax", priceThreshold: 0))
        XCTAssertFalse(appState.addToWatchlist(itemId: 206, name: "Xanax", priceThreshold: -100))
        XCTAssertTrue(appState.watchlist.items.isEmpty)
    }

    // MARK: - Price Refresh Tests

    func testRefreshWatchlistPrices_refreshesAllItems() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: TornAPIFixtures.marketItemSuccess)

        appState.watchlist.items = [
            WatchlistItem(id: 123, name: "Xanax", lowestPrice: 0, lowestPriceQuantity: 0, secondLowestPrice: 0, lastUpdated: nil, error: nil),
            WatchlistItem(id: 456, name: "Donator Pack", lowestPrice: 0, lowestPriceQuantity: 0, secondLowestPrice: 0, lastUpdated: nil, error: nil)
        ]

        appState.refreshWatchlistPrices()

        // Wait for price fetches
        try await Task.sleep(for: .seconds(1))

        // Should have made requests for both items
        let requestedURLStrings = mockSession.requestedURLs.map { $0.absoluteString }
        XCTAssertTrue(requestedURLStrings.contains { $0.contains("123") })
        XCTAssertTrue(requestedURLStrings.contains { $0.contains("456") })
    }

    func testRefreshWatchlistPricesLimitsConcurrencyToFour() async throws {
        let probe = try ConcurrencyProbeNetworkSession(
            json: TornAPIFixtures.marketItemSuccess,
            delay: .milliseconds(120)
        )
        let state = AppState(
            session: probe,
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults()
        )
        state.apiKey = "valid_key"
        state.watchlist.items = (1...12).map {
            WatchlistItem(
                id: $0,
                name: "Item \($0)",
                lowestPrice: 0,
                lowestPriceQuantity: 0,
                secondLowestPrice: 0,
                lastUpdated: nil,
                error: nil
            )
        }

        state.refreshWatchlistPrices()
        try await Task.sleep(for: .milliseconds(800))

        XCTAssertEqual(probe.requestCount, 12)
        XCTAssertEqual(probe.maximumConcurrentRequests, 4)
    }

    func testAccountSwitchCancelsQueuedWatchlistRequests() async throws {
        let probe = try ConcurrencyProbeNetworkSession(
            json: TornAPIFixtures.marketItemSuccess,
            delay: .milliseconds(300)
        )
        let state = AppState(
            session: probe,
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults()
        )
        state.apiKey = "account_a"
        state.watchlist.items = (1...20).map {
            WatchlistItem(
                id: $0,
                name: "Item \($0)",
                lowestPrice: 0,
                lowestPriceQuantity: 0,
                secondLowestPrice: 0,
                lastUpdated: nil,
                error: nil
            )
        }

        state.refreshWatchlistPrices()
        try await Task.sleep(for: .milliseconds(80))
        state.apiKey = "account_b"
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertLessThanOrEqual(probe.requestCount, 4)
        XCTAssertTrue(state.watchlist.items.allSatisfy { $0.lastUpdated == nil })
    }

    /// A refresh superseded mid-run must still deliver the alerts it already latched.
    ///
    /// `MarketWatchService.apply` writes `lastAlertedPrice` the moment a price crosses the
    /// threshold, so the alert epoch is spent at that point. The pending alerts used to
    /// live in one shared array that the next refresh cleared on entry, and the cancelled
    /// run skipped its own flush — the latch was set, the banner never shown, and the
    /// superseding run saw the same cache timestamp and stayed silent. (Audit F-04.)
    func testSupersededRefreshStillDeliversAlertsItAlreadyLatched() async throws {
        let probe = try ConcurrencyProbeNetworkSession(
            json: TornAPIFixtures.marketItemSuccess,
            delay: .milliseconds(300)
        )
        let notifier = RecordingNotifier()
        let state = AppState(
            session: probe,
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            notifier: notifier
        )
        state.apiKey = "valid_key"
        // Five items at a 1,000 threshold; the fixture's lowest price is 950. With the
        // queue limit at four, the first wave lands at ~300 ms and item 5 at ~600 ms.
        state.watchlist.items = (1...5).map {
            WatchlistItem(id: $0, name: "Item \($0)", lowestPrice: 0,
                          lowestPriceQuantity: 0, secondLowestPrice: 0,
                          lastUpdated: nil, error: nil, priceThreshold: 1_000)
        }

        state.refreshWatchlistPrices()
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(state.watchlist.items.filter { $0.lastAlertedPrice == 950 }.count, 4,
                       "precondition: the first wave latched its alerts")
        state.refreshWatchlistPrices()
        try await Task.sleep(for: .milliseconds(1200))

        XCTAssertEqual(notifier.sent.map(\.title).map(Self.alertsAnnounced).reduce(0, +), 5,
                       "every latched alert reaches the user, each exactly once")
    }

    /// How many price alerts one banner announces: "Price Alert: X" is one, "N price alerts" is N.
    private static func alertsAnnounced(_ title: String) -> Int {
        title.hasPrefix("Price Alert:") ? 1 : Int(title.split(separator: " ").first ?? "") ?? 0
    }

    // MARK: - Price Update Tests

    func testPriceFetch_updatesPrices() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: TornAPIFixtures.marketItemSuccess)

        appState.addToWatchlist(itemId: 123, name: "Test Item")

        // Wait for price fetch
        try await Task.sleep(for: .seconds(1))

        let item = appState.watchlist.items.first
        XCTAssertNotNil(item)
        // Prices should be updated from fixtures (950 is the lowest item-market listing)
        XCTAssertGreaterThan(item?.lowestPrice ?? 0, 0)
        XCTAssertEqual(item?.dataTimestamp, Date(timeIntervalSince1970: 1_783_107_206))
        XCTAssertEqual(item?.cacheDelay, 3_600)
        XCTAssertNotNil(item?.lastFetchedAt)
    }

    func testRepeatedNetworkSnapshotDoesNotReplacePriceOrRetriggerAlert() async throws {
        // The second read has to be far enough after the first to be asked for at all.
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_783_110_000))
        appState = AppState(session: mockSession, defaults: testDefaults, time: clock)
        appState.apiKey = "valid_key"
        appState.watchlist.items = [
            WatchlistItem(id: 123, name: "Xanax", lowestPrice: 0,
                          lowestPriceQuantity: 0, secondLowestPrice: 0,
                          lastUpdated: nil, error: nil, priceThreshold: 1_000)
        ]
        var response = TornAPIFixtures.marketItemSuccess
        var market = try XCTUnwrap(response["itemmarket"] as? [String: Any])
        market["cache_delay"] = 0
        response["itemmarket"] = market
        try mockSession.setSuccessResponse(json: response)

        appState.refreshWatchlistPrices()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(appState.watchlist.items.first?.lowestPrice, 950)
        XCTAssertEqual(appState.watchlist.items.first?.lastAlertedPrice, 950)

        market["listings"] = [["price": 800, "amount": 1], ["price": 850, "amount": 1]]
        response["itemmarket"] = market
        try mockSession.setSuccessResponse(json: response)
        clock.advance(AppState.priceAlertPollInterval)
        appState.refreshWatchlistPrices()
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertEqual(appState.watchlist.items.first?.lowestPrice, 950,
                       "same cache timestamp must not be published as a price change")
        XCTAssertEqual(appState.watchlist.items.first?.lastAlertedPrice, 950,
                       "same cache timestamp must not create another alert epoch")
        XCTAssertEqual(appState.watchlist.items.first?.dataTimestamp,
                       Date(timeIntervalSince1970: 1_783_107_206))
        XCTAssertEqual(mockSession.requestedURLs.filter { $0.absoluteString.contains("/123/") }.count, 2)
    }

    func testPriceFetch_noListings() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setSuccessResponse(json: TornAPIFixtures.marketItemNoListings)

        appState.addToWatchlist(itemId: 123, name: "Rare Item")

        // Wait for price fetch
        try await Task.sleep(for: .seconds(1))

        let item = appState.watchlist.items.first
        XCTAssertEqual(item?.error, "No listings")
        XCTAssertNotNil(item?.lastFetchedAt, "an empty read is still a read; it must not be re-asked every tick")
        XCTAssertFalse(try XCTUnwrap(item).isRefreshDue(at: Date()))
    }

    func testPriceFetch_networkError() async throws {
        appState.apiKey = "valid_key"
        mockSession.setNetworkError(MockNetworkError.connectionFailed)

        appState.addToWatchlist(itemId: 123, name: "Test Item")

        // Wait for price fetch
        try await Task.sleep(for: .seconds(1))

        let item = appState.watchlist.items.first
        XCTAssertEqual(item?.error, TornRequestFailure.transport(nil).userMessage)
    }

    func testPriceFetch_httpError() async throws {
        appState.apiKey = "valid_key"
        mockSession.setHTTPError(statusCode: 500)

        appState.addToWatchlist(itemId: 123, name: "Test Item")

        // Wait for price fetch
        try await Task.sleep(for: .seconds(1))

        let item = appState.watchlist.items.first
        XCTAssertEqual(item?.error, TornRequestFailure.http(500).userMessage)
    }

    // MARK: - Empty API Key Tests

    func testPriceFetch_emptyAPIKey() async throws {
        appState.apiKey = ""

        appState.addToWatchlist(itemId: 123, name: "Test Item")

        // Wait
        try await Task.sleep(for: .milliseconds(500))

        // No requests should be made
        XCTAssertTrue(mockSession.requestedURLs.isEmpty)
    }

    // MARK: - Input Validation (F-07)

    func testAddToWatchlist_rejectsZeroAndNegativeIds() {
        appState.addToWatchlist(itemId: 0, name: "Bad")
        appState.addToWatchlist(itemId: -1, name: "Bad")
        XCTAssertEqual(appState.watchlist.items.count, 0)
    }

    func testAddToWatchlist_rejectsImplausiblyLargeIds() {
        appState.addToWatchlist(itemId: 999_999_999, name: "Bad")
        XCTAssertEqual(appState.watchlist.items.count, 0)
    }

    func testAddToWatchlist_trimsAndCapsName() {
        let longName = "  " + String(repeating: "x", count: 200) + "  "
        appState.addToWatchlist(itemId: 123, name: longName)
        let stored = appState.watchlist.items.first?.name ?? ""
        XCTAssertLessThanOrEqual(stored.count, 64)
        XCTAssertFalse(stored.hasPrefix(" "), "leading whitespace not trimmed")
        XCTAssertFalse(stored.hasSuffix(" "), "trailing whitespace not trimmed")
    }

    func testAddToWatchlist_rejectsWhitespaceOnlyName() {
        appState.addToWatchlist(itemId: 123, name: "   \n ")
        XCTAssertTrue(appState.watchlist.items.isEmpty)
    }

    // MARK: - Item ID Field (GitHub #49)

    func testAddToWatchlistByInput_validNumericIdIsAcceptedAndAdded() {
        XCTAssertEqual(appState.addToWatchlist(input: "206"), .added(itemId: 206))
        XCTAssertEqual(appState.watchlist.items.count, 1)
        XCTAssertEqual(appState.watchlist.items.first?.id, 206)
    }

    func testAddToWatchlistByInput_rejectsNonNumericInput() {
        XCTAssertEqual(appState.addToWatchlist(input: "abc"), .notANumber)
        XCTAssertTrue(appState.watchlist.items.isEmpty)
    }

    func testAddToWatchlistByInput_rejectsEmptyInput() {
        XCTAssertEqual(appState.addToWatchlist(input: ""), .notANumber)
        XCTAssertTrue(appState.watchlist.items.isEmpty)
    }

    func testAddToWatchlistByInput_rejectsZero() {
        XCTAssertEqual(appState.addToWatchlist(input: "0"), .notANumber)
        XCTAssertTrue(appState.watchlist.items.isEmpty)
    }

    func testAddToWatchlistByInput_rejectsNegative() {
        XCTAssertEqual(appState.addToWatchlist(input: "-1"), .notANumber)
        XCTAssertTrue(appState.watchlist.items.isEmpty)
    }

    func testAddToWatchlistByInput_rejectsDuplicateId() {
        XCTAssertEqual(appState.addToWatchlist(input: "206"), .added(itemId: 206))
        XCTAssertEqual(appState.addToWatchlist(input: "206"), .alreadyWatched)
        XCTAssertEqual(appState.watchlist.items.count, 1)
    }

    /// An id above Torn's item range must report *why* it was rejected. It used to
    /// come back as a bare `false`, which the panel rendered as "already on your
    /// watchlist" — a statement about an item the user had never added.
    func testAddToWatchlistByInput_rejectsOutOfRangeIdAsOutOfRangeNotDuplicate() {
        let outcome = appState.addToWatchlist(input: "200000")
        XCTAssertEqual(outcome, .outOfRange(maximum: MarketWatchService.maximumItemID))
        XCTAssertNotEqual(outcome, .alreadyWatched)
        XCTAssertTrue(appState.watchlist.items.isEmpty)
    }

    /// The boundary itself is exclusive, and one below it is a normal add.
    func testAddToWatchlistByInput_boundaryIsExclusive() {
        XCTAssertEqual(
            appState.addToWatchlist(input: String(MarketWatchService.maximumItemID)),
            .outOfRange(maximum: MarketWatchService.maximumItemID)
        )
        XCTAssertEqual(
            appState.addToWatchlist(input: String(MarketWatchService.maximumItemID - 1)),
            .added(itemId: MarketWatchService.maximumItemID - 1)
        )
    }

    // MARK: - Price-Alert Threshold Clear Undo (GitHub #54)

    func testRestoreWatchlistThreshold_restoresPreviousThresholdAndAlertPrice() {
        appState.watchlist.items = [
            WatchlistItem(
                id: 123,
                name: "Xanax",
                lowestPrice: 1000,
                lowestPriceQuantity: 5,
                secondLowestPrice: 1100,
                lastUpdated: Date(),
                error: nil,
                priceThreshold: nil,
                lastAlertedPrice: nil
            )
        ]

        XCTAssertTrue(appState.restoreWatchlistThreshold(itemId: 123, threshold: 900, lastAlertedPrice: 850))

        XCTAssertEqual(appState.watchlist.items.first?.priceThreshold, 900)
        XCTAssertEqual(appState.watchlist.items.first?.lastAlertedPrice, 850)
    }

    func testRestoreWatchlistThreshold_returnsFalseForMissingItem() {
        appState.watchlist.items = []

        XCTAssertFalse(appState.restoreWatchlistThreshold(itemId: 999, threshold: 900, lastAlertedPrice: nil))
    }

    func testRestoreWatchlistThreshold_persistsAcrossReload() async {
        appState.watchlist.items = [
            WatchlistItem(id: 123, name: "Xanax", lowestPrice: 1000, lowestPriceQuantity: 5, secondLowestPrice: 1100, lastUpdated: nil, error: nil)
        ]

        XCTAssertTrue(appState.restoreWatchlistThreshold(itemId: 123, threshold: 750, lastAlertedPrice: nil))

        let reloaded = AppState(session: mockSession, defaults: testDefaults)
        await reloaded.waitForHydration()
        XCTAssertEqual(reloaded.watchlist.items.first?.priceThreshold, 750)
    }

    func testApplyThreshold_clearWhenUnset_doesNotScheduleUndo() {
        let item = WatchlistItem(
            id: 123,
            name: "Xanax",
            lowestPrice: 1000,
            lowestPriceQuantity: 5,
            secondLowestPrice: 1100,
            lastUpdated: Date(),
            error: nil,
            priceThreshold: nil,
            lastAlertedPrice: nil
        )
        appState.watchlist.items = [item]

        var announcements: [String] = []
        let undo = UndoController<PendingWatchlistUndo>(window: .seconds(60)) { message in
            announcements.append(message)
        }

        WatchlistView.applyThreshold(nil, for: item, in: appState, undo: undo, reduceMotion: true)

        XCTAssertNil(undo.pending, "Clearing a non-existent threshold must not schedule an Undo banner")
        XCTAssertTrue(announcements.isEmpty)
        XCTAssertNil(appState.watchlist.items.first?.priceThreshold)
    }

    func testApplyThreshold_clearWhenSet_schedulesUndoAndRestoresPreviousThreshold() {
        let item = WatchlistItem(
            id: 123,
            name: "Xanax",
            lowestPrice: 1000,
            lowestPriceQuantity: 5,
            secondLowestPrice: 1100,
            lastUpdated: Date(),
            error: nil,
            priceThreshold: 900,
            lastAlertedPrice: 850
        )
        appState.watchlist.items = [item]

        var announcements: [String] = []
        let undo = UndoController<PendingWatchlistUndo>(window: .seconds(60)) { message in
            announcements.append(message)
        }

        WatchlistView.applyThreshold(nil, for: item, in: appState, undo: undo, reduceMotion: true)

        XCTAssertNil(appState.watchlist.items.first?.priceThreshold)
        XCTAssertEqual(
            undo.pending,
            .thresholdCleared(itemId: 123, name: "Xanax", threshold: 900, lastAlertedPrice: 850)
        )
        XCTAssertEqual(announcements, ["Xanax price alert cleared. Undo available."])

        undo.undo(reduceMotion: true, announcement: { $0.restoreAnnouncement }) { pending in
            if case .thresholdCleared(let itemId, _, let threshold, let lastAlertedPrice) = pending {
                appState.restoreWatchlistThreshold(
                    itemId: itemId,
                    threshold: threshold,
                    lastAlertedPrice: lastAlertedPrice
                )
            }
        }

        XCTAssertNil(undo.pending)
        XCTAssertEqual(appState.watchlist.items.first?.priceThreshold, 900)
        XCTAssertEqual(appState.watchlist.items.first?.lastAlertedPrice, 850)
        XCTAssertEqual(
            announcements,
            ["Xanax price alert cleared. Undo available.", "Xanax price alert restored."]
        )
    }

    func testApplyThreshold_setNonNil_updatesThresholdWithoutUndo() {
        let item = WatchlistItem(
            id: 123,
            name: "Xanax",
            lowestPrice: 1000,
            lowestPriceQuantity: 5,
            secondLowestPrice: 1100,
            lastUpdated: Date(),
            error: nil,
            priceThreshold: nil,
            lastAlertedPrice: nil
        )
        appState.watchlist.items = [item]

        let undo = UndoController<PendingWatchlistUndo>(window: .seconds(60)) { _ in }

        WatchlistView.applyThreshold(800, for: item, in: appState, undo: undo, reduceMotion: true)

        XCTAssertNil(undo.pending)
        XCTAssertEqual(appState.watchlist.items.first?.priceThreshold, 800)
    }

    func testRestoreWatchlistThreshold_returnsFalseWhenThresholdAlreadySet() {
        appState.watchlist.items = [
            WatchlistItem(
                id: 123,
                name: "Xanax",
                lowestPrice: 1000,
                lowestPriceQuantity: 5,
                secondLowestPrice: 1100,
                lastUpdated: Date(),
                error: nil,
                priceThreshold: 800,
                lastAlertedPrice: nil
            )
        ]

        XCTAssertFalse(appState.restoreWatchlistThreshold(itemId: 123, threshold: 900, lastAlertedPrice: 850))
        XCTAssertEqual(appState.watchlist.items.first?.priceThreshold, 800)
        XCTAssertNil(appState.watchlist.items.first?.lastAlertedPrice)
    }

    func testWatchlistUndoInvalidatesOnlyWhenMatchingItemIsEditedOrReadded() {
        let controller = UndoController<PendingWatchlistUndo>(window: .seconds(60)) { _ in }
        let item = WatchlistItem(
            id: 123,
            name: "Xanax",
            lowestPrice: 1000,
            lowestPriceQuantity: 5,
            secondLowestPrice: 1100,
            lastUpdated: Date(),
            error: nil,
            priceThreshold: 900,
            lastAlertedPrice: 850
        )

        let cleared = PendingWatchlistUndo.thresholdCleared(
            itemId: 123,
            name: "Xanax",
            threshold: 900,
            lastAlertedPrice: 850
        )
        XCTAssertEqual(cleared.itemId, 123)
        controller.schedule(cleared, reduceMotion: true, announcement: cleared.scheduleAnnouncement) {}
        XCTAssertEqual(controller.pending, cleared)

        controller.invalidateIfMatching(itemId: 456, reduceMotion: true)
        XCTAssertEqual(controller.pending, cleared)

        controller.invalidateIfMatching(itemId: 123, reduceMotion: true)
        XCTAssertNil(controller.pending)

        let removed = PendingWatchlistUndo.itemRemoved(item: item, index: 0)
        XCTAssertEqual(removed.itemId, 123)
        controller.schedule(removed, reduceMotion: true, announcement: removed.scheduleAnnouncement) {}
        XCTAssertEqual(controller.pending, removed)

        controller.invalidateIfMatching(itemId: 456, reduceMotion: true)
        XCTAssertEqual(controller.pending, removed)

        controller.invalidateIfMatching(itemId: 123, reduceMotion: true)
        XCTAssertNil(controller.pending)
    }

    func testApplyThreshold_setNonNil_invalidatesMatchingPendingUndoOnly() {
        let itemA = WatchlistItem(
            id: 123,
            name: "Xanax",
            lowestPrice: 1000,
            lowestPriceQuantity: 5,
            secondLowestPrice: 1100,
            lastUpdated: Date(),
            error: nil,
            priceThreshold: 900,
            lastAlertedPrice: 850
        )
        let itemB = WatchlistItem(
            id: 456,
            name: "Donator Pack",
            lowestPrice: 25_000_000,
            lowestPriceQuantity: 2,
            secondLowestPrice: 25_100_000,
            lastUpdated: Date(),
            error: nil,
            priceThreshold: nil,
            lastAlertedPrice: nil
        )
        appState.watchlist.items = [itemA, itemB]

        let undo = UndoController<PendingWatchlistUndo>(window: .seconds(60)) { _ in }

        WatchlistView.applyThreshold(nil, for: itemA, in: appState, undo: undo, reduceMotion: true)
        XCTAssertEqual(
            undo.pending,
            .thresholdCleared(itemId: 123, name: "Xanax", threshold: 900, lastAlertedPrice: 850)
        )

        // Editing item B must keep item A's pending undo banner active.
        WatchlistView.applyThreshold(24_000_000, for: itemB, in: appState, undo: undo, reduceMotion: true)
        XCTAssertEqual(
            undo.pending,
            .thresholdCleared(itemId: 123, name: "Xanax", threshold: 900, lastAlertedPrice: 850)
        )
        XCTAssertEqual(appState.watchlist.items[1].priceThreshold, 24_000_000)

        // Saving a new threshold on item A invalidates item A's stale undo banner.
        WatchlistView.applyThreshold(800, for: itemA, in: appState, undo: undo, reduceMotion: true)
        XCTAssertNil(undo.pending)
        XCTAssertEqual(appState.watchlist.items[0].priceThreshold, 800)
    }

    func testUndoPending_suppressesVoiceOverAnnouncementWhenThresholdRestoreFails() {
        let item = WatchlistItem(
            id: 123,
            name: "Xanax",
            lowestPrice: 1000,
            lowestPriceQuantity: 5,
            secondLowestPrice: 1100,
            lastUpdated: Date(),
            error: nil,
            priceThreshold: 900,
            lastAlertedPrice: 850
        )
        appState.watchlist.items = [item]

        var announcements: [String] = []
        let undo = UndoController<PendingWatchlistUndo>(window: .seconds(60)) { message in
            announcements.append(message)
        }

        WatchlistView.applyThreshold(nil, for: item, in: appState, undo: undo, reduceMotion: true)
        XCTAssertEqual(announcements, ["Xanax price alert cleared. Undo available."])

        // Simulate a newer threshold being written without clearing the undo banner.
        appState.setWatchlistThreshold(800, for: 123)

        WatchlistView.undoPending(in: appState, undo: undo, reduceMotion: true)

        XCTAssertNil(undo.pending)
        XCTAssertEqual(appState.watchlist.items.first?.priceThreshold, 800)
        XCTAssertEqual(announcements, ["Xanax price alert cleared. Undo available."])
    }

    func testUndoPending_suppressesVoiceOverAnnouncementWhenItemRestoreFails() {
        let item = WatchlistItem(
            id: 123,
            name: "Xanax",
            lowestPrice: 1000,
            lowestPriceQuantity: 5,
            secondLowestPrice: 1100,
            lastUpdated: Date(),
            error: nil,
            priceThreshold: nil,
            lastAlertedPrice: nil
        )
        appState.watchlist.items = [item]

        var announcements: [String] = []
        let undo = UndoController<PendingWatchlistUndo>(window: .seconds(60)) { message in
            announcements.append(message)
        }

        let pending = PendingWatchlistUndo.itemRemoved(item: item, index: 0)
        undo.schedule(pending, reduceMotion: true, announcement: pending.scheduleAnnouncement) {
            appState.watchlist.remove(itemID: item.id)
        }
        XCTAssertEqual(announcements, ["Xanax removed. Undo available."])

        // Simulate the item being re-added before the stale Undo fires.
        XCTAssertTrue(appState.addToWatchlist(itemId: 123, name: "Xanax", priceThreshold: 750))

        WatchlistView.undoPending(in: appState, undo: undo, reduceMotion: true)

        XCTAssertNil(undo.pending)
        XCTAssertEqual(appState.watchlist.items.count, 1)
        XCTAssertEqual(appState.watchlist.items.first?.priceThreshold, 750)
        XCTAssertEqual(announcements, ["Xanax removed. Undo available."])
    }

    func testUndoPending_announcesWhenRestoreSucceeds() {
        let item = WatchlistItem(
            id: 123,
            name: "Xanax",
            lowestPrice: 1000,
            lowestPriceQuantity: 5,
            secondLowestPrice: 1100,
            lastUpdated: Date(),
            error: nil,
            priceThreshold: 900,
            lastAlertedPrice: 850
        )
        appState.watchlist.items = [item]

        var announcements: [String] = []
        let undo = UndoController<PendingWatchlistUndo>(window: .seconds(60)) { message in
            announcements.append(message)
        }

        WatchlistView.applyThreshold(nil, for: item, in: appState, undo: undo, reduceMotion: true)
        WatchlistView.undoPending(in: appState, undo: undo, reduceMotion: true)

        XCTAssertNil(undo.pending)
        XCTAssertEqual(appState.watchlist.items.first?.priceThreshold, 900)
        XCTAssertEqual(appState.watchlist.items.first?.lastAlertedPrice, 850)
        XCTAssertEqual(
            announcements,
            ["Xanax price alert cleared. Undo available.", "Xanax price alert restored."]
        )
    }

    // MARK: - v2 Error Envelope Contract (market endpoint)

    /// The market endpoint is v2 (`/v2/market/{id}`). Torn's v2 error envelope is
    /// `{"code":Int,"error":String}` with `error` as a TOP-LEVEL string. When the
    /// error is swallowed it gets mis-reported to the user as "No listings"; this
    /// must surface the real message (e.g. rate-limit) instead.
    func testFetchItemPrice_surfacesV2RateLimitError() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setTornAPIErrorV2(code: 5, message: "Too many requests")

        appState.addToWatchlist(itemId: 123, name: "Xanax")
        try await Task.sleep(for: .milliseconds(800))

        XCTAssertEqual(appState.watchlist.items.first?.error, "Too many requests — backing off.",
                       "v2 market error envelope must be surfaced, not swallowed as 'No listings'")
    }

    func testFetchItemPrice_surfacesV2IncorrectKeyError() async throws {
        appState.apiKey = "valid_key"
        try mockSession.setTornAPIErrorV2(code: 2, message: "Incorrect key")

        appState.addToWatchlist(itemId: 456, name: "Item")
        try await Task.sleep(for: .milliseconds(800))

        XCTAssertEqual(appState.watchlist.items.first?.error, "Incorrect key",
                       "v2 incorrect-key error must surface")
    }
}

private final class ConcurrencyProbeNetworkSession: NetworkSession, @unchecked Sendable {
    private let responseData: Data
    private let delay: Duration
    private let lock = NSLock()
    private var activeRequests = 0
    private var recordedRequestCount = 0
    private var recordedMaximum = 0

    init(json: [String: Any], delay: Duration) throws {
        self.responseData = try JSONSerialization.data(withJSONObject: json)
        self.delay = delay
    }

    var requestCount: Int {
        lock.withLock { recordedRequestCount }
    }

    var maximumConcurrentRequests: Int {
        lock.withLock { recordedMaximum }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock {
            recordedRequestCount += 1
            activeRequests += 1
            recordedMaximum = max(recordedMaximum, activeRequests)
        }
        defer {
            lock.withLock {
                activeRequests -= 1
            }
        }

        try await Task.sleep(for: delay)
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.torn.com")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!
        return (responseData, response)
    }
}

// MARK: - Background price-alert timer (audit F-05)

/// Price alerts used to be checked only while the Watchlist tab was on screen — the only
/// caller of `refreshWatchlistPrices` was the view. These pin the background timer that
/// refreshes threshold items with no view involved.
@MainActor
final class WatchlistPriceAlertTimerTests: XCTestCase {
    private var mockSession: MockNetworkSession!
    private var state: AppState!
    private var notifier: RecordingNotifier!

    override func setUp() async throws {
        try await super.setUp()
        mockSession = MockNetworkSession()
        notifier = RecordingNotifier()
        state = AppState(session: mockSession,
                         connectivity: ControllableConnectivity(),
                         defaults: .createMockDefaults(),
                         notifier: notifier)
        state.apiKey = "price-alert-\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        state.stopPolling()
        state = nil
        mockSession = nil
        try await super.tearDown()
    }

    func testRemovingTheLastThresholdItemFromTheStoreStopsTheTimer() {
        state.startPolling()
        state.watchlist.items = [item(7, threshold: 1_000)]
        XCTAssertTrue(state.priceAlertTimer.isRunning)

        state.watchlist.remove(itemID: 7)

        XCTAssertFalse(state.priceAlertTimer.isRunning, "no threshold left, so nothing to poll for")
    }

    private func item(_ id: Int, threshold: Int?) -> WatchlistItem {
        WatchlistItem(id: id, name: "Item \(id)", lowestPrice: 0, lowestPriceQuantity: 0,
                      secondLowestPrice: 0, lastUpdated: nil, error: nil,
                      priceThreshold: threshold)
    }

    private var marketRequests: [URL] {
        mockSession.requestedURLs.filter { $0.absoluteString.contains("/market/") }
    }

    func testBackgroundRefreshDeliversAlertWithoutAnyView() async throws {
        try mockSession.setSuccessResponse(json: TornAPIFixtures.marketItemSuccess)
        state.watchlist.items = [item(123, threshold: 1_000)]

        state.refreshPriceAlerts()
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertEqual(state.watchlist.items.first?.lastAlertedPrice, 950)
        XCTAssertEqual(notifier.sent.map(\.title), ["Price Alert: Item 123"])
    }

    func testBackgroundRefreshOnlyRequestsItemsWithAThreshold() async throws {
        try mockSession.setSuccessResponse(json: TornAPIFixtures.marketItemSuccess)
        state.watchlist.items = [item(123, threshold: 1_000), item(456, threshold: nil)]

        state.refreshPriceAlerts()
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertEqual(marketRequests.count, 1)
        XCTAssertTrue(marketRequests.first?.absoluteString.contains("/123") == true)
    }

    func testBackgroundRefreshRespectsTheCacheDelay() async throws {
        try mockSession.setSuccessResponse(json: TornAPIFixtures.marketItemSuccess)
        var fresh = item(123, threshold: 1_000)
        fresh.dataTimestamp = Date()
        fresh.cacheDelay = 600
        state.watchlist.items = [fresh]

        state.refreshPriceAlerts()
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertTrue(marketRequests.isEmpty, "a price Torn has not re-cached yet is not re-requested")
    }

    func testNoThresholdsMeansNoRequestAndNoTimer() async throws {
        try mockSession.setSuccessResponse(json: TornAPIFixtures.marketItemSuccess)
        state.watchlist.items = [item(123, threshold: nil)]

        state.refreshPriceAlerts()
        state.startPolling()
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertTrue(marketRequests.isEmpty)
        XCTAssertFalse(state.priceAlertTimer.isRunning)
    }

    func testTimerFollowsPollingAndThresholds() {
        state.watchlist.items = [item(123, threshold: nil)]
        state.startPolling()
        XCTAssertFalse(state.priceAlertTimer.isRunning)

        state.watchlist.items[0].priceThreshold = 1_000
        XCTAssertTrue(state.priceAlertTimer.isRunning, "setting a threshold starts it")

        state.watchlist.items[0].priceThreshold = nil
        XCTAssertFalse(state.priceAlertTimer.isRunning, "clearing the last threshold stops it")
    }

    func testTimerIsGoneAfterKeyClear() {
        state.watchlist.items = [item(123, threshold: 1_000)]
        state.startPolling()
        XCTAssertTrue(state.priceAlertTimer.isRunning)

        state.apiKey = ""

        XCTAssertFalse(state.priceAlertTimer.isRunning)
    }

    func testTimerIsGoneAfterPermanentKeyError() async throws {
        state.watchlist.items = [item(123, threshold: 1_000)]
        state.startPolling()
        XCTAssertTrue(state.priceAlertTimer.isRunning)

        state.handlePermanentKeyError(.permanentKey(code: 2, message: "Incorrect key"))
        XCTAssertFalse(state.priceAlertTimer.isRunning)

        try mockSession.setSuccessResponse(json: TornAPIFixtures.marketItemSuccess)
        state.refreshPriceAlerts()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(marketRequests.isEmpty, "a halted key spends nothing")
    }

    func testTimerIsGoneAfterStopPolling() {
        state.watchlist.items = [item(123, threshold: 1_000)]
        state.startPolling()
        XCTAssertTrue(state.priceAlertTimer.isRunning)

        state.stopPolling()

        XCTAssertFalse(state.priceAlertTimer.isRunning)
    }
}

// MARK: - Torn's hourly item-market cache (2026-11-11)

/// On 2026-11-11 Torn raised the global cache on `market → itemmarket` from 30 seconds to
/// an hour. Measured the same day: the response reports `cache_delay: 3600`, and a snapshot
/// is served from `cache_timestamp + 3600` until `+ 7200` — it is already older than its own
/// delay when it first appears. These drive the alert timer across simulated hours and
/// count the requests the mock session saw.
@MainActor
final class WatchlistHourlyCacheTests: XCTestCase {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)
    /// The snapshot Torn is serving when the test begins: 4,000 s old, as live ones are.
    private static let firstCache = start.addingTimeInterval(-4_000)

    private var mockSession: MockNetworkSession!
    private var clock: MutableTimeSource!
    private var notifier: RecordingNotifier!
    private var state: AppState!

    override func setUp() async throws {
        try await super.setUp()
        mockSession = MockNetworkSession()
        clock = MutableTimeSource(Self.start)
        notifier = RecordingNotifier()
        state = AppState(session: mockSession,
                         connectivity: ControllableConnectivity(),
                         defaults: .createMockDefaults(),
                         time: clock,
                         notifier: notifier)
        state.apiKey = "hourly-cache-\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        state.stopPolling()
        state = nil
        mockSession = nil
        try await super.tearDown()
    }

    private func item(_ id: Int, threshold: Int?) -> WatchlistItem {
        WatchlistItem(id: id, name: "Item \(id)", lowestPrice: 0, lowestPriceQuantity: 0,
                      secondLowestPrice: 0, lastUpdated: nil, error: nil,
                      priceThreshold: threshold)
    }

    /// What Torn answers from now on: the snapshot it cached at `cachedAt`.
    private func serve(cachedAt: Date, lowest: Int) throws {
        try mockSession.setSuccessResponse(json: ["itemmarket": [
            "cache_timestamp": Int(cachedAt.timeIntervalSince1970),
            "cache_delay": 3_600,
            "listings": [["price": lowest, "amount": 2], ["price": lowest + 50, "amount": 5]]
        ]])
    }

    private var marketRequests: Int {
        mockSession.requestedURLs.filter { $0.absoluteString.contains("/market/") }.count
    }

    /// Runs `refresh` `seconds` later and asserts how many market requests have been made
    /// in total since the test began.
    private func after(_ seconds: TimeInterval, expectRequests expected: Int, _ message: String,
                       refresh: () -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        clock.advance(seconds)
        refresh()
        await quiesce()
        XCTAssertEqual(marketRequests, expected, message, file: file, line: line)
    }

    /// Waits for the refresh just started to finish: its request, if it made one, is in
    /// flight by the first suspension, and done once nothing is.
    private func quiesce() async {
        await settle(milliseconds: 50)
        _ = await eventually { !self.state.requester.isInFlight("market.item") }
        await settle(milliseconds: 50)
    }

    private func tick(after seconds: TimeInterval, expectRequests expected: Int, _ message: String,
                      file: StaticString = #filePath, line: UInt = #line) async {
        await after(seconds, expectRequests: expected, message,
                    refresh: { state.refreshPriceAlerts() }, file: file, line: line)
    }

    /// Torn as measured: the snapshot cached at T is served from T + 3,600 s until
    /// T + 7,200 s, then replaced by the one cached at T + 3,600 s.
    private func serveAsTornDoes(prices: [Int]) throws {
        let windowsElapsed = Int(clock.now.timeIntervalSince(Self.firstCache) / 3_600)
        let index = max(0, windowsElapsed - 1)
        try serve(cachedAt: Self.firstCache.addingTimeInterval(Double(index) * 3_600),
                  lowest: prices[min(index, prices.count - 1)])
    }

    /// Three and a half hours of five-minute alert ticks against Torn's real rollover:
    /// snapshots change 3,200 s, 6,800 s and 10,400 s into the test.
    func testAlertTicksCostTwoRequestsPerHourOnceTornsScheduleIsKnown() async throws {
        state.watchlist.items = [item(123, threshold: 1_000)]
        let prices = [1_500, 950, 900, 900]
        var requestedAt: [Int] = []
        var priceChangedAt: [Int] = []

        for second in stride(from: 0, through: 12_600, by: 300) {
            if second > 0 { clock.advance(300) }
            try serveAsTornDoes(prices: prices)
            let requestsBefore = marketRequests
            let priceBefore = state.watchlist.items.first?.lowestPrice
            state.refreshPriceAlerts()
            await quiesce()
            if marketRequests > requestsBefore { requestedAt.append(second) }
            if state.watchlist.items.first?.lowestPrice != priceBefore { priceChangedAt.append(second) }
        }

        XCTAssertEqual(requestedAt.filter { $0 <= 3_300 }, Array(stride(from: 0, through: 3_300, by: 300)),
                       "until a snapshot has been seen to change, Torn's schedule is unknown and every tick looks")
        XCTAssertEqual(requestedAt.filter { $0 > 3_300 }, [6_600, 6_900, 10_200, 10_500],
                       "after that: one look as the window closes and one that finds the new snapshot — two an hour, not twelve")
        XCTAssertEqual(priceChangedAt, [0, 3_300, 6_900],
                       "each new snapshot is noticed on the first tick after Torn publishes it")
        XCTAssertEqual(notifier.sent.map(\.title), ["Price Alert: Item 123", "Price Alert: Item 123"],
                       "950 crosses the threshold, 900 undercuts the price already announced")
    }

    func testReopeningTheTabDoesNotReAskForPricesItJustRead() async throws {
        state.watchlist.items = [item(123, threshold: nil), item(456, threshold: nil)]
        try serve(cachedAt: Self.firstCache, lowest: 950)
        let open = { self.state.refreshWatchlistPrices() }

        await after(0, expectRequests: 2, "opening the tab prices both items", refresh: open)
        await after(30, expectRequests: 2, "reopening it half a minute later asks for nothing", refresh: open)
        await after(AppState.priceAlertPollInterval, expectRequests: 4,
                    "minutes later the snapshot may have changed, so it looks again", refresh: open)
    }

    func testAFailedReadIsRetriedOnTheNextTick() async throws {
        state.watchlist.items = [item(123, threshold: 1_000)]
        try serve(cachedAt: Self.firstCache, lowest: 1_500)
        await tick(after: 0, expectRequests: 1, "the first price")

        mockSession.setHTTPError(statusCode: 502)
        await tick(after: 300, expectRequests: 2, "a tick that fails")
        XCTAssertNotNil(state.watchlist.items.first?.error)

        try serve(cachedAt: Self.firstCache, lowest: 1_500)
        await tick(after: 5, expectRequests: 3, "a retry does not wait out the recheck floor")
        XCTAssertNil(state.watchlist.items.first?.error)
    }

    /// With a 30-second cache a threshold set on a price that already met it was announced
    /// by the next read. With an hourly one that read may be an hour away, so the price
    /// MacTorn already holds has to answer for it.
    func testAThresholdAlreadyMetByTheHeldPriceAlertsOnTheNextTickWithoutARequest() async throws {
        state.watchlist.items = [item(123, threshold: nil)]
        try serve(cachedAt: Self.firstCache, lowest: 950)
        await after(0, expectRequests: 1, "the tab prices the item") { state.refreshWatchlistPrices() }
        XCTAssertTrue(notifier.sent.isEmpty, "no threshold, no alert")

        state.setWatchlistThreshold(1_000, for: 123)
        await tick(after: 60, expectRequests: 1, "the price was read a minute ago; nothing to ask Torn")

        XCTAssertEqual(notifier.sent.map(\.title), ["Price Alert: Item 123"])
        XCTAssertEqual(state.watchlist.items.first?.lastAlertedPrice, 950)

        await tick(after: 300, expectRequests: 2, "the next tick looks for a new snapshot")
        XCTAssertEqual(notifier.sent.count, 1, "and the same price is not announced twice")
    }

    /// The prices are over an hour old by design; the tab is judged by when it last asked.
    func testTabIsFreshAfterARecentCheckAndStaleOnceAChecksIsOverdue() async throws {
        state.watchlist.items = [item(123, threshold: 1_000)]
        try serve(cachedAt: Self.firstCache, lowest: 1_500)
        await tick(after: 0, expectRequests: 1, "the first price")

        XCTAssertEqual(state.watchlistPresentationState.kind, .fresh,
                       "a price Torn published 4,000 s ago, read just now, is as fresh as it gets")
        XCTAssertEqual(state.watchlistPresentationState.updatedAt, Self.start)

        clock.advance(3_600)
        XCTAssertEqual(state.watchlistPresentationState.kind, .fresh, "one cache window without a read is normal")

        clock.advance(601)
        XCTAssertEqual(state.watchlistPresentationState.kind, .stale,
                       "a window plus two alert ticks with no read means something stopped")
    }

    func testPostPriceAlertsFormatsZeroSingleAndMultiAlertBatches() {
        state.watchlist.items = [item(206, threshold: 900_000)]

        state.postPriceAlerts([])
        XCTAssertTrue(notifier.sent.isEmpty)

        state.postPriceAlerts([MarketPriceAlert(name: "Xanax", price: 825_000)])
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent.last?.title, "Price Alert: Xanax")
        XCTAssertEqual(notifier.sent.last?.body, "Lowest price dropped to \(TornFormatter.formatMoney(825_000))")
        XCTAssertEqual(notifier.sent.last?.type, .priceAlert)

        state.postPriceAlerts([
            MarketPriceAlert(name: "Xanax", price: 800_000),
            MarketPriceAlert(name: "Donator Pack", price: 23_000_000),
        ])
        XCTAssertEqual(notifier.sent.last?.title, "2 price alerts")
        XCTAssertEqual(notifier.sent.last?.body, "Xanax, Donator Pack")

        state.postPriceAlerts([
            MarketPriceAlert(name: "Xanax", price: 800_000),
            MarketPriceAlert(name: "Donator Pack", price: 23_000_000),
            MarketPriceAlert(name: "Feathery Hotel Coupon", price: 13_000_000),
        ])
        XCTAssertEqual(notifier.sent.last?.title, "3 price alerts")
        XCTAssertEqual(notifier.sent.last?.body, "Xanax, Donator Pack, Feathery Hotel Coupon")

        state.postPriceAlerts([
            MarketPriceAlert(name: "Xanax", price: 800_000),
            MarketPriceAlert(name: "Donator Pack", price: 23_000_000),
            MarketPriceAlert(name: "Feathery Hotel Coupon", price: 13_000_000),
            MarketPriceAlert(name: "Drug Pack", price: 4_000_000),
        ])
        XCTAssertEqual(notifier.sent.last?.title, "4 price alerts")
        XCTAssertEqual(notifier.sent.last?.body, "Xanax, Donator Pack, Feathery Hotel Coupon +1 more")
    }

    func testTwelveIdleWatchlistAlertTicksPerformZeroWritesWhenNothingIsDueOrAlerting() async {
        let recording = UserDefaults.createRecordingDefaults()
        let localClock = MutableTimeSource(Self.start)
        let localNotifier = RecordingNotifier()
        let app = AppState(
            session: mockSession,
            connectivity: ControllableConnectivity(),
            defaults: recording,
            time: localClock,
            notifier: localNotifier
        )
        defer { app.stopPolling() }
        app.apiKey = "watchlist-idle-12-\(UUID().uuidString)"
        app.watchlist.items = [
            WatchlistItem(
                id: 206,
                name: "Xanax",
                lowestPrice: 1_500,
                lowestPriceQuantity: 2,
                secondLowestPrice: 1_550,
                lastUpdated: Self.start,
                error: nil,
                priceThreshold: 1_000,
                lastAlertedPrice: nil,
                lastFetchedAt: Self.start,
                dataTimestamp: Self.start,
                cacheDelay: 3_600,
                refreshNotBefore: Self.start.addingTimeInterval(3_600)
            )
        ]

        recording.resetWriteCounts()
        for tick in 0..<12 {
            if tick > 0 { localClock.advance(300) }
            await app.fetchPrices(for: app.watchlist.items.filter { $0.priceThreshold != nil })
        }

        XCTAssertEqual(recording.writeCount(forKey: "watchlist"), 0,
                       "12 idle watchlist ticks with no due items and no alerts must perform zero watchlist writes")
        XCTAssertTrue(localNotifier.sent.isEmpty)

        // When a threshold is met by the held price (due still empty), latching the alert must persist.
        app.watchlist.items[0].priceThreshold = 1_600
        await app.fetchPrices(for: app.watchlist.items.filter { $0.priceThreshold != nil })
        XCTAssertEqual(recording.writeCount(forKey: "watchlist"), 1,
                       "latching a price alert must persist lastAlertedPrice even when due is empty")
        XCTAssertEqual(app.watchlist.items[0].lastAlertedPrice, 1_500)
        XCTAssertEqual(localNotifier.sent.count, 1)
    }

    // MARK: - Muted Alert Notice & Row States

    func testMutedAlertsNoticeVisibility_requiresDisabledMasterAndConfiguredThreshold() {
        let withoutThreshold = WatchlistItem(
            id: 206,
            name: "Xanax",
            lowestPrice: 840_000,
            lowestPriceQuantity: 10,
            secondLowestPrice: 845_000,
            lastUpdated: Date(),
            error: nil,
            priceThreshold: nil
        )
        let withThreshold = WatchlistItem(
            id: 367,
            name: "FHC",
            lowestPrice: 12_500_000,
            lowestPriceQuantity: 2,
            secondLowestPrice: 12_600_000,
            lastUpdated: Date(),
            error: nil,
            priceThreshold: 12_000_000
        )

        XCTAssertFalse(
            WatchlistView.shouldShowMutedAlertsNotice(masterEnabled: false, items: []),
            "empty watchlist must not show muted notice"
        )
        XCTAssertFalse(
            WatchlistView.shouldShowMutedAlertsNotice(masterEnabled: false, items: [withoutThreshold]),
            "watchlist with no price thresholds must not show muted notice"
        )
        XCTAssertFalse(
            WatchlistView.shouldShowMutedAlertsNotice(masterEnabled: true, items: [withThreshold]),
            "enabled global notifications must not show muted notice"
        )
        XCTAssertTrue(
            WatchlistView.shouldShowMutedAlertsNotice(masterEnabled: false, items: [withoutThreshold, withThreshold]),
            "disabled global notifications with at least one threshold must show muted notice"
        )
    }

    func testWatchlistPriceRow_mutedIconLabelAndAlertLine() {
        XCTAssertEqual(WatchlistPriceRow.alertIconName(hasThreshold: false, isAlertsMuted: false), "bell")
        XCTAssertEqual(WatchlistPriceRow.alertIconName(hasThreshold: false, isAlertsMuted: true), "bell")
        XCTAssertEqual(WatchlistPriceRow.alertIconName(hasThreshold: true, isAlertsMuted: false), "bell.fill")
        XCTAssertEqual(WatchlistPriceRow.alertIconName(hasThreshold: true, isAlertsMuted: true), "bell.slash")

        XCTAssertEqual(
            WatchlistPriceRow.alertButtonLabel(itemName: "Xanax", hasThreshold: false, isAlertsMuted: true),
            "Set price alert for Xanax"
        )
        XCTAssertEqual(
            WatchlistPriceRow.alertButtonLabel(itemName: "Xanax", hasThreshold: true, isAlertsMuted: false),
            "Edit price alert for Xanax"
        )
        XCTAssertEqual(
            WatchlistPriceRow.alertButtonLabel(itemName: "Xanax", hasThreshold: true, isAlertsMuted: true),
            "Edit muted price alert for Xanax"
        )

        XCTAssertEqual(
            WatchlistPriceRow.alertLineText(threshold: 800_000, thresholdMet: false, isAlertsMuted: false),
            "Alert at or under $800K"
        )
        XCTAssertEqual(
            WatchlistPriceRow.alertLineText(threshold: 800_000, thresholdMet: true, isAlertsMuted: false),
            "At or under your alert of $800K"
        )
        XCTAssertEqual(
            WatchlistPriceRow.alertLineText(threshold: 800_000, thresholdMet: false, isAlertsMuted: true),
            "Alert at or under $800K · Muted"
        )
        XCTAssertEqual(
            WatchlistPriceRow.alertLineText(threshold: 800_000, thresholdMet: true, isAlertsMuted: true),
            "At or under $800K · Alerts muted"
        )
    }

    func testWatchlistMutedNoticeRecoveryActions_turnOnAndOpenNotificationSettings() {
        let item = WatchlistItem(
            id: 206,
            name: "Xanax",
            lowestPrice: 820_000,
            lowestPriceQuantity: 5,
            secondLowestPrice: 825_000,
            lastUpdated: Date(),
            error: nil,
            priceThreshold: 800_000
        )
        appState.watchlist.items = [item]
        appState.alertPreferences.masterEnabled = false
        let navigation = AppNavigationState(selectedTab: .watchlist)

        XCTAssertTrue(
            WatchlistView.shouldShowMutedAlertsNotice(
                masterEnabled: appState.alertPreferences.masterEnabled,
                items: appState.watchlist.items
            )
        )

        WatchlistView.openNotificationSettings(using: navigation)
        XCTAssertTrue(navigation.isShowingSettings)
        XCTAssertEqual(navigation.settingsSection, .notifications)

        WatchlistView.turnOnAllNotifications(in: appState)
        XCTAssertTrue(appState.alertPreferences.masterEnabled)
        XCTAssertFalse(
            WatchlistView.shouldShowMutedAlertsNotice(
                masterEnabled: appState.alertPreferences.masterEnabled,
                items: appState.watchlist.items
            )
        )
    }

    func testWatchlistViewAndRow_renderCleanlyWhenAlertsMutedAndActive() {
        let item = WatchlistItem(
            id: 206,
            name: "Xanax",
            lowestPrice: 790_000,
            lowestPriceQuantity: 3,
            secondLowestPrice: 800_000,
            lastUpdated: Date(),
            error: nil,
            priceThreshold: 800_000
        )
        appState.watchlist.items = [item]
        let navigation = AppNavigationState(selectedTab: .watchlist)

        for masterEnabled in [false, true] {
            appState.alertPreferences.masterEnabled = masterEnabled
            let host = NSHostingView(
                rootView: WatchlistView()
                    .environment(appState)
                    .environment(navigation)
            )
            host.frame = NSRect(x: 0, y: 0, width: 360, height: 640)
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(host.fittingSize.width.isFinite)
        }
    }
}
