import Foundation
import os.log

// MARK: - Item catalog types

struct TornItemSummary: Codable, Equatable, Sendable, Identifiable {
    let id: Int
    let name: String
}

struct CachedCatalogItem: Codable, Sendable {
    let name: String
    let marketPrice: Int
    let shops: [CachedCatalogShop]
    let type: String?

    init(name: String, marketPrice: Int, shops: [CachedCatalogShop], type: String? = nil) {
        self.name = name
        self.marketPrice = marketPrice
        self.shops = shops
        self.type = type
    }
}

struct CachedCatalogShop: Codable, Sendable {
    let country: String
    let shop: String
    let buyPrice: Int?
    let sellPrice: Int?
}

struct ItemCatalogLookups: Equatable, Sendable {
    let prices: [Int: Int]
    let types: [Int: String]

    static let empty = ItemCatalogLookups(prices: [:], types: [:])

    var isEmpty: Bool {
        prices.isEmpty && types.isEmpty
    }
}

struct ItemSearchIndexEntry: Equatable, Sendable {
    let id: Int
    let name: String
    let lowered: String
    let isASCII: Bool
}

enum DecodedItemCatalogCache: Sendable {
    case expanded(
        names: [Int: String],
        items: [Int: CachedCatalogItem],
        lookups: ItemCatalogLookups,
        searchIndex: [ItemSearchIndexEntry]
    )
    case legacy(names: [Int: String], searchIndex: [ItemSearchIndexEntry])
}

enum ShopCatalogRefreshResult {
    case success([ShopItem])
    case pending([ShopItem])
    case denied(String, [ShopItem])
    case failed([ShopItem])
}

// MARK: - AppState Reference Data Facade

extension AppState {
    static let itemCatalogMaxAge: TimeInterval = ReferenceCatalogStore.itemCatalogMaxAge
    nonisolated static let itemCatalogMaxEntries = ReferenceCatalogStore.itemCatalogMaxEntries

    func loadStocksMetadataFromCache() {
        referenceCatalog.loadStocksMetadataFromCache()
    }

    func triggerStocksMetadataFetchIfNeeded() {
        referenceCatalog.triggerStocksMetadataFetchIfNeeded()
    }

    func fetchStocksMetadata() async {
        await referenceCatalog.fetchStocksMetadata()
    }

    func fetchReferenceData<Value: Codable & Sendable>(
        _ endpointID: String,
        cacheKey: String,
        parse: @escaping @Sendable ([String: Any], Logger) -> [Int: Value],
        onFailure: () -> Void,
        publish: ([Int: Value]) -> Void
    ) async -> Bool {
        await referenceCatalog.fetchReferenceData(
            endpointID,
            cacheKey: cacheKey,
            parse: parse,
            onFailure: onFailure,
            publish: publish
        )
    }

    nonisolated static func parseStocksMetadata(json: [String: Any], logger: Logger) -> [Int: StockMetadata] {
        ReferenceCatalogStore.parseStocksMetadata(json: json, logger: logger)
    }

    nonisolated static func buildItemCatalogLookups(from cached: [Int: CachedCatalogItem]) -> ItemCatalogLookups {
        ReferenceCatalogStore.buildItemCatalogLookups(from: cached)
    }

    nonisolated static func buildItemSearchIndex(from names: [Int: String]) -> [ItemSearchIndexEntry] {
        ReferenceCatalogStore.buildItemSearchIndex(from: names)
    }

    nonisolated static func decodeItemCatalogCache(from data: Data) -> DecodedItemCatalogCache? {
        ReferenceCatalogStore.decodeItemCatalogCache(from: data)
    }

    func loadItemCatalogFromCache() {
        referenceCatalog.loadItemCatalogFromCache()
    }

    func ensureItemCatalogCacheHydratedIfNeeded() {
        referenceCatalog.ensureItemCatalogCacheHydratedIfNeeded()
    }

    func triggerItemCatalogFetchIfNeeded() {
        referenceCatalog.triggerItemCatalogFetchIfNeeded()
    }

    @discardableResult
    func fetchItemCatalog() async -> Bool {
        await referenceCatalog.fetchItemCatalog()
    }

    func shopCatalogRefreshingIfNeeded() async -> ShopCatalogRefreshResult {
        await referenceCatalog.shopCatalogRefreshingIfNeeded()
    }

    func cachedShopItems() -> [ShopItem] {
        referenceCatalog.cachedShopItems()
    }

    nonisolated static func parseItemCatalog(json: [String: Any], logger: Logger) -> [Int: CachedCatalogItem] {
        ReferenceCatalogStore.parseItemCatalog(json: json, logger: logger)
    }

    func itemName(for itemID: Int) -> String {
        referenceCatalog.itemName(for: itemID)
    }

    static func placeholderItemName(for itemID: Int) -> String {
        ReferenceCatalogStore.placeholderItemName(for: itemID)
    }

    func searchItems(_ query: String, limit: Int = 12) -> [TornItemSummary] {
        referenceCatalog.searchItems(query, limit: limit)
    }

    nonisolated static func utf8Contains(_ haystack: String, needle: [UInt8]) -> Bool {
        ReferenceCatalogStore.utf8Contains(haystack, needle: needle)
    }

    func rebuildItemSearchIndex() {
        referenceCatalog.rebuildItemSearchIndex()
    }

    /// Replaces the `Item #id` placeholders on the watchlist once real names are known.
    func backfillWatchlistNames() {
        guard !itemCatalog.isEmpty else { return }
        var changed = false
        for index in watchlist.items.indices {
            let item = watchlist.items[index]
            guard item.name == Self.placeholderItemName(for: item.id), let real = itemCatalog[item.id] else { continue }
            watchlist.items[index] = item.renamed(to: real)
            changed = true
        }
        if changed {
            watchlist.save()
            logger.info("Backfilled watchlist item names from the catalog")
        }
    }
}
