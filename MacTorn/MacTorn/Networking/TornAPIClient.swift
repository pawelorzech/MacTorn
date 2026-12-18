import Foundation

/// The one place MacTorn turns a built Torn API URL into the request it actually sends.
///
/// 1. On API v2 the key leaves the URL. Torn's OpenAPI document declares an
///    `Authorization: ApiKey <key>` header, and a key in a query string ends up in every logged,
///    cached or crash-reported URL. v1 has no documented header form, so v1 URLs keep `key=` and
///    `tornRedactedURL` remains the guard there.
/// 2. The URL cache is bypassed. Torn may already serve a response up to ~30 s old; stacking
///    `URLCache` on top of that leaves countdowns minutes stale.
enum TornAPIClient {
    /// Sent as `comment` on every request. Torn surfaces it in the key owner's key log
    /// (`/v2/key/log`), which is how a user tells MacTorn's calls apart from those of
    /// every other tool they have handed the same key to.
    static let comment = "MacTorn"

    /// Header name Torn documents for key auth.
    static let authorizationHeader = "Authorization"

    /// Header that makes API v2 answer errors with their real HTTP status.
    static let statusCodesHeader = "X-Http-Status-Codes"

    /// True for the `/v2/...` paths, the only ones where header auth is documented.
    static func usesHeaderAuth(_ url: URL) -> Bool {
        url.path.hasPrefix("/v2/") || url.path == "/v2"
    }

    /// Builds the request for `url`, relocating the key into the Authorization header
    /// where Torn supports it. Returns the URL unchanged when it carries no `key` item.
    static func request(for url: URL) -> URLRequest {
        var request = keyedRequest(for: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if usesHeaderAuth(url) {
            // Ask v2 for real HTTP statuses on errors (429, 401, 5xx) instead of 200 with an
            // error body. Torn makes this the default on 2027-06-01; sending it now keeps the
            // non-200 path (`tornAPIError(inNon200Body:)`) exercised before the switch.
            request.setValue("true", forHTTPHeaderField: statusCodesHeader)
        }
        return request
    }

    /// The request with the key moved into the Authorization header where Torn supports it.
    private static func keyedRequest(for url: URL) -> URLRequest {
        guard usesHeaderAuth(url),
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems,
              let key = items.first(where: { $0.name == "key" })?.value,
              !key.isEmpty
        else { return URLRequest(url: url) }

        let remaining = items.filter { $0.name != "key" }
        comps.queryItems = remaining.isEmpty ? nil : remaining
        var request = URLRequest(url: comps.url ?? url)
        request.setValue("ApiKey \(key)", forHTTPHeaderField: authorizationHeader)
        return request
    }
}

/// Returns a log-safe description of an api.torn.com URL: scheme://host/path?[sorted-query-keys].
/// Strips every query *value* — Torn API keys travel in the `key` query param, so any
/// `absoluteString` interpolated into a log call would leak the key into os_log / Console.app.
/// Always use this instead of `url.absoluteString` in logger statements.
func tornRedactedURL(_ url: URL) -> String {
    let scheme = url.scheme ?? "?"
    let host = url.host ?? "?"
    let path = url.path
    let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
    let keys = (comps?.queryItems?.map(\.name).sorted() ?? []).joined(separator: ",")
    if keys.isEmpty {
        return "\(scheme)://\(host)\(path)"
    }
    return "\(scheme)://\(host)\(path)?[\(keys)]"
}

/// The classified Torn error in an HTTP 200 response, or nil when the payload is not an error
/// envelope (non-200 bodies go through `tornAPIError(inNon200Body:)`). Torn reports errors as
/// HTTP 200 by default in two shapes, so the envelope, not the status code, is the source of
/// truth: v1 nests `{"error": {"code": Int, "error": String}}`, v2 puts `{"code": Int,
/// "error": String}` at the top level. Parsing only the v1 shape would swallow every v2 error.
func tornAPIError(in json: [String: Any]) -> TornAPIError? {
    if let nested = json["error"] as? [String: Any] {
        let code = nested["code"] as? Int ?? 0
        let message = nested["error"] as? String ?? ""
        return TornAPIError.classify(code: code, message: message)
    }
    if let code = json["code"] as? Int, let message = json["error"] as? String {
        return TornAPIError.classify(code: code, message: message)
    }
    return nil
}

private enum TornErrorEnvelopeKeys: String, CodingKey {
    case error, code
}

/// Decodable counterpart to `tornAPIError(in:)`: inspects top-level `error` and `code` keys
/// on an already-parsed `Decoder` for v1 nested (`{"error": {"code": Int, "error": String}}`)
/// and v2 top-level (`{"code": Int, "error": String}`) Torn error envelopes.
/// Throws if the root value is not a keyed JSON object.
func tornAPIError(in decoder: Decoder) throws -> TornAPIError? {
    let container = try decoder.container(keyedBy: TornErrorEnvelopeKeys.self)
    if let nested = try? container.nestedContainer(keyedBy: TornErrorEnvelopeKeys.self, forKey: .error) {
        let code = (try? nested.decode(Int.self, forKey: .code)) ?? 0
        let message = (try? nested.decode(String.self, forKey: .error)) ?? ""
        return TornAPIError.classify(code: code, message: message)
    }
    if let code = try? container.decode(Int.self, forKey: .code),
       let message = try? container.decode(String.self, forKey: .error) {
        return TornAPIError.classify(code: code, message: message)
    }
    return nil
}

/// The Torn error in a response that did not come back as HTTP 200, or nil when it carries none.
/// Since 2026-12-01 API v2 answers errors with their real status (401, 403, 404, 429, 5xx) when
/// a request sends `X-Http-Status-Codes: true`, and Torn makes that the default on 2027-06-01;
/// the body is the same envelope either way (seen live: 401 + `{"error":{"code":2,…}}`). Both
/// an integer `code` and a string `error` are required, so an edge page (Cloudflare's 403/404
/// HTML) or some proxy's JSON stays a transport failure and can never halt a good key.
func tornAPIError(inNon200Body data: Data) -> TornAPIError? {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    let envelope = json["error"] as? [String: Any] ?? json
    guard let number = envelope["code"] as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID(),
          let code = envelope["code"] as? Int,
          let message = envelope["error"] as? String else { return nil }
    return TornAPIError.classify(code: code, message: message)
}

enum TornServiceResult<Value> {
    case success(Value, responseBytes: Int)
    case apiError(TornAPIError, responseBytes: Int)
    case httpError(statusCode: Int, responseBytes: Int)
    case malformed(responseBytes: Int)
}

/// Single-pass envelope for HTTP 200 Torn API `Decodable` responses. Inspects top-level
/// `error` and `code` keys first so v1 nested (`{"error": {"code": Int, "error": String}}`)
/// and v2 top-level (`{"code": Int, "error": String}`) error envelopes are always classified
/// as `.apiError` — even when `Value` has all-optional properties or lenient decoding.
/// Otherwise decodes `Value(from: decoder)` from the same decoder in one pass.
enum TornDecodableEnvelope<Value: Decodable>: Decodable {
    case apiError(TornAPIError)
    case value(Value)

    init(from decoder: Decoder) throws {
        if let error = try tornAPIError(in: decoder) {
            self = .apiError(error)
            return
        }
        self = .value(try Value(from: decoder))
    }
}

extension TornAPIClient {
    private static func load<Value>(
        from url: URL,
        session: NetworkSession,
        parse: @Sendable (Data) -> TornServiceResult<Value>
    ) async throws -> TornServiceResult<Value> {
        try Task.checkCancellation()
        let (data, response) = try await session.data(for: request(for: url))
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            // Torn's own error wins over the status; a body is never decoded as data here.
            if response is HTTPURLResponse, let error = tornAPIError(inNon200Body: data) {
                return .apiError(error, responseBytes: data.count)
            }
            return .httpError(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0,
                              responseBytes: data.count)
        }
        let result = parse(data)
        if case .success = result {
            try Task.checkCancellation()
        }
        return result
    }

    /// Transport and decoding run outside the main actor; only callers publish state.
    static func loadJSON<Value>(
        from url: URL,
        session: NetworkSession,
        decode: @Sendable (Data, [String: Any]) -> Value?
    ) async throws -> TornServiceResult<Value> {
        try await load(from: url, session: session) { data in
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .malformed(responseBytes: data.count)
            }
            if let error = tornAPIError(in: json) {
                return .apiError(error, responseBytes: data.count)
            }
            guard let value = decode(data, json) else { return .malformed(responseBytes: data.count) }
            return .success(value, responseBytes: data.count)
        }
    }

    /// Single-pass transport and `Decodable` decoding outside the main actor. Avoids the eager
    /// `JSONSerialization.jsonObject` pass of `loadJSON` while preserving exact cancellation,
    /// non-200 error classification, HTTP 200 error envelope detection, and malformed semantics.
    static func loadDecodable<Value: Decodable>(
        _ type: Value.Type = Value.self,
        from url: URL,
        session: NetworkSession,
        makeDecoder: @Sendable () -> JSONDecoder = { JSONDecoder() }
    ) async throws -> TornServiceResult<Value> {
        try await load(from: url, session: session) { data in
            let decoder = makeDecoder()
            guard let envelope = try? decoder.decode(TornDecodableEnvelope<Value>.self, from: data) else {
                return .malformed(responseBytes: data.count)
            }
            switch envelope {
            case .apiError(let error):
                return .apiError(error, responseBytes: data.count)
            case .value(let value):
                return .success(value, responseBytes: data.count)
            }
        }
    }
}
