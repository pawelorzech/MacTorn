import Foundation

/// Outcome of decoding a single optional persisted JSON blob off `@MainActor`.
enum PersistedValueDecodeResult<Value: Sendable>: Sendable {
    case missing
    case decoded(Value)
    case unreadable
}

/// Raw `Data` snapshot of all 12 persisted `UserDefaults` JSON blobs read in O(1) on `@MainActor`
/// before handing decoding off to a single detached background task.
struct StartupHydrationSnapshot: Sendable {
    let watchlistData: Data?
    let forumWatchedThreadsData: Data?
    let forumWatchConfigData: Data?
    let stakeoutTargetsData: Data?
    let stakeoutConfigData: Data?
    let appFeedbackStateData: Data?
    let stocksMetadataCacheData: Data?
    let alertPreferencesData: Data?
    let notificationRulesData: Data?
    let travelNotificationSettingsData: Data?
    let foreignStockWatchRulesData: Data?
    let quickLinksData: Data?

    init(defaults: UserDefaults) {
        self.watchlistData = defaults.data(forKey: "watchlist")
        self.forumWatchedThreadsData = defaults.data(forKey: "forumWatchedThreads")
        self.forumWatchConfigData = defaults.data(forKey: "forumWatchConfig")
        self.stakeoutTargetsData = defaults.data(forKey: "stakeoutTargets")
        self.stakeoutConfigData = defaults.data(forKey: "stakeoutConfig")
        self.appFeedbackStateData = defaults.data(forKey: "appFeedbackState")
        self.stocksMetadataCacheData = defaults.data(forKey: "stocksMetadataCache")
        self.alertPreferencesData = defaults.data(forKey: NotificationSettingsStore.alertPreferencesKey)
        self.notificationRulesData = defaults.data(forKey: "notificationRules")
        self.travelNotificationSettingsData = defaults.data(forKey: "travelNotificationSettings")
        self.foreignStockWatchRulesData = defaults.data(forKey: StoredPreference.foreignStockWatchRules)
        self.quickLinksData = defaults.data(forKey: QuickLinks.storageKey)
    }

    var hasAnyData: Bool {
        watchlistData != nil
            || forumWatchedThreadsData != nil
            || forumWatchConfigData != nil
            || stakeoutTargetsData != nil
            || stakeoutConfigData != nil
            || appFeedbackStateData != nil
            || stocksMetadataCacheData != nil
            || alertPreferencesData != nil
            || notificationRulesData != nil
            || travelNotificationSettingsData != nil
            || foreignStockWatchRulesData != nil
            || quickLinksData != nil
    }
}

/// Decoded output of all 12 persisted `UserDefaults` JSON blobs produced off `@MainActor`.
struct StartupHydrationPayload: Sendable {
    let watchlist: PersistedListDecodeResult<WatchlistItem>
    let forumWatchedThreads: PersistedListDecodeResult<WatchedThread>
    let forumWatchConfig: PersistedValueDecodeResult<ForumWatchConfig>
    let stakeoutTargets: PersistedListDecodeResult<StakeoutTarget>
    let stakeoutConfig: PersistedValueDecodeResult<StakeoutConfig>
    let appFeedbackState: PersistedValueDecodeResult<AppFeedbackState>
    let stocksMetadataCache: PersistedValueDecodeResult<[Int: StockMetadata]>
    let alertPreferences: PersistedValueDecodeResult<AlertPreferences>
    let notificationRules: PersistedValueDecodeResult<[NotificationRule]>
    let travelNotificationSettings: PersistedValueDecodeResult<[TravelNotificationSetting]>
    let foreignStockWatchRules: PersistedListDecodeResult<ForeignStockWatchRule>
    let quickLinks: PersistedValueDecodeResult<[KeyboardShortcut]>
}

/// Decodes all 12 startup `UserDefaults` JSON blobs in a single `Task.detached` call off `@MainActor`,
/// preserving every corruption, lossy-decoding, clamping, and capping contract.
enum StartupHydrationCoordinator {
    static func decodeOffMainActor(_ snapshot: StartupHydrationSnapshot) async -> StartupHydrationPayload {
        await Task.detached(priority: .userInitiated) {
            decodeSynchronously(snapshot)
        }.value
    }

    static func decodeSynchronously(_ snapshot: StartupHydrationSnapshot) -> StartupHydrationPayload {
        let decoder = JSONDecoder()

        let watchlist = PersistedList<WatchlistItem>.decode(from: snapshot.watchlistData)
        let forumWatchedThreads = PersistedList<WatchedThread>.decode(from: snapshot.forumWatchedThreadsData)

        let forumWatchConfig: PersistedValueDecodeResult<ForumWatchConfig> = decodeValue(
            ForumWatchConfig.self,
            from: snapshot.forumWatchConfigData,
            using: decoder
        ).map { config in
            var normalized = config
            if !ForumWatchConfig.pollingIntervals.contains(normalized.pollingIntervalSeconds) {
                normalized.pollingIntervalSeconds = ForumWatchConfig.defaultPollingInterval
            }
            return normalized
        }

        let rawStakeoutTargets = PersistedList<StakeoutTarget>.decode(from: snapshot.stakeoutTargetsData)
        let stakeoutTargets: PersistedListDecodeResult<StakeoutTarget>
        switch rawStakeoutTargets {
        case .missing:
            stakeoutTargets = .missing
        case .unreadable(let data):
            stakeoutTargets = .unreadable(data)
        case .decoded(let saved):
            stakeoutTargets = .decoded(Array(saved.prefix(StakeoutConfig.maxTargets)))
        }

        let stakeoutConfig = decodeValue(StakeoutConfig.self, from: snapshot.stakeoutConfigData, using: decoder)
        let appFeedbackState = decodeValue(AppFeedbackState.self, from: snapshot.appFeedbackStateData, using: decoder)
        let stocksMetadataCache = decodeValue([Int: StockMetadata].self, from: snapshot.stocksMetadataCacheData, using: decoder)
        let alertPreferences = decodeValue(AlertPreferences.self, from: snapshot.alertPreferencesData, using: decoder)
        let notificationRules = decodeValue([NotificationRule].self, from: snapshot.notificationRulesData, using: decoder)
        let travelNotificationSettings = decodeValue([TravelNotificationSetting].self, from: snapshot.travelNotificationSettingsData, using: decoder)

        let foreignStockWatchRules: PersistedListDecodeResult<ForeignStockWatchRule>
        if let data = snapshot.foreignStockWatchRulesData {
            if let saved = ForeignStockWatchRule.decodeLossyList(from: data) {
                foreignStockWatchRules = .decoded(saved)
            } else {
                foreignStockWatchRules = .unreadable(data)
            }
        } else {
            foreignStockWatchRules = .missing
        }

        let quickLinks = decodeValue([KeyboardShortcut].self, from: snapshot.quickLinksData, using: decoder)

        return StartupHydrationPayload(
            watchlist: watchlist,
            forumWatchedThreads: forumWatchedThreads,
            forumWatchConfig: forumWatchConfig,
            stakeoutTargets: stakeoutTargets,
            stakeoutConfig: stakeoutConfig,
            appFeedbackState: appFeedbackState,
            stocksMetadataCache: stocksMetadataCache,
            alertPreferences: alertPreferences,
            notificationRules: notificationRules,
            travelNotificationSettings: travelNotificationSettings,
            foreignStockWatchRules: foreignStockWatchRules,
            quickLinks: quickLinks
        )
    }

    private static func decodeValue<Value: Decodable & Sendable>(
        _ type: Value.Type,
        from data: Data?,
        using decoder: JSONDecoder
    ) -> PersistedValueDecodeResult<Value> {
        guard let data else { return .missing }
        guard let decoded = try? decoder.decode(Value.self, from: data) else {
            return .unreadable
        }
        return .decoded(decoded)
    }
}

private extension PersistedValueDecodeResult {
    func map(_ transform: (Value) -> Value) -> PersistedValueDecodeResult<Value> {
        switch self {
        case .missing: return .missing
        case .unreadable: return .unreadable
        case .decoded(let value): return .decoded(transform(value))
        }
    }
}
