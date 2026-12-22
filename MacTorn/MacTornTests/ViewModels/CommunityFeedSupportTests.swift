import Foundation
import Observation
import XCTest
@testable import MacTorn

private final class ObservationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var triggered = false

    func mark() {
        lock.withLock { triggered = true }
    }

    var isTriggered: Bool {
        lock.withLock { triggered }
    }
}

private actor ControllerSuspendGate {
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitForRelease() async {
        entered = true
        for waiter in enteredWaiters {
            waiter.resume()
        }
        enteredWaiters.removeAll()
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enteredWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        for waiter in releaseWaiters {
            waiter.resume()
        }
        releaseWaiters.removeAll()
    }
}

@MainActor
final class CommunityFeedSupportTests: XCTestCase {

    // MARK: - parseInt

    func testParseIntHandlesIntsDoublesNSNumbersStringsAndRejectsBooleansAndOverflows() throws {
        XCTAssertNil(CommunityFeedSupport.parseInt(nil))
        XCTAssertEqual(CommunityFeedSupport.parseInt(0), 0)
        XCTAssertEqual(CommunityFeedSupport.parseInt(1), 1)
        XCTAssertEqual(CommunityFeedSupport.parseInt(-42), -42)
        XCTAssertEqual(CommunityFeedSupport.parseInt(1_700_000_000), 1_700_000_000)

        // Real booleans are rejected while numeric 0 and 1 NSNumbers succeed.
        XCTAssertNil(CommunityFeedSupport.parseInt(true))
        XCTAssertNil(CommunityFeedSupport.parseInt(false))
        XCTAssertNil(CommunityFeedSupport.parseInt(NSNumber(value: true)))
        XCTAssertNil(CommunityFeedSupport.parseInt(NSNumber(value: false)))
        XCTAssertEqual(CommunityFeedSupport.parseInt(NSNumber(value: 0)), 0)
        XCTAssertEqual(CommunityFeedSupport.parseInt(NSNumber(value: 1)), 1)

        // Verify JSONSerialization bridging distinguishes JSON booleans from 0/1 numbers.
        let jsonData = Data(#"{"boolTrue": true, "boolFalse": false, "zero": 0, "one": 1, "float": 42.9, "str": " 123 "}"#.utf8)
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        XCTAssertNil(CommunityFeedSupport.parseInt(decoded["boolTrue"]))
        XCTAssertNil(CommunityFeedSupport.parseInt(decoded["boolFalse"]))
        XCTAssertEqual(CommunityFeedSupport.parseInt(decoded["zero"]), 0)
        XCTAssertEqual(CommunityFeedSupport.parseInt(decoded["one"]), 1)
        XCTAssertEqual(CommunityFeedSupport.parseInt(decoded["float"]), 42)
        XCTAssertEqual(CommunityFeedSupport.parseInt(decoded["str"]), 123)

        // Finite Double values within Int.min / 2 ... Int.max / 2 convert; non-finite/out-of-bounds fail.
        XCTAssertEqual(CommunityFeedSupport.parseInt(123.75 as Double), 123)
        XCTAssertEqual(CommunityFeedSupport.parseInt(-99.2 as Double), -99)
        XCTAssertNil(CommunityFeedSupport.parseInt(Double.nan))
        XCTAssertNil(CommunityFeedSupport.parseInt(Double.infinity))
        XCTAssertNil(CommunityFeedSupport.parseInt(-Double.infinity))
        XCTAssertNil(CommunityFeedSupport.parseInt(Double(Int.max)))
        XCTAssertNil(CommunityFeedSupport.parseInt(Double(Int.min)))

        // NSNumber with out-of-bounds double is rejected.
        XCTAssertNil(CommunityFeedSupport.parseInt(NSNumber(value: Double.infinity)))
        XCTAssertNil(CommunityFeedSupport.parseInt(NSNumber(value: 1e30)))

        // Strings are trimmed and parsed strictly as integers.
        XCTAssertEqual(CommunityFeedSupport.parseInt("  987 \n"), 987)
        XCTAssertEqual(CommunityFeedSupport.parseInt("-15"), -15)
        XCTAssertNil(CommunityFeedSupport.parseInt(""))
        XCTAssertNil(CommunityFeedSupport.parseInt("   "))
        XCTAssertNil(CommunityFeedSupport.parseInt("12.34"))
        XCTAssertNil(CommunityFeedSupport.parseInt("abc"))

        // Unsupported types return nil.
        XCTAssertNil(CommunityFeedSupport.parseInt(["1"]))
        XCTAssertNil(CommunityFeedSupport.parseInt(["value": 1]))
    }

    // MARK: - Timestamp Validation & Delegation

    func testValidatedTimestampBoundsAndLimitDelegation() {
        XCTAssertEqual(CommunityFeedSupport.maxTimestamp, 4_102_444_800)
        XCTAssertEqual(ForeignStockLimits.maxTimestamp, CommunityFeedSupport.maxTimestamp)
        XCTAssertEqual(NPCLootLimits.maxTimestamp, CommunityFeedSupport.maxTimestamp)

        let cases: [(Int, Int)] = [
            (-100, 0),
            (0, 0),
            (1, 1),
            (1_700_000_000, 1_700_000_000),
            (CommunityFeedSupport.maxTimestamp, CommunityFeedSupport.maxTimestamp),
            (CommunityFeedSupport.maxTimestamp + 1, 0),
        ]

        for (input, expected) in cases {
            XCTAssertEqual(CommunityFeedSupport.validatedTimestamp(input), expected)
            XCTAssertEqual(ForeignStockLimits.validatedTimestamp(input), expected)
            XCTAssertEqual(NPCLootLimits.validatedTimestamp(input), expected)
        }
    }

    // MARK: - Anonymous JSON Request Builder

    func testMakeAnonymousJSONRequestSetsExpectedHeadersPolicyAndNoCredentials() throws {
        let url = try XCTUnwrap(URL(string: "https://yata.yt/api/v1/travel/export/"))
        let request = CommunityFeedSupport.makeAnonymousJSONRequest(url: url)

        XCTAssertEqual(request.url, url)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.timeoutInterval, 10)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "MacTorn")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.allHTTPHeaderFields?.count, 2)

        let customTimeoutRequest = CommunityFeedSupport.makeAnonymousJSONRequest(url: url, timeout: 25)
        XCTAssertEqual(customTimeoutRequest.timeoutInterval, 25)
    }

    // MARK: - Refresh Controller Cooldown & Backoff Windows

    func testRefreshControllerCooldownAndNextAllowedAttemptWindow() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let controller = CommunityFeedRefreshController(time: clock)

        XCTAssertEqual(controller.minimumRefreshCooldown, 60)
        XCTAssertEqual(controller.generation, 0)
        XCTAssertFalse(controller.isLoading)
        XCTAssertNil(controller.lastAttemptAt)
        XCTAssertNil(controller.nextAllowedAttemptAt)
        XCTAssertTrue(controller.canRefreshNow)
        XCTAssertEqual(controller.secondsUntilNextRefresh(), 0)

        await controller.startAndAwaitFetch(
            origin: .foreground,
            isEnabled: { true },
            operation: { "ok" },
            onComplete: { _, _ in nil }
        )

        XCTAssertEqual(controller.lastAttemptAt, clock.now)
        XCTAssertFalse(controller.canRefreshNow)
        XCTAssertEqual(controller.secondsUntilNextRefresh(), 60)

        // Clock stepping backwards clamps elapsed to 0 rather than exceeding cooldown.
        let earlier = clock.now.addingTimeInterval(-30)
        XCTAssertEqual(controller.secondsUntilNextRefresh(at: earlier), 60)

        // Fractional remaining seconds round up via ceil.
        XCTAssertEqual(controller.secondsUntilNextRefresh(at: clock.now.addingTimeInterval(59.2)), 1)
        XCTAssertEqual(controller.secondsUntilNextRefresh(at: clock.now.addingTimeInterval(60)), 0)

        // Explicit nextAllowedAttemptAt overrides the default cooldown window.
        controller.setNextAllowedAttemptAt(clock.now.addingTimeInterval(180))
        XCTAssertEqual(controller.secondsUntilNextRefresh(), 180)
        clock.advance(180)
        XCTAssertTrue(controller.canRefreshNow)
        XCTAssertEqual(controller.secondsUntilNextRefresh(), 0)
    }

    // MARK: - Refresh Controller Cancellation & Generation Gating

    func testRefreshControllerGuardsDisabledAndOverlappingFetches() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let controller = CommunityFeedRefreshController(time: clock)

        let disabledTask = controller.startFetch(
            origin: .foreground,
            isEnabled: { false },
            operation: { "ignored" },
            onComplete: { _, _ in nil }
        )
        XCTAssertNil(disabledTask)
        XCTAssertEqual(controller.generation, 0)
        XCTAssertFalse(controller.isLoading)

        let gate = ControllerSuspendGate()
        let firstTask = controller.startFetch(
            origin: .foreground,
            isEnabled: { true },
            operation: {
                await gate.waitForRelease()
                return "first"
            },
            onComplete: { _, _ in nil }
        )
        XCTAssertNotNil(firstTask)
        await gate.waitUntilEntered()
        XCTAssertTrue(controller.isLoading)

        // Overlapping startFetch while already loading is rejected.
        let overlappingTask = controller.startFetch(
            origin: .backgroundPolling,
            isEnabled: { true },
            operation: { "second" },
            onComplete: { _, _ in nil }
        )
        XCTAssertNil(overlappingTask)
        XCTAssertEqual(controller.activeFetchOrigin, .foreground)

        await gate.release()
        await firstTask?.value
        XCTAssertFalse(controller.isLoading)
        XCTAssertNil(controller.fetchTask)
        XCTAssertNil(controller.activeFetchOrigin)
    }

    func testCancelBackgroundPollingFetchOnlyCancelsBackgroundOriginAndGenerationBlocksStaleCompletion() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let controller = CommunityFeedRefreshController(time: clock)

        // 1. Foreground fetch survives cancelBackgroundPollingFetch().
        let foregroundGate = ControllerSuspendGate()
        let foregroundCompleted = ObservationFlag()
        let foregroundTask = controller.startFetch(
            origin: .foreground,
            isEnabled: { true },
            operation: {
                await foregroundGate.waitForRelease()
                return "foreground"
            },
            onComplete: { _, _ in
                foregroundCompleted.mark()
                return nil
            }
        )
        await foregroundGate.waitUntilEntered()
        XCTAssertEqual(controller.activeFetchOrigin, .foreground)

        controller.cancelBackgroundPollingFetch()
        XCTAssertTrue(controller.isLoading)
        XCTAssertNotNil(controller.fetchTask)

        await foregroundGate.release()
        await foregroundTask?.value
        XCTAssertTrue(foregroundCompleted.isTriggered)
        XCTAssertFalse(controller.isLoading)

        // 2. Background polling fetch is cancelled and its stale completion is dropped.
        let backgroundGate = ControllerSuspendGate()
        let backgroundCompleted = ObservationFlag()
        let backgroundTask = controller.startFetch(
            origin: .backgroundPolling,
            isEnabled: { true },
            operation: {
                await backgroundGate.waitForRelease()
                return "background"
            },
            onComplete: { _, _ in
                backgroundCompleted.mark()
                return nil
            }
        )
        await backgroundGate.waitUntilEntered()
        let generationBeforeCancel = controller.generation
        XCTAssertEqual(controller.activeFetchOrigin, .backgroundPolling)

        controller.cancelBackgroundPollingFetch()
        XCTAssertEqual(controller.generation, generationBeforeCancel &+ 1)
        XCTAssertFalse(controller.isLoading)
        XCTAssertNil(controller.fetchTask)
        XCTAssertNil(controller.activeFetchOrigin)

        await backgroundGate.release()
        await backgroundTask?.value
        XCTAssertFalse(backgroundCompleted.isTriggered, "cancelled generation must never invoke onComplete")
    }

    func testPostFinishCallbackRunsAfterControllerClearsLoadingState() async {
        @MainActor
        final class ObservedState {
            var loadingDuringOnComplete: Bool?
            var loadingDuringPostFinish: Bool?
            var taskDuringPostFinish: Bool?
            var originDuringPostFinish: CommunityFeedFetchOrigin?
        }

        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let controller = CommunityFeedRefreshController(time: clock)
        let observed = ObservedState()

        await controller.startAndAwaitFetch(
            origin: .foreground,
            isEnabled: { true },
            operation: { 42 },
            onComplete: { _, _ in
                observed.loadingDuringOnComplete = controller.isLoading
                return {
                    observed.loadingDuringPostFinish = controller.isLoading
                    observed.taskDuringPostFinish = controller.fetchTask != nil
                    observed.originDuringPostFinish = controller.activeFetchOrigin
                }
            }
        )

        XCTAssertEqual(observed.loadingDuringOnComplete, true)
        XCTAssertEqual(observed.loadingDuringPostFinish, false)
        XCTAssertEqual(observed.taskDuringPostFinish, false)
        XCTAssertNil(observed.originDuringPostFinish)
    }

    // MARK: - Store Observation Forwarding & Typealiases

    func testStoresForwardObservationForLoadingAndAttemptTimestamps() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))

        // Verify FetchOrigin typealiases match the shared enum.
        let foreignOrigin: ForeignStockStore.FetchOrigin = CommunityFeedFetchOrigin.backgroundPolling
        let lootOrigin: NPCLootStore.FetchOrigin = CommunityFeedFetchOrigin.foreground
        XCTAssertEqual(foreignOrigin, .backgroundPolling)
        XCTAssertEqual(lootOrigin, .foreground)

        let stockStore = ForeignStockStore(
            session: MockNetworkSession(),
            defaults: .createMockDefaults(),
            time: clock
        )
        stockStore.setEnabled(true)

        let stockLoadingChanged = ObservationFlag()
        withObservationTracking {
            _ = stockStore.isLoading
        } onChange: {
            stockLoadingChanged.mark()
        }
        stockStore.refreshManually(isConnected: true)
        XCTAssertTrue(stockLoadingChanged.isTriggered, "ForeignStockStore.isLoading must emit Observation notifications")
        await stockStore.fetchTask?.value

        let lootStore = NPCLootStore(
            session: MockNetworkSession(),
            defaults: .createMockDefaults(),
            time: clock
        )
        lootStore.setEnabled(true)

        let lootLoadingChanged = ObservationFlag()
        withObservationTracking {
            _ = lootStore.isLoading
        } onChange: {
            lootLoadingChanged.mark()
        }
        lootStore.refreshManually(isConnected: true)
        XCTAssertTrue(lootLoadingChanged.isTriggered, "NPCLootStore.isLoading must emit Observation notifications")
        await lootStore.fetchTask?.value
    }
}
