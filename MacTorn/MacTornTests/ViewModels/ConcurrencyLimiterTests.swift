import XCTest
@testable import MacTorn

final class ConcurrencyLimiterTests: XCTestCase {
    private actor ConcurrencyProbe {
        private var current = 0
        private(set) var maxConcurrent = 0
        private(set) var completed: [Int] = []

        func enter() {
            current += 1
            if current > maxConcurrent {
                maxConcurrent = current
            }
        }

        func leave(_ item: Int) {
            current -= 1
            completed.append(item)
        }
    }

    func testDefaultLimitIsFour() {
        XCTAssertEqual(ConcurrencyLimiter.defaultLimit, 4)
    }

    func testRunCapsConcurrencyAtDefaultLimitOfFour() async {
        let probe = ConcurrencyProbe()
        let items = Array(0..<16)

        await ConcurrencyLimiter.run(items) { item in
            await probe.enter()
            try? await Task.sleep(for: .milliseconds(20))
            await probe.leave(item)
        }

        let maxConcurrent = await probe.maxConcurrent
        let completed = await probe.completed
        XCTAssertGreaterThan(maxConcurrent, 1, "work should execute concurrently")
        XCTAssertLessThanOrEqual(maxConcurrent, 4, "must never exceed the 4-request concurrency limit")
        XCTAssertEqual(Set(completed), Set(items))
    }

    func testRunHandlesEmptyInput() async {
        let probe = ConcurrencyProbe()
        await ConcurrencyLimiter.run([Int]()) { item in
            await probe.enter()
            await probe.leave(item)
        }
        let completed = await probe.completed
        XCTAssertTrue(completed.isEmpty)
    }

    func testRunRespectsTaskCancellation() async {
        let probe = ConcurrencyProbe()
        let task = Task {
            await ConcurrencyLimiter.run(Array(0..<20), limit: 2) { item in
                await probe.enter()
                try? await Task.sleep(for: .milliseconds(100))
                await probe.leave(item)
            }
        }

        try? await Task.sleep(for: .milliseconds(25))
        task.cancel()
        await task.value

        let completed = await probe.completed
        XCTAssertLessThan(completed.count, 20, "cancellation should prevent queued items from running")
    }

    @MainActor
    func testWithPermitCapsConcurrencyAndReturnsValues() async {
        let limiter = ConcurrencyLimiter(limit: 4)
        let probe = ConcurrencyProbe()

        let results = await withTaskGroup(of: Int?.self) { group in
            for item in 0..<12 {
                group.addTask { @MainActor in
                    await limiter.withPermit {
                        await probe.enter()
                        try? await Task.sleep(for: .milliseconds(20))
                        await probe.leave(item)
                        return item * 2
                    }
                }
            }
            var values: [Int] = []
            for await result in group {
                if let result { values.append(result) }
            }
            return values
        }

        let maxConcurrent = await probe.maxConcurrent
        XCTAssertGreaterThan(maxConcurrent, 1)
        XCTAssertLessThanOrEqual(maxConcurrent, 4)
        XCTAssertEqual(Set(results), Set((0..<12).map { $0 * 2 }))
    }

    @MainActor
    func testWithPermitCancelledWaiterDoesNotLeakPermits() async {
        let limiter = ConcurrencyLimiter(limit: 1)
        var releaseHolder: CheckedContinuation<Void, Never>?

        let holder = Task { @MainActor in
            await limiter.withPermit {
                await withCheckedContinuation { continuation in
                    releaseHolder = continuation
                }
            }
        }

        while releaseHolder == nil {
            await Task.yield()
        }

        let cancelledWaiter = Task { @MainActor in
            await limiter.withPermit { "should-not-run" }
        }
        await Task.yield()
        cancelledWaiter.cancel()
        let cancelledResult = await cancelledWaiter.value
        XCTAssertNil(cancelledResult)

        releaseHolder?.resume()
        _ = await holder.value

        let afterRelease = await limiter.withPermit { "ok" }
        XCTAssertEqual(afterRelease, "ok", "cancelling a queued waiter must not leak the permit")
    }
}
