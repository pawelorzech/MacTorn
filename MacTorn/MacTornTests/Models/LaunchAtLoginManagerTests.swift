import ServiceManagement
import XCTest
@testable import MacTorn

@MainActor
final class LaunchAtLoginManagerTests: XCTestCase {
    private enum TestError: LocalizedError {
        case registrationFailed

        var errorDescription: String? { "Registration failed" }
    }

    private final class LockedState<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value

        init(_ value: Value) {
            self.value = value
        }

        func withLock<T>(_ body: (inout Value) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }
    }

    private final class SignalGate: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)

        func signal() {
            semaphore.signal()
        }

        func wait(timeout: DispatchTime) -> DispatchTimeoutResult {
            semaphore.wait(timeout: timeout)
        }
    }

    func testInitPerformsZeroStatusReads() {
        let reads = LockedState(0)
        let manager = LaunchAtLoginManager(statusReader: {
            reads.withLock { $0 += 1 }
            return .enabled
        })

        XCTAssertEqual(reads.withLock { $0 }, 0, "init() must not synchronously query SMAppService")
        XCTAssertFalse(manager.isEnabled)
    }

    func testRefreshStatusUpdatesIsEnabledAsynchronouslyOffMainActor() async {
        let probe = LockedState<(count: Int, offMainThread: Bool)>((0, false))
        let manager = LaunchAtLoginManager(statusReader: {
            let isOffMain = !Thread.isMainThread
            probe.withLock { state in
                state.count += 1
                state.offMainThread = isOffMain
            }
            return .enabled
        })

        XCTAssertEqual(probe.withLock { $0.count }, 0)

        await manager.refreshStatus()

        let result = probe.withLock { $0 }
        XCTAssertEqual(result.count, 1)
        XCTAssertTrue(result.offMainThread, "refreshStatus() must read SMAppService status off the main thread")
        XCTAssertTrue(manager.isEnabled)
    }

    func testRefreshStatusRespectsCancellation() async {
        let (enteredStream, enteredContinuation) = AsyncStream.makeStream(of: Void.self)
        let releaseGate = SignalGate()
        defer { releaseGate.signal() }

        let manager = LaunchAtLoginManager(statusReader: {
            enteredContinuation.yield()
            enteredContinuation.finish()
            _ = releaseGate.wait(timeout: .now() + 5)
            return .enabled
        })

        let task = Task { @MainActor in
            await manager.refreshStatus()
        }

        for await _ in enteredStream { break }
        task.cancel()
        releaseGate.signal()
        await task.value

        XCTAssertFalse(manager.isEnabled, "a cancelled refreshStatus() must not update isEnabled")
    }

    func testRefreshStatusDoesNotOverwriteStateAfterUserToggle() async {
        let (enteredStream, enteredContinuation) = AsyncStream.makeStream(of: Void.self)
        let releaseGate = SignalGate()
        defer { releaseGate.signal() }

        let state = LockedState<(callIndex: Int, backingStatus: SMAppService.Status)>((0, .notRegistered))
        let manager = LaunchAtLoginManager(
            statusReader: {
                let callNumber = state.withLock { current -> Int in
                    current.callIndex += 1
                    return current.callIndex
                }
                if callNumber == 1 {
                    enteredContinuation.yield()
                    enteredContinuation.finish()
                    _ = releaseGate.wait(timeout: .now() + 5)
                    return .notRegistered
                }
                return state.withLock { $0.backingStatus }
            },
            register: {
                state.withLock { $0.backingStatus = .enabled }
            },
            unregister: {
                state.withLock { $0.backingStatus = .notRegistered }
            }
        )

        let refreshTask = Task { @MainActor in
            await manager.refreshStatus()
        }

        for await _ in enteredStream { break }

        manager.toggle()
        XCTAssertTrue(manager.isEnabled)

        releaseGate.signal()
        await refreshTask.value

        XCTAssertTrue(manager.isEnabled, "a slow initial status read must not overwrite a subsequent user toggle")
    }

    func testToggleRecordsErrorMessageOnFailure() {
        let manager = LaunchAtLoginManager(
            statusReader: { .notRegistered },
            register: { throw TestError.registrationFailed },
            unregister: {}
        )

        manager.toggle()

        XCTAssertFalse(manager.isEnabled)
        XCTAssertEqual(manager.errorMessage, "Registration failed")
    }
}
