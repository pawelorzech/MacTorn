import Foundation
@testable import MacTorn

/// Mock network session for testing API calls
final class MockNetworkSession: NetworkSession, @unchecked Sendable {
    var mockData: Data?
    var mockResponse: URLResponse?
    var mockError: Error?
    var requestedURLs: [URL] = []
    var requestedRequests: [URLRequest] = []

    /// `AppState.fetchData` fans out several `session.data(for:)` calls concurrently
    /// (user v1 + faction + v2-user), each landing on a background thread. Guard all
    /// shared-state access so the concurrent `requestedURLs.append` and field reads
    /// aren't a data race (which showed up as intermittent test failures).
    private let lock = NSLock()

    init(mockData: Data? = nil, mockResponse: URLResponse? = nil, mockError: Error? = nil) {
        self.mockData = mockData
        self.mockResponse = mockResponse
        self.mockError = mockError
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lock.lock()
        defer { lock.unlock() }

        requestedRequests.append(request)
        if let url = request.url {
            requestedURLs.append(url)
        }

        if let error = mockError {
            throw error
        }

        let response = mockResponse ?? HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.torn.com")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!

        return (mockData ?? Data(), response)
    }

    // MARK: - Observation

    /// A snapshot of every URL requested so far, safe to read while requests are in flight.
    var seenURLs: [URL] { lock.withLock { requestedURLs } }

    /// Every request sent so far (headers included), safe to read while requests are in flight.
    var seenRequests: [URLRequest] { lock.withLock { requestedRequests } }

    /// How many requests went to `path` (e.g. "/v2/key/info").
    func requests(to path: String) -> Int { seenURLs.filter { $0.path == path }.count }

    /// How many user fast polls went out; each poll carries the `bars` selection.
    var userPollCount: Int {
        seenURLs.filter { $0.path == "/user" && ($0.query ?? "").contains("bars") }.count
    }

    // MARK: - Helper Methods

    /// Set up successful response with JSON data
    func setSuccessResponse(json: [String: Any]) throws {
        mockData = try JSONSerialization.data(withJSONObject: json)
        mockResponse = HTTPURLResponse(
            url: URL(string: "https://api.torn.com")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )
        mockError = nil
    }

    /// Set up HTTP error response
    func setHTTPError(statusCode: Int) {
        mockData = Data()
        mockResponse = HTTPURLResponse(
            url: URL(string: "https://api.torn.com")!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )
        mockError = nil
    }

    /// Set up Torn API error response (nested `error` object). `statusCode` other than 200
    /// mimics v2 with `X-Http-Status-Codes: true` (Torn's default from 2027-06-01), which
    /// keeps the same body: seen live as 401 + `{"error":{"code":2,"error":"Incorrect key"}}`.
    func setTornAPIError(code: Int, message: String, statusCode: Int = 200) throws {
        let errorJSON: [String: Any] = [
            "error": [
                "code": code,
                "error": message
            ]
        ]
        mockData = try JSONSerialization.data(withJSONObject: errorJSON)
        mockResponse = HTTPURLResponse(
            url: URL(string: "https://api.torn.com")!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )
        mockError = nil
    }

    /// Set up Torn API error response in the **v2 envelope** — `code` and `error`
    /// as sibling top-level keys, exactly as the Torn OpenAPI spec defines for the
    /// v2 endpoints (market, forum). HTTP status is 200, per Torn's contract.
    func setTornAPIErrorV2(code: Int, message: String) throws {
        let errorJSON: [String: Any] = [
            "code": code,
            "error": message
        ]
        mockData = try JSONSerialization.data(withJSONObject: errorJSON)
        mockResponse = HTTPURLResponse(
            url: URL(string: "https://api.torn.com")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )
        mockError = nil
    }

    /// Set up network error
    func setNetworkError(_ error: Error) {
        mockData = nil
        mockResponse = nil
        mockError = error
    }
}

// MARK: - Test Errors

enum MockNetworkError: Error {
    case connectionFailed
}
