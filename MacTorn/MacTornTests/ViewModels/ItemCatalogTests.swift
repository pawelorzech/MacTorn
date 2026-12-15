@testable import MacTorn
import os.log
import XCTest

/// The item catalog turns "Item #206" into "Xanax" and lets the watchlist be searched by
/// name. These tests cover the parse, the search ranking, and the one rule that keeps the
/// backfill safe: it may only overwrite the app's own placeholders.
@MainActor
final class ItemCatalogTests: XCTestCase {
    private let logger = Logger(subsystem: "com.mactorn.tests", category: "ItemCatalog")

    private func makeState() -> AppState {
        AppState(session: MockNetworkSession(),
                 defaults: UserDefaults(suiteName: "com.mactorn.tests.\(UUID().uuidString)")!)
    }

    private func json(_ object: Any) -> Data {
        do {
            return try JSONSerialization.data(withJSONObject: object)
        } catch {
            preconditionFailure("Invalid JSON test fixture: \(error)")
        }
    }

    private func parseCatalog(_ data: Data) -> [Int: String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return AppState.parseItemCatalog(json: json, logger: logger).mapValues(\.name)
    }

    // MARK: - Parsing

    func testParsesTheSpecShapeDownToIdAndName() {
        let data = json(["items": [
            ["id": 206, "name": "Xanax", "type": "Drug", "circulation": 500_000],
            ["id": 180, "name": "Erotic DVD", "type": "Special"]
        ]])
        let parsed = parseCatalog(data)
        XCTAssertEqual(parsed, [206: "Xanax", 180: "Erotic DVD"])
    }

    func testSkipsEntriesThatCannotBeUsedRatherThanFailingTheWholeParse() {
        let data = json(["items": [
            ["id": 206, "name": "Xanax"],
            ["name": "No id here"],
            ["id": 999],
            ["id": 500, "name": "   "],
            ["id": 261, "name": "Energy Drink"]
        ]])
        let parsed = parseCatalog(data)
        XCTAssertEqual(parsed, [206: "Xanax", 261: "Energy Drink"],
                       "one malformed row must not cost the other 1,400")
    }

    func testAnErrorEnvelopeYieldsNothingRatherThanAPartialCatalog() {
        let data = json(["error": ["code": 2, "error": "Incorrect key"]])
        XCTAssertTrue(parseCatalog(data).isEmpty)
    }

    func testNonJSONYieldsNothing() {
        XCTAssertTrue(parseCatalog(Data("not json".utf8)).isEmpty)
    }

    func testFetchPropagatesTypedRateLimitAccountWide() async throws {
        let mock = MockNetworkSession()
        try mock.setTornAPIErrorV2(code: 5, message: "Too many requests")
        let state = AppState(session: mock, defaults: .createMockDefaults())
        state.apiKey = "rate-limited"

        await state.fetchItemCatalog()

        XCTAssertTrue(state.requester.isPaused("forum.thread"),
                      "code 5 from reference data must pause unrelated endpoint families")
        XCTAssertEqual(state.requester.health.latest(for: "torn.items")?.errorClass, .rateLimit)
        state.stopPolling()
    }

    func testNamesAreTrimmed() {
        let data = json(["items": [["id": 1, "name": "  Padded Name  "]]])
        XCTAssertEqual(parseCatalog(data)[1], "Padded Name")
    }

    // MARK: - Lookup

    func testNameFallsBackToThePlaceholderWithoutACatalog() {
        XCTAssertEqual(makeState().itemName(for: 206), "Item #206")
    }

    func testNameComesFromTheCatalogOnceItIsThere() {
        let state = makeState()
        state.itemCatalog = [206: "Xanax"]
        XCTAssertEqual(state.itemName(for: 206), "Xanax")
        XCTAssertEqual(state.itemName(for: 999), "Item #999", "an unknown id still gets a label")
    }

    // MARK: - Search

    func testSearchRanksPrefixMatchesAboveSubstringMatches() {
        let state = makeState()
        state.itemCatalog = [1: "Beer", 2: "Ice Beer", 3: "Bee Costume"]
        XCTAssertEqual(state.searchItems("bee").map(\.name), ["Bee Costume", "Beer", "Ice Beer"])
    }

    func testSearchIsCaseInsensitive() {
        let state = makeState()
        state.itemCatalog = [206: "Xanax"]
        XCTAssertEqual(state.searchItems("XAN").map(\.id), [206])
        XCTAssertEqual(state.searchItems("xan").map(\.id), [206])
    }

    func testSearchIgnoresSurroundingWhitespaceAndEmptyQueries() {
        let state = makeState()
        state.itemCatalog = [206: "Xanax"]
        XCTAssertEqual(state.searchItems("  xanax  ").map(\.id), [206])
        XCTAssertTrue(state.searchItems("").isEmpty)
        XCTAssertTrue(state.searchItems("   ").isEmpty)
    }

    /// A two-letter query matches hundreds of the ~1,400 items. The popover cannot render
    /// hundreds of rows, so the limit is part of the contract, not an optimisation.
    func testSearchIsCappedSoThePopoverStaysRenderable() {
        let state = makeState()
        state.itemCatalog = Dictionary(uniqueKeysWithValues: (1 ... 200).map { ($0, "Item \($0) alpha") })
        XCTAssertEqual(state.searchItems("alpha").count, 12)
        XCTAssertEqual(state.searchItems("alpha", limit: 3).count, 3)
    }

    func testSearchReturnsNothingWhenTheCatalogIsEmpty() {
        XCTAssertTrue(makeState().searchItems("xanax").isEmpty)
    }

    func testSearchHandlesZeroNegativeLimitAndRebuildsWhenCatalogUpdates() {
        let state = makeState()
        state.itemCatalog = [1: "Alpha", 2: "Beta", 3: "Gamma Alpha"]
        XCTAssertTrue(state.searchItems("a", limit: 0).isEmpty)
        XCTAssertTrue(state.searchItems("a", limit: -3).isEmpty)
        XCTAssertEqual(state.searchItems("al", limit: 1).map(\.name), ["Alpha"])

        state.itemCatalog = [4: "Aloe Vera", 1: "Alpha", 3: "Gamma Alpha", 5: "Café Crème"]
        XCTAssertEqual(state.searchItems("al", limit: 2).map(\.name), ["Aloe Vera", "Alpha"])
        XCTAssertEqual(state.searchItems("café", limit: 2).map(\.name), ["Café Crème"])
        XCTAssertEqual(state.searchItems("crème", limit: 2).map(\.name), ["Café Crème"])
    }

    func testShopCatalogCacheInvalidatesOnReloadAndFetch() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let session = MockNetworkSession(mockData: json([
            "items": [[
                "id": 10, "name": "Rose",
                "value": ["market_price": 100, "shops": [["country": "Mexico", "shop": "Flower", "buy_price": 50]]]
            ]]
        ]))
        let state = AppState(session: session, connectivity: ControllableConnectivity(), defaults: defaults)
        state.apiKey = "test-key"

        await state.fetchItemCatalog()
        XCTAssertEqual(state.cachedShopItems().map(\.id), [10])

        // Re-fetching updated catalog replaces the in-memory shop cache.
        session.mockData = json([
            "items": [[
                "id": 20, "name": "Dahlia",
                "value": ["market_price": 200, "shops": [["country": "Mexico", "shop": "Flower", "buy_price": 80]]]
            ]]
        ])
        await state.fetchItemCatalog()
        XCTAssertEqual(state.cachedShopItems().map(\.id), [20])
    }

    // MARK: - Backfill

    func testBackfillReplacesPlaceholderNames() {
        let state = makeState()
        XCTAssertTrue(state.addToWatchlist(itemId: 206, name: "Item #206"))
        state.itemCatalog = [206: "Xanax"]
        state.backfillWatchlistNames()
        XCTAssertEqual(state.watchlist.items.first?.name, "Xanax")
    }

    /// A name the user typed is theirs. The catalog arriving is not a reason to overwrite
    /// it — that would silently undo a deliberate edit.
    func testBackfillLeavesUserChosenNamesAlone() {
        let state = makeState()
        XCTAssertTrue(state.addToWatchlist(itemId: 206, name: "My Xanax Stash"))
        state.itemCatalog = [206: "Xanax"]
        state.backfillWatchlistNames()
        XCTAssertEqual(state.watchlist.items.first?.name, "My Xanax Stash")
    }

    func testBackfillPreservesPriceStateAndThresholds() {
        let state = makeState()
        XCTAssertTrue(state.addToWatchlist(itemId: 206, name: "Item #206"))
        state.watchlist.items[0].lowestPrice = 830_000
        state.watchlist.items[0].priceThreshold = 800_000
        state.watchlist.items[0].lastAlertedPrice = 795_000

        state.itemCatalog = [206: "Xanax"]
        state.backfillWatchlistNames()

        let item = state.watchlist.items[0]
        XCTAssertEqual(item.name, "Xanax")
        XCTAssertEqual(item.id, 206, "the id is the identity; a rename must not move it")
        XCTAssertEqual(item.lowestPrice, 830_000)
        XCTAssertEqual(item.priceThreshold, 800_000)
        XCTAssertEqual(item.lastAlertedPrice, 795_000)
    }

    func testBackfillWithoutACatalogChangesNothing() {
        let state = makeState()
        XCTAssertTrue(state.addToWatchlist(itemId: 206, name: "Item #206"))
        state.backfillWatchlistNames()
        XCTAssertEqual(state.watchlist.items.first?.name, "Item #206")
    }

    // MARK: - Adding

    func testAddingByIdUsesTheCatalogNameWhenItIsKnown() {
        let state = makeState()
        state.itemCatalog = [206: "Xanax"]
        XCTAssertEqual(state.addToWatchlist(input: "206"), .added(itemId: 206))
        XCTAssertEqual(state.watchlist.items.first?.name, "Xanax")
    }

    func testAddingByIdStillWorksWithoutACatalog() {
        let state = makeState()
        XCTAssertEqual(state.addToWatchlist(input: "206"), .added(itemId: 206))
        XCTAssertEqual(state.watchlist.items.first?.name, "Item #206")
    }
}
