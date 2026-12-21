import XCTest
@testable import MacTorn

final class ChainTests: XCTestCase {

    // MARK: - isActive Tests

    func testIsActive_inactive() throws {
        let json = TornAPIFixtures.chainInactive
        let chain = try decode(Chain.self, from: json)

        XCTAssertFalse(chain.isActive)
    }

    func testIsActive_active() throws {
        let json = TornAPIFixtures.chainActive
        let chain = try decode(Chain.self, from: json)

        XCTAssertTrue(chain.isActive)
    }

    func testIsActive_zeroCurrent() throws {
        let json: [String: Any] = [
            "current": 0,
            "maximum": 10,
            "timeout": Int(Date().timeIntervalSince1970) + 300,
            "cooldown": 0
        ]
        let chain = try decode(Chain.self, from: json)
        XCTAssertFalse(chain.isActive)
    }

    func testIsActive_zeroTimeout() throws {
        let json: [String: Any] = [
            "current": 25,
            "maximum": 100,
            "timeout": 0,
            "cooldown": 0
        ]
        let chain = try decode(Chain.self, from: json)
        XCTAssertFalse(chain.isActive)
    }

    func testIsActive_nilValues() throws {
        let json: [String: Any] = [:]
        let chain = try decode(Chain.self, from: json)
        XCTAssertFalse(chain.isActive)
    }

    // MARK: - isOnCooldown Tests

    func testIsOnCooldown_no() throws {
        let json = TornAPIFixtures.chainInactive
        let chain = try decode(Chain.self, from: json)

        XCTAssertFalse(chain.isOnCooldown)
    }

    func testIsOnCooldown_yes() throws {
        let json = TornAPIFixtures.chainOnCooldown
        let chain = try decode(Chain.self, from: json)

        XCTAssertTrue(chain.isOnCooldown)
    }

    func testIsOnCooldown_zeroCooldown() throws {
        let json: [String: Any] = [
            "current": 0,
            "maximum": 10,
            "timeout": 0,
            "cooldown": 0
        ]
        let chain = try decode(Chain.self, from: json)
        XCTAssertFalse(chain.isOnCooldown)
    }

    func testIsOnCooldown_nilCooldown() throws {
        let json: [String: Any] = [
            "current": 0,
            "maximum": 10,
            "timeout": 0
        ]
        let chain = try decode(Chain.self, from: json)
        XCTAssertFalse(chain.isOnCooldown)
    }

    // MARK: - timeoutRemaining Tests

    func testTimeoutRemaining_noTimeout() throws {
        let json: [String: Any] = [
            "current": 0,
            "maximum": 10,
            "cooldown": 0
        ]
        let chain = try decode(Chain.self, from: json)
        XCTAssertEqual(chain.timeoutRemaining(at: Date()), 0)
    }

    func testTimeoutRemaining_timeoutInPast() throws {
        let pastTime = Int(Date().timeIntervalSince1970) - 1000
        let json: [String: Any] = [
            "current": 25,
            "maximum": 100,
            "timeout": pastTime,
            "cooldown": 0
        ]
        let chain = try decode(Chain.self, from: json)
        XCTAssertEqual(chain.timeoutRemaining(at: Date()), 0)
    }

    func testTimeoutRemaining_timeoutInFuture() throws {
        let futureTime = Int(Date().timeIntervalSince1970) + 1000
        let json: [String: Any] = [
            "current": 25,
            "maximum": 100,
            "timeout": futureTime,
            "cooldown": 0
        ]
        let chain = try decode(Chain.self, from: json)

        // Should be approximately 1000, allow some tolerance
        XCTAssertGreaterThan(chain.timeoutRemaining(at: Date()), 900)
        XCTAssertLessThanOrEqual(chain.timeoutRemaining(at: Date()), 1000)
    }

    // MARK: - Decoding Tests

    func testDecoding_activeChain() throws {
        let json: [String: Any] = [
            "current": 50,
            "maximum": 100,
            "timeout": 1700000300,
            "cooldown": 0
        ]
        let chain = try decode(Chain.self, from: json)

        XCTAssertEqual(chain.current, 50)
        XCTAssertEqual(chain.maximum, 100)
        XCTAssertEqual(chain.timeout, 1700000300)
        XCTAssertEqual(chain.cooldown, 0)
    }

    func testDecoding_cooldownChain() throws {
        let json = TornAPIFixtures.chainOnCooldown
        let chain = try decode(Chain.self, from: json)

        XCTAssertEqual(chain.current, 0)
        XCTAssertEqual(chain.cooldown, 3600)
        XCTAssertTrue(chain.isOnCooldown)
    }

    // MARK: - ChainView card choice (audit F-08)

    /// A chain with hits but no resolvable timeout used to show a red "Unavailable" in
    /// FactionView. When FactionView switched to `ChainView` (c71ee24) the card vanished
    /// instead, because `ChainView` only knew active and cooldown.
    func testChainViewShowsUnavailableForHitsWithoutATimeout() {
        XCTAssertEqual(ChainView.mode(for: Chain(current: 1, maximum: 10, timeout: 0, cooldown: 0)),
                       .unavailable)
        XCTAssertEqual(ChainView.mode(for: Chain(current: 1, maximum: 10, timeout: nil, cooldown: 0)),
                       .unavailable)
    }

    func testChainViewCooldownWinsOverUnavailable() {
        XCTAssertEqual(ChainView.mode(for: Chain(current: 5, maximum: 10, timeout: 0, cooldown: 100)),
                       .cooldown, "a finished chain on cooldown must keep its cooldown card")
    }

    func testChainViewActiveAndHiddenModes() {
        let future = Int(Date().timeIntervalSince1970) + 300
        XCTAssertEqual(ChainView.mode(for: Chain(current: 1, maximum: 10, timeout: future, cooldown: 0)),
                       .active)
        XCTAssertEqual(ChainView.mode(for: Chain(current: 0, maximum: 10, timeout: 0, cooldown: 0)),
                       .hidden)
    }

    // MARK: - MenuBarDisplay activeChain VoiceOver

    @MainActor
    func testMenuBarDisplayActiveChainAccessibilityDescription() {
        XCTAssertEqual(
            MenuBarDisplay.activeChain(current: 420, maximum: 500, seconds: 240).accessibilityDescription,
            "Chain 420/500, healthy, 4 minutes remaining"
        )
        XCTAssertEqual(
            MenuBarDisplay.activeChain(current: 420, maximum: 500, seconds: 102).accessibilityDescription,
            "Chain 420/500, warning, 1 minute remaining"
        )
        XCTAssertEqual(
            MenuBarDisplay.activeChain(current: 420, maximum: 500, seconds: 45).accessibilityDescription,
            "Chain 420/500, critical, 40 seconds remaining"
        )
        XCTAssertEqual(
            MenuBarDisplay.activeChain(current: 420, maximum: 500, seconds: 8).accessibilityDescription,
            "Chain 420/500, critical, less than 10 seconds remaining"
        )
        // Consecutive seconds inside the same quantization bucket stay identical for VoiceOver.
        XCTAssertEqual(
            MenuBarDisplay.activeChain(current: 420, maximum: 500, seconds: 102).accessibilityDescription,
            MenuBarDisplay.activeChain(current: 420, maximum: 500, seconds: 101).accessibilityDescription
        )
        XCTAssertEqual(
            MenuBarDisplay.activeChain(current: 420, maximum: 500, seconds: 45).accessibilityDescription,
            MenuBarDisplay.activeChain(current: 420, maximum: 500, seconds: 44).accessibilityDescription
        )
        // Missing maximum falls back to bare hit count.
        XCTAssertEqual(
            MenuBarDisplay.activeChain(current: 42, maximum: 0, seconds: 102).accessibilityDescription,
            "Chain 42, warning, 1 minute remaining"
        )
        // Unread badge appends cleanly after active chain VoiceOver text.
        let base = MenuBarDisplay.activeChain(current: 420, maximum: 500, seconds: 102).accessibilityDescription
        XCTAssertEqual(
            MenuBarLabel.accessibilityText(base: base, unreadMessages: 2, unreadEvents: 1, showBadge: true),
            "Chain 420/500, warning, 1 minute remaining, 2 unread messages, 1 unread event"
        )
    }
}
