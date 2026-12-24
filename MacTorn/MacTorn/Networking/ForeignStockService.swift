import Foundation

typealias ForeignStockFetchOutcome = CommunityFeedFetchOutcome<ForeignStockProvider, ForeignStockSnapshot>

/// Decodes third-party community foreign stock feeds (YATA, Prometheus)
/// into validated, bounded `ForeignStockSnapshot` values.
enum ForeignStockFeedParser {
    nonisolated static func parse(
        data: Data,
        provider: ForeignStockProvider,
        fetchedAt: Date
    ) -> ForeignStockSnapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let topTimestamp = CommunityFeedSupport.parseInt(root["timestamp"]).map(ForeignStockLimits.validatedTimestamp) ?? 0
        var entries: [ForeignStockEntry] = []
        var countryUpdatedAt: [TornDestination: Int] = [:]
        var seenIDs = Set<String>()

        guard let stocksByCountry = (root["stocks"] as? [String: Any]) ?? (root["countries"] as? [String: Any]) else {
            return nil
        }
        parseCountryMap(
            stocksByCountry,
            fallbackTimestamp: topTimestamp,
            entries: &entries,
            countryUpdatedAt: &countryUpdatedAt,
            seenIDs: &seenIDs
        )

        guard !entries.isEmpty else { return nil }
        return ForeignStockSnapshot(
            provider: provider,
            fetchedAt: fetchedAt,
            entries: entries,
            countryUpdatedAt: countryUpdatedAt
        )
    }

    private nonisolated static func parseCountryMap(
        _ map: [String: Any],
        fallbackTimestamp: Int,
        entries: inout [ForeignStockEntry],
        countryUpdatedAt: inout [TornDestination: Int],
        seenIDs: inout Set<String>
    ) {
        for (countryKey, rawCountryPayload) in map {
            guard entries.count < ForeignStockLimits.maxEntries else { break }
            guard let destination = TornDestination.fromFeedCode(countryKey),
                  let countryDict = rawCountryPayload as? [String: Any] else { continue }

            let rawUpdate = CommunityFeedSupport.parseInt(countryDict["update"])
                ?? CommunityFeedSupport.parseInt(countryDict["updated"])
                ?? CommunityFeedSupport.parseInt(countryDict["last_updated"])
                ?? fallbackTimestamp
            let updatedAt = ForeignStockLimits.validatedTimestamp(rawUpdate)
            if updatedAt > 0 {
                countryUpdatedAt[destination] = max(countryUpdatedAt[destination] ?? 0, updatedAt)
            }

            let rows = (countryDict["stocks"] as? [[String: Any]])
                ?? (countryDict["items"] as? [[String: Any]])
                ?? []

            for row in rows {
                guard entries.count < ForeignStockLimits.maxEntries else { break }
                guard let entry = parseEntry(row, destination: destination, defaultUpdatedAt: updatedAt) else {
                    continue
                }
                if seenIDs.insert(entry.id).inserted {
                    entries.append(entry)
                }
            }
        }
    }

    private nonisolated static func parseEntry(
        _ row: [String: Any],
        destination: TornDestination,
        defaultUpdatedAt: Int
    ) -> ForeignStockEntry? {
        guard let itemId = CommunityFeedSupport.parseInt(row["id"]) ?? CommunityFeedSupport.parseInt(row["item_id"]),
              itemId > 0 else { return nil }

        guard let rawName = row["name"] as? String else { return nil }
        let name = String(
            rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(WatchlistItem.maximumNameLength)
        )
        guard !name.isEmpty else { return nil }

        guard let rawQuantity = CommunityFeedSupport.parseInt(row["quantity"]) ?? CommunityFeedSupport.parseInt(row["stock"]),
              let rawCost = CommunityFeedSupport.parseInt(row["cost"]) ?? CommunityFeedSupport.parseInt(row["price"]),
              let validatedPrice = ForeignStockLimits.validatedPrice(rawCost) else {
            return nil
        }

        let quantity = ForeignStockLimits.validatedQuantity(rawQuantity)
        let rowUpdated = CommunityFeedSupport.parseInt(row["update"])
            ?? CommunityFeedSupport.parseInt(row["updated"])
            ?? CommunityFeedSupport.parseInt(row["last_updated"])
            ?? defaultUpdatedAt
        let updatedAt = ForeignStockLimits.validatedTimestamp(rowUpdated)

        return ForeignStockEntry(
            itemId: itemId,
            name: name,
            country: destination,
            quantity: quantity,
            buyPrice: validatedPrice,
            updatedAt: updatedAt
        )
    }
}

/// Fetches public foreign stock snapshots from community feeds in fallback order.
/// Uses `CommunityFeedTransport` and never transmits any Torn API key or user data.
final class ForeignStockService: Sendable {
    static let defaultRateLimitCooldown = CommunityFeedTransportPolicy.defaultRateLimitCooldown
    static let maxRetryAfterSeconds = CommunityFeedTransportPolicy.maxRetryAfterSeconds

    private let transport: CommunityFeedTransport<ForeignStockProvider, ForeignStockSnapshot>

    init(
        session: NetworkSession = URLSession.shared,
        providers: [ForeignStockProvider] = ForeignStockProvider.fallbackOrder
    ) {
        self.transport = CommunityFeedTransport(
            session: session,
            providers: providers,
            logCategory: "ForeignStockService",
            messages: CommunityFeedTransportMessages(
                noProvidersConfigured: "No foreign stock providers configured.",
                rateLimitedAllProviders: { "Live stock feeds rate-limited (\($0)); retrying later." },
                unreachableAllProviders: { "Could not reach live stock feeds (\($0))." },
                logFeedLabel: "Foreign stock feed"
            ),
            parse: ForeignStockFeedParser.parse
        )
    }

    nonisolated static func parseRetryAfter(_ rawValue: String?, now: Date) -> TimeInterval? {
        CommunityFeedTransportPolicy.parseRetryAfter(rawValue, now: now)
    }

    func fetchLatest(
        now: Date,
        skipping skippedProviders: Set<ForeignStockProvider> = []
    ) async -> ForeignStockFetchOutcome {
        await transport.fetchLatest(now: now, skipping: skippedProviders)
    }
}
