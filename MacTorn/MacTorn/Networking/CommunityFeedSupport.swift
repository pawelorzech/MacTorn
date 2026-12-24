import Foundation

/// Shared parsing, timestamp validation, and anonymous HTTP request helpers for
/// third-party community feeds (foreign stocks, NPC loot).
/// None of these helpers attach Torn API keys, player IDs, or `Authorization` headers.
enum CommunityFeedSupport {
    /// 2100-01-01T00:00:00Z — upper bound so absurd timestamps cannot overflow date math.
    static let maxTimestamp = 4_102_444_800
    static let defaultRequestTimeout: TimeInterval = 10

    nonisolated static func validatedTimestamp(_ raw: Int) -> Int {
        guard raw > 0, raw <= maxTimestamp else { return 0 }
        return raw
    }

    nonisolated static func parseInt(_ raw: Any?) -> Int? {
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

    nonisolated static func makeAnonymousJSONRequest(
        url: URL,
        timeout: TimeInterval = defaultRequestTimeout
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("MacTorn", forHTTPHeaderField: "User-Agent")
        return request
    }
}
