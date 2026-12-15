import Foundation
import os.log

enum ForeignStockFetchOutcome: Equatable, Sendable {
    case loaded(ForeignStockSnapshot, fallbackNotice: String?)
    case failed(String)
}

/// Decodes third-party community foreign stock feeds (YATA, Prometheus, Torn Intel)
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

        let topTimestamp = parseInt(root["timestamp"]).map(ForeignStockLimits.validatedTimestamp) ?? 0
        var entries: [ForeignStockEntry] = []
        var countryUpdatedAt: [TornDestination: Int] = [:]
        var seenIDs = Set<String>()

        if let stocksByCountry = (root["stocks"] as? [String: Any]) ?? (root["countries"] as? [String: Any]) {
            parseCountryMap(
                stocksByCountry,
                fallbackTimestamp: topTimestamp,
                entries: &entries,
                countryUpdatedAt: &countryUpdatedAt,
                seenIDs: &seenIDs
            )
        } else if let flatRows = (root["stocks"] as? [[String: Any]]) ?? (root["items"] as? [[String: Any]]) {
            parseFlatRows(
                flatRows,
                fallbackTimestamp: topTimestamp,
                entries: &entries,
                countryUpdatedAt: &countryUpdatedAt,
                seenIDs: &seenIDs
            )
        } else {
            return nil
        }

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

            let rawUpdate = parseInt(countryDict["update"])
                ?? parseInt(countryDict["updated"])
                ?? parseInt(countryDict["last_updated"])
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

    private nonisolated static func parseFlatRows(
        _ rows: [[String: Any]],
        fallbackTimestamp: Int,
        entries: inout [ForeignStockEntry],
        countryUpdatedAt: inout [TornDestination: Int],
        seenIDs: inout Set<String>
    ) {
        for row in rows {
            guard entries.count < ForeignStockLimits.maxEntries else { break }
            guard let rawCountry = row["country"] as? String,
                  let destination = TornDestination.fromFeedCode(rawCountry) else { continue }
            guard let entry = parseEntry(row, destination: destination, defaultUpdatedAt: fallbackTimestamp) else {
                continue
            }
            if entry.updatedAt > 0 {
                countryUpdatedAt[destination] = max(countryUpdatedAt[destination] ?? 0, entry.updatedAt)
            }
            if seenIDs.insert(entry.id).inserted {
                entries.append(entry)
            }
        }
    }

    private nonisolated static func parseEntry(
        _ row: [String: Any],
        destination: TornDestination,
        defaultUpdatedAt: Int
    ) -> ForeignStockEntry? {
        guard let itemId = parseInt(row["id"]) ?? parseInt(row["item_id"]),
              itemId > 0 else { return nil }

        guard let rawName = row["name"] as? String else { return nil }
        let name = String(
            rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(WatchlistItem.maximumNameLength)
        )
        guard !name.isEmpty else { return nil }

        guard let rawQuantity = parseInt(row["quantity"]) ?? parseInt(row["stock"]),
              let rawCost = parseInt(row["cost"]) ?? parseInt(row["price"]),
              let validatedPrice = ForeignStockLimits.validatedPrice(rawCost) else {
            return nil
        }

        let quantity = ForeignStockLimits.validatedQuantity(rawQuantity)
        let rowUpdated = parseInt(row["update"])
            ?? parseInt(row["updated"])
            ?? parseInt(row["last_updated"])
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

    private nonisolated static func parseInt(_ raw: Any?) -> Int? {
        guard let raw, !(raw is Bool) else { return nil }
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
}

/// Fetches public foreign stock snapshots from community feeds in fallback order.
/// Uses `NetworkSession` directly and never transmits any Torn API key or user data.
final class ForeignStockService: Sendable {
    private static let logger = Logger(subsystem: TornConstants.logSubsystem, category: "ForeignStockService")
    private static let requestTimeout: TimeInterval = 10

    private let session: NetworkSession
    private let providers: [ForeignStockProvider]

    init(
        session: NetworkSession = URLSession.shared,
        providers: [ForeignStockProvider] = ForeignStockProvider.fallbackOrder
    ) {
        self.session = session
        self.providers = providers
    }

    func fetchLatest(now: Date) async -> ForeignStockFetchOutcome {
        guard !providers.isEmpty else {
            return .failed("No foreign stock providers configured.")
        }

        var failedProviders: [ForeignStockProvider] = []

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
        return .failed("Could not reach live stock feeds (\(providerNames)).")
    }

    private func fetch(provider: ForeignStockProvider, now: Date) async -> ForeignStockSnapshot? {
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
                Self.logger.warning("Foreign stock feed \(provider.displayName) returned non-2xx status")
                return nil
            }
            guard let snapshot = ForeignStockFeedParser.parse(data: data, provider: provider, fetchedAt: now) else {
                Self.logger.warning("Foreign stock feed \(provider.displayName) returned an unreadable payload")
                return nil
            }
            return snapshot
        } catch {
            if !Task.isCancelled {
                Self.logger.warning("Foreign stock feed \(provider.displayName) failed: \(error.localizedDescription)")
            }
            return nil
        }
    }
}
