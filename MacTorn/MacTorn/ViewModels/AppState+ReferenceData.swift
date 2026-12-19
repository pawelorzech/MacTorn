import Foundation
import os.log

// MARK: - Item catalog (v2 /torn/items)
//
// Torn publishes the name of every item in the game. The catalog is slow-changing reference data, so
// it follows the shape `stocksMetadata` established: fetch once, cache in UserDefaults, back off on
// failure, and never block anything on having it. Everything below degrades to the `Item #id`
// placeholder when the catalog is absent.

/// One catalogue entry. Deliberately just the two fields the app uses: the payload for
/// every item in Torn runs to hundreds of kilobytes, and none of the rest of it earns a
/// place in a cache that lives in the user's preferences.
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

extension AppState {
    private static var stocksMetadataCacheKey: String { "stocksMetadataCache" }

    // MARK: - Stocks Metadata

    func loadStocksMetadataFromCache() {
        guard let data = defaults.data(forKey: Self.stocksMetadataCacheKey) else { return }
        guard let cached = try? JSONDecoder().decode([Int: StockMetadata].self, from: data) else {
            defaults.removeObject(forKey: Self.stocksMetadataCacheKey)
            stocksMetadata = [:]
            return
        }
        stocksMetadata = cached
    }

    func triggerStocksMetadataFetchIfNeeded() {
        guard stocksMetadata.isEmpty, !apiKey.isEmpty, stocksBackoff.allows(at: time.now),
              !requester.isInFlight("torn.stocks") else { return }
        accountSession.startTask(.stockMetadata) { await self.fetchStocksMetadata() }
    }

    func fetchStocksMetadata() async {
        _ = await fetchReferenceData("torn.stocks", cacheKey: Self.stocksMetadataCacheKey,
                                 parse: { Self.parseStocksMetadata(json: $0, logger: $1) },
                                 onFailure: { stocksBackoff.fail(at: time.now) }) { parsed in
            stocksMetadata = parsed
            stocksBackoff.succeed()
        }
    }

    /// One request per reference source at a time. The parsed map is cached in defaults
    /// before it is published, so the next launch starts from it.
    func fetchReferenceData<Value: Codable & Sendable>(
        _ endpointID: String,
        cacheKey: String,
        parse: @escaping @Sendable ([String: Any], Logger) -> [Int: Value],
        onFailure: () -> Void,
        publish: ([Int: Value]) -> Void
    ) async -> Bool {
        guard !requester.isInFlight(endpointID) else { return false }
        let result = await requester.fetch(endpointID) { _, json -> ([Int: Value], Data)? in
            let parsed = parse(json, Self.appReferenceLogger)
            guard !parsed.isEmpty, let encoded = try? JSONEncoder().encode(parsed) else { return nil }
            return (parsed, encoded)
        }
        switch result {
        case .loaded(let (parsed, encoded)):
            defaults.set(encoded, forKey: cacheKey)
            publish(parsed)
            return true
        case .failed:
            onFailure()
            return false
        case .nothingToServe, .skipped, .superseded:
            return false
        }
    }

    nonisolated private static let appReferenceLogger =
        Logger(subsystem: TornConstants.logSubsystem, category: "ReferenceData")

    nonisolated static func parseStocksMetadata(json: [String: Any], logger: Logger) -> [Int: StockMetadata] {
        guard let stocksDict = json["stocks"] as? [String: [String: Any]] else {
            logger.warning("Stocks metadata: no 'stocks' key in response")
            return [:]
        }
        var result: [Int: StockMetadata] = [:]
        for (key, stockData) in stocksDict {
            guard let id = Int(key) else { continue }
            let name = stockData["name"] as? String ?? ""
            let acronym = stockData["acronym"] as? String ?? ""
            let price: Double
            if let n = stockData["current_price"] as? NSNumber {
                price = n.doubleValue
            } else if let s = stockData["current_price"] as? String, let d = Double(s) {
                price = d
            } else {
                price = 0
            }
            guard StockMetadata.isValidPrice(price) else { return [:] }
            result[id] = StockMetadata(id: id, name: name, acronym: acronym, currentPrice: price)
        }
        return result
    }
}

extension AppState {
    private static var itemCatalogCacheKey: String { "itemCatalogCache" }
    private static var itemCatalogFetchedAtKey: String { "itemCatalogFetchedAt" }
    /// A week. Torn adds items occasionally, never hourly.
    static let itemCatalogMaxAge: TimeInterval = 604_800

    // MARK: Cache

    /// Extracts market-price (> 0) and non-empty type lookup maps from a decoded item catalog.
    /// `nonisolated` so cache hydration and network fetches build these maps off `@MainActor`.
    nonisolated static func buildItemCatalogLookups(from cached: [Int: CachedCatalogItem]) -> ItemCatalogLookups {
        var prices: [Int: Int] = [:]
        var types: [Int: String] = [:]
        prices.reserveCapacity(cached.count)
        types.reserveCapacity(cached.count)
        for (id, item) in cached {
            if item.marketPrice > 0 {
                prices[id] = item.marketPrice
            }
            if let type = item.type, !type.isEmpty {
                types[id] = type
            }
        }
        return ItemCatalogLookups(prices: prices, types: types)
    }

    /// Builds a pre-sorted lowercased search mirror from an item-name map.
    /// `nonisolated` so cache hydration and catalog fetches sort off `@MainActor`.
    nonisolated static func buildItemSearchIndex(from names: [Int: String]) -> [ItemSearchIndexEntry] {
        names
            .map { id, name in
                let lowered = name.lowercased()
                return ItemSearchIndexEntry(
                    id: id,
                    name: name,
                    lowered: lowered,
                    isASCII: lowered.utf8.allSatisfy { $0 < 0x80 }
                )
            }
            .sorted { lhs, rhs in
                let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                return order == .orderedAscending || (order == .orderedSame && lhs.id < rhs.id)
            }
    }

    /// Decodes a persisted item catalog blob off `@MainActor`, supporting both the current
    /// `[Int: CachedCatalogItem]` format and the legacy `[Int: String]` format.
    nonisolated static func decodeItemCatalogCache(from data: Data) -> DecodedItemCatalogCache? {
        if let cached = try? JSONDecoder().decode([Int: CachedCatalogItem].self, from: data) {
            let names = cached.mapValues(\.name)
            return .expanded(
                names: names,
                items: cached,
                lookups: Self.buildItemCatalogLookups(from: cached),
                searchIndex: Self.buildItemSearchIndex(from: names)
            )
        }
        if let legacy = try? JSONDecoder().decode([Int: String].self, from: data) {
            return .legacy(
                names: legacy,
                searchIndex: Self.buildItemSearchIndex(from: legacy)
            )
        }
        return nil
    }

    /// Seeds lightweight catalog metadata synchronously and decodes the persisted JSON blob
    /// asynchronously off `@MainActor` when cached data is present.
    func loadItemCatalogFromCache() {
        itemCatalogHydrationTask?.cancel()
        itemCatalogHydrationTask = nil
        cachedExpandedCatalog = nil
        cachedShopCatalog = nil

        let fetchedAt = defaults.double(forKey: Self.itemCatalogFetchedAtKey)
        itemCatalogFetchedAt = fetchedAt > 0 ? Date(timeIntervalSince1970: fetchedAt) : nil

        guard let data = defaults.data(forKey: Self.itemCatalogCacheKey) else {
            isHydratingItemCatalogCache = false
            itemCatalogLookups = .empty
            return
        }

        itemCatalogGeneration &+= 1
        let generation = itemCatalogGeneration
        isHydratingItemCatalogCache = true
        let decoder = itemCatalogCacheDecoder

        itemCatalogHydrationTask = Task { [weak self] in
            let decoded = await decoder(data)
            guard let self, !Task.isCancelled, self.itemCatalogGeneration == generation else { return }
            self.applyDecodedItemCatalogCache(decoded)
        }
    }

    /// Starts off-`@MainActor` cache hydration when persisted catalog data exists on disk and
    /// has not been hydrated yet. Never decodes synchronously on `@MainActor`.
    func ensureItemCatalogCacheHydratedIfNeeded() {
        guard itemCatalog.isEmpty,
              cachedExpandedCatalog == nil,
              !isHydratingItemCatalogCache,
              defaults.data(forKey: Self.itemCatalogCacheKey) != nil else { return }
        loadItemCatalogFromCache()
    }

    private func installItemCatalog(_ names: [Int: String], searchIndex: [ItemSearchIndexEntry]) {
        itemCatalog = names
        itemSearchIndex = searchIndex
        itemSearchIndexDirty = false
    }

    private func applyDecodedItemCatalogCache(_ decoded: DecodedItemCatalogCache?) {
        isHydratingItemCatalogCache = false
        itemCatalogHydrationTask = nil
        switch decoded {
        case .expanded(let names, let items, let lookups, let searchIndex):
            installItemCatalog(names, searchIndex: searchIndex)
            cachedExpandedCatalog = items
            cachedShopCatalog = nil
            itemCatalogLookups = lookups
            itemCatalogCacheExpanded = true
        case .legacy(let legacy, let searchIndex):
            // A cache written before the shop fields existed: keep its names immediately and
            // refresh once to add the public shop fields from the same `/torn/items` response.
            installItemCatalog(legacy, searchIndex: searchIndex)
            cachedExpandedCatalog = nil
            cachedShopCatalog = nil
            itemCatalogLookups = .empty
            itemCatalogCacheExpanded = false
        case nil:
            cachedExpandedCatalog = nil
            cachedShopCatalog = nil
            itemCatalogLookups = .empty
            itemCatalogCacheExpanded = false
        }
    }

    /// True while background cache hydration is still running for a cache whose persisted
    /// timestamp is within `itemCatalogMaxAge`, preventing a redundant network fetch at launch.
    private var isHydratingFreshItemCatalogCache: Bool {
        guard isHydratingItemCatalogCache,
              let fetchedAt = itemCatalogFetchedAt else { return false }
        return time.now.timeIntervalSince(fetchedAt) <= Self.itemCatalogMaxAge
    }

    /// True when the catalogue is missing or old enough to be worth re-reading. Reads only in-memory
    /// state: this runs ~2× per poll, so it must not decode the persisted blob.
    private var itemCatalogIsStale: Bool {
        guard !itemCatalog.isEmpty, itemCatalogCacheExpanded,
              let fetchedAt = itemCatalogFetchedAt else { return true }
        return time.now.timeIntervalSince(fetchedAt) > Self.itemCatalogMaxAge
    }

    /// Refreshes the catalogue if it is stale and nothing is holding it back. Safe to call
    /// on every poll — it does nothing almost every time.
    func triggerItemCatalogFetchIfNeeded() {
        guard !isHydratingFreshItemCatalogCache else { return }
        guard itemCatalogIsStale, !apiKey.isEmpty else { return }
        guard itemCatalogBackoff.allows(at: time.now), !requester.isInFlight("torn.items") else { return }
        accountSession.startTask(.itemCatalog) { _ = await self.fetchItemCatalog() }
    }

    // MARK: Fetch

    @discardableResult
    func fetchItemCatalog() async -> Bool {
        guard !requester.isInFlight("torn.items") else { return false }
        let result = await requester.fetch("torn.items") { _, json -> (
            parsed: [Int: CachedCatalogItem],
            encoded: Data,
            names: [Int: String],
            lookups: ItemCatalogLookups,
            searchIndex: [ItemSearchIndexEntry]
        )? in
            let parsed = Self.parseItemCatalog(json: json, logger: Self.appReferenceLogger)
            guard !parsed.isEmpty, let encoded = try? JSONEncoder().encode(parsed) else { return nil }
            let names = parsed.mapValues(\.name)
            let lookups = Self.buildItemCatalogLookups(from: parsed)
            let searchIndex = Self.buildItemSearchIndex(from: names)
            return (parsed, encoded, names, lookups, searchIndex)
        }
        switch result {
        case .loaded(let payload):
            defaults.set(payload.encoded, forKey: Self.itemCatalogCacheKey)
            itemCatalogGeneration &+= 1
            itemCatalogHydrationTask?.cancel()
            itemCatalogHydrationTask = nil
            isHydratingItemCatalogCache = false

            installItemCatalog(payload.names, searchIndex: payload.searchIndex)
            cachedExpandedCatalog = payload.parsed
            cachedShopCatalog = nil
            itemCatalogLookups = payload.lookups
            let now = time.now
            itemCatalogFetchedAt = now
            itemCatalogCacheExpanded = true
            defaults.set(now.timeIntervalSince1970, forKey: Self.itemCatalogFetchedAtKey)
            itemCatalogBackoff.succeed()
            backfillWatchlistNames()
            return true
        case .failed:
            itemCatalogBackoff.fail(at: time.now)
            return false
        case .nothingToServe, .skipped, .superseded:
            return false
        }
    }

    /// Supplies the optional shop module from the same public catalogue/cache used by
    /// item-name search. A fresh catalogue never causes a second full download.
    func shopCatalogRefreshingIfNeeded() async -> ShopCatalogRefreshResult {
        if let hydrationTask = itemCatalogHydrationTask {
            await hydrationTask.value
        } else if itemCatalog.isEmpty, cachedExpandedCatalog == nil, cachedShopCatalog == nil,
                  defaults.data(forKey: Self.itemCatalogCacheKey) != nil {
            loadItemCatalogFromCache()
            await itemCatalogHydrationTask?.value
        }
        let cached = await loadShopItemsOffMainActor()
        guard itemCatalogIsStale else { return .success(cached) }
        guard !requester.isInFlight("torn.items") else { return .pending(cached) }
        if let denial = requester.denial("torn.items") {
            return .denied(denial.userExplanation, cached)
        }
        guard itemCatalogBackoff.allows(at: time.now) else { return .pending(cached) }
        let fetched = await fetchItemCatalog()
        let items = await loadShopItemsOffMainActor()
        return fetched ? .success(items) : .failed(items)
    }

    private func loadShopItemsOffMainActor() async -> [ShopItem] {
        if let cached = cachedShopCatalog { return cached }
        let generation = itemCatalogGeneration
        if let expanded = cachedExpandedCatalog {
            let built = await Task.detached(priority: .utility) {
                Self.buildShopItems(from: expanded)
            }.value
            if itemCatalogGeneration == generation {
                cachedShopCatalog = built
                return built
            }
            return cachedShopItems()
        }
        guard let data = defaults.data(forKey: Self.itemCatalogCacheKey) else { return [] }
        let decoder = itemCatalogCacheDecoder
        let decoded = await decoder(data)
        guard case .expanded(_, let items, let lookups, _) = decoded else { return [] }
        let built = await Task.detached(priority: .utility) {
            Self.buildShopItems(from: items)
        }.value
        if itemCatalogGeneration == generation {
            cachedExpandedCatalog = items
            cachedShopCatalog = built
            itemCatalogLookups = lookups
            return built
        }
        return cachedShopItems()
    }

    func cachedShopItems() -> [ShopItem] {
        if let cached = cachedShopCatalog { return cached }
        if let expanded = cachedExpandedCatalog {
            let built = Self.buildShopItems(from: expanded)
            cachedShopCatalog = built
            return built
        }
        guard let decoded = cachedCatalogItems() else { return [] }
        cachedExpandedCatalog = decoded
        let built = Self.buildShopItems(from: decoded)
        cachedShopCatalog = built
        return built
    }

    private nonisolated static func buildShopItems(from cached: [Int: CachedCatalogItem]) -> [ShopItem] {
        cached.compactMap { id, item in
            guard !item.shops.isEmpty else { return nil }
            return ShopItem(
                id: id,
                name: item.name,
                value: ShopItem.Value(
                    marketPrice: item.marketPrice,
                    shops: item.shops.map {
                        ShopItem.Shop(country: $0.country, shop: $0.shop,
                                      buyPrice: $0.buyPrice, sellPrice: $0.sellPrice)
                    }
                ),
                type: item.type
            )
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func cachedCatalogItems() -> [Int: CachedCatalogItem]? {
        guard let data = defaults.data(forKey: Self.itemCatalogCacheKey) else { return nil }
        return try? JSONDecoder().decode([Int: CachedCatalogItem].self, from: data)
    }

    /// Most entries MacTorn will keep from one catalog response.
    ///
    /// Torn ships on the order of 1,500 items, so this is generous headroom rather than a
    /// working limit. It exists because the parsed map is written straight into
    /// UserDefaults, which macOS materialises in full at every launch: without a ceiling a
    /// hostile or MITM'd response could persist an arbitrarily large blob that reloads on
    /// every start and only clears on the next *successful* fetch.
    nonisolated static let itemCatalogMaxEntries = 5_000

    /// Decodes the `/v2/torn/items` response down to id → name.
    ///
    /// `nonisolated` and `static` so it can run off the main actor on a payload with well
    /// over a thousand entries, matching `parseStocksMetadata`.
    ///
    /// Names are trimmed and capped at the same length a user-typed watchlist name is.
    /// These strings end up in the user's persisted watchlist via `backfillWatchlistNames`,
    /// so they get the discipline that path already applied to typed input.
    nonisolated static func parseItemCatalog(json: [String: Any], logger: Logger) -> [Int: CachedCatalogItem] {
        guard let items = json["items"] as? [[String: Any]] else {
            logger.warning("Item catalog: no 'items' array in response")
            return [:]
        }
        var result: [Int: CachedCatalogItem] = [:]
        result.reserveCapacity(min(items.count, itemCatalogMaxEntries))
        for item in items {
            guard result.count < itemCatalogMaxEntries else {
                logger.warning("Item catalog truncated at \(itemCatalogMaxEntries) entries")
                break
            }
            guard let id = item["id"] as? Int,
                  let raw = item["name"] as? String else { continue }
            let name = String(
                raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(WatchlistItem.maximumNameLength)
            )
            guard !name.isEmpty else { continue }
            var shops: [CachedCatalogShop] = []
            var marketPrice = 0
            if let value = item["value"] as? [String: Any] {
                marketPrice = value["market_price"] as? Int ?? 0
                if let rows = value["shops"] as? [[String: Any]] {
                    shops = rows.compactMap { row in
                        guard let country = row["country"] as? String,
                              let shop = row["shop"] as? String else { return nil }
                        return CachedCatalogShop(country: country, shop: shop,
                                                 buyPrice: row["buy_price"] as? Int,
                                                 sellPrice: row["sell_price"] as? Int)
                    }
                }
            }
            let itemType = (item["type"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            result[id] = CachedCatalogItem(name: name, marketPrice: marketPrice, shops: shops, type: itemType)
        }
        return result
    }

    // MARK: Lookup

    /// The catalogue name for an item, falling back to the numbered placeholder.
    func itemName(for itemID: Int) -> String {
        itemCatalog[itemID] ?? Self.placeholderItemName(for: itemID)
    }

    /// The fallback label for an item MacTorn has no catalogue entry for. One definition, used by both
    /// the lookup and the backfill's "is this still a placeholder?" guard.
    static func placeholderItemName(for itemID: Int) -> String {
        "Item #\(itemID)"
    }

    /// Catalogue entries whose name contains `query`, best matches first: names that start
    /// with the query come before names that merely contain it, then alphabetical.
    ///
    /// `limit` keeps the result small enough to render in a menu-bar popover — a bare
    /// substring search over the whole catalogue otherwise returns hundreds of rows for a
    /// two-letter query.
    func searchItems(_ query: String, limit: Int = 12) -> [TornItemSummary] {
        guard limit > 0 else { return [] }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }

        if itemSearchIndexDirty, !itemCatalog.isEmpty {
            rebuildItemSearchIndex()
        }

        var prefixMatches: [TornItemSummary] = []
        var containsMatches: [TornItemSummary] = []
        prefixMatches.reserveCapacity(limit)
        containsMatches.reserveCapacity(limit)

        let needleBytes = Array(needle.utf8)
        let needleIsASCII = needleBytes.allSatisfy { $0 < 0x80 }

        // `itemSearchIndex` is pre-sorted alphabetically by `localizedCaseInsensitiveCompare`,
        // so scanning in order yields sorted prefix and substring matches without sorting per keystroke.
        for entry in itemSearchIndex {
            let isPrefix: Bool
            if needleIsASCII && entry.isASCII {
                isPrefix = Self.utf8HasPrefix(entry.lowered, prefix: needleBytes)
            } else {
                isPrefix = entry.lowered.hasPrefix(needle)
            }
            if isPrefix {
                prefixMatches.append(TornItemSummary(id: entry.id, name: entry.name))
                if prefixMatches.count == limit {
                    return prefixMatches
                }
            } else if containsMatches.count < limit {
                let hasMatch = (needleIsASCII && entry.isASCII)
                    ? Self.utf8Contains(entry.lowered, needle: needleBytes)
                    : entry.lowered.contains(needle)
                if hasMatch {
                    containsMatches.append(TornItemSummary(id: entry.id, name: entry.name))
                }
            }
        }
        if prefixMatches.isEmpty {
            return containsMatches
        }
        let remaining = limit - prefixMatches.count
        if remaining > 0, !containsMatches.isEmpty {
            prefixMatches.append(contentsOf: containsMatches.prefix(remaining))
        }
        return prefixMatches
    }

    private static func utf8HasPrefix(_ haystack: String, prefix: [UInt8]) -> Bool {
        var copy = haystack
        return copy.withUTF8 { buf in
            let m = prefix.count
            guard buf.count >= m else { return false }
            for i in 0..<m where buf[i] != prefix[i] { return false }
            return true
        }
    }

    nonisolated static func utf8Contains(_ haystack: String, needle: [UInt8]) -> Bool {
        var copy = haystack
        return copy.withUTF8 { buf in
            let n = buf.count
            let m = needle.count
            guard m > 0, n >= m else { return false }
            let first = needle[0]
            let lastStart = n - m
            var i = 0
            while i <= lastStart {
                if buf[i] == first {
                    var matched = true
                    var j = 1
                    while j < m {
                        if buf[i + j] != needle[j] {
                            matched = false
                            break
                        }
                        j += 1
                    }
                    if matched { return true }
                }
                i += 1
            }
            return false
        }
    }

    /// Rebuilds the pre-sorted lowercased search mirror. Called lazily on the first
    /// `searchItems(_:limit:)` query after a direct `itemCatalog` assignment.
    func rebuildItemSearchIndex() {
        itemSearchIndex = Self.buildItemSearchIndex(from: itemCatalog)
        itemSearchIndexDirty = false
    }

    /// Replaces the `Item #id` placeholders on the watchlist once real names are known.
    ///
    /// Only placeholders are touched. A name the user typed themselves is theirs, and
    /// having the catalogue arrive is no reason to overwrite it.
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
