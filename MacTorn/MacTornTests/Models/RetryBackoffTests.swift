import XCTest
@testable import MacTorn

final class RetryBackoffTests: XCTestCase {
    func testRetryBackoffLadderCapsAtThirtyMinutesAndClearsOnSuccess() {
        var backoff = RetryBackoff()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        for expected: TimeInterval in [60, 300, 1_800, 1_800] {
            backoff.fail(at: t0)
            XCTAssertEqual(backoff.retryAfter, t0.addingTimeInterval(expected))
        }
        XCTAssertFalse(backoff.allows(at: t0.addingTimeInterval(1_799)))
        XCTAssertTrue(backoff.allows(at: t0.addingTimeInterval(1_800)))
        backoff.succeed()
        XCTAssertTrue(backoff.allows(at: t0))
    }

    func testCustomLadderAndMinimumDelayOverride() {
        var backoff = RetryBackoff(ladder: [120, 300, 600, 1_800])
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        // minimumDelay larger than ladder step wins
        backoff.fail(at: t0, minimumDelay: 250)
        XCTAssertEqual(backoff.failures, 1)
        XCTAssertEqual(backoff.retryAfter, t0.addingTimeInterval(250))

        // minimumDelay smaller than ladder step falls back to ladder step
        backoff.fail(at: t0, minimumDelay: 60)
        XCTAssertEqual(backoff.failures, 2)
        XCTAssertEqual(backoff.retryAfter, t0.addingTimeInterval(300))

        // subsequent failures continue along custom ladder
        backoff.fail(at: t0)
        XCTAssertEqual(backoff.failures, 3)
        XCTAssertEqual(backoff.retryAfter, t0.addingTimeInterval(600))

        backoff.fail(at: t0)
        XCTAssertEqual(backoff.failures, 4)
        XCTAssertEqual(backoff.retryAfter, t0.addingTimeInterval(1_800))

        backoff.succeed()
        XCTAssertEqual(backoff.failures, 0)
        XCTAssertNil(backoff.retryAfter)
    }

    func testEmptyLadderFallsBackToDefaultLadder() {
        var backoff = RetryBackoff(ladder: [])
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        backoff.fail(at: t0)
        XCTAssertEqual(backoff.retryAfter, t0.addingTimeInterval(60))
    }
}
