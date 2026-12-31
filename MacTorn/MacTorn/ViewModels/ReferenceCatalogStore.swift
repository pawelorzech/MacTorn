import Foundation
import Observation
import os.log

/// Owns Torn's slow-changing public reference data: the global item catalog, derived
/// lookup tables (`ItemCatalogLookups`), pre-sorted search index, lazy shop catalog,
/// and stocks metadata. Heavy JSON decoding and index building stay off `@MainActor`.
@MainActor
@Observable
final class ReferenceCatalogStore {
    nonisolated fileprivate static let logger =
        Logger(subsystem: TornConstants.logSubsystem, category: "ReferenceData")

    private static var stocksMetadataCacheKey: String { "stocksMetadataCache" }
    private static var itemCatalogCacheKey: String { "itemCatalogCache" }
    private static var itemCatalogFetchedAtKey: String { "itemCatalogFetchedAt" }
    private nonisolated static let itemCatalogCacheFilename = "item-catalog-cache.json"
    private static var honorsCatalogFetchedAtKey: String { "honorsCatalogFetchedAt" }
    private static var medalsCatalogFetchedAtKey: String { "medalsCatalogFetchedAt" }
    private nonisolated static let honorsCatalogCacheFilename = "honors-catalog-cache.json"
    private nonisolated static let medalsCatalogCacheFilename = "medals-catalog-cache.json"

    nonisolated static func defaultItemCatalogCacheURL(fileManager: FileManager = .default) -> URL? {
        fileManager.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(itemCatalogCacheFilename, isDirectory: false)
    }

    nonisolated static func defaultHonorsCatalogCacheURL(fileManager: FileManager = .default) -> URL? {
        fileManager.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(honorsCatalogCacheFilename, isDirectory: false)
    }

    nonisolated static func defaultMedalsCatalogCacheURL(fileManager: FileManager = .default) -> URL? {
        fileManager.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(medalsCatalogCacheFilename, isDirectory: false)
    }

    /// Only the app's own defaults may share the on-disk cache. Any other defaults (tests,
    /// UI-test states) get a file of their own unless the caller names one.
    private nonisolated static func isolatedItemCatalogCacheURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("item-catalog-cache-\(UUID().uuidString).json", isDirectory: false)
    }

    private nonisolated static func isolatedAwardsCatalogCacheURL(prefix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString).json", isDirectory: false)
    }

    /// A week. Torn adds items occasionally, never hourly.
    static let itemCatalogMaxAge: TimeInterval = 604_800
    /// A week. Torn adds honors and medals infrequently.
    static let awardsCatalogMaxAge: TimeInterval = 604_800

    /// Most entries MacTorn will keep from one catalog response.
    nonisolated static let itemCatalogMaxEntries = 5_000
    /// Bounded pagination limits for `/v2/torn/honors` (Torn defaults to 20 per page).
    nonisolated static let honorsCatalogPageSize = 100
    nonisolated static let honorsCatalogMaxPages = 50
    nonisolated static let honorsCatalogMaxEntries = 5_000

    var stocksMetadata: [Int: StockMetadata] = [:] {
        didSet {
            if !isApplyingStocksMetadataHydration {
                stocksMetadataHydrationGeneration &+= 1
            }
        }
    }
    @ObservationIgnored private(set) var stocksMetadataHydrationGeneration: UInt = 0
    @ObservationIgnored private var isApplyingStocksMetadataHydration = false

    /// Torn's global item catalogue, id → name. Empty until the first successful fetch or
    /// background cache hydration; everything that reads it degrades to `Item #id` rather
    /// than waiting on it.
    var itemCatalog: [Int: String] = [:] {
        didSet {
            guard itemCatalog != oldValue else { return }
            itemSearchIndex = []
            itemSearchIndexDirty = !itemCatalog.isEmpty
        }
    }

    /// Cached item catalog market prices and types, built off `@MainActor` during
    /// cache hydration and `/v2/torn/items` fetches so views never decode or scan the
    /// catalog synchronously on render.
    var itemCatalogLookups: ItemCatalogLookups = .empty {
        didSet {
            guard itemCatalogLookups != oldValue else { return }
            itemCatalogLookupsVersion &+= 1
        }
    }

    /// Monotonic version bumped whenever `itemCatalogLookups` changes, enabling O(1)
    /// change detection in views without comparing large dictionaries on `@MainActor`.
    private(set) var itemCatalogLookupsVersion: UInt = 0

    /// Pre-sorted lowercased mirror of `itemCatalog`, used by `searchItems`.
    @ObservationIgnored var itemSearchIndex: [ItemSearchIndexEntry] = []
    /// Tracks whether `itemSearchIndex` needs to be rebuilt on the next `searchItems` call.
    @ObservationIgnored var itemSearchIndexDirty = false

    @ObservationIgnored var stocksBackoff = RetryBackoff()
    @ObservationIgnored var itemCatalogBackoff = RetryBackoff()
    @ObservationIgnored var honorsCatalogBackoff = RetryBackoff()
    @ObservationIgnored var medalsCatalogBackoff = RetryBackoff()
    var honorsCatalog: [Int: TornHonorDefinition] = [:]
    var medalsCatalog: [Int: TornMedalDefinition] = [:]
    @ObservationIgnored var honorsCatalogFetchedAt: Date?
    @ObservationIgnored var medalsCatalogFetchedAt: Date?
    @ObservationIgnored private var isFetchingHonorsCatalog = false
    @ObservationIgnored var itemCatalogFetchedAt: Date?
    @ObservationIgnored var itemCatalogCacheExpanded = false
    @ObservationIgnored var cachedShopCatalog: [ShopItem]?
    @ObservationIgnored var cachedExpandedCatalog: [Int: CachedCatalogItem]?
    @ObservationIgnored var itemCatalogGeneration: UInt = 0
    @ObservationIgnored var itemCatalogSnapshotGeneration: UInt = 0
    @ObservationIgnored var itemCatalogHydrationTask: Task<Void, Never>?
    @ObservationIgnored var isHydratingItemCatalogCache = false
    @ObservationIgnored private var itemCatalogFetch: (token: UUID, identity: AccountIdentity)?
    /// A fetch started for a previous account no longer counts, so the new one need not wait for it.
    var isFetchingItemCatalog: Bool {
        itemCatalogFetch.map { accountSession.isCurrent($0.identity) } ?? false
    }

    /// Off-MainActor cache decode closure. Defaults to `Task.detached` running
    /// `ReferenceCatalogStore.decodeItemCatalogCache(from:)`; tests can override it to coordinate timing.
    @ObservationIgnored var itemCatalogCacheDecoder: @Sendable (Data) async -> DecodedItemCatalogCache? = { data in
        await Task.detached(priority: .utility) {
            ReferenceCatalogStore.decodeItemCatalogCache(from: data)
        }.value
    }

    /// Optional off-MainActor hook invoked in `fetchItemCatalog()` after payload construction
    /// and before committing to disk. Used by tests to coordinate concurrent fetches and cancellation.
    @ObservationIgnored var itemCatalogBeforeDiskCommitHook: (@Sendable () async -> Void)?

    /// Optional hook invoked in `fetchItemCatalog()` during the disk commit phase (after
    /// `commitGeneration` is assigned and before installing the new in-memory snapshot).
    /// Used by tests to coordinate shop builder races during disk commit.
    @ObservationIgnored var itemCatalogDuringDiskCommitHook: (@Sendable () async -> Void)?

    /// Off-MainActor shop catalog builder closure. Defaults to `Task.detached` running
    /// `ReferenceCatalogStore.buildShopItems(from:)`; tests can override it to coordinate timing.
    @ObservationIgnored var shopCatalogBuilder: @Sendable ([Int: CachedCatalogItem]) async -> [ShopItem] = { items in
        await Task.detached(priority: .utility) {
            ReferenceCatalogStore.buildShopItems(from: items)
        }.value
    }

    /// Serializes item catalog cache file reads and generation-guarded atomic writes off `@MainActor`.
    @ObservationIgnored let itemCatalogCacheWriter = ItemCatalogCacheWriter()

    /// Invoked after a network item catalog fetch succeeds (e.g. to backfill watchlist names).
    @ObservationIgnored var onItemCatalogLoaded: (() -> Void)?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let time: TimeSource
    @ObservationIgnored private let requester: TornRequester
    @ObservationIgnored private let accountSession: AccountSessionStore
    @ObservationIgnored let itemCatalogCacheURL: URL?
    @ObservationIgnored let honorsCatalogCacheURL: URL?
    @ObservationIgnored let medalsCatalogCacheURL: URL?

    init(
        defaults: UserDefaults,
        time: TimeSource,
        requester: TornRequester,
        accountSession: AccountSessionStore,
        itemCatalogCacheURL: URL? = nil,
        honorsCatalogCacheURL: URL? = nil,
        medalsCatalogCacheURL: URL? = nil
    ) {
        self.defaults = defaults
        self.time = time
        self.requester = requester
        self.accountSession = accountSession
        self.itemCatalogCacheURL = itemCatalogCacheURL
            ?? (defaults === UserDefaults.standard
                ? Self.defaultItemCatalogCacheURL()
                : Self.isolatedItemCatalogCacheURL())
        self.honorsCatalogCacheURL = honorsCatalogCacheURL
            ?? (defaults === UserDefaults.standard
                ? Self.defaultHonorsCatalogCacheURL()
                : Self.isolatedAwardsCatalogCacheURL(prefix: "honors-catalog-cache"))
        self.medalsCatalogCacheURL = medalsCatalogCacheURL
            ?? (defaults === UserDefaults.standard
                ? Self.defaultMedalsCatalogCacheURL()
                : Self.isolatedAwardsCatalogCacheURL(prefix: "medals-catalog-cache"))
    }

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

    func applyHydratedStocksMetadata(
        _ result: PersistedValueDecodeResult<[Int: StockMetadata]>,
        expectedGeneration: UInt
    ) {
        guard stocksMetadataHydrationGeneration == expectedGeneration else { return }
        isApplyingStocksMetadataHydration = true
        defer { isApplyingStocksMetadataHydration = false }
        switch result {
        case .missing:
            break
        case .decoded(let cached):
            stocksMetadata = cached
        case .unreadable:
            defaults.removeObject(forKey: Self.stocksMetadataCacheKey)
            stocksMetadata = [:]
        }
    }

    func triggerStocksMetadataFetchIfNeeded() {
        guard stocksMetadata.isEmpty, !accountSession.apiKey.isEmpty, stocksBackoff.allows(at: time.now),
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
            let parsed = parse(json, Self.logger)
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

    // MARK: - Item Catalog Cache & Off-MainActor Builders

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

    private var hasItemCatalogCacheFile: Bool {
        guard let url = itemCatalogCacheURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private var hasItemCatalogCacheOnDiskOrLegacy: Bool {
        hasItemCatalogCacheFile || defaults.object(forKey: Self.itemCatalogCacheKey) != nil
    }

    fileprivate nonisolated static func writeItemCatalogCache(_ data: Data, to url: URL?) -> Bool {
        guard let url else { return false }
        do {
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            logger.warning("Item catalog cache write failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private nonisolated static func runDetachedCancellable<T: Sendable>(
        priority: TaskPriority = .utility,
        operation: @escaping @Sendable () async -> T
    ) async -> T {
        let task = Task.detached(priority: priority) {
            await operation()
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    nonisolated static func decodeItemCatalogResponse(from data: Data) -> [Int: CachedCatalogItem] {
        (try? JSONDecoder().decode(TornItemCatalogResponse.self, from: data))?.items ?? [:]
    }

    func loadItemCatalogFromCache() {
        itemCatalogHydrationTask?.cancel()
        itemCatalogHydrationTask = nil
        cachedExpandedCatalog = nil
        cachedShopCatalog = nil
        itemCatalogSnapshotGeneration &+= 1

        let fetchedAt = defaults.double(forKey: Self.itemCatalogFetchedAtKey)
        itemCatalogFetchedAt = fetchedAt > 0 ? Date(timeIntervalSince1970: fetchedAt) : nil

        let cacheURL = itemCatalogCacheURL
        let decoder = itemCatalogCacheDecoder
        let writer = itemCatalogCacheWriter

        if hasItemCatalogCacheFile {
            itemCatalogGeneration &+= 1
            let generation = itemCatalogGeneration
            isHydratingItemCatalogCache = true

            itemCatalogHydrationTask = Task { [weak self] in
                let fileData = await writer.read(from: cacheURL)
                guard !Task.isCancelled else { return }
                let decoded: DecodedItemCatalogCache?
                if let fileData {
                    decoded = await decoder(fileData)
                } else {
                    decoded = nil
                }
                guard let self, !Task.isCancelled, self.itemCatalogGeneration == generation else { return }
                if decoded != nil {
                    if self.defaults.object(forKey: Self.itemCatalogCacheKey) != nil {
                        self.defaults.removeObject(forKey: Self.itemCatalogCacheKey)
                    }
                    self.applyDecodedItemCatalogCache(decoded)
                    return
                }
                await self.migrateOrApplyLegacyItemCatalogCache(
                    generation: generation,
                    cacheURL: cacheURL,
                    decoder: decoder,
                    writer: writer
                )
            }
            return
        }

        guard let legacyData = defaults.data(forKey: Self.itemCatalogCacheKey) else {
            isHydratingItemCatalogCache = false
            itemCatalogLookups = .empty
            return
        }

        itemCatalogGeneration &+= 1
        let generation = itemCatalogGeneration
        isHydratingItemCatalogCache = true

        itemCatalogHydrationTask = Task { [weak self] in
            guard let self else { return }
            await self.migrateOrApplyLegacyItemCatalogCache(
                legacyData: legacyData,
                generation: generation,
                cacheURL: cacheURL,
                decoder: decoder,
                writer: writer
            )
        }
    }

    private func migrateOrApplyLegacyItemCatalogCache(
        legacyData: Data? = nil,
        generation: UInt,
        cacheURL: URL?,
        decoder: @escaping @Sendable (Data) async -> DecodedItemCatalogCache?,
        writer: ItemCatalogCacheWriter
    ) async {
        let data = legacyData ?? defaults.data(forKey: Self.itemCatalogCacheKey)
        guard let data else {
            if defaults.object(forKey: Self.itemCatalogCacheKey) != nil {
                defaults.removeObject(forKey: Self.itemCatalogCacheKey)
            }
            guard !Task.isCancelled, itemCatalogGeneration == generation else { return }
            applyDecodedItemCatalogCache(nil)
            return
        }

        let decoded = await decoder(data)
        guard !Task.isCancelled, itemCatalogGeneration == generation else { return }
        if decoded != nil {
            let migrated = await writer.write(data, to: cacheURL, generation: generation)
            guard !Task.isCancelled, itemCatalogGeneration == generation else { return }
            if migrated {
                defaults.removeObject(forKey: Self.itemCatalogCacheKey)
            }
        } else {
            defaults.removeObject(forKey: Self.itemCatalogCacheKey)
        }
        applyDecodedItemCatalogCache(decoded)
    }

    func ensureItemCatalogCacheHydratedIfNeeded() {
        guard itemCatalog.isEmpty,
              cachedExpandedCatalog == nil,
              !isHydratingItemCatalogCache,
              hasItemCatalogCacheOnDiskOrLegacy else { return }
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
        itemCatalogSnapshotGeneration &+= 1
        switch decoded {
        case .expanded(let names, let items, let lookups, let searchIndex):
            installItemCatalog(names, searchIndex: searchIndex)
            cachedExpandedCatalog = items
            cachedShopCatalog = nil
            itemCatalogLookups = lookups
            itemCatalogCacheExpanded = true
        case .legacy(let legacy, let searchIndex):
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

    private var isHydratingFreshItemCatalogCache: Bool {
        guard isHydratingItemCatalogCache,
              let fetchedAt = itemCatalogFetchedAt else { return false }
        return time.now.timeIntervalSince(fetchedAt) <= Self.itemCatalogMaxAge
    }

    private var itemCatalogIsStale: Bool {
        guard !itemCatalog.isEmpty, itemCatalogCacheExpanded,
              let fetchedAt = itemCatalogFetchedAt else { return true }
        return time.now.timeIntervalSince(fetchedAt) > Self.itemCatalogMaxAge
    }

    private var isItemCatalogFetchInFlight: Bool {
        isFetchingItemCatalog || requester.isInFlight("torn.items")
    }

    func triggerItemCatalogFetchIfNeeded() {
        guard !isHydratingFreshItemCatalogCache else { return }
        guard itemCatalogIsStale, !accountSession.apiKey.isEmpty else { return }
        guard itemCatalogBackoff.allows(at: time.now), !isItemCatalogFetchInFlight else { return }
        accountSession.startTask(.itemCatalog) { _ = await self.fetchItemCatalog() }
    }

    // MARK: - Item Catalog Fetch & Shops

    @discardableResult
    func fetchItemCatalog() async -> Bool {
        guard !isItemCatalogFetchInFlight else { return false }
        let fetchToken = UUID()
        itemCatalogFetch = (fetchToken, accountSession.identity)
        defer {
            if itemCatalogFetch?.token == fetchToken { itemCatalogFetch = nil }
        }

        let result = await requester.fetchDecodable("torn.items", as: TornItemCatalogResponse.self)
        switch result {
        case .loaded(let response):
            guard !Task.isCancelled else { return false }
            let cacheURL = itemCatalogCacheURL
            let beforeDiskCommit = itemCatalogBeforeDiskCommitHook
            let payload = await Self.runDetachedCancellable(priority: .utility) { () -> BuiltItemCatalogFetchPayload? in
                guard !Task.isCancelled else { return nil }
                let parsed = response.items
                let encoded = try? JSONEncoder().encode(parsed)
                let names = parsed.mapValues(\.name)
                let lookups = Self.buildItemCatalogLookups(from: parsed)
                let searchIndex = Self.buildItemSearchIndex(from: names)
                if let beforeDiskCommit {
                    await beforeDiskCommit()
                }
                guard !Task.isCancelled else { return nil }
                return BuiltItemCatalogFetchPayload(
                    parsed: parsed,
                    encoded: encoded,
                    names: names,
                    lookups: lookups,
                    searchIndex: searchIndex
                )
            }
            guard let payload, !Task.isCancelled else { return false }

            itemCatalogGeneration &+= 1
            let commitGeneration = itemCatalogGeneration
            let duringDiskCommit = itemCatalogDuringDiskCommitHook
            let wroteFile: Bool
            if let encoded = payload.encoded {
                wroteFile = await itemCatalogCacheWriter.write(encoded, to: cacheURL, generation: commitGeneration)
            } else {
                wroteFile = false
            }
            if let duringDiskCommit {
                await duringDiskCommit()
            }
            guard !Task.isCancelled, itemCatalogGeneration == commitGeneration else { return false }

            if wroteFile {
                defaults.removeObject(forKey: Self.itemCatalogCacheKey)
            }
            itemCatalogHydrationTask?.cancel()
            itemCatalogHydrationTask = nil
            isHydratingItemCatalogCache = false

            installItemCatalog(payload.names, searchIndex: payload.searchIndex)
            cachedExpandedCatalog = payload.parsed
            cachedShopCatalog = nil
            itemCatalogLookups = payload.lookups
            itemCatalogSnapshotGeneration &+= 1
            let now = time.now
            itemCatalogFetchedAt = now
            itemCatalogCacheExpanded = true
            if wroteFile {
                defaults.set(now.timeIntervalSince1970, forKey: Self.itemCatalogFetchedAtKey)
            }
            itemCatalogBackoff.succeed()
            onItemCatalogLoaded?()
            return true
        case .failed:
            itemCatalogBackoff.fail(at: time.now)
            return false
        case .nothingToServe, .skipped, .superseded:
            return false
        }
    }

    func shopCatalogRefreshingIfNeeded() async -> ShopCatalogRefreshResult {
        if let hydrationTask = itemCatalogHydrationTask {
            await hydrationTask.value
        } else if itemCatalog.isEmpty, cachedExpandedCatalog == nil, cachedShopCatalog == nil,
                  hasItemCatalogCacheOnDiskOrLegacy {
            loadItemCatalogFromCache()
            await itemCatalogHydrationTask?.value
        }
        let cached = await loadShopItemsOffMainActor()
        guard itemCatalogIsStale else { return .success(cached) }
        guard !isItemCatalogFetchInFlight else { return .pending(cached) }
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
        let snapshotGeneration = itemCatalogSnapshotGeneration
        let builder = shopCatalogBuilder
        if let expanded = cachedExpandedCatalog {
            let built = await builder(expanded)
            if itemCatalogSnapshotGeneration == snapshotGeneration {
                cachedShopCatalog = built
                return built
            }
            return await rebuildShopItemsFromMemoryOffMainActor()
        }
        let cacheURL = itemCatalogCacheURL
        let fileData = await itemCatalogCacheWriter.read(from: cacheURL)
        guard let data = fileData else { return [] }
        let decoder = itemCatalogCacheDecoder
        let decoded = await decoder(data)
        guard case .expanded(_, let items, let lookups, _) = decoded else { return [] }
        let built = await builder(items)
        if itemCatalogSnapshotGeneration == snapshotGeneration {
            cachedExpandedCatalog = items
            cachedShopCatalog = built
            itemCatalogLookups = lookups
            return built
        }
        return await rebuildShopItemsFromMemoryOffMainActor()
    }

    private func rebuildShopItemsFromMemoryOffMainActor() async -> [ShopItem] {
        if let cached = cachedShopCatalog { return cached }
        guard let expanded = cachedExpandedCatalog else { return [] }
        let snapshotGeneration = itemCatalogSnapshotGeneration
        let builder = shopCatalogBuilder
        let built = await builder(expanded)
        if itemCatalogSnapshotGeneration == snapshotGeneration {
            cachedShopCatalog = built
        }
        return built
    }

    func cachedShopItems() -> [ShopItem] {
        if let cached = cachedShopCatalog { return cached }
        guard let expanded = cachedExpandedCatalog else { return [] }
        let built = Self.buildShopItems(from: expanded)
        cachedShopCatalog = built
        return built
    }

    nonisolated static func buildShopItems(from cached: [Int: CachedCatalogItem]) -> [ShopItem] {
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

    // MARK: - Lookup & Search

    func itemName(for itemID: Int) -> String {
        itemCatalog[itemID] ?? Self.placeholderItemName(for: itemID)
    }

    static func placeholderItemName(for itemID: Int) -> String {
        "Item #\(itemID)"
    }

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

    func rebuildItemSearchIndex() {
        itemSearchIndex = Self.buildItemSearchIndex(from: itemCatalog)
        itemSearchIndexDirty = false
    }

    // MARK: - Weekly Honors & Medals Catalogs

    var honorsCatalogIsStale: Bool {
        guard !honorsCatalog.isEmpty, let fetchedAt = honorsCatalogFetchedAt else { return true }
        return time.now.timeIntervalSince(fetchedAt) > Self.awardsCatalogMaxAge
    }

    var medalsCatalogIsStale: Bool {
        guard !medalsCatalog.isEmpty, let fetchedAt = medalsCatalogFetchedAt else { return true }
        return time.now.timeIntervalSince(fetchedAt) > Self.awardsCatalogMaxAge
    }

    private func loadHonorsCatalogFromDiskIfNeeded() async {
        if honorsCatalogFetchedAt == nil {
            let stored = defaults.double(forKey: Self.honorsCatalogFetchedAtKey)
            if stored > 0 {
                honorsCatalogFetchedAt = Date(timeIntervalSince1970: stored)
            }
        }
        guard honorsCatalog.isEmpty, let cacheURL = honorsCatalogCacheURL else { return }
        let decoded: [Int: TornHonorDefinition]? = await Self.runDetachedCancellable(priority: .utility) {
            guard let data = try? Data(contentsOf: cacheURL) else { return nil }
            return try? JSONDecoder().decode([Int: TornHonorDefinition].self, from: data)
        }
        if let decoded, !decoded.isEmpty {
            honorsCatalog = decoded
        }
    }

    private func loadMedalsCatalogFromDiskIfNeeded() async {
        if medalsCatalogFetchedAt == nil {
            let stored = defaults.double(forKey: Self.medalsCatalogFetchedAtKey)
            if stored > 0 {
                medalsCatalogFetchedAt = Date(timeIntervalSince1970: stored)
            }
        }
        guard medalsCatalog.isEmpty, let cacheURL = medalsCatalogCacheURL else { return }
        let decoded: [Int: TornMedalDefinition]? = await Self.runDetachedCancellable(priority: .utility) {
            guard let data = try? Data(contentsOf: cacheURL) else { return nil }
            return try? JSONDecoder().decode([Int: TornMedalDefinition].self, from: data)
        }
        if let decoded, !decoded.isEmpty {
            medalsCatalog = decoded
        }
    }

    func honorsCatalogRefreshingIfNeeded() async -> AwardsCatalogRefreshResult<[Int: TornHonorDefinition]> {
        await loadHonorsCatalogFromDiskIfNeeded()
        guard honorsCatalogIsStale else { return .success(honorsCatalog) }
        if let denial = requester.denial("torn.honors") {
            return .denied(denial.userExplanation, honorsCatalog)
        }
        guard honorsCatalogBackoff.allows(at: time.now) else {
            return .failed(honorsCatalog)
        }
        let fetched = await fetchHonorsCatalog()
        return fetched ? .success(honorsCatalog) : .failed(honorsCatalog)
    }

    func medalsCatalogRefreshingIfNeeded() async -> AwardsCatalogRefreshResult<[Int: TornMedalDefinition]> {
        await loadMedalsCatalogFromDiskIfNeeded()
        guard medalsCatalogIsStale else { return .success(medalsCatalog) }
        if let denial = requester.denial("torn.medals") {
            return .denied(denial.userExplanation, medalsCatalog)
        }
        guard medalsCatalogBackoff.allows(at: time.now) else {
            return .failed(medalsCatalog)
        }
        let fetched = await fetchMedalsCatalog()
        return fetched ? .success(medalsCatalog) : .failed(medalsCatalog)
    }

    @discardableResult
    func fetchHonorsCatalog(pageSize: Int = ReferenceCatalogStore.honorsCatalogPageSize) async -> Bool {
        guard !isFetchingHonorsCatalog, !requester.isInFlight("torn.honors") else { return false }
        let effectivePageSize = max(1, min(pageSize, Self.honorsCatalogMaxEntries))
        isFetchingHonorsCatalog = true
        defer { isFetchingHonorsCatalog = false }

        var combined: [Int: TornHonorDefinition] = [:]
        var offset = 0
        var pagesFetched = 0

        while pagesFetched < Self.honorsCatalogMaxPages {
            guard !Task.isCancelled else { return false }
            let query = [
                URLQueryItem(name: "limit", value: String(effectivePageSize)),
                URLQueryItem(name: "offset", value: String(offset)),
                URLQueryItem(name: "sort", value: "ASC"),
            ]
            let result = await requester.fetchDecodable(
                "torn.honors",
                as: TornHonorsCatalogResponse.self,
                query: query
            )
            switch result {
            case .loaded(let response):
                pagesFetched += 1
                let previousCount = combined.count
                for (id, honor) in response.honors {
                    if combined.count < Self.honorsCatalogMaxEntries || combined[id] != nil {
                        combined[id] = honor
                    }
                }
                let pageCount = response.rawCount
                if pageCount == 0
                    || pageCount < effectivePageSize
                    || combined.count == previousCount
                    || combined.count >= Self.honorsCatalogMaxEntries {
                    pagesFetched = Self.honorsCatalogMaxPages
                    break
                }
                offset += pageCount
            case .failed:
                honorsCatalogBackoff.fail(at: time.now)
                return false
            case .nothingToServe, .skipped, .superseded:
                return false
            }
        }

        guard !combined.isEmpty else {
            honorsCatalogBackoff.fail(at: time.now)
            return false
        }

        let parsed = combined
        let cacheURL = honorsCatalogCacheURL
        let wroteFile = await Self.runDetachedCancellable(priority: .utility) { () -> Bool in
            guard let encoded = try? JSONEncoder().encode(parsed) else { return false }
            return Self.writeItemCatalogCache(encoded, to: cacheURL)
        }
        honorsCatalog = parsed
        let now = time.now
        honorsCatalogFetchedAt = now
        if wroteFile {
            defaults.set(now.timeIntervalSince1970, forKey: Self.honorsCatalogFetchedAtKey)
        }
        honorsCatalogBackoff.succeed()
        return true
    }

    @discardableResult
    func fetchMedalsCatalog() async -> Bool {
        guard !requester.isInFlight("torn.medals") else { return false }
        let result = await requester.fetchDecodable("torn.medals", as: TornMedalsCatalogResponse.self)
        switch result {
        case .loaded(let response):
            guard !response.medals.isEmpty else {
                medalsCatalogBackoff.fail(at: time.now)
                return false
            }
            let parsed = response.medals
            let cacheURL = medalsCatalogCacheURL
            let wroteFile = await Self.runDetachedCancellable(priority: .utility) { () -> Bool in
                guard let encoded = try? JSONEncoder().encode(parsed) else { return false }
                return Self.writeItemCatalogCache(encoded, to: cacheURL)
            }
            medalsCatalog = parsed
            let now = time.now
            medalsCatalogFetchedAt = now
            if wroteFile {
                defaults.set(now.timeIntervalSince1970, forKey: Self.medalsCatalogFetchedAtKey)
            }
            medalsCatalogBackoff.succeed()
            return true
        case .failed:
            medalsCatalogBackoff.fail(at: time.now)
            return false
        case .nothingToServe, .skipped, .superseded:
            return false
        }
    }
}

enum AwardsCatalogRefreshResult<Value: Sendable>: Sendable {
    case success(Value)
    case denied(String, Value)
    case failed(Value)
}

// MARK: - Serialized Item Catalog Cache Writer

private struct BuiltItemCatalogFetchPayload: Sendable {
    let parsed: [Int: CachedCatalogItem]
    let encoded: Data?
    let names: [Int: String]
    let lookups: ItemCatalogLookups
    let searchIndex: [ItemSearchIndexEntry]
}

actor ItemCatalogCacheWriter {
    private var lastCommittedGeneration: UInt = 0

    func read(from url: URL?) -> Data? {
        guard !Task.isCancelled, let url else { return nil }
        return try? Data(contentsOf: url)
    }

    func write(_ data: Data, to url: URL?, generation: UInt) -> Bool {
        guard !Task.isCancelled else { return false }
        guard generation > lastCommittedGeneration else { return false }
        let wrote = ReferenceCatalogStore.writeItemCatalogCache(data, to: url)
        lastCommittedGeneration = generation
        return wrote
    }
}

// MARK: - /v2/torn/items Decodable Models

private struct IgnoredDecodable: Decodable {
    init(from decoder: Decoder) throws {}
}

private struct TornCatalogShopRow: Decodable, Sendable {
    let shop: CachedCatalogShop?

    private enum CodingKeys: String, CodingKey {
        case country
        case shop
        case buyPrice = "buy_price"
        case sellPrice = "sell_price"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let country = try? container.decode(String.self, forKey: .country),
              let shopName = try? container.decode(String.self, forKey: .shop) else {
            self.shop = nil
            return
        }
        let buyPrice = try? container.decode(Int.self, forKey: .buyPrice)
        let sellPrice = try? container.decode(Int.self, forKey: .sellPrice)
        self.shop = CachedCatalogShop(
            country: country,
            shop: shopName,
            buyPrice: buyPrice,
            sellPrice: sellPrice
        )
    }
}

private struct TornCatalogItemValue: Decodable, Sendable {
    let marketPrice: Int
    let shops: [CachedCatalogShop]

    private enum CodingKeys: String, CodingKey {
        case marketPrice = "market_price"
        case shops
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.marketPrice = (try? container.decode(Int.self, forKey: .marketPrice)) ?? 0
        var parsedShops: [CachedCatalogShop] = []
        if var shopsContainer = try? container.nestedUnkeyedContainer(forKey: .shops) {
            if let count = shopsContainer.count {
                parsedShops.reserveCapacity(count)
            }
            while !shopsContainer.isAtEnd {
                let beforeIndex = shopsContainer.currentIndex
                if (try? shopsContainer.decodeNil()) == true {
                    continue
                }
                if let row = try? shopsContainer.decode(TornCatalogShopRow.self) {
                    if let shop = row.shop {
                        parsedShops.append(shop)
                    }
                } else {
                    _ = try? shopsContainer.decode(IgnoredDecodable.self)
                }
                if shopsContainer.currentIndex == beforeIndex {
                    break
                }
            }
        }
        self.shops = parsedShops
    }
}

private struct TornCatalogItemRow: Decodable, Sendable {
    let id: Int?
    let item: CachedCatalogItem?

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case type
        case value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let id = try? container.decode(Int.self, forKey: .id),
              let rawName = try? container.decode(String.self, forKey: .name) else {
            self.id = nil
            self.item = nil
            return
        }
        let name = String(
            rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(WatchlistItem.maximumNameLength)
        )
        guard !name.isEmpty else {
            self.id = nil
            self.item = nil
            return
        }
        let value = try? container.decode(TornCatalogItemValue.self, forKey: .value)
        let itemType = (try? container.decode(String.self, forKey: .type))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = id
        self.item = CachedCatalogItem(
            name: name,
            marketPrice: value?.marketPrice ?? 0,
            shops: value?.shops ?? [],
            type: itemType
        )
    }
}

private struct TornItemCatalogResponse: Decodable, Sendable {
    let items: [Int: CachedCatalogItem]

    private enum CodingKeys: String, CodingKey {
        case items
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var arrayContainer: UnkeyedDecodingContainer
        do {
            arrayContainer = try container.nestedUnkeyedContainer(forKey: .items)
        } catch {
            ReferenceCatalogStore.logger.warning("Item catalog: no 'items' array in response")
            throw error
        }

        var result: [Int: CachedCatalogItem] = [:]
        if let count = arrayContainer.count {
            result.reserveCapacity(min(count, ReferenceCatalogStore.itemCatalogMaxEntries))
        }

        while !arrayContainer.isAtEnd {
            guard result.count < ReferenceCatalogStore.itemCatalogMaxEntries else {
                ReferenceCatalogStore.logger.warning(
                    "Item catalog truncated at \(ReferenceCatalogStore.itemCatalogMaxEntries) entries"
                )
                break
            }
            let beforeIndex = arrayContainer.currentIndex
            if (try? arrayContainer.decodeNil()) == true {
                continue
            }
            if let row = try? arrayContainer.decode(TornCatalogItemRow.self) {
                if let id = row.id, let item = row.item {
                    result[id] = item
                }
            } else {
                _ = try? arrayContainer.decode(IgnoredDecodable.self)
            }
            if arrayContainer.currentIndex == beforeIndex {
                break
            }
        }

        guard !result.isEmpty else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: container.codingPath, debugDescription: "Item catalog response contained no valid items")
            )
        }
        self.items = result
    }
}
