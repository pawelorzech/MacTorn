import Foundation

/// Validation bounds for third-party community NPC loot payloads and lead-time preferences.
enum NPCLootLimits {
    static let maxNPCs = 64
    static let maxOrderEntries = 64
    static let maxNameLength = 60
    /// 2100-01-01T00:00:00Z — upper bound so absurd timestamps cannot overflow date math.
    static let maxTimestamp = 4_102_444_800
    static let maxNPCID = 100_000_000

    static let leadTimeOptions: [Int] = [3, 6, 10]
    static let defaultLeadMinutes = 6

    static func validatedTimestamp(_ raw: Int) -> Int {
        guard raw > 0, raw <= maxTimestamp else { return 0 }
        return raw
    }

    static func validatedNPCID(_ raw: Int) -> Int? {
        guard raw > 0, raw <= maxNPCID else { return nil }
        return raw
    }

    static func validatedLeadMinutes(_ raw: Int) -> Int {
        leadTimeOptions.contains(raw) ? raw : defaultLeadMinutes
    }

    static func sanitizedName(_ raw: String?, fallbackID: Int) -> String {
        if let raw {
            let cleaned = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .sanitizedForDisplay(limit: maxNameLength)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                return cleaned
            }
        }
        return NPCLootEntry.knownNames[fallbackID] ?? "NPC #\(fallbackID)"
    }
}

/// Community NPC loot feed providers queried in fallback order.
/// None of these endpoints receive the user's Torn API key, player ID, or private data.
enum NPCLootProvider: String, CaseIterable, Identifiable, Sendable {
    case lootRangers
    case yata

    static let fallbackOrder: [NPCLootProvider] = [.lootRangers, .yata]

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .lootRangers: return "Loot Rangers"
        case .yata: return "YATA"
        }
    }

    var url: URL {
        switch self {
        case .lootRangers: return URL(string: "https://api.lzpt.io/loot")!
        case .yata: return URL(string: "https://yata.yt/api/v1/loot/")!
        }
    }
}

/// Torn NPC loot progression state relative to hospital release (`hospOut`).
enum NPCLootLevel: Int, Comparable, CaseIterable, Sendable {
    case hospital = 0
    case level1 = 1
    case level2 = 2
    case level3 = 3
    case level4 = 4
    case level5 = 5

    static func < (lhs: NPCLootLevel, rhs: NPCLootLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Seconds after `hospOut` when this loot level begins.
    /// Torn's progression doubles each interval: 0m, 30m, 90m, 210m, 450m.
    var offsetSeconds: Int {
        switch self {
        case .hospital, .level1: return 0
        case .level2: return 1_800
        case .level3: return 5_400
        case .level4: return 12_600
        case .level5: return 27_000
        }
    }

    var romanNumeral: String? {
        switch self {
        case .hospital: return nil
        case .level1: return "I"
        case .level2: return "II"
        case .level3: return "III"
        case .level4: return "IV"
        case .level5: return "V"
        }
    }

    var displayName: String {
        switch self {
        case .hospital: return "In hospital"
        case .level1: return "Loot Level I"
        case .level2: return "Loot Level II"
        case .level3: return "Loot Level III"
        case .level4: return "Loot Level IV"
        case .level5: return "Loot Level V"
        }
    }

    var next: NPCLootLevel? {
        NPCLootLevel(rawValue: rawValue + 1)
    }
}

/// A single Torn lootable NPC decoded from a community feed.
struct NPCLootEntry: Identifiable, Equatable, Sendable {
    /// Canonical Torn loot NPC names used when a fallback feed (such as YATA) omits names.
    static let knownNames: [Int: String] = [
        4: "Duke",
        7: "Amanda",
        10: "Scrooge",
        15: "Leslie",
        17: "Easter Bunny",
        19: "Jimmy",
        20: "Fernando",
        21: "Tiny",
    ]

    let id: Int
    let name: String
    /// Unix timestamp when the NPC leaves hospital and enters Loot Level I.
    let hospOut: Int
    /// Whether Loot Rangers includes this NPC in the next planned attack.
    let inNextAttack: Bool
    /// Optional clear timestamp reported by Loot Rangers (0 when active).
    let clear: Int

    /// Absolute Unix timestamp when this NPC reaches `level`, or `0` if `hospOut` is invalid.
    func levelTimestamp(_ level: NPCLootLevel) -> Int {
        guard hospOut > 0 else { return 0 }
        let (ts, overflow) = hospOut.addingReportingOverflow(level.offsetSeconds)
        guard !overflow, ts <= NPCLootLimits.maxTimestamp else { return 0 }
        return ts
    }

    func currentLevel(at nowUnix: Int) -> NPCLootLevel {
        guard hospOut > 0 else { return .hospital }
        if nowUnix < hospOut { return .hospital }
        if nowUnix >= levelTimestamp(.level5) { return .level5 }
        if nowUnix >= levelTimestamp(.level4) { return .level4 }
        if nowUnix >= levelTimestamp(.level3) { return .level3 }
        if nowUnix >= levelTimestamp(.level2) { return .level2 }
        return .level1
    }

    /// Next upcoming level transition and its Unix timestamp, or `nil` once at Level V.
    func nextMilestone(at nowUnix: Int) -> (level: NPCLootLevel, timestamp: Int)? {
        guard hospOut > 0 else { return nil }
        let current = currentLevel(at: nowUnix)
        guard let next = current.next else { return nil }
        let ts = levelTimestamp(next)
        guard ts > nowUnix else { return nil }
        return (level: next, timestamp: ts)
    }

    func isInHospital(at nowUnix: Int) -> Bool {
        currentLevel(at: nowUnix) == .hospital
    }

    func isLootReady(at nowUnix: Int) -> Bool {
        currentLevel(at: nowUnix) >= .level4
    }

    func remainingSeconds(until targetTimestamp: Int, at nowUnix: Int) -> Int {
        NumericSafety.remaining(until: targetTimestamp, now: nowUnix) ?? 0
    }

    /// Next countdown target timestamp displayed on `NPCLootRow` at `nowUnix`:
    /// `hospOut` while in hospital, Level IV while in Levels I–III, Level V while in Level IV,
    /// and `nil` once at Level V or when timestamps are invalid.
    func countdownTarget(at nowUnix: Int) -> Int? {
        switch currentLevel(at: nowUnix) {
        case .hospital:
            let ts = levelTimestamp(.level1)
            return ts > 0 ? ts : nil
        case .level1, .level2, .level3:
            let ts = levelTimestamp(.level4)
            return ts > 0 ? ts : nil
        case .level4:
            let ts = levelTimestamp(.level5)
            return ts > 0 ? ts : nil
        case .level5:
            return nil
        }
    }
}

/// Planned Loot Rangers attack schedule and target order.
struct LootRangersSchedule: Equatable, Sendable {
    /// Planned attack start time in Unix seconds (0 when no attack is scheduled).
    let attackAt: Int
    /// Ordered Torn NPC IDs for the planned attack.
    let order: [Int]
    /// Optional status reason when no attack is scheduled.
    let reason: String?

    func isUpcoming(at nowUnix: Int) -> Bool {
        attackAt > nowUnix && !order.isEmpty
    }
}

/// Soonest NPC loot or Loot Rangers event surfaced in `NextUpSection`.
struct NPCLootNextAction: Equatable, Sendable {
    let fireAt: Int
    let title: String
    let targetNPCID: Int?
}

/// Point-in-time community NPC loot snapshot from Loot Rangers or YATA.
struct NPCLootSnapshot: Equatable, Sendable {
    let provider: NPCLootProvider
    let fetchedAt: Date
    let feedTimestamp: Int
    let npcs: [NPCLootEntry]
    let lootRangers: LootRangersSchedule?

    func npc(id: Int) -> NPCLootEntry? {
        npcs.first { $0.id == id }
    }

    /// NPCs participating in the planned Loot Rangers attack, in attack order.
    func orderedLootRangersNPCs() -> [NPCLootEntry] {
        guard let schedule = lootRangers, !schedule.order.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: npcs.map { ($0.id, $0) })
        return schedule.order.compactMap { id in
            guard let entry = byID[id], entry.inNextAttack else { return nil }
            return entry
        }
    }

    /// NPCs ordered for the Attacks board:
    /// 1. Ready for loot (Level IV / V), highest level first then soonest next transition
    /// 2. Attackable (Level I–III), soonest to reach Level IV first
    /// 3. In hospital, soonest hospital release first
    func sortedNPCs(at nowUnix: Int) -> [NPCLootEntry] {
        npcs.sorted { lhs, rhs in
            let lhsLevel = lhs.currentLevel(at: nowUnix)
            let rhsLevel = rhs.currentLevel(at: nowUnix)

            let lhsBucket = sortBucket(for: lhsLevel)
            let rhsBucket = sortBucket(for: rhsLevel)
            if lhsBucket != rhsBucket {
                return lhsBucket < rhsBucket
            }

            if lhsBucket == 0 {
                // Both Level IV or V: higher level first, then soonest hospOut (longest out)
                if lhsLevel != rhsLevel {
                    return lhsLevel > rhsLevel
                }
                if lhs.hospOut != rhs.hospOut {
                    return lhs.hospOut < rhs.hospOut
                }
            } else {
                // Counting toward Level IV or in hospital: soonest hospOut first
                if lhs.hospOut != rhs.hospOut {
                    return lhs.hospOut < rhs.hospOut
                }
            }
            return lhs.id < rhs.id
        }
    }

    /// Soonest upcoming Loot Rangers attack or NPC Loot Level IV/V window for `NextUpSection`.
    func soonestNextAction(at nowUnix: Int) -> NPCLootNextAction? {
        var best: NPCLootNextAction?

        func consider(_ candidate: NPCLootNextAction) {
            guard candidate.fireAt > nowUnix else { return }
            if let existing = best {
                if candidate.fireAt < existing.fireAt {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }

        if let schedule = lootRangers, schedule.isUpcoming(at: nowUnix) {
            let ordered = orderedLootRangersNPCs()
            let firstTarget = ordered.first?.id ?? schedule.order.first
            consider(NPCLootNextAction(
                fireAt: schedule.attackAt,
                title: "Loot Rangers attack",
                targetNPCID: firstTarget
            ))
        }

        for npc in npcs {
            for targetLevel in [NPCLootLevel.level4, NPCLootLevel.level5] {
                let ts = npc.levelTimestamp(targetLevel)
                if ts > nowUnix, let roman = targetLevel.romanNumeral {
                    consider(NPCLootNextAction(
                        fireAt: ts,
                        title: "\(npc.name) · Loot \(roman)",
                        targetNPCID: npc.id
                    ))
                    break
                }
            }
        }

        return best
    }

    /// Sorted, deduplicated future server Unix timestamps (`> nowUnix`) at which any NPC changes
    /// loot level (hospital release through Level V) or an upcoming Loot Rangers attack begins.
    func transitionTimestamps(after nowUnix: Int) -> [Int] {
        var timestamps: [Int] = []
        timestamps.reserveCapacity(npcs.count * 5 + 1)

        let transitionLevels: [NPCLootLevel] = [.level1, .level2, .level3, .level4, .level5]
        for npc in npcs {
            for level in transitionLevels {
                let ts = npc.levelTimestamp(level)
                if ts > 0, ts > nowUnix {
                    timestamps.append(ts)
                }
            }
        }

        if let schedule = lootRangers,
           schedule.isUpcoming(at: nowUnix),
           schedule.attackAt <= NPCLootLimits.maxTimestamp {
            timestamps.append(schedule.attackAt)
        }

        timestamps.sort()
        var unique: [Int] = []
        unique.reserveCapacity(timestamps.count)
        for ts in timestamps where unique.last != ts {
            unique.append(ts)
        }
        return unique
    }

    /// Full explicit `TimelineView` schedule for `NPCLootBoardContent`, anchored at `now`
    /// followed by each future transition boundary converted through `serverClock`.
    func boardScheduleDates(serverClock: ServerClock, now: Date) -> [Date] {
        let nowUnix = serverClock.serverUnix(now)
        let transitions = transitionTimestamps(after: nowUnix)
        var dates: [Date] = [now]
        dates.reserveCapacity(transitions.count + 1)
        for ts in transitions {
            let date = serverClock.localDate(forServerTimestamp: ts)
            if date > now, dates.last != date {
                dates.append(date)
            }
        }
        return dates
    }

    private func sortBucket(for level: NPCLootLevel) -> Int {
        switch level {
        case .level4, .level5: return 0
        case .level1, .level2, .level3: return 1
        case .hospital: return 2
        }
    }
}
