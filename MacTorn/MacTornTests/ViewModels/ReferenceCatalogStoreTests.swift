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

    private func makeStore(
        session: NetworkSession = MockNetworkSession(),
        defaults: UserDefaults = .createMockDefaults(),
        time: TimeSource = SystemTimeSource()
    ) -> ReferenceCatalogStore {
        let accountSession = AccountSessionStore(defaults: defaults, credentialStore: StubKeyStore(), hydrateSynchronously: true)
        let requester = TornRequester(session: session, time: time, account: accountSession)
        return ReferenceCatalogStore(defaults: defaults, time: time, requester: requester, accountSession: accountSession)
    }

    func testFetchItemCatalogPopulatesLookupsBumpsVersionAndCachesShops() async {
        let payload = Data(#"""
        {"items":[
            {"id":260,"name":"Dahlia","type":"Flower","value":{"market_price":2500,"shops":[{"country":"Mexico","shop":"Flower Shop","buy_price":300,"sell_price":null}]}},
            {"id":261,"name":"Wolverine Plushie","type":"Plushie","value":{"market_price":9000,"shops":[]}}
        ]}
        """#.utf8)
        let session = MockNetworkSession(mockData: payload)
        let store = makeStore(session: session)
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
        let cached: [Int: CachedCatalogItem] = [
            18: CachedCatalogItem(name: "Serrated Blade", marketPrice: 45_000, shops: [], type: "Melee")
        ]
        defaults.set(try JSONEncoder().encode(cached), forKey: "itemCatalogCache")
        defaults.set(Date().timeIntervalSince1970, forKey: "itemCatalogFetchedAt")

        let store = makeStore(defaults: defaults)
        let initialVersion = store.itemCatalogLookupsVersion
        store.loadItemCatalogFromCache()
        await store.itemCatalogHydrationTask?.value

        XCTAssertEqual(store.itemCatalog[18], "Serrated Blade")
        XCTAssertEqual(store.itemCatalogLookups.prices[18], 45_000)
        XCTAssertEqual(store.itemCatalogLookups.types[18], "Melee")
        XCTAssertGreaterThan(store.itemCatalogLookupsVersion, initialVersion)
    }

    func testResetAccountScopedStateDelegatesToAccountResettableStoresWhilePreservingCoordinatorLatches() {
        let defaults = UserDefaults.createMockDefaults()
        let keyStore = StubKeyStore("account-A")
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            accountSession: AccountSessionStore(defaults: defaults, credentialStore: keyStore, hydrateSynchronously: true)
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
