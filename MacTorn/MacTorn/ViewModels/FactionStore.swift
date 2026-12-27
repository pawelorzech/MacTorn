import Foundation
import Observation

/// The signed-in player's faction: identity and live chain, ranked wars, news.
@MainActor
@Observable
final class FactionStore: AccountResettable {
    var basic: FactionData? {
        didSet {
            if basic?.chain != oldValue?.chain {
                chainInputsVersion &+= 1
            }
        }
    }
    var wars: [RankedWar] = [] {
        didSet {
            if wars != oldValue {
                warsInputsVersion &+= 1
            }
        }
    }
    var news: [FactionNews] = []
    /// Opposing Ranked War faction members currently loaded for the inline enemy roster.
    var enemyFactionId: Int?
    var enemyMembers: [EnemyFactionMember] = [] {
        didSet {
            guard enemyMembers != oldValue else { return }
            rebuildEnemyRosterCaches()
        }
    }
    var enemyMembersUpdatedAt: Date?
    var enemyMembersError: String?
    var isLoadingEnemyMembers: Bool = false
    /// Session-scoped view controls for the inline Ranked War enemy roster.
    var isEnemyRosterExpanded: Bool = false
    var enemyRosterFilter: EnemyRosterFilter = .all
    var enemyRosterSort: EnemyRosterSort = .attackableFirst
    var enemyRosterPollCadence: EnemyRosterPollCadence = .off
    /// Cached filter counts derived once per `enemyMembers` update.
    private(set) var enemyRosterFilterCounts: EnemyRosterFilterCounts = .empty
    /// Monotonic counter bumped whenever `basic` (and its live chain) changes.
    @ObservationIgnored private(set) var chainInputsVersion: UInt = 0
    /// Monotonic counter bumped whenever `wars` changes.
    @ObservationIgnored private(set) var warsInputsVersion: UInt = 0
    /// Monotonic counter bumped whenever `enemyMembers` changes.
    @ObservationIgnored private(set) var enemyMembersVersion: UInt = 0
    /// Deterministic name tie-break ranks precomputed once per `enemyMembers` update.
    @ObservationIgnored private(set) var enemyMemberNameRanks: [Int: Int] = [:]
    /// Sorted, deduplicated positive release timestamps for confined `enemyMembers`.
    @ObservationIgnored private var enemyMemberExpiryTimestamps: [Int] = []
    /// Memoized filtered-and-sorted roster slice keyed by inputs and active expiry boundary.
    @ObservationIgnored private var cachedSortedRosterKey: SortedRosterCacheKey?
    @ObservationIgnored private(set) var cachedSortedRoster: [EnemyFactionMember] = []
    /// Number of times `sortedEnemyMembers(at:)` recomputed the sorted projection (diagnostic/test hook).
    @ObservationIgnored private(set) var sortedRosterComputeCount: Int = 0

    private struct SortedRosterCacheKey: Equatable {
        let membersVersion: UInt
        let filter: EnemyRosterFilter
        let sort: EnemyRosterSort
        let activeExpiryBoundary: Int?
    }

    var liveChain: Chain? {
        guard let chain = basic?.chain else { return nil }
        return Chain(
            current: chain.current,
            maximum: chain.max,
            timeout: chain.timeout,
            cooldown: chain.cooldown
        )
    }

    /// Returns the filtered and sorted enemy roster at `serverNow`, reusing the cached
    /// projection in O(1) time when `enemyMembers`, `enemyRosterFilter`, `enemyRosterSort`,
    /// and the active expiry boundary are unchanged.
    func sortedEnemyMembers(at serverNow: Date) -> [EnemyFactionMember] {
        let members = enemyMembers
        let filter = enemyRosterFilter
        let sort = enemyRosterSort
        guard !members.isEmpty else { return [] }

        let key = SortedRosterCacheKey(
            membersVersion: enemyMembersVersion,
            filter: filter,
            sort: sort,
            activeExpiryBoundary: activeExpiryBoundary(sort: sort, at: serverNow)
        )
        if cachedSortedRosterKey == key {
            return cachedSortedRoster
        }

        let sorted = EnemyRosterSort.filteredAndSorted(
            members,
            filter: filter,
            sort: sort,
            nameRanks: enemyMemberNameRanks,
            at: serverNow
        )
        cachedSortedRosterKey = key
        cachedSortedRoster = sorted
        sortedRosterComputeCount &+= 1
        return sorted
    }

    func resetForAccountChange() {
        reset()
    }

    func clearEnemyRoster() {
        enemyFactionId = nil
        enemyMembers = []
        enemyMembersUpdatedAt = nil
        enemyMembersError = nil
        isLoadingEnemyMembers = false
        isEnemyRosterExpanded = false
        enemyRosterFilter = .all
        enemyRosterSort = .attackableFirst
        enemyRosterPollCadence = .off
        clearEnemyRosterCaches()
    }

    func reset() {
        basic = nil
        wars = []
        news = []
        clearEnemyRoster()
    }

    private func rebuildEnemyRosterCaches() {
        enemyMembersVersion &+= 1
        enemyRosterFilterCounts = EnemyRosterFilterCounts(members: enemyMembers)
        enemyMemberNameRanks = EnemyRosterSort.nameTieBreakRanks(for: enemyMembers)
        enemyMemberExpiryTimestamps = Self.confinedExpiryTimestamps(for: enemyMembers)
        cachedSortedRosterKey = nil
        cachedSortedRoster = []
    }

    private func clearEnemyRosterCaches() {
        enemyRosterFilterCounts = .empty
        enemyMemberNameRanks = [:]
        enemyMemberExpiryTimestamps = []
        cachedSortedRosterKey = nil
        cachedSortedRoster = []
    }

    private func activeExpiryBoundary(sort: EnemyRosterSort, at serverNow: Date) -> Int? {
        guard sort != .level, !enemyMemberExpiryTimestamps.isEmpty else { return nil }
        let nowUnix = Int(serverNow.timeIntervalSince1970)
        guard nowUnix >= 0 else { return nil }
        var low = 0
        var high = enemyMemberExpiryTimestamps.count
        while low < high {
            let mid = low + (high - low) / 2
            if enemyMemberExpiryTimestamps[mid] <= nowUnix {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low < enemyMemberExpiryTimestamps.count ? enemyMemberExpiryTimestamps[low] : nil
    }

    private static func confinedExpiryTimestamps(for members: [EnemyFactionMember]) -> [Int] {
        var unique = Set<Int>()
        for member in members {
            guard member.status.isConfined, let until = member.status.until, until > 0 else { continue }
            unique.insert(until)
        }
        return unique.sorted()
    }

    /// `FactionData`'s decoder forgives missing fields for UI compatibility, so the wire
    /// check is stricter: `{}` must never publish a plausible empty faction or erase a
    /// valid chain.
    nonisolated static func decodeBasic(_ data: Data, _ json: [String: Any]) -> FactionData? {
        guard let name = json["name"] as? String,
              let factionId = json["ID"] as? Int,
              let respect = json["respect"] as? Int,
              let chain = json["chain"] as? [String: Any],
              let current = chain["current"] as? Int,
              let max = chain["max"] as? Int,
              let timeout = chain["timeout"] as? Int,
              let cooldown = chain["cooldown"] as? Int else { return nil }
        let rawEnd = chain["end"] as? Int ?? 0
        return FactionData(
            name: name,
            factionId: factionId,
            respect: respect,
            chain: FactionChain(
                current: current,
                max: max,
                timeout: timeout,
                cooldown: cooldown,
                end: rawEnd > 0 ? rawEnd : nil
            )
        )
    }

    nonisolated static func decodeWars(_ data: Data, _ json: [String: Any]) -> [RankedWar]? {
        guard let rows = json["rankedwars"] as? [[String: Any]] else { return nil }
        var wars: [RankedWar] = []
        wars.reserveCapacity(rows.count)
        for row in rows {
            guard let id = row["id"] as? Int,
                  let start = row["start"] as? Int,
                  let end = row["end"] as? Int,
                  let target = row["target"] as? Int,
                  let factionRows = row["factions"] as? [[String: Any]] else { return nil }
            let winner: Int?
            if let rawWinner = row["winner"], !(rawWinner is NSNull) {
                guard let parsedWinner = rawWinner as? Int else { return nil }
                winner = parsedWinner
            } else {
                winner = nil
            }
            var factions: [RankedWarFaction] = []
            factions.reserveCapacity(factionRows.count)
            for f in factionRows {
                guard let fID = f["id"] as? Int,
                      let fName = f["name"] as? String,
                      let fScore = f["score"] as? Int else { return nil }
                let chain: Int?
                if let rawChain = f["chain"], !(rawChain is NSNull) {
                    guard let parsedChain = rawChain as? Int else { return nil }
                    chain = parsedChain
                } else {
                    chain = nil
                }
                factions.append(RankedWarFaction(id: fID, name: fName, score: fScore, chain: chain))
            }
            wars.append(RankedWar(id: id, start: start, end: end, target: target, winner: winner, factions: factions))
        }
        return wars
    }

    nonisolated static func decodeNews(_ data: Data, _ json: [String: Any]) -> [FactionNews]? {
        guard let rows = json["news"] as? [[String: Any]] else { return nil }
        var items: [FactionNews] = []
        items.reserveCapacity(rows.count)
        for row in rows {
            guard let id = row["id"] as? String,
                  let text = row["text"] as? String,
                  let timestamp = row["timestamp"] as? Int else { return nil }
            items.append(FactionNews(id: id, text: text, timestamp: timestamp))
        }
        return items
    }

    nonisolated static func decodeMembers(_ data: Data, _ json: [String: Any]) -> [EnemyFactionMember]? {
        guard let rows = json["members"] as? [[String: Any]] else { return nil }
        var members: [EnemyFactionMember] = []
        members.reserveCapacity(rows.count)
        for row in rows {
            guard let id = row["id"] as? Int, id > 0,
                  let name = TornPlayerStatus.boundedText(row["name"]),
                  let level = row["level"] as? Int else { return nil }

            members.append(
                EnemyFactionMember(
                    id: id,
                    name: name,
                    level: level,
                    status: TornPlayerStatus.decode(from: row)
                )
            )
        }
        return members
    }
}
