import Foundation
import Observation

struct ForumThreadSnapshot: Equatable {
    let title: String
    let postCount: Int
}

struct ForumNewPosts: Equatable {
    let threadID: Int
    let title: String
    let count: Int
}

/// One thread in a forum category listing. Only what the new-thread alert needs.
struct ForumCategoryThread: Equatable, Identifiable, Sendable {
    let id: Int
    let title: String
}

/// Owns forum-watch state, config, persistence and response decoding. Poll timers,
/// bounded fan-out, account cancellation, budgets and notifications stay in AppState.
@MainActor
@Observable
final class ForumWatchService: AccountResettable {
    var threads: [WatchedThread] = [] {
        didSet {
            if !isApplyingHydration {
                threadsHydrationGeneration &+= 1
            }
        }
    }
    var config = ForumWatchConfig() {
        didSet {
            if !isApplyingHydration {
                configHydrationGeneration &+= 1
            }
            guard config != oldValue else { return }
            onConfigChanged()
        }
    }
    var categoryLastChecked: Date?
    var categoryError: String?
    var isCheckingCategory: Bool = false

    /// AppState re-times the forum poll through this when the cadence changes.
    @ObservationIgnored var onConfigChanged: () -> Void = {}
    @ObservationIgnored private(set) var threadsHydrationGeneration: UInt = 0
    @ObservationIgnored private(set) var configHydrationGeneration: UInt = 0
    @ObservationIgnored private var isApplyingHydration = false
    @ObservationIgnored private var categoryCheckToken: UUID?

    var activeCategoryID: Int? {
        guard config.factionForumAutoMonitor,
              let categoryID = config.factionForumCategoryId,
              categoryID > 0 else {
            return nil
        }
        return categoryID
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    @ObservationIgnored private var storedThreads = PersistedList<WatchedThread>(key: "forumWatchedThreads")
    @ObservationIgnored private var threadsDirty = false
    @ObservationIgnored private var lastPersistedConfig: ForumWatchConfig?
    @ObservationIgnored private let configEncoder = JSONEncoder()
    private static let configKey = "forumWatchConfig"

    func load() {
        if let saved = storedThreads.load(from: defaults) { threads = saved }
        threadsDirty = false
        if let decoded = defaults.decoded(ForumWatchConfig.self, forKey: Self.configKey) {
            config = decoded
            if !ForumWatchConfig.pollingIntervals.contains(config.pollingIntervalSeconds) {
                config.pollingIntervalSeconds = ForumWatchConfig.defaultPollingInterval
                lastPersistedConfig = nil
            } else {
                lastPersistedConfig = decoded
            }
        } else {
            lastPersistedConfig = nil
        }
    }

    func applyHydratedThreads(
        _ result: PersistedListDecodeResult<WatchedThread>,
        expectedGeneration: UInt
    ) {
        guard threadsHydrationGeneration == expectedGeneration else { return }
        isApplyingHydration = true
        defer { isApplyingHydration = false }
        if let saved = storedThreads.applyDecoded(result, to: defaults) {
            threads = saved
        }
        threadsDirty = false
    }

    func applyHydratedConfig(
        _ result: PersistedValueDecodeResult<ForumWatchConfig>,
        expectedGeneration: UInt
    ) {
        guard configHydrationGeneration == expectedGeneration else { return }
        guard case .decoded(var decoded) = result else { return }
        let clamped: Bool
        if !ForumWatchConfig.pollingIntervals.contains(decoded.pollingIntervalSeconds) {
            decoded.pollingIntervalSeconds = ForumWatchConfig.defaultPollingInterval
            clamped = true
        } else {
            clamped = false
        }
        isApplyingHydration = true
        defer { isApplyingHydration = false }
        config = decoded
        lastPersistedConfig = clamped ? nil : decoded
    }

    func save() {
        saveThreads()
        saveConfig()
    }

    func saveThreads() {
        storedThreads.save(threads, to: defaults)
        threadsDirty = false
    }

    func saveThreadsIfDirty() {
        guard threadsDirty else { return }
        saveThreads()
    }

    func saveConfig() {
        guard lastPersistedConfig != config else { return }
        // The config is a small, always-regenerable preference, so it needs no unreadable-blob guard.
        if let data = try? configEncoder.encode(config) {
            defaults.set(data, forKey: Self.configKey)
            lastPersistedConfig = config
        }
    }

    struct BackupState {
        let threads: [WatchedThread]
        let config: ForumWatchConfig
        let threadsDirty: Bool
        let lastPersistedConfig: ForumWatchConfig?
        let persistedThreads: PersistedList<WatchedThread>.BackupState
        let configEntry: UserDefaultsBackupEntry
    }

    func captureBackupState() -> BackupState {
        BackupState(
            threads: threads,
            config: config,
            threadsDirty: threadsDirty,
            lastPersistedConfig: lastPersistedConfig,
            persistedThreads: storedThreads.captureBackupState(from: defaults),
            configEntry: defaults.captureBackupEntry(forKey: Self.configKey)
        )
    }

    @discardableResult
    func applyPreEncodedAll(
        threads newThreads: [WatchedThread],
        threadsData: Data,
        config validatedConfig: ForumWatchConfig,
        configData: Data
    ) -> Bool {
        allowPersistenceAfterUserEdit()
        threads = newThreads
        config = validatedConfig
        let savedThreads = storedThreads.writePreEncoded(threadsData, elements: newThreads, to: defaults)
        threadsDirty = false
        defaults.set(configData, forKey: Self.configKey)
        lastPersistedConfig = validatedConfig
        return savedThreads && UserDefaults.backupValuesEqual(defaults.object(forKey: Self.configKey), configData)
    }

    @discardableResult
    func restoreBackupState(_ state: BackupState) -> Bool {
        isApplyingHydration = true
        threads = state.threads
        config = state.config
        isApplyingHydration = false
        threadsDirty = state.threadsDirty
        lastPersistedConfig = state.lastPersistedConfig
        let restoredThreads = storedThreads.restoreBackupState(state.persistedThreads, to: defaults)
        let restoredConfig = defaults.restoreBackupEntry(state.configEntry)
        return restoredThreads && restoredConfig
    }

    @discardableResult
    func replaceAll(threads newThreads: [WatchedThread], config newConfig: ForumWatchConfig) -> Bool {
        var validatedConfig = newConfig
        if !ForumWatchConfig.pollingIntervals.contains(validatedConfig.pollingIntervalSeconds) {
            validatedConfig.pollingIntervalSeconds = ForumWatchConfig.defaultPollingInterval
        }
        guard let threadsData = try? JSONEncoder().encode(newThreads),
              let configData = try? configEncoder.encode(validatedConfig) else {
            return false
        }
        return applyPreEncodedAll(
            threads: newThreads,
            threadsData: threadsData,
            config: validatedConfig,
            configData: configData
        )
    }

    private func allowPersistenceAfterUserEdit() {
        threadsHydrationGeneration &+= 1
        storedThreads.userEdited()
    }

    func setPollingInterval(_ seconds: Int) {
        config.pollingIntervalSeconds = seconds
        saveConfig()
    }

    /// Turning the watch off forgets which threads it had seen, so switching it back on
    /// seeds again rather than announcing everything posted meanwhile.
    func setCategoryMonitoring(_ enabled: Bool) {
        let changed = config.factionForumAutoMonitor != enabled
        config.factionForumAutoMonitor = enabled
        if !enabled {
            config.forgetSeenThreads()
            clearCategoryStatus()
        } else if changed {
            clearCategoryStatus()
        }
        saveConfig()
    }

    enum CategoryCommitResult: Equatable, Sendable {
        case saved(Int)
        case cleared
        case invalid(String)
    }

    static let invalidCategoryMessage = "Enter a positive category ID or Torn forum URL containing f=<id>."

    /// A different category is a different set of threads; the old seen-ids would mark
    /// every thread in the new one as already known.
    func setCategory(_ categoryID: Int?) {
        guard categoryID != config.factionForumCategoryId else { return }
        config.factionForumCategoryId = categoryID
        config.forgetSeenThreads()
        clearCategoryStatus()
        saveConfig()
    }

    func resetForAccountChange() {
        clearCategoryStatus()
    }

    func clearCategoryStatus() {
        categoryLastChecked = nil
        categoryError = nil
        categoryCheckToken = nil
        isCheckingCategory = false
    }

    func beginCategoryCheck(for categoryID: Int) -> UUID? {
        guard categoryID == activeCategoryID else { return nil }
        let token = UUID()
        categoryCheckToken = token
        isCheckingCategory = true
        return token
    }

    func isCurrentCategoryCheck(_ token: UUID) -> Bool {
        categoryCheckToken == token
    }

    func endCategoryCheck(_ token: UUID) {
        guard categoryCheckToken == token else { return }
        categoryCheckToken = nil
        isCheckingCategory = false
    }

    func setCategoryError(_ error: String, for categoryID: Int) {
        guard categoryID == config.factionForumCategoryId else { return }
        categoryError = error
    }

    /// Returns true when the edited draft differs from the stored `factionForumCategoryId`.
    /// An empty draft matches `nil`; any non-empty unparseable draft differs so explicit
    /// commit stays enabled and surfaces inline validation.
    func hasUnsavedCategoryInput(_ input: String) -> Bool {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedID = config.factionForumCategoryId
        if trimmed.isEmpty {
            return storedID != nil
        }
        guard let parsed = parseCategoryInput(trimmed) else {
            return true
        }
        return parsed != storedID
    }

    /// Validates and persists a category draft on explicit commit.
    /// Empty input clears the watched category; invalid input leaves config untouched.
    @discardableResult
    func commitCategoryInput(_ input: String) -> CategoryCommitResult {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            setCategory(nil)
            return .cleared
        }
        guard let parsed = parseCategoryInput(trimmed) else {
            return .invalid(Self.invalidCategoryMessage)
        }
        setCategory(parsed)
        return .saved(parsed)
    }

    func parseThreadInput(_ input: String) -> Int? {
        func valid(_ id: Int?) -> Int? {
            guard let id, id > 0 else { return nil }
            return id
        }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = Int(trimmed) {
            return valid(id)
        }
        guard let range = trimmed.range(
            of: #"[?&#]t=(\d+)"#,
            options: .regularExpression
        ) else {
            return nil
        }
        let match = trimmed[range]
        return valid(Int(match.drop(while: { !$0.isNumber })))
    }

    /// Parses a Torn forum category ID from either a raw positive integer or a pasted
    /// forum URL containing `f=<id>` (for example `torn.com/forums.php#/p=forums&f=4`).
    func parseCategoryInput(_ input: String) -> Int? {
        func valid(_ id: Int?) -> Int? {
            guard let id, id > 0 else { return nil }
            return id
        }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = Int(trimmed) {
            return valid(id)
        }
        guard let range = trimmed.range(
            of: #"[?&#/]f=(\d+)"#,
            options: .regularExpression
        ) else {
            return nil
        }
        let match = trimmed[range]
        return valid(Int(match.drop(while: { !$0.isNumber })))
    }

    func add(input: String) -> Int? {
        guard let threadID = parseThreadInput(input),
              !threads.contains(where: { $0.id == threadID }) else {
            return nil
        }
        threads.append(
            WatchedThread(
                id: threadID,
                title: "Loading...",
                lastKnownPostCount: 0
            )
        )
        allowPersistenceAfterUserEdit()
        saveThreads()
        return threadID
    }

    func remove(threadID: Int) {
        let before = threads.count
        threads.removeAll { $0.id == threadID }
        guard threads.count != before else { return }
        allowPersistenceAfterUserEdit()
        saveThreads()
    }

    func restore(_ thread: WatchedThread, at originalIndex: Int) -> Bool {
        guard threads.reinsert(thread, at: originalIndex) else { return false }
        allowPersistenceAfterUserEdit()
        saveThreads()
        return true
    }

    func toggleNotifications(threadID: Int) {
        guard let index = threads.firstIndex(where: { $0.id == threadID }) else { return }
        threads[index].notificationsEnabled.toggle()
        allowPersistenceAfterUserEdit()
        saveThreads()
    }

    func markAsRead(threadID: Int) {
        guard let index = threads.firstIndex(where: { $0.id == threadID }) else { return }
        threads[index].error = nil
        saveThreads()
    }

    func apply(_ snapshot: ForumThreadSnapshot, to threadID: Int) -> ForumNewPosts? {
        guard let index = threads.firstIndex(where: { $0.id == threadID }) else { return nil }
        let previous = threads[index]
        let previousCount = previous.lastKnownPostCount

        let isFirstCheck = previous.lastChecked == nil
        let durableFieldsChanged =
            previous.title != snapshot.title ||
            previous.lastKnownPostCount != snapshot.postCount ||
            previous.error != nil

        threads[index].title = snapshot.title
        threads[index].lastChecked = Date()
        threads[index].error = nil
        threads[index].lastKnownPostCount = snapshot.postCount

        if isFirstCheck || durableFieldsChanged {
            threadsDirty = true
        }

        guard previousCount > 0,
              snapshot.postCount > previousCount,
              threads[index].notificationsEnabled else {
            return nil
        }
        return ForumNewPosts(
            threadID: threadID,
            title: snapshot.title,
            count: snapshot.postCount - previousCount
        )
    }

    func setError(_ error: String, for threadID: Int) {
        guard let index = threads.firstIndex(where: { $0.id == threadID }) else { return }
        var changed = false
        if threads[index].error != error {
            threads[index].error = error
            changed = true
        }
        if threads[index].lastChecked == nil, threads[index].title == "Loading..." {
            threads[index].title = "Thread #\(threadID)"
            changed = true
        }
        if changed {
            threadsDirty = true
        }
    }

    /// Diffs a category listing against the ids already seen and returns only what is
    /// genuinely new.
    ///
    /// The first listing is *seeded*, never announced. The seen list starts empty, so
    /// treating "not in the list" as "new" on the first read would greet anyone switching
    /// the feature on with a page of notifications about conversations that have been
    /// there for months.
    func applyCategory(
        _ threads: [ForumCategoryThread],
        for categoryID: Int,
        checkedAt: Date = Date()
    ) -> [ForumCategoryThread] {
        // A listing that was in flight when the user changed the category describes a
        // category nobody is watching any more. Writing its ids under the new category's
        // seed would make the next poll treat a whole page of old threads as new.
        guard categoryID == config.factionForumCategoryId else { return [] }

        categoryLastChecked = checkedAt
        categoryError = nil

        // Seeded ids belong to one category. Pointing the watch somewhere else starts over
        // rather than diffing against a category the user has left.
        let wasSeeded = config.hasSeededFactionThreads && config.seededCategoryId == categoryID
        let alreadySeen = wasSeeded ? Set(config.seenFactionThreadIds) : []
        let fresh = threads.filter { !alreadySeen.contains($0.id) }

        defer {
            // Union, most-recently-seen first. The listing is one capped page, so replacing
            // the set here would forget every thread below the cut and re-announce it the
            // next time a reply bumped it back up.
            var seen = threads.map(\.id)
            var known = Set(seen)
            for id in config.seenFactionThreadIds where !known.contains(id) {
                seen.append(id)
                known.insert(id)
            }
            let updatedSeen = Array(seen.prefix(ForumWatchConfig.maximumSeenThreadIds))
            let changed =
                config.seenFactionThreadIds != updatedSeen ||
                config.seededCategoryId != categoryID ||
                !config.hasSeededFactionThreads
            if changed {
                config.seenFactionThreadIds = updatedSeen
                config.seededCategoryId = categoryID
                config.hasSeededFactionThreads = true
                saveConfig()
            }
        }
        guard wasSeeded else { return [] }
        return fresh
    }

    nonisolated static func decodeCategoryThreads(_ data: Data, _ json: [String: Any]) -> [ForumCategoryThread]? {
        guard let rows = json["threads"] as? [[String: Any]] else {
            return nil
        }
        // A row without an id cannot be tracked, and one without a title cannot be announced; skip those
        // rather than failing the whole listing over one bad row. The rows read are capped too: `limit=20`
        // is only a request parameter a remote server need not honour, and a listing longer than
        // `maximumSeenThreadIds` would make every poll evict the tail and re-announce it on the next.
        let threads: [ForumCategoryThread] = rows.prefix(ForumWatchService.maximumThreadsPerListing).compactMap { row in
            guard let id = row["id"] as? Int else { return nil }
            return ForumCategoryThread(id: id,
                                       title: ForumWatchService.boundedTitle(row["title"]) ?? "Untitled thread")
        }
        return threads
    }

    /// Most rows MacTorn will accept from one category listing.
    ///
    /// Generous against the 20 rows the request asks for, and far below
    /// `ForumWatchConfig.maximumSeenThreadIds` so the seen list can always hold several
    /// pages. That gap is what stops eviction and the page from oscillating.
    nonisolated static let maximumThreadsPerListing = 100

    /// A forum title, trimmed and length-capped, or nil when there is nothing usable.
    ///
    /// Titles are server text encoded into the persisted `forumWatchedThreads` blob. Without a cap a
    /// hostile or MITM'd response could write unbounded text there, and because the unreadable-blob guard in `PersistedList`
    /// stops an undecodable blob from being overwritten, the bloat would stick. Same rule as the item
    /// catalog and typed watchlist names.
    nonisolated static func boundedTitle(_ raw: Any?) -> String? {
        guard let text = raw as? String else { return nil }
        let cleaned = String(
            text.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(WatchlistItem.maximumNameLength)
        )
        return cleaned.isEmpty ? nil : cleaned
    }

    nonisolated static func decodeThread(_ data: Data, _ json: [String: Any]) -> ForumThreadSnapshot? {
        let thread = json["thread"] as? [String: Any] ?? json
        // The post count is the whole point of this call, so a response without a usable one is malformed,
        // not a success with `postCount: 0`: a stored zero would make `apply`'s `previousCount > 0` guard
        // swallow the next real increase.
        let postCount: Int
        if let count = thread["posts"] as? Int {
            postCount = count
        } else if let text = thread["posts"] as? String, let count = Int(text) {
            postCount = count   // tolerate a stringified number
        } else {
            return nil
        }
        // Likewise, never overwrite a good title with a placeholder.
        let title = ForumWatchService.boundedTitle(thread["title"])
        return ForumThreadSnapshot(
                title: title ?? "Unknown",
                postCount: postCount
        )
    }
}
