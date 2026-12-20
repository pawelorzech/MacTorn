import XCTest
import os.log
@testable import MacTorn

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
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func parseCatalog(_ data: Data) -> [Int: String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return ReferenceCatalogStore.parseItemCatalog(json: json, logger: logger).mapValues(\.name)
    }

    // MARK: - Parsing

    func testParsesTheSpecShapeDownToIdAndName() {
        let data = json(["items": [
            ["id": 206, "name": "Xanax", "type": "Drug", "circulation": 500_000],
            ["id": 180, "name": "Erotic DVD", "type": "Special"],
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
            ["id": 261, "name": "Energy Drink"],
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
        state.accountSession.updateAPIKey("rate-limited")

        await state.referenceCatalog.fetchItemCatalog()

        XCTAssertTrue(state.requester.isPaused("forum.thread"),
                      "code 5 from reference data must pause unrelated endpoint families")
        XCTAssertEqual(state.requester.health.latest(for: "torn.items")?.errorClass, .rateLimit)
        state.polling.stopPolling()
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
        state.referenceCatalog.itemCatalog = [206: "Xanax"]
        XCTAssertEqual(state.referenceCatalog.itemName(for: 206), "Xanax")
        XCTAssertEqual(state.referenceCatalog.itemName(for: 999), "Item #999", "an unknown id still gets a label")
    }

    // MARK: - Search

    func testSearchRanksPrefixMatchesAboveSubstringMatches() {
        let state = makeState()
        state.referenceCatalog.itemCatalog = [1: "Beer", 2: "Ice Beer", 3: "Bee Costume"]
        XCTAssertEqual(state.referenceCatalog.searchItems("bee").map(\.name), ["Bee Costume", "Beer", "Ice Beer"])
    }

    func testSearchIsCaseInsensitive() {
        let state = makeState()
        state.referenceCatalog.itemCatalog = [206: "Xanax"]
        XCTAssertEqual(state.referenceCatalog.searchItems("XAN").map(\.id), [206])
        XCTAssertEqual(state.referenceCatalog.searchItems("xan").map(\.id), [206])
    }

    func testSearchIgnoresSurroundingWhitespaceAndEmptyQueries() {
        let state = makeState()
        state.referenceCatalog.itemCatalog = [206: "Xanax"]
        XCTAssertEqual(state.referenceCatalog.searchItems("  xanax  ").map(\.id), [206])
        XCTAssertTrue(state.referenceCatalog.searchItems("").isEmpty)
        XCTAssertTrue(state.referenceCatalog.searchItems("   ").isEmpty)
    }

    /// A two-letter query matches hundreds of the ~1,400 items. The popover cannot render
    /// hundreds of rows, so the limit is part of the contract, not an optimisation.
    func testSearchIsCappedSoThePopoverStaysRenderable() {
        let state = makeState()
        state.referenceCatalog.itemCatalog = Dictionary(uniqueKeysWithValues: (1...200).map { ($0, "Item \($0) alpha") })
        XCTAssertEqual(state.referenceCatalog.searchItems("alpha").count, 12)
        XCTAssertEqual(state.referenceCatalog.searchItems("alpha", limit: 3).count, 3)
    }

    func testSearchReturnsNothingWhenTheCatalogIsEmpty() {
        XCTAssertTrue(makeState().searchItems("xanax").isEmpty)
    }

    func testSearchHandlesZeroNegativeLimitAndRebuildsWhenCatalogUpdates() {
        let state = makeState()
        state.referenceCatalog.itemCatalog = [1: "Alpha", 2: "Beta", 3: "Gamma Alpha"]
        XCTAssertTrue(state.referenceCatalog.searchItems("a", limit: 0).isEmpty)
        XCTAssertTrue(state.referenceCatalog.searchItems("a", limit: -3).isEmpty)
        XCTAssertEqual(state.referenceCatalog.searchItems("al", limit: 1).map(\.name), ["Alpha"])

        state.referenceCatalog.itemCatalog = [4: "Aloe Vera", 1: "Alpha", 3: "Gamma Alpha", 5: "Café Crème"]
        XCTAssertEqual(state.referenceCatalog.searchItems("al", limit: 2).map(\.name), ["Aloe Vera", "Alpha"])
        XCTAssertEqual(state.referenceCatalog.searchItems("café", limit: 2).map(\.name), ["Café Crème"])
        XCTAssertEqual(state.referenceCatalog.searchItems("crème", limit: 2).map(\.name), ["Café Crème"])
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
        state.accountSession.updateAPIKey("test-key")

        await state.referenceCatalog.fetchItemCatalog()
        XCTAssertEqual(state.referenceCatalog.cachedShopItems().map(\.id), [10])

        // Re-fetching updated catalog replaces the in-memory shop cache.
        session.mockData = json([
            "items": [[
                "id": 20, "name": "Dahlia",
                "value": ["market_price": 200, "shops": [["country": "Mexico", "shop": "Flower", "buy_price": 80]]]
            ]]
        ])
        await state.referenceCatalog.fetchItemCatalog()
        XCTAssertEqual(state.referenceCatalog.cachedShopItems().map(\.id), [20])
    }

    // MARK: - Backfill

    func testBackfillReplacesPlaceholderNames() {
        let state = makeState()
        XCTAssertTrue(state.watchlist.addToWatchlist(itemId: 206, name: "Item #206"))
        state.referenceCatalog.itemCatalog = [206: "Xanax"]
        state.watchlist.backfillNames(from: state.referenceCatalog.itemCatalog)
        XCTAssertEqual(state.watchlist.items.first?.name, "Xanax")
    }

    /// A name the user typed is theirs. The catalog arriving is not a reason to overwrite
    /// it — that would silently undo a deliberate edit.
    func testBackfillLeavesUserChosenNamesAlone() {
        let state = makeState()
        XCTAssertTrue(state.watchlist.addToWatchlist(itemId: 206, name: "My Xanax Stash"))
        state.referenceCatalog.itemCatalog = [206: "Xanax"]
        state.watchlist.backfillNames(from: state.referenceCatalog.itemCatalog)
        XCTAssertEqual(state.watchlist.items.first?.name, "My Xanax Stash")
    }

    func testBackfillPreservesPriceStateAndThresholds() {
        let state = makeState()
        XCTAssertTrue(state.watchlist.addToWatchlist(itemId: 206, name: "Item #206"))
        state.watchlist.items[0].lowestPrice = 830_000
        state.watchlist.items[0].priceThreshold = 800_000
        state.watchlist.items[0].lastAlertedPrice = 795_000

        state.referenceCatalog.itemCatalog = [206: "Xanax"]
        state.watchlist.backfillNames(from: state.referenceCatalog.itemCatalog)

        let item = state.watchlist.items[0]
        XCTAssertEqual(item.name, "Xanax")
        XCTAssertEqual(item.id, 206, "the id is the identity; a rename must not move it")
        XCTAssertEqual(item.lowestPrice, 830_000)
        XCTAssertEqual(item.priceThreshold, 800_000)
        XCTAssertEqual(item.lastAlertedPrice, 795_000)
    }

    func testBackfillWithoutACatalogChangesNothing() {
        let state = makeState()
        XCTAssertTrue(state.watchlist.addToWatchlist(itemId: 206, name: "Item #206"))
        state.watchlist.backfillNames(from: state.referenceCatalog.itemCatalog)
        XCTAssertEqual(state.watchlist.items.first?.name, "Item #206")
    }

    // MARK: - Adding

    func testAddingByIdUsesTheCatalogNameWhenItIsKnown() {
        let state = makeState()
        state.referenceCatalog.itemCatalog = [206: "Xanax"]
        XCTAssertEqual(state.watchlist.addToWatchlist(input: "206"), .added(itemId: 206))
        XCTAssertEqual(state.watchlist.items.first?.name, "Xanax")
    }

    func testAddingByIdStillWorksWithoutACatalog() {
        let state = makeState()
        XCTAssertEqual(state.watchlist.addToWatchlist(input: "206"), .added(itemId: 206))
        XCTAssertEqual(state.watchlist.items.first?.name, "Item #206")
    }

    // MARK: - Deferred Cache Decode & Lazy Indexing

    private func makeCachedCatalog(count: Int) -> [Int: CachedCatalogItem] {
        var catalog: [Int: CachedCatalogItem] = [:]
        catalog.reserveCapacity(count)
        for id in 1...count {
            let shops: [CachedCatalogShop] = (id % 5 == 0)
                ? [CachedCatalogShop(country: "Mexico", shop: "Flower Shop", buyPrice: id * 10, sellPrice: nil)]
                : []
            catalog[id] = CachedCatalogItem(name: "Item \(count - id + 1)", marketPrice: id * 100, shops: shops)
        }
        return catalog
    }

    /// Repeatable launch benchmark: pre-populates 5,000 cached catalog entries (including shop rows)
    /// and measures `AppState.init()` wall time while confirming neither JSON decoding nor sorting
    /// runs synchronously on `@MainActor`.
    func testAppStateInitWithFiveThousandCachedItemsSkipsMainActorDecodeAndSort() throws {
        let defaults = UserDefaults.createMockDefaults()
        let encoded = try JSONEncoder().encode(makeCachedCatalog(count: 5_000))
        defaults.set(encoded, forKey: "itemCatalogCache")
        defaults.set(Date().timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        measure {
            let state = AppState(session: MockNetworkSession(),
                                 connectivity: ControllableConnectivity(),
                                 defaults: defaults)
            XCTAssertTrue(state.referenceCatalog.itemCatalog.isEmpty,
                          "AppState.init() must not synchronously decode itemCatalogCache on MainActor")
            XCTAssertTrue(state.referenceCatalog.itemSearchIndex.isEmpty,
                          "AppState.init() must not eagerly build itemSearchIndex on MainActor")
            XCTAssertNil(state.referenceCatalog.cachedShopCatalog,
                         "AppState.init() must not eagerly build cachedShopCatalog on MainActor")
            XCTAssertTrue(state.referenceCatalog.isHydratingItemCatalogCache)
            state.referenceCatalog.itemCatalogHydrationTask?.cancel()
        }
    }

    func testLazyIndexesRemainUnbuiltUntilQueriedAfterAssignmentHydrationAndFetch() async throws {
        // 1. Direct assignment marks search index dirty without sorting eagerly.
        let directState = makeState()
        directState.referenceCatalog.itemCatalog = [1: "Beer", 2: "Ice Beer", 3: "Bee Costume"]
        XCTAssertTrue(directState.referenceCatalog.itemSearchIndex.isEmpty)
        XCTAssertTrue(directState.referenceCatalog.itemSearchIndexDirty)
        XCTAssertNil(directState.referenceCatalog.cachedShopCatalog)
        // Empty and non-positive limit queries do not trigger an index rebuild.
        XCTAssertTrue(directState.referenceCatalog.searchItems("").isEmpty)
        XCTAssertTrue(directState.referenceCatalog.searchItems("bee", limit: 0).isEmpty)
        XCTAssertTrue(directState.referenceCatalog.itemSearchIndex.isEmpty)
        // First real query builds the index and preserves prefix-before-substring ordering.
        XCTAssertEqual(directState.referenceCatalog.searchItems("bee").map(\.name), ["Bee Costume", "Beer", "Ice Beer"])
        XCTAssertEqual(directState.referenceCatalog.itemSearchIndex.count, 3)
        XCTAssertFalse(directState.referenceCatalog.itemSearchIndexDirty)

        // 2. Background cache hydration prebuilds itemSearchIndex off-MainActor while keeping cachedShopCatalog lazy.
        let defaults = UserDefaults.createMockDefaults()
        let expanded: [Int: CachedCatalogItem] = [
            10: CachedCatalogItem(name: "Rose", marketPrice: 100, shops: [
                CachedCatalogShop(country: "Mexico", shop: "Flower", buyPrice: 50, sellPrice: nil)
            ]),
            11: CachedCatalogItem(name: "Apple", marketPrice: 10, shops: [])
        ]
        defaults.set(try JSONEncoder().encode(expanded), forKey: "itemCatalogCache")
        defaults.set(Date().timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        let hydratedState = AppState(session: MockNetworkSession(),
                                     connectivity: ControllableConnectivity(),
                                     defaults: defaults)
        await hydratedState.referenceCatalog.itemCatalogHydrationTask?.value
        XCTAssertEqual(hydratedState.referenceCatalog.itemCatalog, [10: "Rose", 11: "Apple"])
        XCTAssertEqual(hydratedState.referenceCatalog.itemSearchIndex.map(\.id), [11, 10])
        XCTAssertFalse(hydratedState.referenceCatalog.itemSearchIndexDirty)
        XCTAssertNil(hydratedState.referenceCatalog.cachedShopCatalog)

        XCTAssertEqual(hydratedState.referenceCatalog.searchItems("ro").map(\.id), [10])
        XCTAssertEqual(hydratedState.referenceCatalog.itemSearchIndex.count, 2)
        XCTAssertFalse(hydratedState.referenceCatalog.itemSearchIndexDirty)
        XCTAssertNil(hydratedState.referenceCatalog.cachedShopCatalog, "search must not eagerly build shop catalog")

        XCTAssertEqual(hydratedState.referenceCatalog.cachedShopItems().map(\.id), [10])
        XCTAssertEqual(hydratedState.referenceCatalog.cachedShopCatalog?.map(\.id), [10])

        // 3. Legacy [Int: String] cache also hydrates off-MainActor with a prebuilt search index.
        let legacyDefaults = UserDefaults.createMockDefaults()
        legacyDefaults.set(try JSONEncoder().encode([206: "Xanax"]), forKey: "itemCatalogCache")
        let legacyState = AppState(session: MockNetworkSession(),
                                   connectivity: ControllableConnectivity(),
                                   defaults: legacyDefaults)
        await legacyState.referenceCatalog.itemCatalogHydrationTask?.value
        XCTAssertEqual(legacyState.referenceCatalog.itemCatalog, [206: "Xanax"])
        XCTAssertFalse(legacyState.referenceCatalog.itemCatalogCacheExpanded)
        XCTAssertEqual(legacyState.referenceCatalog.itemSearchIndex.map(\.id), [206])
        XCTAssertFalse(legacyState.referenceCatalog.itemSearchIndexDirty)
        XCTAssertNil(legacyState.referenceCatalog.cachedShopCatalog)
        XCTAssertEqual(legacyState.referenceCatalog.searchItems("xan").map(\.id), [206])

        // 4. Network fetch prebuilds itemSearchIndex off-MainActor while keeping cachedShopCatalog lazy.
        let fetchSession = MockNetworkSession(mockData: json([
            "items": [[
                "id": 30, "name": "Tulip",
                "value": ["market_price": 300, "shops": [["country": "Netherlands", "shop": "Flower", "buy_price": 90]]]
            ]]
        ]))
        let fetchedState = AppState(session: fetchSession,
                                    connectivity: ControllableConnectivity(),
                                    defaults: UserDefaults.createMockDefaults())
        fetchedState.accountSession.updateAPIKey("test-key")
        await fetchedState.referenceCatalog.fetchItemCatalog()
        XCTAssertEqual(fetchedState.referenceCatalog.itemCatalog, [30: "Tulip"])
        XCTAssertEqual(fetchedState.referenceCatalog.itemSearchIndex.map(\.id), [30])
        XCTAssertFalse(fetchedState.referenceCatalog.itemSearchIndexDirty)
        XCTAssertNil(fetchedState.referenceCatalog.cachedShopCatalog)
        XCTAssertEqual(fetchedState.referenceCatalog.cachedShopItems().map(\.id), [30])
    }

    /// Benchmarks first-keystroke `searchItems(_:limit:)` after hydrating 5,000 cached items off
    /// `@MainActor`, verifying `itemSearchIndex` is prebuilt (`itemSearchIndexDirty == false`).
    func testFirstKeystrokeSearchAfterHydratingFiveThousandItemsUsesPrebuiltIndex() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let encoded = try JSONEncoder().encode(makeCachedCatalog(count: 5_000))
        defaults.set(encoded, forKey: "itemCatalogCache")
        defaults.set(Date().timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        let state = AppState(session: MockNetworkSession(),
                             connectivity: ControllableConnectivity(),
                             defaults: defaults)
        await state.referenceCatalog.itemCatalogHydrationTask?.value

        XCTAssertEqual(state.referenceCatalog.itemCatalog.count, 5_000)
        XCTAssertEqual(state.referenceCatalog.itemSearchIndex.count, 5_000)
        XCTAssertFalse(state.referenceCatalog.itemSearchIndexDirty,
                       "Hydration must prebuild itemSearchIndex off MainActor so first-keystroke search does not sort")

        measure {
            XCTAssertFalse(state.referenceCatalog.itemSearchIndexDirty)
            let results = state.referenceCatalog.searchItems("Item 499", limit: 6)
            XCTAssertEqual(results.count, 6)
            XCTAssertEqual(results.first?.name, "Item 499")
        }
    }

    func testFresherNetworkFetchIsNotOverwrittenByInFlightCacheHydration() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let oldCache: [Int: CachedCatalogItem] = [
            10: CachedCatalogItem(name: "Old Rose", marketPrice: 50, shops: [
                CachedCatalogShop(country: "Mexico", shop: "Flower", buyPrice: 25, sellPrice: nil)
            ])
        ]
        let session = MockNetworkSession(mockData: json([
            "items": [[
                "id": 20, "name": "Fresh Dahlia",
                "value": ["market_price": 200, "shops": [["country": "Mexico", "shop": "Flower", "buy_price": 80]]]
            ]]
        ]))
        let state = AppState(session: session, connectivity: ControllableConnectivity(), defaults: defaults)
        state.accountSession.updateAPIKey("test-key")

        let gate = SuspendedCatalogDecoderGate()
        state.referenceCatalog.itemCatalogCacheDecoder = { data in
            await gate.decode(data)
        }
        defaults.set(try JSONEncoder().encode(oldCache), forKey: "itemCatalogCache")
        defaults.set(Date(timeIntervalSince1970: 1_000).timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        state.referenceCatalog.loadItemCatalogFromCache()
        let hydrationTask = state.referenceCatalog.itemCatalogHydrationTask
        await gate.waitUntilStarted()

        // Network fetch completes before background cache hydration finishes.
        let fetched = await state.referenceCatalog.fetchItemCatalog()
        XCTAssertTrue(fetched)
        XCTAssertEqual(state.referenceCatalog.itemCatalog, [20: "Fresh Dahlia"])

        // Resume the older cache hydration and ensure it cannot overwrite the newer catalog.
        await gate.resume()
        await hydrationTask?.value

        XCTAssertEqual(state.referenceCatalog.itemCatalog, [20: "Fresh Dahlia"])
        XCTAssertEqual(state.referenceCatalog.itemSearchIndex.map(\.id), [20])
        XCTAssertFalse(state.referenceCatalog.itemSearchIndexDirty)
        XCTAssertEqual(state.referenceCatalog.cachedShopItems().map(\.id), [20])
        XCTAssertFalse(state.referenceCatalog.isHydratingItemCatalogCache)
    }

    func testFreshHydratingCacheSuppressesRedundantNetworkFetchAndCoalescesShops() async throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 2_000_000))
        let defaults = UserDefaults.createMockDefaults()
        let freshCache: [Int: CachedCatalogItem] = [
            42: CachedCatalogItem(name: "Orchid", marketPrice: 500, shops: [
                CachedCatalogShop(country: "Hawaii", shop: "Flower", buyPrice: 250, sellPrice: nil)
            ])
        ]
        let session = MockNetworkSession(mockData: json(["items": []]))
        let state = AppState(session: session,
                             connectivity: ControllableConnectivity(),
                             defaults: defaults,
                             time: clock)
        state.accountSession.updateAPIKey("test-key")

        let gate = SuspendedCatalogDecoderGate()
        state.referenceCatalog.itemCatalogCacheDecoder = { data in
            await gate.decode(data)
        }
        defaults.set(try JSONEncoder().encode(freshCache), forKey: "itemCatalogCache")
        defaults.set(clock.now.addingTimeInterval(-60).timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        state.referenceCatalog.loadItemCatalogFromCache()
        await gate.waitUntilStarted()

        // A poll tick before hydration completes must not trigger a redundant /v2/torn/items request.
        state.referenceCatalog.triggerItemCatalogFetchIfNeeded()
        XCTAssertTrue(session.requestedURLs.isEmpty)
        XCTAssertFalse(state.requester.isInFlight("torn.items"))

        // shopCatalogRefreshingIfNeeded() awaits the in-flight hydration and reuses the fresh cache.
        let shopTask = Task { await state.referenceCatalog.shopCatalogRefreshingIfNeeded() }
        await Task.yield()
        await gate.resume()
        let result = await shopTask.value

        guard case .success(let shops) = result else {
            return XCTFail("Expected .success from hydrated fresh cache, got \(result)")
        }
        XCTAssertEqual(shops.map(\.id), [42])
        XCTAssertEqual(state.referenceCatalog.itemCatalog, [42: "Orchid"])
        XCTAssertEqual(state.referenceCatalog.itemSearchIndex.map(\.id), [42])
        XCTAssertFalse(state.referenceCatalog.itemSearchIndexDirty)
        XCTAssertTrue(session.requestedURLs.isEmpty)

        // Subsequent poll ticks also skip network fetch while cache remains fresh.
        state.referenceCatalog.triggerItemCatalogFetchIfNeeded()
        XCTAssertTrue(session.requestedURLs.isEmpty)
    }
}

private actor SuspendedCatalogDecoderGate {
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
        return ReferenceCatalogStore.decodeItemCatalogCache(from: data)
    }

    func resume() {
        resumed = true
        resumeContinuation?.resume()
        resumeContinuation = nil
    }
}
