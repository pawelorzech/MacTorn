import CryptoKit
import Foundation
import Observation
import os.log

private let requesterLogger = Logger(subsystem: TornConstants.logSubsystem, category: "TornRequester")

/// Why a request that was sent produced no value.
enum TornRequestFailure: Equatable, Sendable {
    case api(TornAPIError)
    /// A status other than 200 whose body carries no Torn error envelope (an envelope is
    /// classified as `.api` whatever the status), so this is the edge or the backend,
    /// never a bad key.
    case http(Int)
    case malformed
    /// `nil` when the thrown error was not a `URLError`.
    case transport(TornAPIError?)

    var errorClass: TornErrorClass {
        switch self {
        case .api(let error): return error.classification
        case .http: return .temporaryBackend
        case .malformed: return .malformedResponse
        case .transport(let error): return error?.classification ?? .transport
        }
    }

    var userMessage: String {
        switch self {
        case .api(let error): return error.userMessage
        case .http(let status): return TornAPIError.httpStatusMessage(status)
        case .malformed: return TornAPIError.malformedResponse(detail: "").userMessage
        case .transport(let error): return error?.userMessage ?? "Network request failed. Please try again."
        }
    }
}

enum TornFetch<Value> {
    case loaded(Value)
    /// Healthy, but Torn has nothing to serve right now (codes 32 / 33).
    case nothingToServe(code: Int)
    /// Nothing was sent: no key or URL, a gate denial, or the endpoint is not due yet.
    case skipped(TornEndpointDenial?)
    /// Sent and failed. Health, the gate and account-wide handling have already run.
    case failed(TornRequestFailure)
    /// The account changed or the task was cancelled; publish nothing.
    case superseded

    var value: Value? {
        if case .loaded(let value) = self { return value }
        return nil
    }

    var userErrorMessage: String? {
        switch self {
        case .failed(let failure):
            return failure.userMessage
        case .skipped(let denial?):
            return denial.userExplanation
        case .loaded, .nothingToServe, .skipped(nil), .superseded:
            return nil
        }
    }
}

/// A request that has been built and charged to the budget, waiting to be sent.
struct TornPreparedRequest: Sendable {
    let endpointID: String
    /// The item id of a per-item endpoint (`market.item`, `forum.thread`), or nil.
    var parameter: Int? = nil
    let url: URL
    let identity: AccountIdentity
    /// The key the URL carries. Account-wide errors only say something about the account
    /// when the request was made with the account's own key.
    let key: String
}

/// Per-endpoint `@Observable` cell so views checking `isInFlight(_:)` for one endpoint
/// are not invalidated when unrelated background requests start or complete.
@MainActor
@Observable
private final class EndpointInFlightCell {
    var isInFlight: Bool = false
}

/// The one path every Torn request takes: build the URL for what the key can read, ask
/// the gate, charge the budget, send, classify the answer, record health, and hand
/// account-wide failures to the owner of the account.
@MainActor
@Observable
final class TornRequester: AccountResettable {
    @ObservationIgnored let gate: TornEndpointGate
    @ObservationIgnored let budget: PollingCoordinator
    let health: EndpointHealthTracker
    /// What `/key/info` says this key can read. `nil` until known; the gate then allows
    /// everything rather than guessing.
    private(set) var keyInfo: TornKeyInfo?
    /// Last known capabilities for the active account, retained across same-account
    /// `forgetKeyInfo()` invalidations so an automatic code-16 refresh can still detect
    /// newly granted capabilities and reconcile paused endpoints. Cleared on `reset()`.
    @ObservationIgnored private var lastKnownKeyInfo: (identity: AccountIdentity, info: TornKeyInfo)?
    @ObservationIgnored private(set) var keyInfoLoadedAt: Date?
    /// True when `keyInfo` was restored from `UserDefaults` and has not yet been
    /// refreshed from `/v2/key/info` during the current session.
    @ObservationIgnored private(set) var isKeyInfoFromCache: Bool = false
    @ObservationIgnored private var inFlightTokens: [String: UUID] = [:]
    @ObservationIgnored private var inFlightCells: [String: EndpointInFlightCell] = [:]

    var inFlight: [String: UUID] { inFlightTokens }

    private struct PersistedKeyInfo: Codable {
        let info: TornKeyInfo
        let loadedAt: Date
    }

    private static let keyInfoCachePrefix = "tornKeyInfoCache."

    @ObservationIgnored let session: NetworkSession
    @ObservationIgnored private let time: TimeSource
    @ObservationIgnored private let account: AccountSessionStore
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var lastAttempt: [String: Date] = [:]
    /// Errors that refuse the whole account (bad or suspended key, rate limit, IP block,
    /// stale capabilities). Set by `AppState`, which owns polling.
    @ObservationIgnored var onAccountError: (TornAPIError, String) -> Void = { _, _ in }

    init(session: NetworkSession, time: TimeSource, account: AccountSessionStore,
         budget: PollingCoordinator? = nil, defaults: UserDefaults? = nil) {
        self.session = session
        self.time = time
        self.account = account
        self.defaults = defaults
        self.budget = budget ?? PollingCoordinator(time: time)
        self.gate = TornEndpointGate(time: time)
        self.health = EndpointHealthTracker(time: time)
        restoreCachedKeyInfo()
    }

    func resetForAccountChange() {
        reset()
    }

    /// Forgets everything learned about the previous account.
    func reset() {
        gate.reset()
        health.reset()
        keyInfo = nil
        lastKnownKeyInfo = nil
        keyInfoLoadedAt = nil
        isKeyInfoFromCache = false
        lastAttempt.removeAll()
        inFlightTokens.removeAll()
        for cell in inFlightCells.values where cell.isInFlight {
            cell.isInFlight = false
        }
    }

    /// Non-reversible per-account cache key derived from a SHA-256 fingerprint of the API key.
    /// Never embeds the raw API key or `TornKeyInfo.User.id`.
    static func keyInfoCacheKey(for apiKey: String) -> String? {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        let fingerprint = digest.map { String(format: "%02x", $0) }.joined()
        return keyInfoCachePrefix + fingerprint
    }

    /// Restores cached capabilities for the active account from local storage when not yet loaded.
    func restoreCachedKeyInfo() {
        guard keyInfo == nil,
              let defaults,
              let cacheKey = Self.keyInfoCacheKey(for: account.apiKey),
              let data = defaults.data(forKey: cacheKey) else { return }
        guard let persisted = try? JSONDecoder().decode(PersistedKeyInfo.self, from: data) else {
            defaults.removeObject(forKey: cacheKey)
            return
        }
        keyInfo = persisted.info
        lastKnownKeyInfo = (account.identity, persisted.info)
        keyInfoLoadedAt = persisted.loadedAt
        isKeyInfoFromCache = true
    }

    /// Removes persisted key-info cache entries from `UserDefaults`.
    /// When `activeAPIKey` is provided, preserves only the entry matching that key;
    /// otherwise removes all `tornKeyInfoCache.*` entries (e.g., on sign-out).
    func removePersistedKeyInfo(keeping activeAPIKey: String? = nil) {
        guard let defaults else { return }
        let keptCacheKey = activeAPIKey.flatMap(Self.keyInfoCacheKey(for:))
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.keyInfoCachePrefix) {
            if key != keptCacheKey {
                defaults.removeObject(forKey: key)
            }
        }
    }

    /// Adopts live `/v2/key/info` capabilities, persists them, and reconciles permission
    /// pauses and due timestamps when capabilities expand over the prior same-account state.
    ///
    /// - Returns: `true` when `info` expanded capabilities over the previously held or
    ///   recently invalidated same-account `keyInfo`.
    @discardableResult
    func adopt(_ info: TornKeyInfo, at loadedAt: Date) -> Bool {
        let currentIdentity = account.identity
        let retainedPrevious = lastKnownKeyInfo?.identity == currentIdentity ? lastKnownKeyInfo?.info : nil
        let previous = keyInfo ?? retainedPrevious
        keyInfo = info
        lastKnownKeyInfo = (currentIdentity, info)
        keyInfoLoadedAt = loadedAt
        isKeyInfoFromCache = false
        if let defaults,
           let cacheKey = Self.keyInfoCacheKey(for: account.apiKey),
           let encoded = try? JSONEncoder().encode(PersistedKeyInfo(info: info, loadedAt: loadedAt)) {
            defaults.set(encoded, forKey: cacheKey)
        }
        guard let previous, info.expandsCapabilities(over: previous) else {
            return false
        }
        let clearedPausedIDs = gate.clearPermissionPauses()
        let unlockedIDs = info.newlyUnlockedEndpointIDs(over: previous)
        makeDue(Array(clearedPausedIDs.union(unlockedIDs)))
        return true
    }

    /// Capabilities are re-read before the next request; until then the gate allows all.
    /// Retains the prior same-account snapshot in `lastKnownKeyInfo` so a subsequent
    /// `adopt(_:at:)` can detect expansions after a code-16 capability refresh.
    func forgetKeyInfo() {
        if let current = keyInfo {
            lastKnownKeyInfo = (account.identity, current)
        }
        keyInfo = nil
        keyInfoLoadedAt = nil
        isKeyInfoFromCache = false
        if let defaults, let cacheKey = Self.keyInfoCacheKey(for: account.apiKey) {
            defaults.removeObject(forKey: cacheKey)
        }
    }

    func url(_ endpointID: String, parameter: Int? = nil, key: String? = nil) -> URL? {
        guard let endpoint = TornEndpointRegistry.endpoint(id: endpointID) else { return nil }
        let resolvedKey = key ?? account.apiKey
        guard !resolvedKey.isEmpty else { return nil }
        let granted = resolvedKey == account.apiKey ? keyInfo?.grantedNames(for: endpoint) : nil
        return endpoint.url(key: resolvedKey, parameter: parameter, granted: granted)
    }

    func denial(_ endpointID: String, key: String? = nil) -> TornEndpointDenial? {
        let resolvedKey = key ?? account.apiKey
        guard resolvedKey != account.apiKey else {
            return gate.denial(for: endpointID, keyInfo: keyInfo, coordinator: budget)
        }
        guard TornEndpointRegistry.endpoint(id: endpointID) != nil else {
            return .unknownEndpoint
        }
        if case let .paused(until, reason) = gate.denial(for: endpointID, keyInfo: nil, coordinator: budget),
           reason == .ipBlocked {
            return .paused(until: until, reason: reason)
        }
        if !budget.canMakeRequest() {
            return .perMinuteCapReached
        }
        return nil
    }

    func isDue(_ endpointID: String, every interval: TimeInterval? = nil) -> Bool {
        guard let interval = interval ?? TornEndpointRegistry.endpoint(id: endpointID)?.minimumInterval,
              let last = lastAttempt[endpointID] else { return true }
        return time.now.timeIntervalSince(last) >= interval
    }

    func makeDue(_ endpointIDs: [String]) {
        for id in endpointIDs { lastAttempt[id] = nil }
    }

    func isInFlight(_ endpointID: String) -> Bool {
        inFlightCell(for: endpointID).isInFlight
    }

    private func inFlightCell(for endpointID: String) -> EndpointInFlightCell {
        if let existing = inFlightCells[endpointID] {
            return existing
        }
        let created = EndpointInFlightCell()
        inFlightCells[endpointID] = created
        return created
    }

    private func setInFlight(_ active: Bool, for endpointID: String) {
        let cell = inFlightCell(for: endpointID)
        if cell.isInFlight != active {
            cell.isInFlight = active
        }
    }

    /// Builds the URL and charges the budget now, on the caller's turn, so a request the
    /// caller has accepted is already counted before its transport runs.
    func prepare(_ endpointID: String, parameter: Int? = nil, query: [URLQueryItem] = [],
                 key: String? = nil) -> TornPreparedRequest? {
        let identity = account.identity
        let key = key ?? identity.apiKey
        // A halted account spends nothing on its own key, whichever feature is asking. A
        // different key (Settings testing a new one) is not halted.
        guard !(account.isHalted && key == identity.apiKey) else { return nil }
        guard var url = url(endpointID, parameter: parameter, key: key) else { return nil }
        if !query.isEmpty, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.queryItems = (components.queryItems ?? []) + query
            guard let extended = components.url else { return nil }
            url = extended
        }
        guard reserve(endpointID, key: key) else { return nil }
        return TornPreparedRequest(endpointID: endpointID, parameter: parameter, url: url, identity: identity, key: key)
    }

    private func prepareAndSend<Value>(
        _ endpointID: String,
        parameter: Int?,
        query: [URLQueryItem],
        key: String?,
        send: (TornPreparedRequest) async -> TornFetch<Value>
    ) async -> TornFetch<Value> {
        guard !Task.isCancelled else { return .superseded }
        guard let request = prepare(endpointID, parameter: parameter, query: query, key: key) else {
            return .skipped(denial(endpointID, key: key))
        }
        return await send(request)
    }

    func fetch<Value>(_ endpointID: String, parameter: Int? = nil, query: [URLQueryItem] = [],
                      key: String? = nil,
                      decode: @escaping @Sendable (Data, [String: Any]) -> Value?) async -> TornFetch<Value> {
        await prepareAndSend(endpointID, parameter: parameter, query: query, key: key) { request in
            await send(request, decode: decode)
        }
    }

    func send<Value>(_ request: TornPreparedRequest,
                     decode: @escaping @Sendable (Data, [String: Any]) -> Value?) async -> TornFetch<Value> {
        let session = self.session
        return await send(request) { url in
            try await TornAPIClient.loadJSON(from: url, session: session, decode: decode)
        }
    }

    func fetchDecodable<Value: Decodable>(
        _ endpointID: String,
        as type: Value.Type = Value.self,
        parameter: Int? = nil,
        query: [URLQueryItem] = [],
        key: String? = nil,
        makeDecoder: @escaping @Sendable () -> JSONDecoder = { JSONDecoder() }
    ) async -> TornFetch<Value> {
        await prepareAndSend(endpointID, parameter: parameter, query: query, key: key) { request in
            await sendDecodable(request, as: type, makeDecoder: makeDecoder)
        }
    }

    func sendDecodable<Value: Decodable>(
        _ request: TornPreparedRequest,
        as type: Value.Type = Value.self,
        makeDecoder: @escaping @Sendable () -> JSONDecoder = { JSONDecoder() }
    ) async -> TornFetch<Value> {
        let session = self.session
        return await send(request) { url in
            try await TornAPIClient.loadDecodable(type, from: url, session: session, makeDecoder: makeDecoder)
        }
    }

    /// `transport` turns the URL into a classified response; the user snapshot uses its own
    /// so it can stamp receipt before decoding off the main actor.
    func send<Value>(_ request: TornPreparedRequest,
                     transport: (URL) async throws -> TornServiceResult<Value>) async -> TornFetch<Value> {
        let id = request.endpointID
        let token = UUID()
        inFlightTokens[id] = token
        setInFlight(true, for: id)
        defer {
            if inFlightTokens[id] == token {
                inFlightTokens[id] = nil
                setInFlight(false, for: id)
            }
        }
        let start = Date()
        let result: TornServiceResult<Value>
        do {
            result = try await transport(request.url)
        } catch {
            guard account.isCurrent(request.identity) else { return .superseded }
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                record(request, .cancelled, since: start, bytes: 0)
                return .superseded
            }
            let mapped = (error as? URLError).map(TornAPIError.from(urlError:))
            record(request, mapped?.classification == .offline ? .offline : .error, since: start, bytes: 0,
                   errorClass: mapped?.classification ?? .transport)
            return .failed(.transport(mapped))
        }
        guard !Task.isCancelled, account.isCurrent(request.identity) else { return .superseded }
        return conclude(result, for: request, since: start)
    }

    private func conclude<Value>(_ result: TornServiceResult<Value>, for request: TornPreparedRequest,
                         since start: Date) -> TornFetch<Value> {
        let id = request.endpointID
        let isOwnKey = request.key == account.apiKey
        switch result {
        case .success(let value, let bytes):
            if isOwnKey {
                gate.noteSuccess(for: id)
            }
            record(request, .ok, since: start, bytes: bytes)
            return .loaded(value)
        case .apiError(let error, let bytes) where error.classification == .notAvailable:
            if isOwnKey {
                gate.noteSuccess(for: id)
            }
            record(request, .ok, since: start, bytes: bytes)
            return .nothingToServe(code: error.tornCode ?? 0)
        case .apiError(let error, let bytes):
            if isOwnKey {
                if error.isAccountWide {
                    // Handled before recording: a permanent-key halt resets account state, and
                    // the failure that caused it must still be in the health readout afterwards.
                    onAccountError(error, id)
                    record(request, .error, since: start, bytes: bytes, errorClass: error.classification)
                } else {
                    record(request, .error, since: start, bytes: bytes, errorClass: error.classification)
                    gate.note(error, for: id)
                    if let pause = error.pauseDuration {
                        requesterLogger.warning(
                            "Paused \(id) for \(Int(pause))s after \(error.classification.rawValue) (code \(error.tornCode ?? -1))"
                        )
                    }
                }
            } else {
                record(request, .error, since: start, bytes: bytes, errorClass: error.classification)
                if error.classification == .ipBlocked {
                    gate.noteAccountWideFailure(error)
                    if let pause = error.pauseDuration {
                        requesterLogger.warning(
                            "Paused all endpoints for \(Int(pause))s after \(error.classification.rawValue) (code \(error.tornCode ?? -1))"
                        )
                    }
                }
            }
            return .failed(.api(error))
        case .httpError(let status, let bytes):
            record(request, .error, since: start, bytes: bytes, errorClass: .temporaryBackend)
            return .failed(.http(status))
        case .malformed(let bytes):
            record(request, .error, since: start, bytes: bytes, errorClass: .malformedResponse)
            return .failed(.malformed)
        }
    }

    /// Records against the request, so a per-item endpoint keeps one entry per item.
    private func record(_ request: TornPreparedRequest, _ outcome: EndpointOutcome, since start: Date, bytes: Int,
                        errorClass: TornErrorClass? = nil) {
        health.record(endpointID: request.endpointID, item: request.parameter, outcome: outcome,
                      latencyMs: Int(Date().timeIntervalSince(start) * 1000),
                      responseBytes: bytes, errorClass: errorClass)
    }

    func record(_ endpointID: String, _ outcome: EndpointOutcome, since start: Date, bytes: Int,
                errorClass: TornErrorClass? = nil) {
        health.record(endpointID: endpointID, outcome: outcome,
                      latencyMs: Int(Date().timeIntervalSince(start) * 1000),
                      responseBytes: bytes, errorClass: errorClass)
    }

    private func reserve(_ endpointID: String, key: String? = nil) -> Bool {
        guard let endpoint = TornEndpointRegistry.endpoint(id: endpointID) else {
            requesterLogger.error("Request skipped for \(endpointID): not in the endpoint registry")
            return false
        }
        if let denial = denial(endpointID, key: key) {
            // Debug, not warning: a skip is the gate working, and a factionless player
            // would otherwise log "faction/basic denied" every thirty seconds.
            requesterLogger.debug("Request skipped for \(endpointID): \(denial.label)")
            return false
        }
        budget.record(endpoint)
        if (key ?? account.apiKey) == account.apiKey {
            lastAttempt[endpointID] = time.now
        }
        return true
    }
}
