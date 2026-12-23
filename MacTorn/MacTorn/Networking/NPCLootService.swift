import Foundation

typealias NPCLootFetchOutcome = CommunityFeedFetchOutcome<NPCLootProvider, NPCLootSnapshot>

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
        let feedTimestamp = CommunityFeedParser.parseInt(timeDict?["current"]).map(NPCLootLimits.validatedTimestamp) ?? 0
        let clearTimestamp = CommunityFeedParser.parseInt(timeDict?["clear"]).map(NPCLootLimits.validatedTimestamp) ?? 0
        let rawReason = (timeDict?["reason"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .sanitizedForDisplay(limit: 120)
        let reason = rawReason?.isEmpty == false ? rawReason : nil

        var npcs: [NPCLootEntry] = []
        var seenIDs = Set<Int>()

        for (idKey, rawValue) in rawNPCs.sorted(by: { $0.key < $1.key }) {
            guard npcs.count < NPCLootLimits.maxNPCs else { break }
            guard let rawID = CommunityFeedParser.parseInt(idKey),
                  let npcID = NPCLootLimits.validatedNPCID(rawID),
                  let dict = rawValue as? [String: Any] else {
                continue
            }

            guard let rawHospOut = CommunityFeedParser.parseInt(dict["hosp_out"]) else { continue }
            let hospOut = NPCLootLimits.validatedTimestamp(rawHospOut)
            guard hospOut > 0 else { continue }

            let name = NPCLootLimits.sanitizedName(dict["name"] as? String, fallbackID: npcID)
            let inNextAttack = parseBool(dict["next"]) ?? true
            let clear = CommunityFeedParser.parseInt(dict["clear"]).map(NPCLootLimits.validatedTimestamp) ?? 0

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
                guard let rawID = CommunityFeedParser.parseInt(element),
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

        let feedTimestamp = CommunityFeedParser.parseInt(root["timestamp"]).map(NPCLootLimits.validatedTimestamp) ?? 0
        var npcs: [NPCLootEntry] = []
        var seenIDs = Set<Int>()

        for (idKey, rawTimestamp) in hospOutMap.sorted(by: { $0.key < $1.key }) {
            guard npcs.count < NPCLootLimits.maxNPCs else { break }
            guard let rawID = CommunityFeedParser.parseInt(idKey),
                  let npcID = NPCLootLimits.validatedNPCID(rawID),
                  let rawHospOut = CommunityFeedParser.parseInt(rawTimestamp) else {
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
/// Uses `CommunityFeedTransport` and never transmits any Torn API key, player ID, or private data.
final class NPCLootService: Sendable {
    static let defaultRateLimitCooldown = CommunityFeedTransportPolicy.defaultRateLimitCooldown
    static let maxRetryAfterSeconds = CommunityFeedTransportPolicy.maxRetryAfterSeconds

    private let transport: CommunityFeedTransport<NPCLootProvider, NPCLootSnapshot>

    init(
        session: NetworkSession = URLSession.shared,
        providers: [NPCLootProvider] = NPCLootProvider.fallbackOrder
    ) {
        self.transport = CommunityFeedTransport(
            session: session,
            providers: providers,
            logCategory: "NPCLootService",
            messages: CommunityFeedTransportMessages(
                noProvidersConfigured: "No NPC loot providers configured.",
                rateLimitedAllProviders: { "NPC loot feeds rate-limited (\($0)); retrying later." },
                unreachableAllProviders: { "Could not reach NPC loot feeds (\($0))." },
                logFeedLabel: "NPC loot feed"
            ),
            parse: NPCLootFeedParser.parse
        )
    }

    /// Parses an HTTP `Retry-After` header value (delta-seconds or RFC 7231 HTTP-date)
    /// into a bounded positive delay in seconds.
    nonisolated static func parseRetryAfter(_ rawValue: String?, now: Date) -> TimeInterval? {
        CommunityFeedTransportPolicy.parseRetryAfter(rawValue, now: now)
    }

    func fetchLatest(
        now: Date,
        skipping skippedProviders: Set<NPCLootProvider> = []
    ) async -> NPCLootFetchOutcome {
        await transport.fetchLatest(now: now, skipping: skippedProviders)
    }
}
