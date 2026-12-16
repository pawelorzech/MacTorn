import XCTest
@testable import MacTorn

final class CrashReportsPreferenceTests: XCTestCase {
    private func freshDefaults() -> UserDefaults {
        let name = "crash-reports-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testCrashReportsAreOnByDefault() {
        XCTAssertTrue(CrashReportsPreference.isEnabled(in: freshDefaults()))
    }

    func testTheChoiceIsStoredAndRestored() {
        let defaults = freshDefaults()
        CrashReportsPreference.set(false, in: defaults)
        XCTAssertFalse(CrashReportsPreference.isEnabled(in: defaults))
        CrashReportsPreference.set(true, in: defaults)
        XCTAssertTrue(CrashReportsPreference.isEnabled(in: defaults))
    }

    func testTheKeyIsNotTheSentryOptInKey() {
        XCTAssertNotEqual(CrashReportsPreference.key, SentryManager.enabledKey)
    }

    func testNothingStartsWithoutTheConfigFile() {
        XCTAssertFalse(CrashReporting.shouldConfigure(hasConfigFile: false, isIsolated: false, isDebugBuild: false))
    }

    func testNothingStartsInUITestsOrDebugBuilds() {
        XCTAssertFalse(CrashReporting.shouldConfigure(hasConfigFile: true, isIsolated: true, isDebugBuild: false))
        XCTAssertFalse(CrashReporting.shouldConfigure(hasConfigFile: true, isIsolated: false, isDebugBuild: true))
    }

    func testReleaseWithTheConfigFileStarts() {
        XCTAssertTrue(CrashReporting.shouldConfigure(hasConfigFile: true, isIsolated: false, isDebugBuild: false))
    }

    func testApplyBeforeConfigureIsHarmless() {
        CrashReporting.apply(enabled: false)
        CrashReporting.apply(enabled: true)
    }
}

final class CrashReportsCopyTests: XCTestCase {
    func testPolishSpeakersGetThePolishPromise() {
        XCTAssertEqual(CrashReportsCopy.forLanguages(["pl-PL", "en-US"]).title, "Wysyłaj raporty o błędach")
        XCTAssertTrue(CrashReportsCopy.forLanguages(["pl"]).detail.hasSuffix("nigdy Twoich danych."))
    }

    func testEveryoneElseGetsEnglish() {
        XCTAssertEqual(CrashReportsCopy.forLanguages(["en-GB"]), .english)
        XCTAssertEqual(CrashReportsCopy.forLanguages([]), .english)
        XCTAssertEqual(CrashReportsCopy.english.title, "Send crash reports")
        XCTAssertTrue(CrashReportsCopy.english.detail.hasSuffix("never your data."))
    }
}
