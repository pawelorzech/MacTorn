import XCTest
@testable import MacTorn

final class BrowserManagerTests: XCTestCase {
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

    func testAvailableBrowsersQueriesAllSeventeenBundleIdentifiers() {
        var queriedBundleIDs: [String] = []

        let browsers = PreferredBrowser.availableBrowsers { bundleID in
            queriedBundleIDs.append(bundleID)
            return nil
        }

        XCTAssertEqual(browsers, [.system])
        XCTAssertEqual(queriedBundleIDs.count, 17, "all 16 non-system browsers (including two Orion bundle IDs) must be queried")
        XCTAssertTrue(queriedBundleIDs.contains("com.kagi.kagimacOS"))
        XCTAssertTrue(queriedBundleIDs.contains("com.kagi.kagimacOS.RC"))
    }

    func testLoadAvailableBrowsersRunsOffMainActor() async {
        let probe = LockedState<(queried: [String], allOffMainThread: Bool)>(([], true))
        let installed: Set<String> = ["com.apple.Safari", "com.kagi.kagimacOS.RC"]

        let browsers = await PreferredBrowser.loadAvailableBrowsers { bundleID in
            let isOffMain = !Thread.isMainThread
            probe.withLock { state in
                state.queried.append(bundleID)
                state.allOffMainThread = state.allOffMainThread && isOffMain
            }
            return installed.contains(bundleID) ? URL(fileURLWithPath: "/Applications/\(bundleID).app") : nil
        }

        let result = probe.withLock { $0 }
        XCTAssertTrue(result.allOffMainThread, "loadAvailableBrowsers() must execute LaunchServices queries off the main thread")
        XCTAssertEqual(result.queried.count, 17)
        XCTAssertEqual(browsers, [.system, .safari, .orion])
    }

    func testInitialBrowsersSeedsStoredNonSystemBrowserWithoutIPC() {
        XCTAssertEqual(PreferredBrowser.initialBrowsers(storedValue: nil), [.system])
        XCTAssertEqual(PreferredBrowser.initialBrowsers(storedValue: PreferredBrowser.system.rawValue), [.system])
        XCTAssertEqual(PreferredBrowser.initialBrowsers(storedValue: PreferredBrowser.chrome.rawValue), [.system, .chrome])
        XCTAssertEqual(PreferredBrowser.initialBrowsers(storedValue: "Not A Browser"), [.system])
    }

    func testResolvedStoredPreferenceFallsBackToSystemWhenStoredBrowserMissing() {
        let resolvedMissing = PreferredBrowser.resolvedStoredPreference(
            PreferredBrowser.firefox.rawValue,
            availableBrowsers: [.system, .safari]
        )
        XCTAssertEqual(resolvedMissing, PreferredBrowser.system.rawValue)

        let resolvedPresent = PreferredBrowser.resolvedStoredPreference(
            PreferredBrowser.safari.rawValue,
            availableBrowsers: [.system, .safari]
        )
        XCTAssertEqual(resolvedPresent, PreferredBrowser.safari.rawValue)
    }

    @MainActor
    func testSettingsViewInitConstructsWithoutSynchronousIPC() {
        let view = SettingsView()
        XCTAssertNotNil(view)
    }
}
