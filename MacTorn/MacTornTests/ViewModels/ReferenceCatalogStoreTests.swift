import XCTest
@testable import MacTorn

@MainActor
final class ReferenceCatalogStoreTests: XCTestCase {
    private final class StubKeyStore: APIKeyStoring, @unchecked Sendable {
        var key: String
        init(_ key: String = "catalog-test-key") { self.key = key }
        func get() -> String? { key }
        @discardableResult func set(_ value: String) -> Bool { key = value; return true }
    }

    private func makeTempCacheURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacTornRefCatalogTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir.appendingPathComponent("item-catalog-cache.json", isDirectory: false)
    }

    private func writeCatalogCache<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    private func makeStore(
        session: NetworkSession = MockNetworkSession(),
        defaults: UserDefaults = .createMockDefaults(),
        time: TimeSource = SystemTimeSource(),
        cacheURL: URL? = nil
    ) -> ReferenceCatalogStore {
        let accountSession = AccountSessionStore(defaults: defaults, credentialStore: StubKeyStore(), hydrateSynchronously: true)
        let requester = TornRequester(session: session, time: time, account: accountSession)
        return ReferenceCatalogStore(
            defaults: defaults,
            time: time,
            requester: requester,
            accountSession: accountSession,
            itemCatalogCacheURL: cacheURL ?? makeTempCacheURL()
        )
    }

    func testFetchItemCatalogPopulatesLookupsBumpsVersionAndCachesShops() async {
        let payload = Data(#"""
        {"items":[
            {"id":260,"name":"Dahlia","type":"Flower","value":{"market_price":2500,"shops":[{"country":"Mexico","shop":"Flower Shop","buy_price":300,"sell_price":null}]}},
            {"id":261,"name":"Wolverine Plushie","type":"Plushie","value":{"market_price":9000,"shops":[]}}
        ]}
        """#.utf8)
        let session = MockNetworkSession(mockData: payload)
        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
        let store = makeStore(session: session, defaults: defaults, cacheURL: cacheURL)
        let initialVersion = store.itemCatalogLookupsVersion

        var callbackCount = 0
        store.onItemCatalogLoaded = { callbackCount += 1 }

        await store.fetchItemCatalog()

        XCTAssertEqual(store.itemCatalog[260], "Dahlia")
        XCTAssertEqual(store.itemCatalog[261], "Wolverine Plushie")
        XCTAssertEqual(store.itemCatalogLookups.prices[260], 2500)
        XCTAssertEqual(store.itemCatalogLookups.types[261], "Plushie")
        XCTAssertGreaterThan(store.itemCatalogLookupsVersion, initialVersion)
        XCTAssertEqual(callbackCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))
        XCTAssertNil(defaults.object(forKey: "itemCatalogCache"))

        let shops = store.cachedShopItems()
        XCTAssertEqual(shops.map(\.id), [260])
        XCTAssertEqual(shops.first?.value.shops.first?.buyPrice, 300)
    }

    func testShopCatalogRefreshingIfNeededReusesFreshCacheWithoutRefetching() async {
        let payload = Data(#"{"items":[{"id":2,"name":"Flower","type":"Flower","value":{"market_price":123,"shops":[{"country":"Mexico","shop":"Flower Shop","buy_price":50,"sell_price":null}]}}]}"#.utf8)
        let session = MockNetworkSession(mockData: payload)
        let defaults = UserDefaults.createMockDefaults()
        let store = makeStore(session: session, defaults: defaults)

        guard case .success(let first) = await store.shopCatalogRefreshingIfNeeded() else {
            return XCTFail("Expected .success on initial shop catalog fetch")
        }
        XCTAssertEqual(first.map(\.id), [2])
        XCTAssertEqual(session.requestedURLs.count, 1)

        guard case .success(let second) = await store.shopCatalogRefreshingIfNeeded() else {
            return XCTFail("Expected .success on cached shop catalog read")
        }
        XCTAssertEqual(second.map(\.id), [2])
        XCTAssertEqual(session.requestedURLs.count, 1, "fresh cached shop catalog must not re-fetch")
    }

    func testSearchItemsRanksExactPrefixAndSubstringMatches() {
        let store = makeStore()
        store.itemCatalog = [
            1: "Xanax",
            2: "Xanax Bar",
            3: "Super Xanax",
            4: "Lollipop"
        ]

        let matches = store.searchItems("xanax")
        XCTAssertEqual(matches.map(\.id), [1, 2, 3])
        XCTAssertTrue(store.searchItems("   ").isEmpty)
    }

    func testLoadItemCatalogFromCacheHydratesOffMainActorAndBumpsVersion() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
        let cached: [Int: CachedCatalogItem] = [
            18: CachedCatalogItem(name: "Serrated Blade", marketPrice: 45_000, shops: [], type: "Melee")
        ]
        try writeCatalogCache(cached, to: cacheURL)
        defaults.set(Date().timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        let store = makeStore(defaults: defaults, cacheURL: cacheURL)
        let initialVersion = store.itemCatalogLookupsVersion
        store.loadItemCatalogFromCache()
        await store.itemCatalogHydrationTask?.value

        XCTAssertEqual(store.itemCatalog[18], "Serrated Blade")
        XCTAssertEqual(store.itemCatalogLookups.prices[18], 45_000)
        XCTAssertEqual(store.itemCatalogLookups.types[18], "Melee")
        XCTAssertGreaterThan(store.itemCatalogLookupsVersion, initialVersion)
    }

    func testFetchItemCatalogWritesCacheFileAndDeletesLegacyUserDefaultsKey() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
        defaults.set(try JSONEncoder().encode([1: "Legacy Item"]), forKey: "itemCatalogCache")

        let payload = Data(#"{"items":[{"id":206,"name":"Xanax","type":"Drug","value":{"market_price":830000,"shops":[]}}]}"#.utf8)
        let store = makeStore(session: MockNetworkSession(mockData: payload), defaults: defaults, cacheURL: cacheURL)

        let fetched = await store.fetchItemCatalog()
        XCTAssertTrue(fetched)
        XCTAssertNil(defaults.object(forKey: "itemCatalogCache"),
                     "fetchItemCatalog must delete legacy itemCatalogCache key from UserDefaults")
        XCTAssertGreaterThan(defaults.double(forKey: "itemCatalogFetchedAt"), 0)

        let fileData = try Data(contentsOf: cacheURL)
        let decoded = try JSONDecoder().decode([Int: CachedCatalogItem].self, from: fileData)
        XCTAssertEqual(decoded[206]?.name, "Xanax")
        XCTAssertEqual(decoded[206]?.marketPrice, 830_000)
    }

    func testLegacyUserDefaultsCacheMigratesOnceToFileAndDeletesLegacyKey() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
        let legacy: [Int: CachedCatalogItem] = [
            42: CachedCatalogItem(name: "Orchid", marketPrice: 500, shops: [
                CachedCatalogShop(country: "Hawaii", shop: "Flower Shop", buyPrice: 250, sellPrice: nil)
            ], type: "Flower")
        ]
        defaults.set(try JSONEncoder().encode(legacy), forKey: "itemCatalogCache")
        defaults.set(Date().timeIntervalSince1970, forKey: "itemCatalogFetchedAt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))

        let store = makeStore(defaults: defaults, cacheURL: cacheURL)
        store.loadItemCatalogFromCache()
        await store.itemCatalogHydrationTask?.value

        XCTAssertEqual(store.itemCatalog[42], "Orchid")
        XCTAssertEqual(store.itemCatalogLookups.prices[42], 500)
        XCTAssertEqual(store.itemCatalogLookups.types[42], "Flower")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path),
                      "legacy UserDefaults catalog must migrate to disk cache file")
        XCTAssertNil(defaults.object(forKey: "itemCatalogCache"),
                     "legacy UserDefaults key must be removed after one-time migration")
    }

    func testCachedShopItemsNeverSynchronouslyDecodesFromDiskOrDefaults() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
        let cached: [Int: CachedCatalogItem] = [
            10: CachedCatalogItem(name: "Rose", marketPrice: 100, shops: [
                CachedCatalogShop(country: "Mexico", shop: "Flower", buyPrice: 50, sellPrice: nil)
            ], type: "Flower")
        ]
        try writeCatalogCache(cached, to: cacheURL)
        defaults.set(Date().timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        let store = makeStore(defaults: defaults, cacheURL: cacheURL)
        XCTAssertTrue(store.cachedShopItems().isEmpty,
                      "cachedShopItems() must only read in-memory state and never decode synchronously on MainActor")

        store.loadItemCatalogFromCache()
        await store.itemCatalogHydrationTask?.value
        XCTAssertEqual(store.cachedShopItems().map(\.id), [10])
    }

    func testUnreadableCacheFileAndUnwritableCacheURLFallBackCleanly() async throws {
        // 1. Corrupt cache file on disk falls back to empty catalog without crashing.
        let defaults = UserDefaults.createMockDefaults()
        let corruptURL = makeTempCacheURL()
        try FileManager.default.createDirectory(at: corruptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not valid json".utf8).write(to: corruptURL, options: .atomic)
        defaults.set(Date().timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        let corruptStore = makeStore(defaults: defaults, cacheURL: corruptURL)
        corruptStore.loadItemCatalogFromCache()
        await corruptStore.itemCatalogHydrationTask?.value
        XCTAssertTrue(corruptStore.itemCatalog.isEmpty)
        XCTAssertTrue(corruptStore.itemCatalogLookups.isEmpty)
        XCTAssertFalse(corruptStore.isHydratingItemCatalogCache)

        // 2. Unwritable cache URL (pointing to an existing directory) does not crash fetch.
        let dirURL = makeTempCacheURL()
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let payload = Data(#"{"items":[{"id":206,"name":"Xanax","type":"Drug","value":{"market_price":830000,"shops":[]}}]}"#.utf8)
        let unwritableDefaults = UserDefaults.createMockDefaults()
        let unwritableStore = makeStore(session: MockNetworkSession(mockData: payload),
                                        defaults: unwritableDefaults,
                                        cacheURL: dirURL)
        let fetched = await unwritableStore.fetchItemCatalog()
        XCTAssertTrue(fetched)
        XCTAssertEqual(unwritableStore.itemCatalog[206], "Xanax")
        XCTAssertNil(unwritableDefaults.object(forKey: "itemCatalogCache"))
    }

    func testCorruptOrUnreadableCacheFilePreservesAndHydratesValidLegacyDefaults() async throws {
        // 1. Corrupt regular file on disk + valid legacy UserDefaults blob:
        //    falls back to legacy, overwrites corrupt file with valid bytes, then deletes legacy key.
        let writableDefaults = UserDefaults.createMockDefaults()
        let corruptFileURL = makeTempCacheURL()
        try FileManager.default.createDirectory(at: corruptFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not valid json".utf8).write(to: corruptFileURL, options: .atomic)
        let legacy: [Int: CachedCatalogItem] = [
            42: CachedCatalogItem(name: "Orchid", marketPrice: 500, shops: [
                CachedCatalogShop(country: "Hawaii", shop: "Flower Shop", buyPrice: 250, sellPrice: nil)
            ], type: "Flower")
        ]
        writableDefaults.set(try JSONEncoder().encode(legacy), forKey: "itemCatalogCache")
        writableDefaults.set(Date().timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        let recoverableStore = makeStore(defaults: writableDefaults, cacheURL: corruptFileURL)
        recoverableStore.loadItemCatalogFromCache()
        await recoverableStore.itemCatalogHydrationTask?.value

        XCTAssertEqual(recoverableStore.itemCatalog[42], "Orchid")
        XCTAssertEqual(recoverableStore.itemCatalogLookups.prices[42], 500)
        XCTAssertEqual(recoverableStore.cachedShopItems().map(\.id), [42])
        XCTAssertNil(writableDefaults.object(forKey: "itemCatalogCache"),
                     "legacy UserDefaults key should be deleted once the corrupt file is replaced with valid bytes")
        let repaired = try JSONDecoder().decode([Int: CachedCatalogItem].self, from: Data(contentsOf: corruptFileURL))
        XCTAssertEqual(repaired[42]?.name, "Orchid")

        // 2. Unreadable/unwritable directory at cacheURL + valid legacy UserDefaults blob (offline):
        //    hydrates legacy data and retains itemCatalogCache in UserDefaults across launches.
        let offlineDefaults = UserDefaults.createMockDefaults()
        let dirCacheURL = makeTempCacheURL()
        try FileManager.default.createDirectory(at: dirCacheURL, withIntermediateDirectories: true)
        offlineDefaults.set(try JSONEncoder().encode(legacy), forKey: "itemCatalogCache")
        offlineDefaults.set(Date().timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        let offlineStore = makeStore(defaults: offlineDefaults, cacheURL: dirCacheURL)
        offlineStore.loadItemCatalogFromCache()
        await offlineStore.itemCatalogHydrationTask?.value

        XCTAssertEqual(offlineStore.itemCatalog[42], "Orchid")
        XCTAssertEqual(offlineStore.itemCatalogLookups.prices[42], 500)
        XCTAssertNotNil(offlineDefaults.data(forKey: "itemCatalogCache"),
                        "legacy UserDefaults key must be retained when cache file cannot be persisted")

        // Next offline launch still recovers from the retained legacy UserDefaults blob.
        let secondOfflineStore = makeStore(defaults: offlineDefaults, cacheURL: dirCacheURL)
        secondOfflineStore.loadItemCatalogFromCache()
        await secondOfflineStore.itemCatalogHydrationTask?.value
        XCTAssertEqual(secondOfflineStore.itemCatalog[42], "Orchid")
        XCTAssertNotNil(offlineDefaults.data(forKey: "itemCatalogCache"))
    }

    func testDelayedFetchBlocksConcurrentFetchAndShopRefreshUntilCommitCompletes() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
        let payloadA = Data(#"{"items":[{"id":100,"name":"First Item","type":"Flower","value":{"market_price":1000,"shops":[]}}]}"#.utf8)
        let payloadB = Data(#"{"items":[{"id":200,"name":"Second Item","type":"Flower","value":{"market_price":2000,"shops":[]}}]}"#.utf8)
        let session = MockNetworkSession(mockData: payloadA)
        let store = makeStore(session: session, defaults: defaults, cacheURL: cacheURL)

        let gate = SuspendedRefCatalogGate()
        store.itemCatalogBeforeDiskCommitHook = {
            await gate.enterAndWait()
        }

        let taskA = Task { await store.fetchItemCatalog() }
        await gate.waitUntilEntered()

        // Network transport has already returned, but disk/memory commit is still pending.
        XCTAssertTrue(store.isFetchingItemCatalog)

        session.mockData = payloadB
        let concurrentFetch = await store.fetchItemCatalog()
        XCTAssertFalse(concurrentFetch, "second fetch must be rejected while first fetch is still committing")

        let shopResult = await store.shopCatalogRefreshingIfNeeded()
        if case .pending = shopResult {
            // Expected: shop refresh sees fetch still in flight.
        } else {
            XCTFail("Expected .pending while catalog fetch is still committing, got \(shopResult)")
        }

        store.triggerItemCatalogFetchIfNeeded()
        XCTAssertEqual(session.seenURLs.count, 1, "no second network request may start while commit is in flight")

        await gate.resume()
        let fetchedA = await taskA.value
        XCTAssertTrue(fetchedA)
        XCTAssertFalse(store.isFetchingItemCatalog)
        XCTAssertEqual(store.itemCatalog[100], "First Item")
        XCTAssertNil(store.itemCatalog[200])

        let persisted = try JSONDecoder().decode([Int: CachedCatalogItem].self, from: Data(contentsOf: cacheURL))
        XCTAssertEqual(persisted[100]?.name, "First Item")
        XCTAssertNil(persisted[200])
    }

    func testFresherFetchWinsOverDelayedLegacyMigrationAndSerializedWriterRejectsStaleGeneration() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
        let legacy: [Int: CachedCatalogItem] = [
            10: CachedCatalogItem(name: "Legacy Rose", marketPrice: 50, shops: [], type: "Flower")
        ]
        defaults.set(try JSONEncoder().encode(legacy), forKey: "itemCatalogCache")
        defaults.set(Date(timeIntervalSince1970: 1_000).timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        let freshPayload = Data(#"{"items":[{"id":20,"name":"Fresh Dahlia","type":"Flower","value":{"market_price":200,"shops":[]}}]}"#.utf8)
        let store = makeStore(session: MockNetworkSession(mockData: freshPayload), defaults: defaults, cacheURL: cacheURL)

        let gate = SuspendedRefCatalogGate()
        store.itemCatalogCacheDecoder = { data in
            await gate.enterAndWait()
            return ReferenceCatalogStore.decodeItemCatalogCache(from: data)
        }

        store.loadItemCatalogFromCache()
        let migrationTask = store.itemCatalogHydrationTask
        await gate.waitUntilEntered()

        // Fresher fetch completes while legacy migration is still suspended.
        let fetched = await store.fetchItemCatalog()
        XCTAssertTrue(fetched)
        XCTAssertEqual(store.itemCatalog, [20: "Fresh Dahlia"])

        await gate.resume()
        await migrationTask?.value

        XCTAssertEqual(store.itemCatalog, [20: "Fresh Dahlia"],
                       "delayed legacy migration must not overwrite fresher fetched catalog in memory")
        let diskItems = try JSONDecoder().decode([Int: CachedCatalogItem].self, from: Data(contentsOf: cacheURL))
        XCTAssertEqual(diskItems.keys.sorted(), [20],
                       "delayed legacy migration must not overwrite fresher fetched catalog on disk")

        // Direct serialized writer check: an older generation arriving after a newer commit is rejected.
        let writer = ItemCatalogCacheWriter()
        let writerURL = makeTempCacheURL()
        let newerData = try JSONEncoder().encode([20: CachedCatalogItem(name: "Newer", marketPrice: 200, shops: [], type: "Flower")])
        let olderData = try JSONEncoder().encode([10: CachedCatalogItem(name: "Older", marketPrice: 50, shops: [], type: "Flower")])
        let wroteNewer = await writer.write(newerData, to: writerURL, generation: 2)
        let wroteOlder = await writer.write(olderData, to: writerURL, generation: 1)
        XCTAssertTrue(wroteNewer)
        XCTAssertFalse(wroteOlder, "serialized writer must reject out-of-order stale generation writes")
        let written = try JSONDecoder().decode([Int: CachedCatalogItem].self, from: Data(contentsOf: writerURL))
        XCTAssertEqual(written.keys.sorted(), [20])
    }

    func testCancelledFetchBeforeDiskCommitDoesNotOverwriteCacheOrInstallState() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
        let existing: [Int: CachedCatalogItem] = [
            1: CachedCatalogItem(name: "Existing Item", marketPrice: 100, shops: [], type: "Flower")
        ]
        try writeCatalogCache(existing, to: cacheURL)
        defaults.set(1_000.0, forKey: "itemCatalogFetchedAt")

        let cancelledPayload = Data(#"{"items":[{"id":2,"name":"Cancelled Item","type":"Drug","value":{"market_price":999,"shops":[]}}]}"#.utf8)
        let session = MockNetworkSession(mockData: cancelledPayload)
        let store = makeStore(session: session, defaults: defaults, cacheURL: cacheURL)

        let gate = SuspendedRefCatalogGate()
        store.itemCatalogBeforeDiskCommitHook = {
            await gate.enterAndWait()
        }

        let taskA = Task { await store.fetchItemCatalog() }
        await gate.waitUntilEntered()
        taskA.cancel()
        await gate.resume()

        let resultA = await taskA.value
        XCTAssertFalse(resultA)
        XCTAssertFalse(store.isFetchingItemCatalog)
        XCTAssertNil(store.itemCatalog[2], "cancelled fetch must not install items in memory")
        XCTAssertEqual(defaults.double(forKey: "itemCatalogFetchedAt"), 1_000.0,
                       "cancelled fetch must not update itemCatalogFetchedAt")
        let diskAfterCancel = try JSONDecoder().decode([Int: CachedCatalogItem].self, from: Data(contentsOf: cacheURL))
        XCTAssertEqual(diskAfterCancel.keys.sorted(), [1],
                       "cancelled fetch must not overwrite the existing cache file on disk")

        // A subsequent fetch succeeds normally after cancellation releases the in-flight guard.
        store.itemCatalogBeforeDiskCommitHook = nil
        session.mockData = Data(#"{"items":[{"id":3,"name":"Fresh Item","type":"Drug","value":{"market_price":500,"shops":[]}}]}"#.utf8)
        let resultB = await store.fetchItemCatalog()
        XCTAssertTrue(resultB)
        XCTAssertEqual(store.itemCatalog[3], "Fresh Item")
        let diskAfterFresh = try JSONDecoder().decode([Int: CachedCatalogItem].self, from: Data(contentsOf: cacheURL))
        XCTAssertEqual(diskAfterFresh.keys.sorted(), [3])
    }

    func testShopBuilderStartingDuringDiskCommitAndFinishingAfterInstallDoesNotCacheStaleSnapshot() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let cacheURL = makeTempCacheURL()
        let payloadA = Data(#"""
        {"items":[
            {"id":100,"name":"Old Flower","type":"Flower","value":{"market_price":1000,"shops":[{"country":"Mexico","shop":"Old Shop","buy_price":100,"sell_price":null}]}}
        ]}
        """#.utf8)
        let payloadB = Data(#"""
        {"items":[
            {"id":200,"name":"New Flower","type":"Flower","value":{"market_price":2000,"shops":[{"country":"Hawaii","shop":"New Shop","buy_price":200,"sell_price":null}]}}
        ]}
        """#.utf8)
        let session = MockNetworkSession(mockData: payloadA)
        let store = makeStore(session: session, defaults: defaults, cacheURL: cacheURL)

        // Seed store with snapshot A and mark it stale with unbuilt shop cache.
        let seeded = await store.fetchItemCatalog()
        XCTAssertTrue(seeded)
        store.itemCatalogFetchedAt = Date(timeIntervalSince1970: 1_000)
        store.cachedShopCatalog = nil

        let diskCommitGate = SuspendedRefCatalogGate()
        let shopBuildGate = SuspendedRefCatalogGate()
        store.itemCatalogDuringDiskCommitHook = {
            await diskCommitGate.enterAndWait()
        }
        store.shopCatalogBuilder = { items in
            if items[100] != nil {
                await shopBuildGate.enterAndWait()
            }
            return ReferenceCatalogStore.buildShopItems(from: items)
        }

        // Start fetching snapshot B and pause during the disk commit phase (after commitGeneration
        // is assigned, while cachedExpandedCatalog still holds snapshot A).
        session.mockData = payloadB
        let fetchTask = Task { await store.fetchItemCatalog() }
        await diskCommitGate.waitUntilEntered()

        // Start shop refresh during disk commit; loadShopItemsOffMainActor captures snapshot A
        // and suspends in shopCatalogBuilder before B is installed.
        let shopTask = Task { await store.shopCatalogRefreshingIfNeeded() }
        await shopBuildGate.waitUntilEntered()

        // Let fetch B finish installing snapshot B and clearing cachedShopCatalog.
        await diskCommitGate.resume()
        let fetchedB = await fetchTask.value
        XCTAssertTrue(fetchedB)
        XCTAssertEqual(store.itemCatalog[200], "New Flower")
        XCTAssertNil(store.itemCatalog[100])

        // Resume the stale snapshot A shop builder; it must see the snapshot generation mismatch,
        // discard A, and rebuild/cache snapshot B instead.
        await shopBuildGate.resume()
        let shopResult = await shopTask.value
        guard case .success(let shopItems) = shopResult else {
            return XCTFail("Expected .success with rebuilt snapshot B shop items, got \(shopResult)")
        }
        XCTAssertEqual(shopItems.map(\.id), [200],
                       "shop builder finishing after B install must return B's shop items, not stale A")
        XCTAssertEqual(store.cachedShopItems().map(\.id), [200],
                       "cachedShopCatalog must contain B, not stale A")
    }

    func testFetchItemCatalogDecodableToleratesHostilePayloadsAndTruncatesAtLimit() async throws {
        let overlong = String(repeating: "X", count: WatchlistItem.maximumNameLength + 50)
        let hostilePayload = Data("""
        {"items":[
            null,
            "not-an-object",
            123,
            {"name":"Missing ID"},
            {"id":"206","name":"String ID"},
            {"id":true,"name":"Bool ID"},
            {"id":999},
            {"id":500,"name":"   "},
            {"id":1,"name":"  \(overlong)  ","type":"  Melee  ","value":{"market_price":4200,"shops":[
                null,
                "bad-shop",
                {"country":"Mexico"},
                {"country":"Mexico","shop":"Flower Shop","buy_price":100,"sell_price":null}
            ]}},
            {"id":2,"name":"Bad Value","type":123,"value":"broken"},
            {"id":3,"name":"Bad Shops","value":{"market_price":"nan","shops":"not-an-array"}}
        ]}
        """.utf8)
        let store = makeStore(session: MockNetworkSession(mockData: hostilePayload))

        let fetched = await store.fetchItemCatalog()
        XCTAssertTrue(fetched)
        XCTAssertEqual(store.itemCatalog.count, 3)
        XCTAssertEqual(store.itemCatalog[1]?.count, WatchlistItem.maximumNameLength)
        XCTAssertEqual(store.itemCatalogLookups.prices[1], 4200)
        XCTAssertEqual(store.itemCatalogLookups.types[1], "Melee")
        XCTAssertEqual(store.cachedShopItems().map(\.id), [1])
        XCTAssertEqual(store.cachedShopItems().first?.value.shops.count, 1)
        XCTAssertEqual(store.itemCatalog[2], "Bad Value")
        XCTAssertNil(store.itemCatalogLookups.types[2])
        XCTAssertEqual(store.itemCatalog[3], "Bad Shops")
        XCTAssertNil(store.itemCatalogLookups.prices[3])

        // Flood > itemCatalogMaxEntries truncates cleanly at 5,000.
        let floodCount = ReferenceCatalogStore.itemCatalogMaxEntries + 250
        let floodEntries = (1...floodCount).map { #"{"id":\#($0),"name":"Item \#($0)"}"# }.joined(separator: ",")
        let floodData = Data("{\"items\":[\(floodEntries)]}".utf8)
        let decodedFlood = ReferenceCatalogStore.decodeItemCatalogResponse(from: floodData)
        XCTAssertEqual(decodedFlood.count, ReferenceCatalogStore.itemCatalogMaxEntries)

        // Missing or empty items array fails cleanly.
        let emptyStore = makeStore(session: MockNetworkSession(mockData: Data(#"{"items":[]}"#.utf8)))
        let emptyFetchSucceeded = await emptyStore.fetchItemCatalog()
        XCTAssertFalse(emptyFetchSucceeded)
        XCTAssertTrue(ReferenceCatalogStore.decodeItemCatalogResponse(from: Data(#"{"items":"broken"}"#.utf8)).isEmpty)
    }

    func testResetAccountScopedStateDelegatesToAccountResettableStoresWhilePreservingCoordinatorLatches() {
        let defaults = UserDefaults.createMockDefaults()
        let keyStore = StubKeyStore("account-A")
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            accountSession: AccountSessionStore(defaults: defaults, credentialStore: keyStore, hydrateSynchronously: true),
            itemCatalogCacheURL: makeTempCacheURL()
        )

        // Seed persistent dedup state and session-scoped store state.
        XCTAssertTrue(app.notificationCoordinator.shouldFireOnEdge("chain.danger", active: true))
        app.companion.trades = [
            TradeV2(id: 1, user: .init(id: 1, name: nil), trader: .init(id: 2, name: nil), description: "Test",
                    completedAt: nil, expiresAt: 500, modifiedAt: 100)
        ]
        app.polling.isLoading = true
        app.liveNextAction.cachedFutureNextEvents = [
            CachedNextEventDeadline(category: .energy, fireAt: Int(Date().timeIntervalSince1970) + 60)
        ]

        // Account-scoped reset (also invoked on transient permanent-key errors) resets
        // session stores while preserving NotificationCoordinator latches.
        app.resetAccountScopedState()

        XCTAssertTrue(app.companion.trades.isEmpty)
        XCTAssertFalse(app.polling.isLoading)
        XCTAssertTrue(app.liveNextAction.cachedFutureNextEvents.isEmpty)
        XCTAssertFalse(
            app.notificationCoordinator.shouldFireOnEdge("chain.danger", active: true),
            "resetAccountScopedState must preserve persisted NotificationCoordinator latches"
        )

        // Switching to a genuinely different API key resets NotificationCoordinator too.
        app.apiKey = "account-B"
        XCTAssertTrue(
            app.notificationCoordinator.shouldFireOnEdge("chain.danger", active: true),
            "changing the API key must reset NotificationCoordinator latches"
        )
    }
}

private actor SuspendedRefCatalogGate {
    private var entered = false
    private var resumed = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var resumeContinuation: CheckedContinuation<Void, Never>?

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enteredWaiter = continuation
        }
    }

    func enterAndWait() async {
        entered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        if !resumed {
            await withCheckedContinuation { continuation in
                resumeContinuation = continuation
            }
        }
    }

    func resume() {
        resumed = true
        resumeContinuation?.resume()
        resumeContinuation = nil
    }
}
