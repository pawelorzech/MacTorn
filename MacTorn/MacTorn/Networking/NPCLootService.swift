import Foundation
import os.log

enum NPCLootFetchOutcome: Equatable, Sendable {
    case loaded(NPCLootSnapshot, fallbackNotice: String?)
    case failed(String)
}

/// Decodes third-party community NPC loot feeds (Loot Rangers and YATA)
/// into validated, bounded `NPCLootSnapshot` values.
enum NPCLootFeedParser {
    nonisolated static func parse(
        data: Data,
        provider: NPCLootProvider,
        fetchedAt: Date
    ) -> NPCLootSnapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        switch provider {
        case .lootRangers:
            return parseLootRangers(root, fetchedAt: fetchedAt)
        case .yata:
            return parseYATA(root, fetchedAt: fetchedAt)
        }
    }

    private nonisolated static func parseLootRangers(
        _ root: [String: Any],
        fetchedAt: Date
    ) -> NPCLootSnapshot? {
        guard let rawNPCs = root["npcs"] as? [String: Any] else { return nil }

        let timeDict = root["time"] as? [String: Any]
        let feedTimestamp = parseInt(timeDict?["current"]).map(NPCLootLimits.validatedTimestamp) ?? 0
        let clearTimestamp = parseInt(timeDict?["clear"]).map(NPCLootLimits.validatedTimestamp) ?? 0
        let rawReason = (timeDict?["reason"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .sanitizedForDisplay(limit: 120)
        let reason = rawReason?.isEmpty == false ? rawReason : nil

        var npcs: [NPCLootEntry] = []
        var seenIDs = Set<Int>()

        for (idKey, rawValue) in rawNPCs.sorted(by: { $0.key < $1.key }) {
            guard npcs.count < NPCLootLimits.maxNPCs else { break }
            guard let rawID = parseInt(idKey),
                  let npcID = NPCLootLimits.validatedNPCID(rawID),
                  let dict = rawValue as? [String: Any] else {
                continue
            }

            guard let rawHospOut = parseInt(dict["hosp_out"]) else { continue }
            let hospOut = NPCLootLimits.validatedTimestamp(rawHospOut)
            guard hospOut > 0 else { continue }

            let name = NPCLootLimits.sanitizedName(dict["name"] as? String, fallbackID: npcID)
            let inNextAttack = parseBool(dict["next"]) ?? true
            let clear = parseInt(dict["clear"]).map(NPCLootLimits.validatedTimestamp) ?? 0

            if seenIDs.insert(npcID).inserted {
                npcs.append(NPCLootEntry(
                    id: npcID,
                    name: name,
                    hospOut: hospOut,
                    inNextAttack: inNextAttack,
                    clear: clear
                ))
            }
        }

        guard !npcs.isEmpty else { return nil }

        var order: [Int] = []
        if let rawOrder = root["order"] as? [Any] {
            var seenOrder = Set<Int>()
            for element in rawOrder {
                guard order.count < NPCLootLimits.maxOrderEntries else { break }
                guard let rawID = parseInt(element),
                      let npcID = NPCLootLimits.validatedNPCID(rawID),
                      seenIDs.contains(npcID),
                      seenOrder.insert(npcID).inserted else {
                    continue
                }
                order.append(npcID)
            }
        }

        let schedule: LootRangersSchedule?
        if clearTimestamp > 0 || !order.isEmpty || reason != nil {
            schedule = LootRangersSchedule(attackAt: clearTimestamp, order: order, reason: reason)
        } else {
            schedule = nil
        }

        return NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: fetchedAt,
            feedTimestamp: feedTimestamp,
            npcs: npcs,
            lootRangers: schedule
        )
    }

    private nonisolated static func parseYATA(
        _ root: [String: Any],
        fetchedAt: Date
    ) -> NPCLootSnapshot? {
        guard let hospOutMap = root["hosp_out"] as? [String: Any] else { return nil }

        let feedTimestamp = parseInt(root["timestamp"]).map(NPCLootLimits.validatedTimestamp) ?? 0
        var npcs: [NPCLootEntry] = []
        var seenIDs = Set<Int>()

        for (idKey, rawTimestamp) in hospOutMap.sorted(by: { $0.key < $1.key }) {
            guard npcs.count < NPCLootLimits.maxNPCs else { break }
            guard let rawID = parseInt(idKey),
                  let npcID = NPCLootLimits.validatedNPCID(rawID),
                  let rawHospOut = parseInt(rawTimestamp) else {
                continue
            }
            let hospOut = NPCLootLimits.validatedTimestamp(rawHospOut)
            guard hospOut > 0 else { continue }

            let name = NPCLootLimits.sanitizedName(nil, fallbackID: npcID)
            if seenIDs.insert(npcID).inserted {
                npcs.append(NPCLootEntry(
                    id: npcID,
                    name: name,
                    hospOut: hospOut,
                    inNextAttack: false,
                    clear: 0
                ))
            }
        }

        guard !npcs.isEmpty else { return nil }

        return NPCLootSnapshot(
            provider: .yata,
            fetchedAt: fetchedAt,
            feedTimestamp: feedTimestamp,
            npcs: npcs,
            lootRangers: nil
        )
    }

    private nonisolated static func parseInt(_ raw: Any?) -> Int? {
        guard let raw else { return nil }
        // JSONSerialization bridges 0 and 1 to NSNumber, which `is Bool` also matches;
        // only reject real JSON booleans.
        if let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        if let intValue = raw as? Int { return intValue }
        if let doubleValue = raw as? Double {
            guard doubleValue.isFinite,
                  doubleValue >= Double(Int.min / 2),
                  doubleValue <= Double(Int.max / 2) else { return nil }
            return Int(doubleValue)
        }
        if let number = raw as? NSNumber {
            let doubleValue = number.doubleValue
            guard doubleValue.isFinite,
                  doubleValue >= Double(Int.min / 2),
                  doubleValue <= Double(Int.max / 2) else { return nil }
            return Int(doubleValue)
        }
        if let stringValue = raw as? String {
            return Int(stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private nonisolated static func parseBool(_ raw: Any?) -> Bool? {
        guard let raw else { return nil }
        if let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        if let boolValue = raw as? Bool { return boolValue }
        return nil
    }
}

/// Fetches public NPC loot timers from community feeds in fallback order (Loot Rangers → YATA).
/// Uses `NetworkSession` directly and never transmits any Torn API key, player ID, or private data.
final class NPCLootService: Sendable {
    private static let logger = Logger(subsystem: TornConstants.logSubsystem, category: "NPCLootService")
    private static let requestTimeout: TimeInterval = 10

    private let session: NetworkSession
    private let providers: [NPCLootProvider]

    init(
        session: NetworkSession = URLSession.shared,
        providers: [NPCLootProvider] = NPCLootProvider.fallbackOrder
    ) {
        self.session = session
        self.providers = providers
    }

    func fetchLatest(now: Date) async -> NPCLootFetchOutcome {
        guard !providers.isEmpty else {
            return .failed("No NPC loot providers configured.")
        }

        var failedProviders: [NPCLootProvider] = []

        for provider in providers {
            if Task.isCancelled {
                return .failed("Refresh cancelled.")
            }

            if let snapshot = await fetch(provider: provider, now: now) {
                let notice: String?
                if failedProviders.isEmpty {
                    notice = nil
                } else {
                    let failedNames = failedProviders.map(\.displayName).joined(separator: ", ")
                    notice = "\(failedNames) unavailable; showing \(provider.displayName)."
                }
                return .loaded(snapshot, fallbackNotice: notice)
            }

            failedProviders.append(provider)
        }

        let providerNames = providers.map(\.displayName).joined(separator: ", ")
        return .failed("Could not reach NPC loot feeds (\(providerNames)).")
    }

    private func fetch(provider: NPCLootProvider, now: Date) async -> NPCLootSnapshot? {
        var request = URLRequest(url: provider.url)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.requestTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("MacTorn", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard !Task.isCancelled else { return nil }
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                Self.logger.warning("NPC loot feed \(provider.displayName) returned non-2xx status")
                return nil
            }
            guard let snapshot = NPCLootFeedParser.parse(data: data, provider: provider, fetchedAt: now) else {
                Self.logger.warning("NPC loot feed \(provider.displayName) returned an unreadable payload")
                return nil
            }
            return snapshot
        } catch {
            if !Task.isCancelled {
                Self.logger.warning("NPC loot feed \(provider.displayName) failed: \(error.localizedDescription)")
            }
            return nil
        }
    }
}
