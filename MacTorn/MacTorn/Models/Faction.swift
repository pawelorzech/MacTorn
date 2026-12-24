import Foundation

struct Chain: Codable, Equatable {
    let current: Int?
    let maximum: Int?
    let timeout: Int?
    let cooldown: Int?
    
    var isActive: Bool {
        guard let current = current, let timeout = timeout else { return false }
        return current > 0 && timeout > 0
    }
    
    var isOnCooldown: Bool {
        guard let cooldown = cooldown else { return false }
        return cooldown > 0
    }
    
    /// Seconds until the chain lapses. `timeout` is an absolute **server** timestamp, so
    /// `now` must be Torn's now (`AppState.serverNow`).
    func timeoutRemaining(at now: Date) -> Int {
        NumericSafety.secondsRemaining(until: timeout, at: now)
    }
}

/// How alarming the remaining chain time is. The thresholds (60 s / 180 s) and the red/orange/green
/// mapping live here once, shared by colour and the VoiceOver description.
enum ChainUrgency {
    case critical
    case warning
    case healthy

    init(remaining: Int) {
        if remaining < 60 {
            self = .critical
        } else if remaining < 180 {
            self = .warning
        } else {
            self = .healthy
        }
    }

    var spokenDescription: String {
        switch self {
        case .critical: return "critical"
        case .warning: return "warning"
        case .healthy: return "healthy"
        }
    }
}

struct FactionData: Codable, Equatable {
    let name: String
    let factionId: Int
    let respect: Int
    let chain: FactionChain
    
    enum CodingKeys: String, CodingKey {
        case name
        case factionId = "ID"
        case respect
        case chain
    }
    
    init(name: String = "", factionId: Int = 0, respect: Int = 0, chain: FactionChain = FactionChain()) {
        self.name = name
        self.factionId = factionId
        self.respect = respect
        self.chain = chain
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? container.decode(String.self, forKey: .name)) ?? ""
        factionId = (try? container.decode(Int.self, forKey: .factionId)) ?? 0
        respect = (try? container.decode(Int.self, forKey: .respect)) ?? 0
        chain = (try? container.decode(FactionChain.self, forKey: .chain)) ?? FactionChain()
    }

    /// A copy whose `chain.timeout` is an absolute server timestamp. See
    /// `FactionChain.resolvingExpiry(fetchedAt:clock:)`.
    func resolvingChainExpiry(fetchedAt: Date, clock: ServerClock) -> FactionData {
        FactionData(name: name, factionId: factionId, respect: respect,
                    chain: chain.resolvingExpiry(fetchedAt: fetchedAt, clock: clock))
    }
}

/// The `chain` object of v1 `faction/?selections=chain`.
///
/// **Wire semantics (verified live 2026-09-01):** Torn sends `timeout` as the number of
/// **seconds remaining** when the response was built, and `end` as the absolute Unix expiry —
/// `{"current":1,"timeout":146,"start":1788292282,"end":1788292582}` next to a `server_time` of
/// 1788292436. Every consumer compares `timeout` against the server clock as an absolute timestamp,
/// so a raw payload must go through `resolvingExpiry(fetchedAt:clock:)` before it is published;
/// after that `timeout == end`.
struct FactionChain: Codable, Equatable {
    let current: Int
    let max: Int
    /// Raw off the wire: seconds remaining. After `resolvingExpiry`: absolute expiry.
    let timeout: Int
    let cooldown: Int
    /// Absolute Unix expiry as reported by Torn (`nil` when absent or 0).
    let end: Int?

    init(current: Int = 0, max: Int = 0, timeout: Int = 0, cooldown: Int = 0, end: Int? = nil) {
        self.current = current
        self.max = max
        self.timeout = timeout
        self.cooldown = cooldown
        self.end = end
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        current = (try? container.decode(Int.self, forKey: .current)) ?? 0
        max = (try? container.decode(Int.self, forKey: .max)) ?? 0
        timeout = (try? container.decode(Int.self, forKey: .timeout)) ?? 0
        cooldown = (try? container.decode(Int.self, forKey: .cooldown)) ?? 0
        let rawEnd = (try? container.decode(Int.self, forKey: .end)) ?? 0
        end = rawEnd > 0 ? rawEnd : nil
    }

    enum CodingKeys: String, CodingKey {
        case current, max, timeout, cooldown, end
    }

    /// Turns the wire shape (relative `timeout`) into the app shape (absolute `timeout`).
    ///
    /// Prefers Torn's own `end` timestamp; without one, anchors the remaining seconds to
    /// the server clock at the moment the response arrived, the same way `travel.time_left`
    /// and `bar.fulltime` are anchored. An inactive chain (no links or no time left) is
    /// returned unchanged so `timeout` stays 0 and `isActive` stays false.
    func resolvingExpiry(fetchedAt: Date, clock: ServerClock) -> FactionChain {
        guard timeout >= 0 else {
            return FactionChain(current: current, max: max, timeout: 0, cooldown: cooldown, end: nil)
        }
        guard current > 0, timeout > 0 else { return self }
        guard let expiry = end ?? clock.serverTimestamp(fetchedAt: fetchedAt, plus: timeout) else {
            // An invalid duration is not an active countdown.
            return FactionChain(current: current, max: max, timeout: 0, cooldown: cooldown, end: nil)
        }
        return FactionChain(current: current, max: max, timeout: expiry, cooldown: cooldown, end: expiry)
    }
}

// MARK: - Faction Ranked War (v2 /faction/rankedwars)
struct RankedWar: Codable, Equatable, Identifiable {
    let id: Int
    let start: Int
    let end: Int
    let target: Int
    let winner: Int?
    let factions: [RankedWarFaction]

    /// Ongoing war: no end timestamp yet. Shape verified live 2026-07-03.
    var isActive: Bool { end == 0 }

    func faction(id: Int) -> RankedWarFaction? { factions.first { $0.id == id } }
    func opponent(of factionId: Int) -> RankedWarFaction? { factions.first { $0.id != factionId } }
}

struct RankedWarFaction: Codable, Equatable, Identifiable {
    let id: Int
    let name: String
    let score: Int
    let chain: Int?
}

// MARK: - Faction News (v2 /faction/news?cat=main)
struct FactionNews: Codable, Equatable, Identifiable {
    let id: String
    let text: String
    let timestamp: Int

    /// News text arrives as HTML (profile/faction links); strip tags and decode entities for display,
    /// matching `TornEvent.cleanEvent`.
    var plainText: String {
        text.strippedHTMLAndDecodedEntities
    }
}

// MARK: - Opposing Faction Member (v2 /faction/{id}/members)

/// One opposing faction member loaded for the inline Ranked War enemy roster.
struct EnemyFactionMember: Codable, Equatable, Identifiable, Sendable {
    let id: Int
    let name: String
    let level: Int
    let status: TornPlayerStatus

    init(
        id: Int,
        name: String,
        level: Int,
        status: TornPlayerStatus
    ) {
        self.id = id
        self.name = name
        self.level = level
        self.status = status
    }

    init(
        id: Int,
        name: String,
        level: Int,
        statusState: String? = nil,
        statusDescription: String? = nil,
        statusDetails: String? = nil,
        statusUntil: Int? = nil,
        lastActionStatus: String? = nil
    ) {
        self.init(
            id: id,
            name: name,
            level: level,
            status: TornPlayerStatus(
                state: statusState,
                description: statusDescription,
                details: statusDetails,
                until: statusUntil,
                lastActionStatus: lastActionStatus
            )
        )
    }

    var statusState: String? { status.state }
    var statusDescription: String? { status.description }
    var statusDetails: String? { status.details }
    /// Absolute Torn server Unix timestamp when Hospital or Jail ends (`nil` when inactive).
    var statusUntil: Int? { status.until }
    /// Player's `last_action.status` ("Online", "Idle", "Offline").
    var lastActionStatus: String? { status.lastActionStatus }

    var isOkay: Bool { status.isOkay }
    var isInHospital: Bool { status.isInHospital }
    var isInJail: Bool { status.isInJail }
    var isTraveling: Bool { status.isTraveling }
    var isAbroad: Bool { status.isAbroad }
    var isAwayFromTorn: Bool { status.isAwayFromTorn }
    var isConfined: Bool { status.isConfined }
    var isOnline: Bool { status.isOnline }

    /// Seconds until Hospital or Jail release. `statusUntil` is an absolute **server**
    /// timestamp, so `now` must be Torn's now (`AppState.serverNow`).
    func releaseTimeRemaining(at now: Date) -> Int {
        status.releaseTimeRemaining(at: now)
    }

    /// Whether this member currently has a future Hospital or Jail release timestamp.
    func hasActiveCountdown(at now: Date) -> Bool {
        status.hasActiveCountdown(at: now)
    }

    /// Concise status line for the row: state + live countdown or online indicator.
    func statusText(at now: Date, isRefreshing: Bool = false) -> String {
        status.statusText(
            at: now,
            expiredLabel: isRefreshing ? "Refreshing" : "Stale"
        )
    }
}

/// Single-select status filter for the Ranked War enemy roster.
enum EnemyRosterFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case okay
    case hospital
    case online

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "All"
        case .okay: return "Okay"
        case .hospital: return "Hosp"
        case .online: return "Online"
        }
    }

    var accessibilityTitle: String {
        switch self {
        case .all: return "All"
        case .okay: return "Okay"
        case .hospital: return "Hospital"
        case .online: return "Online"
        }
    }

    func matches(_ member: EnemyFactionMember) -> Bool {
        switch self {
        case .all: return true
        case .okay: return member.isOkay
        case .hospital: return member.isInHospital
        case .online: return member.isOnline
        }
    }
}

/// Single-pass counts for all `EnemyRosterFilter` buckets without allocating temporary arrays.
struct EnemyRosterFilterCounts: Equatable, Sendable {
    static let empty = EnemyRosterFilterCounts(members: [])

    let all: Int
    let okay: Int
    let hospital: Int
    let online: Int

    init(members: [EnemyFactionMember]) {
        var okayCount = 0
        var hospitalCount = 0
        var onlineCount = 0
        for member in members {
            if member.isOkay { okayCount += 1 }
            if member.isInHospital { hospitalCount += 1 }
            if member.isOnline { onlineCount += 1 }
        }
        self.all = members.count
        self.okay = okayCount
        self.hospital = hospitalCount
        self.online = onlineCount
    }

    func count(for filter: EnemyRosterFilter) -> Int {
        switch filter {
        case .all: return all
        case .okay: return okay
        case .hospital: return hospital
        case .online: return online
        }
    }
}

/// Sort order for the Ranked War enemy roster.
enum EnemyRosterSort: String, CaseIterable, Identifiable, Sendable {
    case attackableFirst
    case hospitalTimer
    case level

    var id: String { rawValue }

    var label: String {
        switch self {
        case .attackableFirst: return "Attackable first"
        case .hospitalTimer: return "Hospital timer"
        case .level: return "Level"
        }
    }

    /// Sorted, deduplicated local `Date` boundaries (`> now`) at which any confined member's
    /// `statusUntil` expires and could change relative roster order under `sort`.
    ///
    /// Returns an empty array for `.level` (which never depends on `now`) or when no confined
    /// member has a future `statusUntil`.
    static func expiryDates(
        for members: [EnemyFactionMember],
        sort: EnemyRosterSort,
        serverClock: ServerClock,
        now: Date
    ) -> [Date] {
        guard sort != .level else { return [] }
        let nowUnix = serverClock.serverUnix(now)
        var uniqueTimestamps = Set<Int>()
        for member in members {
            guard member.isConfined,
                  let until = member.statusUntil,
                  let remaining = NumericSafety.remaining(until: until, now: nowUnix),
                  remaining > 0 else {
                continue
            }
            uniqueTimestamps.insert(until)
        }
        guard !uniqueTimestamps.isEmpty else { return [] }
        return uniqueTimestamps
            .sorted()
            .map { serverClock.localDate(forServerTimestamp: $0) }
            .filter { $0 > now }
    }

    /// Precomputes a deterministic tie-break rank per member ID matching `nameAndIDOrder(_:_:)`,
    /// avoiding repeated ICU `localizedCaseInsensitiveCompare` calls during sorting.
    static func nameTieBreakRanks(for members: [EnemyFactionMember]) -> [Int: Int] {
        guard !members.isEmpty else { return [:] }
        let ordered = members.sorted { nameAndIDOrder($0, $1) }
        var ranks: [Int: Int] = Dictionary(minimumCapacity: ordered.count)
        for (index, member) in ordered.enumerated() where ranks[member.id] == nil {
            ranks[member.id] = index
        }
        return ranks
    }

    /// Filters and sorts `members` deterministically at `now` (Torn server time).
    /// Pass precomputed `nameRanks` from `nameTieBreakRanks(for:)` to avoid repeated
    /// `localizedCaseInsensitiveCompare` calls during tie-breaking.
    static func filteredAndSorted(
        _ members: [EnemyFactionMember],
        filter: EnemyRosterFilter,
        sort: EnemyRosterSort,
        nameRanks: [Int: Int]? = nil,
        at now: Date
    ) -> [EnemyFactionMember] {
        let filtered = members.filter { filter.matches($0) }
        return filtered.sorted { lhs, rhs in
            switch sort {
            case .attackableFirst:
                let lhsBucket = attackableBucket(lhs)
                let rhsBucket = attackableBucket(rhs)
                if lhsBucket != rhsBucket { return lhsBucket < rhsBucket }
                if lhsBucket == 0 {
                    let lhsOnline = onlineRank(lhs.lastActionStatus)
                    let rhsOnline = onlineRank(rhs.lastActionStatus)
                    if lhsOnline != rhsOnline { return lhsOnline < rhsOnline }
                } else if lhsBucket == 1 {
                    let lhsRemaining = lhs.releaseTimeRemaining(at: now)
                    let rhsRemaining = rhs.releaseTimeRemaining(at: now)
                    if lhsRemaining != rhsRemaining { return lhsRemaining < rhsRemaining }
                }
                return tieBreak(lhs, rhs, nameRanks: nameRanks)

            case .hospitalTimer:
                let lhsRemaining = lhs.releaseTimeRemaining(at: now)
                let rhsRemaining = rhs.releaseTimeRemaining(at: now)
                let lhsBucket = hospitalBucket(lhs, remaining: lhsRemaining)
                let rhsBucket = hospitalBucket(rhs, remaining: rhsRemaining)
                if lhsBucket != rhsBucket { return lhsBucket < rhsBucket }
                if lhsBucket == 0, lhsRemaining != rhsRemaining {
                    return lhsRemaining < rhsRemaining
                }
                return tieBreak(lhs, rhs, nameRanks: nameRanks)

            case .level:
                if lhs.level != rhs.level { return lhs.level > rhs.level }
                if lhs.isOkay != rhs.isOkay { return lhs.isOkay }
                return nameAndIDOrder(lhs, rhs, nameRanks: nameRanks)
            }
        }
    }

    private static func attackableBucket(_ member: EnemyFactionMember) -> Int {
        if member.isOkay { return 0 }
        if member.isConfined { return 1 }
        return 2
    }

    private static func hospitalBucket(_ member: EnemyFactionMember, remaining: Int) -> Int {
        if member.isConfined && remaining > 0 { return 0 }
        if member.isOkay { return 1 }
        if member.isConfined { return 2 }
        return 3
    }

    private static func onlineRank(_ status: String?) -> Int {
        switch status {
        case "Online": return 0
        case "Idle": return 1
        default: return 2
        }
    }

    private static func tieBreak(
        _ lhs: EnemyFactionMember,
        _ rhs: EnemyFactionMember,
        nameRanks: [Int: Int]?
    ) -> Bool {
        if lhs.level != rhs.level { return lhs.level > rhs.level }
        return nameAndIDOrder(lhs, rhs, nameRanks: nameRanks)
    }

    private static func nameAndIDOrder(
        _ lhs: EnemyFactionMember,
        _ rhs: EnemyFactionMember,
        nameRanks: [Int: Int]?
    ) -> Bool {
        if let nameRanks,
           let lhsRank = nameRanks[lhs.id],
           let rhsRank = nameRanks[rhs.id],
           lhsRank != rhsRank {
            return lhsRank < rhsRank
        }
        return nameAndIDOrder(lhs, rhs)
    }

    private static func nameAndIDOrder(_ lhs: EnemyFactionMember, _ rhs: EnemyFactionMember) -> Bool {
        let comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        if comparison != .orderedSame { return comparison == .orderedAscending }
        return lhs.id < rhs.id
    }
}

/// Opt-in polling cadence while the Ranked War enemy roster is expanded.
enum EnemyRosterPollCadence: Int, CaseIterable, Identifiable, Sendable {
    case off = 0
    case seconds30 = 30
    case seconds60 = 60

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .off: return "Manual"
        case .seconds30: return "30s poll"
        case .seconds60: return "60s poll"
        }
    }
}
