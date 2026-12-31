import Foundation

// Alert de-duplication: an alert fires exactly once per distinct occurrence of an event. State is
// persisted so it survives a restart (relaunching mid-danger-window must not re-alert), yet it
// re-arms once the situation clears so a genuinely new event alerts again. Two primitives:
//
//  - `shouldFireOnEdge(_:active:seedOnFirstSight:)`: a rising-edge latch. True the first time
//    `active` becomes true, then false until `active` returns to false. Used for the chain danger
//    window, bar thresholds, cooldown-ready alerts and hospital/jail release.
//
//    `seedOnFirstSight` makes those survive a relaunch. The latch persists its cleared state, so
//    "never observed" and "observed, inactive" are distinguishable: the first ever observation of a
//    key records the state and stays silent, whatever it is, while every later observation is a real
//    edge, even when the transition happened while the app was closed. Without seeding, a fresh
//    install showing three ready cooldowns would open with three banners; without persistence, a
//    cooldown that expires between launches is silently swallowed.
//
//    Every latch also records when it was observed, and an observation older than `stalenessWindow`
//    counts as a first sight. Otherwise the latch cannot tell an edge from thirty seconds ago from
//    one from three weeks ago, and the first poll after a holiday produces a banner storm. The
//    window is generous so an edge that fell across a restart or a lunch break is still news.
//
//  - `shouldFireOnce(_:epoch:)`: fires once per distinct `epoch` value for a key. Used for
//    per-instance events keyed by a stable identity: OC ready (OC id), landing (destination +
//    arrival time), forum new posts (last post id), price alert (item id + crossed threshold),
//    bounty (bounty id).
//
// Both stores are bounded: their keys embed unbounded identities and nothing deletes a stale one.
// Eviction is least-recently-touched, and every call for a key refreshes its recency (even one
// answering "already alerted"), so an entry still re-checked on each poll can never age out from
// under a live dedup and re-notify.
@MainActor
final class NotificationCoordinator {
    /// Rows kept per persisted dedup store. Far above any plausible working set (a
    /// handful of latches plus the bounties and market items currently in play), far
    /// below anything that would make the store a memory or disk concern.
    static let maxTrackedKeys = 256

    /// Floor for `stalenessWindow`. An hour comfortably covers a relaunch, a reboot or a lunch break
    /// while being far short of "I was away".
    static let minimumStalenessWindow: TimeInterval = 60 * 60

    /// Window for `cooldown.ready.*` edges. Running→ready is one-way and stays true, so it is still worth
    /// announcing after a workday-sized quit: drug and booster cooldowns routinely run 3-5 h, which the
    /// one-hour floor would swallow. A day still keeps a holiday quiet.
    static let cooldownStalenessWindow: TimeInterval = 24 * 60 * 60

    /// Fraction of `stalenessWindow(for:)` after which an unchanged latch refreshes its
    /// persisted timestamp so an app restart never mistakes an actively polled latch for stale.
    static let heartbeatWindowFraction: Double = 0.25

    private let defaults: UserDefaults
    private let time: TimeSource
    static let latchesStoreID = "notifications.latched.v2"
    static let epochsStoreID = "notifications.epochs.v2"
    /// Legacy uncapped stores in a different encoding; dropped on first launch. Worst case is one alert
    /// suppressed or repeated on the upgrade poll.
    private static let retiredStoreIDs = ["notifications.latched.v1", "notifications.epochs.v1"]

    private static let latchedValue = "1"
    private static let clearedValue = "0"

    /// Poll cadence in seconds, mirrored from `AppState.refreshInterval`. Only feeds
    /// `stalenessWindow`; nothing here schedules anything.
    var refreshInterval: TimeInterval = 30

    /// How old a recorded observation may be and still count as "the previous state" rather than "no
    /// state at all". `max(1 h, 4 × refreshInterval)`: the floor keeps restart- and break-sized gaps
    /// alerting, and the multiple keeps the window a few polls wide if the cadence is ever slowed.
    var stalenessWindow: TimeInterval {
        max(Self.minimumStalenessWindow, 4 * refreshInterval)
    }

    /// Per-category window. Cooldown and City Bank readiness get the long one; status releases and
    /// bar thresholds really are stale news after a long gap, so they keep the default.
    func stalenessWindow(for key: String) -> TimeInterval {
        AlertKey.isCooldown(key) || key == AlertKey.cityBankReady
            ? max(Self.cooldownStalenessWindow, stalenessWindow)
            : stalenessWindow
    }

    /// Elapsed time since the last persisted write after which an unchanged latch
    /// refreshes its on-disk timestamp.
    func heartbeatWindow(for key: String) -> TimeInterval {
        stalenessWindow(for: key) * Self.heartbeatWindowFraction
    }

    /// Last observed `active` state per edge key, with the instant it was observed.
    /// Presence means "observed at least once" and the instant means "recently enough to
    /// still be the previous state" — both distinctions feed `seedOnFirstSight`.
    private var latches: BoundedRecencyStore
    /// Last epoch value alerted for each key.
    private var epochs: BoundedRecencyStore

    /// Persistence batching. `checkNotifications` evaluates ~9 predicates per poll, each of which would
    /// otherwise encode and write the whole store; the batch defers the writes and flushes once. Direct
    /// predicate calls persist eagerly.
    private var batchDepth = 0
    private var latchesDirty = false
    private var epochsDirty = false

    func batched<T>(_ body: () -> T) -> T {
        batchDepth += 1
        defer {
            batchDepth -= 1
            if batchDepth == 0 { flush() }
        }
        return body()
    }

    private func flush() {
        if latchesDirty {
            latchesDirty = false
            persistLatches()
        }
        if epochsDirty {
            epochsDirty = false
            persistEpochs()
        }
    }

    init(defaults: UserDefaults = .standard, time: TimeSource = SystemTimeSource()) {
        self.defaults = defaults
        self.time = time
        self.latches = BoundedRecencyStore(
            encoded: defaults.stringArray(forKey: Self.latchesStoreID) ?? [],
            capacity: Self.maxTrackedKeys
        )
        self.epochs = BoundedRecencyStore(
            encoded: defaults.stringArray(forKey: Self.epochsStoreID) ?? [],
            capacity: Self.maxTrackedKeys
        )
        for retired in Self.retiredStoreIDs { defaults.removeObject(forKey: retired) }
    }

    /// Rising-edge latch. Fires (returns true) exactly once when `active` transitions
    /// from false to true, then stays silent until `active` returns to false.
    ///
    /// - Parameter seedOnFirstSight: when true, the very first observation of `key`
    ///   records the state and returns false whatever it is. Use it for any alert whose
    ///   "active" condition can legitimately already hold at launch. An observation older
    ///   than `stalenessWindow` counts as a first sight too — a transition nobody saw for
    ///   three weeks is not news, and announcing it is the storm this flag prevents.
    @discardableResult
    func shouldFireOnEdge(_ key: String, active: Bool, seedOnFirstSight: Bool = false) -> Bool {
        let now = time.now
        let observed = latches.entry(for: key)
        // A row with no usable timestamp is a pre-timestamp row written by an older
        // build: its age is unknown, so it is treated as stale rather than trusted.
        let firstSight = observed.map { isStale($0.observedAt, now: now, window: stalenessWindow(for: key)) } ?? true
        let wasActive = !firstSight && observed?.value == Self.latchedValue
        let fire = active && !wasActive && !(firstSight && seedOnFirstSight)
        let result = latches.record(key, as: active ? Self.latchedValue : Self.clearedValue, at: now)
        if shouldPersistLatch(result, for: key, now: now) {
            latchesDirty = true
            if batchDepth == 0 { flush() }
        }
        return fire
    }

    /// Persisted count-increase check. Returns the positive delta (`current - previous`) when
    /// `current` exceeds the persisted baseline, or `nil` otherwise.
    ///
    /// Always records `current` (clamped to `>= 0`) with the current observation instant so
    /// subsequent decreases re-arm alerts and continuous polling keeps the baseline fresh.
    ///
    /// - Parameter seedOnFirstSight: when true, a first-ever observation, a stale observation
    ///   (older than `stalenessWindow(for:)`), or a non-integer/negative persisted value seeds
    ///   the baseline silently and returns `nil`.
    @discardableResult
    func countIncrease(for key: String, current: Int, seedOnFirstSight: Bool = true) -> Int? {
        let sanitizedCurrent = max(0, current)
        let now = time.now
        let observed = latches.entry(for: key)
        let previousCount: Int?
        if let observed,
           !isStale(observed.observedAt, now: now, window: stalenessWindow(for: key)),
           let parsed = Int(observed.value),
           parsed >= 0 {
            previousCount = parsed
        } else {
            previousCount = nil
        }

        let result = latches.record(key, as: String(sanitizedCurrent), at: now)
        if shouldPersistLatch(result, for: key, now: now) {
            latchesDirty = true
            if batchDepth == 0 { flush() }
        }

        if let previousCount {
            return sanitizedCurrent > previousCount ? sanitizedCurrent - previousCount : nil
        }
        return (!seedOnFirstSight && sanitizedCurrent > 0) ? sanitizedCurrent : nil
    }

    /// Fires (returns true) once per distinct `epoch` for `key`. A new epoch re-alerts;
    /// the same epoch is suppressed, even across app restarts. A suppressed call still
    /// refreshes the key's recency, so anything polled regularly is never evicted.
    ///
    /// No staleness rule here: an epoch identifies one specific occurrence (this bounty,
    /// this OC), so a remembered epoch means "already announced" no matter how long ago —
    /// exactly what should stay suppressed.
    @discardableResult
    func shouldFireOnce(_ key: String, epoch: String, seedOnFirstSight: Bool = false) -> Bool {
        let previous = epochs.entry(for: key)?.value
        let suppressed = previous == epoch || (previous == nil && seedOnFirstSight)
        let result = epochs.record(key, as: epoch, at: time.now)
        if shouldPersistEpoch(result) {
            epochsDirty = true
            if batchDepth == 0 { flush() }
        }
        return !suppressed
    }

    /// Records `epoch` only when nothing was ever recorded for `key`.
    func seedEpoch(_ key: String, epoch: String) {
        guard epochs.entry(for: key) == nil else { return }
        _ = shouldFireOnce(key, epoch: epoch)
    }

    /// Seeds silently on first sight; on subsequent calls (including across app restarts),
    /// returns only values that were not present in the previously recorded set and persists
    /// the current set.
    @discardableResult
    func newlyAvailable(forKey key: String, values: Set<String>) -> Set<String> {
        let encoded = Self.encodeSet(values)
        let previous = epochs.entry(for: key)?.value
        let result = epochs.record(key, as: encoded, at: time.now)
        if shouldPersistEpoch(result) {
            epochsDirty = true
            if batchDepth == 0 { flush() }
        }
        guard let previous else { return [] }
        return values.subtracting(Self.decodeSet(previous))
    }

    /// Seeds silently on first sight; on subsequent calls (including across app restarts),
    /// returns `true` only when `snapshot` differs from the previously recorded value.
    @discardableResult
    func hasSnapshotChanged(forKey key: String, snapshot: String) -> Bool {
        let previous = epochs.entry(for: key)?.value
        let result = epochs.record(key, as: snapshot, at: time.now)
        if shouldPersistEpoch(result) {
            epochsDirty = true
            if batchDepth == 0 { flush() }
        }
        guard let previous else { return false }
        return previous != snapshot
    }

    /// Removes a single epoch key so the next observation seeds a fresh baseline.
    func forgetEpoch(forKey key: String) {
        guard epochs.remove(key) else { return }
        epochsDirty = true
        if batchDepth == 0 { flush() }
    }

    private static let setSeparator = "\u{1E}"

    private static func encodeSet(_ values: Set<String>) -> String {
        values.sorted().joined(separator: setSeparator)
    }

    private static func decodeSet(_ encoded: String) -> Set<String> {
        guard !encoded.isEmpty else { return [] }
        return Set(encoded.split(separator: "\u{1E}").map(String.init))
    }

    /// Whether an observation recorded at `observedAt` is too old to count as the
    /// previous state. A `nil` instant (row from before timestamps existed) is unknown
    /// and therefore stale; an instant in the future (clock moved backwards) is not.
    private func isStale(_ observedAt: Date?, now: Date, window: TimeInterval) -> Bool {
        guard let observedAt else { return true }
        return now.timeIntervalSince(observedAt) > window
    }

    private func shouldPersistLatch(
        _ result: BoundedRecencyStore.RecordResult,
        for key: String,
        now: Date
    ) -> Bool {
        if result.inserted || result.valueChanged || result.evicted {
            return true
        }
        guard let lastPersistedAt = result.previousPersistedObservedAt else {
            return true
        }
        return now.timeIntervalSince(lastPersistedAt) >= heartbeatWindow(for: key)
    }

    private func shouldPersistEpoch(_ result: BoundedRecencyStore.RecordResult) -> Bool {
        result.inserted || result.valueChanged || result.evicted
    }

    /// Forget all dedup state (used when the key changes, or in tests).
    func reset() {
        latches.removeAll()
        epochs.removeAll()
        latchesDirty = false
        epochsDirty = false
        defaults.removeObject(forKey: Self.latchesStoreID)
        defaults.removeObject(forKey: Self.epochsStoreID)
    }

    private func persistLatches() {
        defaults.set(latches.encoded, forKey: Self.latchesStoreID)
        latches.markAllPersisted()
    }

    private func persistEpochs() {
        defaults.set(epochs.encoded, forKey: Self.epochsStoreID)
        epochs.markAllPersisted()
    }
}

/// A capped name→(value, observation instant) map that evicts the least-recently-touched
/// entry.
///
/// Persisted as a plain `[String]` in recency order (coldest first) so the *ordering* —
/// not just the contents — round-trips through `UserDefaults`. A dictionary would lose it
/// and a relaunch would then evict arbitrary entries. Each row is
/// `name`, a unit-separator character, `value`, the separator again, then the observation
/// instant as a Unix timestamp; the separator cannot occur in any key or value this app
/// builds. Rows written by a build from before the timestamp existed still parse — they
/// simply carry no instant, which callers read as "age unknown".
///
/// The instant is refreshed in memory on *every* observation, not only when the value changes: it
/// answers "how long ago did we last look at this key", so a value that has held steady for days
/// while the app polls must not read as ancient. `NotificationCoordinator` persists the store
/// synchronously on state changes, evictions, missing timestamps, and periodic latch heartbeats.
private struct BoundedRecencyStore {
    private static let separator: Character = "\u{1F}"

    struct Entry {
        var value: String
        /// `nil` for rows migrated from a build that stored no timestamp.
        var observedAt: Date?
        /// Timestamp last written to (or loaded from) `UserDefaults`.
        var persistedObservedAt: Date?
    }

    struct RecordResult {
        let inserted: Bool
        let valueChanged: Bool
        let evicted: Bool
        let previousPersistedObservedAt: Date?
    }

    private let capacity: Int
    /// Coldest first, hottest last.
    private var order: [String] = []
    private var entries: [String: Entry] = [:]

    /// Year 3000. An instant past this is a corrupt row, not a real observation.
    private static let latestPlausibleInstant: TimeInterval = 32_503_680_000

    init(encoded: [String], capacity: Int) {
        self.capacity = max(1, capacity)
        // Only the hottest `capacity` rows can survive `trim()`, so parse just those:
        // a store full of repeated names would otherwise cost O(n²) in `firstIndex`.
        for row in encoded.suffix(self.capacity) {
            let fields = row.split(separator: Self.separator, omittingEmptySubsequences: false)
            guard fields.count >= 2 else { continue }
            let name = String(fields[0])
            guard !name.isEmpty else { continue }
            let entry: Entry
            if fields.count == 2 {
                entry = Entry(value: String(fields[1]), observedAt: nil, persistedObservedAt: nil)
            } else {
                // Value keeps any interior separators it somehow acquired; the trailing
                // field is the instant.
                let value = fields[1..<(fields.count - 1)].joined(separator: String(Self.separator))
                // NaN, ±inf, `1e400` and absurd magnitudes parse as Doubles but would
                // read as "fresh" forever (every comparison against NaN is false). Nil
                // means "age unknown", which is treated as stale: the safe direction.
                let observedAt = Double(fields[fields.count - 1])
                    .flatMap { $0 > 0 && $0 < Self.latestPlausibleInstant ? $0 : nil }
                    .map(Date.init(timeIntervalSince1970:))
                entry = Entry(value: value, observedAt: observedAt, persistedObservedAt: observedAt)
            }
            if entries.updateValue(entry, forKey: name) != nil,
               let existing = order.firstIndex(of: name) {
                order.remove(at: existing)
            }
            order.append(name)
        }
        trim()
    }

    func entry(for name: String) -> Entry? { entries[name] }

    /// Stores `value` under `name`, stamps it as observed at `date`, and marks it the most
    /// recently touched entry. Preserves `persistedObservedAt` until `markAllPersisted()` is
    /// called after an actual `UserDefaults` write.
    @discardableResult
    mutating func record(_ name: String, as value: String, at date: Date) -> RecordResult {
        let previous = entries[name]
        let inserted = previous == nil
        let valueChanged = previous.map { $0.value != value } ?? false
        entries[name] = Entry(
            value: value,
            observedAt: date,
            persistedObservedAt: previous?.persistedObservedAt
        )
        if !inserted, let existing = order.firstIndex(of: name) {
            order.remove(at: existing)
        }
        order.append(name)
        let evicted = trim()
        return RecordResult(
            inserted: inserted,
            valueChanged: valueChanged,
            evicted: evicted,
            previousPersistedObservedAt: previous?.persistedObservedAt
        )
    }

    mutating func markAllPersisted() {
        for name in order {
            let observedAt = entries[name]?.observedAt
            entries[name]?.persistedObservedAt = observedAt
        }
    }

    @discardableResult
    mutating func remove(_ name: String) -> Bool {
        guard entries.removeValue(forKey: name) != nil else { return false }
        if let existing = order.firstIndex(of: name) {
            order.remove(at: existing)
        }
        return true
    }

    mutating func removeAll() {
        order.removeAll()
        entries.removeAll()
    }

    var encoded: [String] {
        order.compactMap { name in
            guard let entry = entries[name] else { return nil }
            let sep = Self.separator
            guard let observedAt = entry.observedAt else { return "\(name)\(sep)\(entry.value)" }
            return "\(name)\(sep)\(entry.value)\(sep)\(observedAt.timeIntervalSince1970)"
        }
    }

    @discardableResult
    private mutating func trim() -> Bool {
        var evictedAny = false
        while order.count > capacity {
            let evicted = order.removeFirst()
            entries.removeValue(forKey: evicted)
            evictedAny = true
        }
        return evictedAny
    }
}

/// The persisted dedup keys. They are stored, so the strings never change once shipped.
enum AlertKey {
    private static let cooldownPrefix = "cooldown.ready."

    static let chainExpiring = "chain.expiring"
    static let released = "status.released"
    static let virusReady = "virus.ready"
    static let ocReady = "oc.ready"
    static let ocMissingItem = "oc.missingItem"
    static let ocIdle = "oc.idle"
    static let cityBankReady = "cityBank.ready"
    static let educationComplete = "education.complete"
    static let raceFinished = "racing.finished"
    static let racingIdle = "racing.idle"
    static let companionRecruiting = "companion.recruiting"
    static let companionStockBonuses = "companion.stockBonuses"
    static let companionTrades = "companion.trades"
    static let companionListings = "companion.listings"
    static let unreadMessages = "inbox.unreadMessages"
    static let unreadEvents = "inbox.unreadEvents"
    static let refillReminder = "refills.dailyReminder"
    static let companyAddiction = "company.preReset.addiction"
    static let companyInactiveEmployees = "company.preReset.inactiveEmployees"
    static let companyLowStock = "company.preReset.lowStock"

    static func chainExpiring(seconds: Int) -> String { "\(chainExpiring).\(seconds)" }
    static func rankedWarStarting(warID: Int, leadMinutes: Int) -> String {
        "rankedWar.starting.\(warID).\(leadMinutes)m"
    }
    static func rankedWarStarted(warID: Int) -> String {
        "rankedWar.started.\(warID)"
    }
    static func cooldownReady(_ kind: CooldownKind) -> String { cooldownPrefix + kind.displayName }
    static func cooldownAdvance(_ kind: CooldownKind) -> String { "cooldown.advance.\(kind.displayName)" }
    static let releaseAdvance = "status.releaseAdvance"
    static func bar(_ rule: NotificationRule) -> String { "bar.\(rule.barType.rawValue).\(rule.id).\(rule.threshold)" }
    static func bounty(_ id: String) -> String { "bounty.\(id)" }
    static func foreignStockRestock(country: TornDestination, itemId: Int) -> String {
        "foreignStock.restock.\(country.rawValue).\(itemId)"
    }
    static func stakeoutOkay(_ playerID: Int) -> String { "stakeout.okay.\(playerID)" }
    static func stakeoutLanded(_ playerID: Int) -> String { "stakeout.landed.\(playerID)" }
    static func stakeoutOnline(_ playerID: Int) -> String { "stakeout.online.\(playerID)" }
    static func npcLoot(npcID: Int, level: Int) -> String { "npcLoot.\(npcID).level\(level)" }
    static let lootRangers = "npcLoot.lootRangers"
    static func propertyRentExpiring(_ propertyID: Int) -> String { "propertyRent.expiring.\(propertyID)" }
    static func missionExpiring(giverID: Int, title: String) -> String { "mission.expiring.\(giverID).\(title)" }
    static func missionContractLimit(giverID: Int) -> String { "mission.contractLimit.\(giverID)" }
    static func missionRewardExpiring(_ rewardID: String) -> String { "mission.rewardExpiring.\(rewardID)" }
    static func calendarEvent(_ eventKey: String) -> String { "calendar.event.\(eventKey)" }

    /// Cooldowns run for many hours, so a ready edge stays news far longer than a bar's.
    static func isCooldown(_ key: String) -> Bool { key.hasPrefix(cooldownPrefix) }
}
