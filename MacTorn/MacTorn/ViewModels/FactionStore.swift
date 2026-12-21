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
    var wars: [RankedWar] = []
    var news: [FactionNews] = []
    /// Opposing Ranked War faction members currently loaded for the inline enemy roster.
    var enemyFactionId: Int?
    var enemyMembers: [EnemyFactionMember] = []
    var enemyMembersUpdatedAt: Date?
    var enemyMembersError: String?
    var isLoadingEnemyMembers: Bool = false
    /// Session-scoped view controls for the inline Ranked War enemy roster.
    var isEnemyRosterExpanded: Bool = false
    var enemyRosterFilter: EnemyRosterFilter = .all
    var enemyRosterSort: EnemyRosterSort = .attackableFirst
    var enemyRosterPollCadence: EnemyRosterPollCadence = .off
    /// Monotonic counter bumped whenever `basic` (and its live chain) changes.
    @ObservationIgnored private(set) var chainInputsVersion: UInt = 0

    var liveChain: Chain? {
        guard let chain = basic?.chain else { return nil }
        return Chain(
            current: chain.current,
            maximum: chain.max,
            timeout: chain.timeout,
            cooldown: chain.cooldown
        )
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
    }

    func reset() {
        basic = nil
        wars = []
        news = []
        clearEnemyRoster()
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
                  let name = StakeoutService.boundedText(row["name"]),
                  let level = row["level"] as? Int else { return nil }

            let status = row["status"] as? [String: Any]
            let statusState = StakeoutService.boundedText(status?["state"], maxLength: 32)
            let statusDescription = StakeoutService.boundedText(status?["description"], maxLength: 120)
            let statusDetails = StakeoutService.boundedText(status?["details"], maxLength: 160)

            let statusUntil: Int?
            if let rawUntil = status?["until"] as? Int {
                statusUntil = rawUntil > 0 ? rawUntil : nil
            } else if let text = status?["until"] as? String, let parsed = Int(text) {
                statusUntil = parsed > 0 ? parsed : nil
            } else {
                statusUntil = nil
            }

            let lastAction = row["last_action"] as? [String: Any]
            let lastActionStatus = StakeoutService.boundedText(lastAction?["status"], maxLength: 32)

            members.append(
                EnemyFactionMember(
                    id: id,
                    name: name,
                    level: level,
                    statusState: statusState,
                    statusDescription: statusDescription,
                    statusDetails: statusDetails,
                    statusUntil: statusUntil,
                    lastActionStatus: lastActionStatus
                )
            )
        }
        return members
    }
}
