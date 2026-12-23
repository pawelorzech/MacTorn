import Foundation
import os.log

/// A public third-party community feed endpoint queried in fallback order.
/// Community feed providers never receive the user's Torn API key, player ID, or private data.
protocol CommunityFeedProvider: Hashable, Sendable {
    var displayName: String { get }
    var url: URL { get }
}

/// Shared JSON decoding utilities for third-party community feed payloads.
enum CommunityFeedParser {
    /// Parses a JSON value into an `Int`, rejecting real JSON booleans (`true`/`false`)
    /// while safely converting bounded integers, floating-point numbers, `NSNumber`s, and strings.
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
}

/// Outcome of a community feed refresh attempt across all configured fallback providers.
enum CommunityFeedFetchOutcome<
    Provider: CommunityFeedProvider,
    Snapshot: Equatable & Sendable
>: Equatable, Sendable {
    case loaded(
        Snapshot,
        fallbackNotice: String?,
        providerRetryAfter: [Provider: TimeInterval] = [:]
    )
    case failed(
        String,
        retryAfter: TimeInterval? = nil,
        providerRetryAfter: [Provider: TimeInterval] = [:]
    )
}

/// Shared HTTP policy and `Retry-After` parser for all opt-in community feeds.
enum CommunityFeedTransportPolicy {
    static let requestTimeout: TimeInterval = 10
    static let defaultRateLimitCooldown: TimeInterval = 120
    static let maxRetryAfterSeconds: TimeInterval = 3_600

    /// Parses an HTTP `Retry-After` header value (delta-seconds or RFC 7231 HTTP-date)
    /// into a bounded positive delay in seconds.
    nonisolated static func parseRetryAfter(_ rawValue: String?, now: Date) -> TimeInterval? {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }

        if let seconds = TimeInterval(trimmed), seconds.isFinite {
            guard seconds > 0 else { return nil }
            return min(ceil(seconds), maxRetryAfterSeconds)
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: trimmed) {
            let delta = date.timeIntervalSince(now)
            guard delta > 0 else { return nil }
            return min(ceil(delta), maxRetryAfterSeconds)
        }

        return nil
    }
}

/// Feed-specific user-facing messages and log label for `CommunityFeedTransport`.
struct CommunityFeedTransportMessages: Sendable {
    let noProvidersConfigured: String
    let rateLimitedAllProviders: @Sendable (_ providerNames: String) -> String
    let unreachableAllProviders: @Sendable (_ providerNames: String) -> String
    let logFeedLabel: String
}

/// Generic HTTP transport for public community feeds with provider fallback,
/// HTTP 429/503 `Retry-After` parsing, and per-provider cooldown skipping.
/// Uses `NetworkSession` directly and never transmits any Torn API key or user data.
final class CommunityFeedTransport<
    Provider: CommunityFeedProvider,
    Snapshot: Equatable & Sendable
>: Sendable {
    static var requestTimeout: TimeInterval { CommunityFeedTransportPolicy.requestTimeout }
    static var defaultRateLimitCooldown: TimeInterval { CommunityFeedTransportPolicy.defaultRateLimitCooldown }
    static var maxRetryAfterSeconds: TimeInterval { CommunityFeedTransportPolicy.maxRetryAfterSeconds }

    private enum ProviderFetchResult {
        case success(Snapshot)
        case failure(retryAfter: TimeInterval?, isRateLimited: Bool)
    }

    private let session: NetworkSession
    private let providers: [Provider]
    private let logger: Logger
    private let messages: CommunityFeedTransportMessages
    private let parse: @Sendable (Data, Provider, Date) -> Snapshot?

    init(
        session: NetworkSession = URLSession.shared,
        providers: [Provider],
        logCategory: String,
        messages: CommunityFeedTransportMessages,
        parse: @escaping @Sendable (Data, Provider, Date) -> Snapshot?
    ) {
        self.session = session
        self.providers = providers
        self.logger = Logger(subsystem: TornConstants.logSubsystem, category: logCategory)
        self.messages = messages
        self.parse = parse
    }

    nonisolated static func parseRetryAfter(_ rawValue: String?, now: Date) -> TimeInterval? {
        CommunityFeedTransportPolicy.parseRetryAfter(rawValue, now: now)
    }

    func fetchLatest(
        now: Date,
        skipping skippedProviders: Set<Provider> = []
    ) async -> CommunityFeedFetchOutcome<Provider, Snapshot> {
        guard !providers.isEmpty else {
            return .failed(messages.noProvidersConfigured)
        }

        var failedProviders: [Provider] = []
        var providerRetryAfter: [Provider: TimeInterval] = [:]
        var anyRateLimited = false

        for provider in providers {
            if Task.isCancelled {
                return .failed("Refresh cancelled.")
            }

            if skippedProviders.contains(provider) {
                failedProviders.append(provider)
                anyRateLimited = true
                continue
            }

            switch await fetch(provider: provider, now: now) {
            case .success(let snapshot):
                let notice: String?
                if failedProviders.isEmpty {
                    notice = nil
                } else {
                    let failedNames = failedProviders.map(\.displayName).joined(separator: ", ")
                    let reason = anyRateLimited ? "rate-limited" : "unavailable"
                    notice = "\(failedNames) \(reason); showing \(provider.displayName)."
                }
                return .loaded(snapshot, fallbackNotice: notice, providerRetryAfter: providerRetryAfter)

            case .failure(let retryAfter, let isRateLimited):
                failedProviders.append(provider)
                if let retryAfter {
                    providerRetryAfter[provider] = retryAfter
                }
                if isRateLimited {
                    anyRateLimited = true
                }
            }
        }

        let uniqueProviders = Set(providers)
        let overallRetryAfter: TimeInterval?
        if uniqueProviders.allSatisfy({ providerRetryAfter[$0] != nil }) {
            overallRetryAfter = providerRetryAfter.values.min()
        } else {
            overallRetryAfter = nil
        }

        let providerNames = providers.map(\.displayName).joined(separator: ", ")
        let message = anyRateLimited
            ? messages.rateLimitedAllProviders(providerNames)
            : messages.unreachableAllProviders(providerNames)
        return .failed(message, retryAfter: overallRetryAfter, providerRetryAfter: providerRetryAfter)
    }

    private func fetch(provider: Provider, now: Date) async -> ProviderFetchResult {
        var request = URLRequest(url: provider.url)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.requestTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("MacTorn", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard !Task.isCancelled else {
                return .failure(retryAfter: nil, isRateLimited: false)
            }
            guard let http = response as? HTTPURLResponse else {
                logger.warning("\(self.messages.logFeedLabel) \(provider.displayName) returned non-HTTP response")
                return .failure(retryAfter: nil, isRateLimited: false)
            }
            if http.statusCode == 429 {
                let parsed = Self.parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"), now: now)
                let delay = parsed ?? Self.defaultRateLimitCooldown
                logger.warning("\(self.messages.logFeedLabel) \(provider.displayName) rate-limited (429); retry after \(Int(delay))s")
                return .failure(retryAfter: delay, isRateLimited: true)
            }
            guard (200..<300).contains(http.statusCode) else {
                let retryAfter = http.statusCode == 503
                    ? Self.parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"), now: now)
                    : nil
                logger.warning("\(self.messages.logFeedLabel) \(provider.displayName) returned status \(http.statusCode)")
                return .failure(retryAfter: retryAfter, isRateLimited: false)
            }
            guard let snapshot = parse(data, provider, now) else {
                logger.warning("\(self.messages.logFeedLabel) \(provider.displayName) returned an unreadable payload")
                return .failure(retryAfter: nil, isRateLimited: false)
            }
            return .success(snapshot)
        } catch {
            if !Task.isCancelled {
                logger.warning("\(self.messages.logFeedLabel) \(provider.displayName) failed: \(error.localizedDescription)")
            }
            return .failure(retryAfter: nil, isRateLimited: false)
        }
    }
}
