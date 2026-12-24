import Foundation
import Observation

/// Manages the opt-in community NPC loot feed (Loot Rangers with YATA fallback),
/// enforces a 60-second refresh cooldown with exponential backoff and 429/Retry-After
/// handling, and preserves the last valid snapshot on transient errors. Strictly off by
/// default so MacTorn sends zero third-party requests until the user opts in via Settings › Modules.
@MainActor @Observable
final class NPCLootStore {
    typealias FetchOrigin = CommunityFeedFetchOrigin
    static let minimumRefreshCooldown = CommunityFeedRefreshPolicy.minimumRefreshCooldown
    /// Exponential backoff steps after consecutive failed refreshes: 2m, 5m, 10m, 30m.
    static let failureBackoffLadder = CommunityFeedRefreshPolicy.failureBackoffLadder

    @ObservationIgnored private let preferences: PreferencesStore
    @ObservationIgnored private let coordinator: CommunityFeedRefreshCoordinator<NPCLootProvider, NPCLootSnapshot>
    @ObservationIgnored var onEnabledChanged: (() -> Void)?

    var onSnapshotUpdated: ((NPCLootSnapshot) -> Void)? {
        get { coordinator.onSnapshotUpdated }
        set { coordinator.onSnapshotUpdated = newValue }
    }

    var fetchTask: Task<Void, Never>? { coordinator.fetchTask }
    var activeFetchOrigin: FetchOrigin? { coordinator.activeFetchOrigin }

    var isEnabled: Bool {
        preferences.npcLootTimersEnabled
    }

    var snapshot: NPCLootSnapshot? { coordinator.snapshot }
    /// Monotonic version bumped whenever `snapshot` updates, enabling O(1) cache invalidation.
    var snapshotVersion: UInt { coordinator.snapshotVersion }
    var isLoading: Bool { coordinator.isLoading }
    var statusNotice: String? { coordinator.statusNotice }
    var lastAttemptAt: Date? { coordinator.lastAttemptAt }
    var nextAllowedAttemptAt: Date? { coordinator.nextAllowedAttemptAt }
    var consecutiveFailures: Int { coordinator.consecutiveFailures }

    init(
        session: NetworkSession = URLSession.shared,
        preferences: PreferencesStore,
        time: TimeSource = SystemTimeSource(),
        providers: [NPCLootProvider] = NPCLootProvider.fallbackOrder
    ) {
        let service = NPCLootService(session: session, providers: providers)
        self.preferences = preferences
        self.coordinator = CommunityFeedRefreshCoordinator(
            time: time,
            providers: providers,
            backoffLadder: Self.failureBackoffLadder,
            messages: CommunityFeedRefreshMessages(
                offlineWithoutSnapshot: "No internet connection. Reconnect to load NPC loot timers.",
                offlineWithSnapshot: "No internet connection. Showing the last valid loot timers.",
                cachedSnapshotSuffix: "Showing the last valid timers."
            ),
            isEnabled: { preferences.npcLootTimersEnabled },
            fetch: { now, skipped in
                await service.fetchLatest(now: now, skipping: skipped)
            }
        )
    }

    convenience init(
        session: NetworkSession = URLSession.shared,
        defaults: UserDefaults = .standard,
        time: TimeSource = SystemTimeSource(),
        providers: [NPCLootProvider] = NPCLootProvider.fallbackOrder
    ) {
        self.init(
            session: session,
            preferences: PreferencesStore(defaults: defaults),
            time: time,
            providers: providers
        )
    }

    /// Enables or disables community NPC loot feed fetching. Disabling immediately cancels
    /// any in-flight request and suppresses further third-party calls.
    func setEnabled(_ enabled: Bool) {
        guard preferences.npcLootTimersEnabled != enabled else { return }
        preferences.npcLootTimersEnabled = enabled
        if !enabled {
            coordinator.cancel(clearStatusNotice: true)
        }
        onEnabledChanged?()
    }

    /// Absolute date at which manual or automatic refresh becomes allowed again,
    /// derived from observable attempt timestamps without reading `@ObservationIgnored` `time`.
    var refreshGateDate: Date? {
        coordinator.refreshGateDate
    }

    var canRefreshNow: Bool {
        coordinator.canRefreshNow
    }

    func canRefresh(at now: Date) -> Bool {
        coordinator.canRefresh(at: now)
    }

    func secondsUntilNextRefresh(at now: Date? = nil) -> Int {
        coordinator.secondsUntilNextRefresh(at: now)
    }

    /// Refreshes NPC loot data if enabled, connected, idle, and past the cooldown/backoff window.
    func refreshIfDue(isConnected: Bool, origin: FetchOrigin = .foreground) async {
        await coordinator.refreshIfDue(isConnected: isConnected, origin: origin)
    }

    /// Triggered by the user's manual refresh button; respects opt-in and cooldown/backoff.
    func refreshManually(isConnected: Bool) {
        coordinator.refreshManually(isConnected: isConnected)
    }

    /// Cancels an in-flight fetch only if it was started by background alert polling,
    /// leaving foreground Attacks-tab loads and manual refreshes untouched.
    func cancelBackgroundPollingFetch() {
        coordinator.cancelBackgroundPollingFetch()
    }

    func cancel() {
        coordinator.cancel()
    }

    /// Injects a snapshot directly in unit tests without hitting the network.
    func adoptSnapshotForTesting(_ newSnapshot: NPCLootSnapshot?) {
        coordinator.adoptSnapshotForTesting(newSnapshot)
    }
}
