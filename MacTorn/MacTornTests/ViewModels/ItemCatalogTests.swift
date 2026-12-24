import XCTest
import os.log
@testable import MacTorn

/// The item catalog turns "Item #206" into "Xanax" and lets the watchlist be searched by
/// name. These tests cover the parse, the search ranking, and the one rule that keeps the
/// backfill safe: it may only overwrite the app's own placeholders.
@MainActor
final class ItemCatalogTests: XCTestCase {

    private let logger = Logger(subsystem: "com.mactorn.tests", category: "ItemCatalog")

    private func makeTempCacheURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacTornItemCatalogTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir.appendingPathComponent("item-catalog-cache.json", isDirectory: false)
    }

    private func writeCatalogCache<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    private func makeState() -> AppState {
        AppState(session: MockNetworkSession(),
                 defaults: UserDefaults(suiteName: "com.mactorn.tests.\(UUID().uuidString)")!,
                 itemCatalogCacheURL: makeTempCacheURL())
    }

    private func json(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func parseCatalog(_ data: Data) -> [Int: String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return AppState.parseItemCatalog(json: json, logger: logger).mapValues(\.name)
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
        let state = AppState(session: mock, defaults: .createMockDefaults(), itemCatalogCacheURL: makeTempCacheURL())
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
        state.itemCatalog = Dictionary(uniqueKeysWithValues: (1...200).map { ($0, "Item \($0) alpha") })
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
        let state = AppState(session: session, connectivity: ControllableConnectivity(), defaults: defaults,
                             itemCatalogCacheURL: makeTempCacheURL())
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
    /// in the file cache and measures `AppState.init()` wall time while confirming neither JSON
    /// decoding nor sorting runs synchronously on `@MainActor`.
    func testAppStateInitWithFiveThousandCachedItemsSkipsMainActorDecodeAndSort() throws {
        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
        try writeCatalogCache(makeCachedCatalog(count: 5_000), to: cacheURL)
        defaults.set(Date().timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        measure {
            let state = AppState(session: MockNetworkSession(),
                                 connectivity: ControllableConnectivity(),
                                 defaults: defaults,
                                 itemCatalogCacheURL: cacheURL)
            XCTAssertTrue(state.itemCatalog.isEmpty,
                          "AppState.init() must not synchronously decode itemCatalogCache on MainActor")
            XCTAssertTrue(state.itemSearchIndex.isEmpty,
                          "AppState.init() must not eagerly build itemSearchIndex on MainActor")
            XCTAssertNil(state.cachedShopCatalog,
                         "AppState.init() must not eagerly build cachedShopCatalog on MainActor")
            XCTAssertTrue(state.isHydratingItemCatalogCache)
            state.itemCatalogHydrationTask?.cancel()
        }
    }

    func testLazyIndexesRemainUnbuiltUntilQueriedAfterAssignmentHydrationAndFetch() async throws {
        // 1. Direct assignment marks search index dirty without sorting eagerly.
        let directState = makeState()
        directState.itemCatalog = [1: "Beer", 2: "Ice Beer", 3: "Bee Costume"]
        XCTAssertTrue(directState.itemSearchIndex.isEmpty)
        XCTAssertTrue(directState.itemSearchIndexDirty)
        XCTAssertNil(directState.cachedShopCatalog)
        // Empty and non-positive limit queries do not trigger an index rebuild.
        XCTAssertTrue(directState.searchItems("").isEmpty)
        XCTAssertTrue(directState.searchItems("bee", limit: 0).isEmpty)
        XCTAssertTrue(directState.itemSearchIndex.isEmpty)
        // First real query builds the index and preserves prefix-before-substring ordering.
        XCTAssertEqual(directState.searchItems("bee").map(\.name), ["Bee Costume", "Beer", "Ice Beer"])
        XCTAssertEqual(directState.itemSearchIndex.count, 3)
        XCTAssertFalse(directState.itemSearchIndexDirty)

        // 2. Background cache hydration prebuilds itemSearchIndex off-MainActor while keeping cachedShopCatalog lazy.
        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
        let expanded: [Int: CachedCatalogItem] = [
            10: CachedCatalogItem(name: "Rose", marketPrice: 100, shops: [
                CachedCatalogShop(country: "Mexico", shop: "Flower", buyPrice: 50, sellPrice: nil)
            ]),
            11: CachedCatalogItem(name: "Apple", marketPrice: 10, shops: [])
        ]
        try writeCatalogCache(expanded, to: cacheURL)
        defaults.set(Date().timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        let hydratedState = AppState(session: MockNetworkSession(),
                                     connectivity: ControllableConnectivity(),
                                     defaults: defaults,
                                     itemCatalogCacheURL: cacheURL)
        await hydratedState.itemCatalogHydrationTask?.value
        XCTAssertEqual(hydratedState.itemCatalog, [10: "Rose", 11: "Apple"])
        XCTAssertEqual(hydratedState.itemSearchIndex.map(\.id), [11, 10])
        XCTAssertFalse(hydratedState.itemSearchIndexDirty)
        XCTAssertNil(hydratedState.cachedShopCatalog)

        XCTAssertEqual(hydratedState.searchItems("ro").map(\.id), [10])
        XCTAssertEqual(hydratedState.itemSearchIndex.count, 2)
        XCTAssertFalse(hydratedState.itemSearchIndexDirty)
        XCTAssertNil(hydratedState.cachedShopCatalog, "search must not eagerly build shop catalog")

        XCTAssertEqual(hydratedState.cachedShopItems().map(\.id), [10])
        XCTAssertEqual(hydratedState.cachedShopCatalog?.map(\.id), [10])

        // 3. Legacy [Int: String] cache in UserDefaults migrates to disk and hydrates off-MainActor.
        let legacyDefaults = UserDefaults.createMockDefaults()
        let legacyCacheURL = makeTempCacheURL()
        legacyDefaults.set(try JSONEncoder().encode([206: "Xanax"]), forKey: "itemCatalogCache")
        let legacyState = AppState(session: MockNetworkSession(),
                                   connectivity: ControllableConnectivity(),
                                   defaults: legacyDefaults,
                                   itemCatalogCacheURL: legacyCacheURL)
        await legacyState.itemCatalogHydrationTask?.value
        XCTAssertEqual(legacyState.itemCatalog, [206: "Xanax"])
        XCTAssertFalse(legacyState.itemCatalogCacheExpanded)
        XCTAssertEqual(legacyState.itemSearchIndex.map(\.id), [206])
        XCTAssertFalse(legacyState.itemSearchIndexDirty)
        XCTAssertNil(legacyState.cachedShopCatalog)
        XCTAssertEqual(legacyState.searchItems("xan").map(\.id), [206])
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyCacheURL.path))
        XCTAssertNil(legacyDefaults.object(forKey: "itemCatalogCache"))

        // 4. Network fetch prebuilds itemSearchIndex off-MainActor while keeping cachedShopCatalog lazy.
        let fetchSession = MockNetworkSession(mockData: json([
            "items": [[
                "id": 30, "name": "Tulip",
                "value": ["market_price": 300, "shops": [["country": "Netherlands", "shop": "Flower", "buy_price": 90]]]
            ]]
        ]))
        let fetchedState = AppState(session: fetchSession,
                                    connectivity: ControllableConnectivity(),
                                    defaults: UserDefaults.createMockDefaults(),
                                    itemCatalogCacheURL: makeTempCacheURL())
        fetchedState.apiKey = "test-key"
        await fetchedState.fetchItemCatalog()
        XCTAssertEqual(fetchedState.itemCatalog, [30: "Tulip"])
        XCTAssertEqual(fetchedState.itemSearchIndex.map(\.id), [30])
        XCTAssertFalse(fetchedState.itemSearchIndexDirty)
        XCTAssertNil(fetchedState.cachedShopCatalog)
        XCTAssertEqual(fetchedState.cachedShopItems().map(\.id), [30])
    }

    /// Benchmarks first-keystroke `searchItems(_:limit:)` after hydrating 5,000 cached items off
    /// `@MainActor`, verifying `itemSearchIndex` is prebuilt (`itemSearchIndexDirty == false`).
    func testFirstKeystrokeSearchAfterHydratingFiveThousandItemsUsesPrebuiltIndex() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
        try writeCatalogCache(makeCachedCatalog(count: 5_000), to: cacheURL)
        defaults.set(Date().timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        let state = AppState(session: MockNetworkSession(),
                             connectivity: ControllableConnectivity(),
                             defaults: defaults,
                             itemCatalogCacheURL: cacheURL)
        await state.itemCatalogHydrationTask?.value

        XCTAssertEqual(state.itemCatalog.count, 5_000)
        XCTAssertEqual(state.itemSearchIndex.count, 5_000)
        XCTAssertFalse(state.itemSearchIndexDirty,
                       "Hydration must prebuild itemSearchIndex off MainActor so first-keystroke search does not sort")

        measure {
            XCTAssertFalse(state.itemSearchIndexDirty)
            let results = state.searchItems("Item 499", limit: 6)
            XCTAssertEqual(results.count, 6)
            XCTAssertEqual(results.first?.name, "Item 499")
        }
    }

    func testFetchItemCatalogWithFiveThousandItemsPopulatesFileCacheOffMainActor() async throws {
        let count = ReferenceCatalogStore.itemCatalogMaxEntries
        let rows = (1...count).map { id -> String in
            if id % 5 == 0 {
                return #"{"id":\#(id),"name":"Item \#(id)","type":"Flower","value":{"market_price":\#(id * 100),"shops":[{"country":"Mexico","shop":"Flower Shop","buy_price":\#(id * 10),"sell_price":null}]}}"#
            }
            return #"{"id":\#(id),"name":"Item \#(id)","type":"Plushie","value":{"market_price":\#(id * 100),"shops":[]}}"#
        }.joined(separator: ",")
        let payload = Data("{\"items\":[\(rows)]}".utf8)

        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
        let session = MockNetworkSession(mockData: payload)
        let state = AppState(session: session,
                             connectivity: ControllableConnectivity(),
                             defaults: defaults,
                             itemCatalogCacheURL: cacheURL)
        state.apiKey = "test-key"

        let fetched = await state.fetchItemCatalog()
        XCTAssertTrue(fetched)
        XCTAssertEqual(state.itemCatalog.count, count)
        XCTAssertEqual(state.itemSearchIndex.count, count)
        XCTAssertFalse(state.itemSearchIndexDirty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))
        XCTAssertNil(defaults.object(forKey: "itemCatalogCache"))
    }

    func testFresherNetworkFetchIsNotOverwrittenByInFlightCacheHydration() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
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
        let state = AppState(session: session,
                             connectivity: ControllableConnectivity(),
                             defaults: defaults,
                             itemCatalogCacheURL: cacheURL)
        state.apiKey = "test-key"

        let gate = SuspendedCatalogDecoderGate()
        state.itemCatalogCacheDecoder = { data in
            await gate.decode(data)
        }
        try writeCatalogCache(oldCache, to: cacheURL)
        defaults.set(Date(timeIntervalSince1970: 1_000).timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        state.loadItemCatalogFromCache()
        let hydrationTask = state.itemCatalogHydrationTask
        await gate.waitUntilStarted()

        // Network fetch completes before background cache hydration finishes.
        let fetched = await state.fetchItemCatalog()
        XCTAssertTrue(fetched)
        XCTAssertEqual(state.itemCatalog, [20: "Fresh Dahlia"])

        // Resume the older cache hydration and ensure it cannot overwrite the newer catalog.
        await gate.resume()
        await hydrationTask?.value

        XCTAssertEqual(state.itemCatalog, [20: "Fresh Dahlia"])
        XCTAssertEqual(state.itemSearchIndex.map(\.id), [20])
        XCTAssertFalse(state.itemSearchIndexDirty)
        XCTAssertEqual(state.cachedShopItems().map(\.id), [20])
        XCTAssertFalse(state.isHydratingItemCatalogCache)
    }

    func testFreshHydratingCacheSuppressesRedundantNetworkFetchAndCoalescesShops() async throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 2_000_000))
        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
        let freshCache: [Int: CachedCatalogItem] = [
            42: CachedCatalogItem(name: "Orchid", marketPrice: 500, shops: [
                CachedCatalogShop(country: "Hawaii", shop: "Flower", buyPrice: 250, sellPrice: nil)
            ])
        ]
        let session = MockNetworkSession(mockData: json(["items": []]))
        let state = AppState(session: session,
                             connectivity: ControllableConnectivity(),
                             defaults: defaults,
                             time: clock,
                             itemCatalogCacheURL: cacheURL)
        state.apiKey = "test-key"

        let gate = SuspendedCatalogDecoderGate()
        state.itemCatalogCacheDecoder = { data in
            await gate.decode(data)
        }
        try writeCatalogCache(freshCache, to: cacheURL)
        defaults.set(clock.now.addingTimeInterval(-60).timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        state.loadItemCatalogFromCache()
        await gate.waitUntilStarted()

        // A poll tick before hydration completes must not trigger a redundant /v2/torn/items request.
        state.triggerItemCatalogFetchIfNeeded()
        XCTAssertTrue(session.requestedURLs.isEmpty)
        XCTAssertFalse(state.requester.isInFlight("torn.items"))

        // shopCatalogRefreshingIfNeeded() awaits the in-flight hydration and reuses the fresh cache.
        let shopTask = Task { await state.shopCatalogRefreshingIfNeeded() }
        await Task.yield()
        await gate.resume()
        let result = await shopTask.value

        guard case .success(let shops) = result else {
            return XCTFail("Expected .success from hydrated fresh cache, got \(result)")
        }
        XCTAssertEqual(shops.map(\.id), [42])
        XCTAssertEqual(state.itemCatalog, [42: "Orchid"])
        XCTAssertEqual(state.itemSearchIndex.map(\.id), [42])
        XCTAssertFalse(state.itemSearchIndexDirty)
        XCTAssertTrue(session.requestedURLs.isEmpty)

        // Subsequent poll ticks also skip network fetch while cache remains fresh.
        state.triggerItemCatalogFetchIfNeeded()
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
        return AppState.decodeItemCatalogCache(from: data)
    }

    func resume() {
        resumed = true
        resumeContinuation?.resume()
        resumeContinuation = nil
    }
}
