@testable import MacTorn
import XCTest

/// Etap D — the request/record budget accounting, driven by a fake clock.
@MainActor
final class PollingCoordinatorTests: XCTestCase {
    private var clock: MutableTimeSource!
    private var coord: PollingCoordinator!

    private func endpoint(_ id: String) -> TornEndpoint {
        TornEndpointRegistry.endpoint(id: id)!
    }

    override func setUp() async throws {
        try await super.setUp()
        clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        coord = PollingCoordinator(time: clock, hardCapPerMinute: 60)
    }

    // MARK: Request counting

    func testRecordsCountRequestsInLastMinute() {
        for _ in 0 ..< 5 { coord.record(endpoint("user.fast")) }
        XCTAssertEqual(coord.requestsInLastMinute, 5)
        XCTAssertEqual(coord.requestsInLastDay, 5)
    }

    func testRequestsRollOffAfterAMinute() {
        for _ in 0 ..< 3 { coord.record(endpoint("user.fast")) }
        clock.advance(61)
        XCTAssertEqual(coord.requestsInLastMinute, 0, "older than 60s should roll off the minute window")
        XCTAssertEqual(coord.requestsInLastDay, 3, "but still within the day window")
    }

    func testRequestsRollOffAfterADay() {
        for _ in 0 ..< 3 { coord.record(endpoint("user.fast")) }
        clock.advance(24 * 60 * 60 + 1)
        XCTAssertEqual(coord.requestsInLastDay, 0)
    }

    // MARK: Hard cap gate

    func testCanMakeRequestUntilHardCap() {
        for _ in 0 ..< 59 { coord.record(endpoint("user.fast")) }
        XCTAssertTrue(coord.canMakeRequest(), "59 < 60 cap")
        coord.record(endpoint("user.fast")) // 60th within the minute
        XCTAssertFalse(coord.canMakeRequest(), "at the cap, no more requests this minute")
        clock.advance(61)
        XCTAssertTrue(coord.canMakeRequest(), "cap frees up as the window slides")
    }

    // MARK: Record (row) budget per category

    func testRowBasedEndpointAccumulatesRecordsInItsCategory() {
        coord.record(endpoint("user.activity")) // row-based, 25 rows, activity
        coord.record(endpoint("user.activity"))
        XCTAssertEqual(coord.recordsInLastDay(.activity), 50)
    }

    func testPointInTimeEndpointRecordsNoRows() {
        coord.record(endpoint("user.fast")) // point-in-time
        XCTAssertEqual(coord.recordsInLastDay(.core), 0)
        XCTAssertEqual(coord.requestsInLastDay, 1, "still counts as a request")
    }

    func testRecordsAreKeyedByCategory() {
        coord.record(endpoint("user.activity")) // activity, 25
        coord.record(endpoint("faction.news")) // faction, 25
        XCTAssertEqual(coord.recordsInLastDay(.activity), 25)
        XCTAssertEqual(coord.recordsInLastDay(.faction), 25)
        XCTAssertEqual(coord.recordsInLastDay(.forum), 0)
    }

    func testRecordsPerDayByCategoryOnlyReportsTraffic() {
        coord.record(endpoint("user.activity"))
        let byCat = coord.recordsPerDayByCategory()
        XCTAssertEqual(byCat[.activity], 25)
        XCTAssertNil(byCat[.forum], "categories with no traffic are omitted")
    }

    // MARK: Budget headroom

    func testWithinRecordBudget() {
        let coordTight = PollingCoordinator(time: clock, recordBudgetPerDayPerCategory: 40)
        coordTight.record(endpoint("user.activity")) // 25
        XCTAssertTrue(coordTight.isWithinRecordBudget(.activity), "25 < 40")
        coordTight.record(endpoint("user.activity")) // 50
        XCTAssertFalse(coordTight.isWithinRecordBudget(.activity), "50 >= 40")
    }

    // MARK: Sliding-window edge cases (regression for the O(1) rewrite)

    /// The window is defined at whole-second resolution, and the boundary is inclusive —
    /// the same `>= now - window` the Date-based array version used. At exactly 60 s the
    /// request still counts; it rolls off one second later. Bucketing may only ever
    /// over-count at the edge (the conservative side of a rate cap), never under-count.
    ///
    /// This test previously expected 0 at 60 s, which encoded the bucketed version
    /// dropping the boundary second early (audit F-07).
    func testSecondResolutionBoundaryIsStable() {
        coord.record(endpoint("user.fast"))
        clock.advance(59)
        XCTAssertEqual(coord.requestsInLastMinute, 1, "59 s later it is still inside the minute")

        clock.advance(1)
        XCTAssertEqual(coord.requestsInLastMinute, 1, "at exactly 60 s the boundary is inclusive")

        clock.advance(1)
        XCTAssertEqual(coord.requestsInLastMinute, 0, "61 s later the window has elapsed")
    }

    /// A request 59.6 s old is inside the minute. Truncating both instants to whole
    /// seconds must not push it out early and let an extra request past the cap.
    func testSubSecondRequestIsNotDroppedBeforeItsMinuteElapses() {
        clock.set(Date(timeIntervalSince1970: 1_700_000_000.9))
        coord.record(endpoint("user.fast"))

        clock.set(Date(timeIntervalSince1970: 1_700_000_060.5))

        XCTAssertEqual(coord.requestsInLastMinute, 1)
    }

    /// Bucketing must not merge counts across adjacent seconds, or a burst would be
    /// under-reported. Ten requests spread over ten seconds all count.
    func testRequestsAcrossAdjacentSecondsAllCount() {
        for _ in 0 ..< 10 {
            coord.record(endpoint("user.fast"))
            clock.advance(1)
        }
        XCTAssertEqual(coord.requestsInLastMinute, 10)
    }

    /// Row totals for a category must decay with the same day window as requests.
    func testCategoryRowTotalDecaysWithTheDayWindow() {
        coord.record(endpoint("user.activity")) // 25 rows
        clock.advance(24 * 60 * 60 - 1)
        XCTAssertEqual(coord.recordsInLastDay(.activity), 25, "one second shy of a day")
        clock.advance(2)
        XCTAssertEqual(coord.recordsInLastDay(.activity), 0, "a day and a second later it is gone")
    }

    func testSlidingWindowCompactsAndHandlesBackwardClockAfterCompaction() {
        // Push >128 distinct seconds through the minute window to trigger head compaction.
        for _ in 0 ..< 200 {
            coord.record(endpoint("user.fast"))
            _ = coord.requestsInLastMinute
            clock.advance(1)
        }
        // Inclusive 60s window at t=200 covers seconds 140...199 -> 60 requests.
        XCTAssertEqual(coord.requestsInLastMinute, 60)
        XCTAssertEqual(coord.requestsInLastDay, 200)

        // Clock moves slightly backwards into an existing active bucket.
        clock.advance(-5)
        coord.record(endpoint("user.fast"))
        XCTAssertEqual(coord.requestsInLastDay, 201)

        // Advance past a full day and verify recordsPerDayByCategory prunes expired rows cleanly.
        coord.record(endpoint("user.activity"))
        XCTAssertEqual(coord.recordsPerDayByCategory()[.activity], 25)
        clock.advance(24 * 60 * 60 + 10)
        XCTAssertTrue(coord.recordsPerDayByCategory().isEmpty)
        XCTAssertEqual(coord.requestsInLastDay, 0)
    }
}
