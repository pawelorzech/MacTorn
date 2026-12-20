import XCTest
@testable import MacTorn

@MainActor
final class AccountSessionStoreTests: XCTestCase {
    func testFailedCredentialWriteDoesNotResetVisibleData() {
        let defaults = UserDefaults.createMockDefaults()
        let store = AccountSessionStore(defaults: defaults, credentialStore: RefusingAPIKeyStore())
        let app = AppState(session: MockNetworkSession(), defaults: defaults, accountSession: store)
        app.player.moneyData = MoneyData(cash: 123)
        app.apiKey = "new-key"
        XCTAssertEqual(app.apiKey, "saved-key")
        XCTAssertEqual(app.player.moneyData?.cash, 123)
        XCTAssertNotNil(store.persistenceError)
    }

    func testFailedDeletionKeepsStoredAccount() {
        let store = AccountSessionStore(defaults: UserDefaults.createMockDefaults(), credentialStore: RefusingAPIKeyStore())
        let identity = store.identity
        XCTAssertFalse(store.updateAPIKey(""))
        XCTAssertEqual(store.identity, identity)
        XCTAssertNotNil(store.persistenceError)
    }

    func testSavingCurrentKeyFinishesPendingMigration() {
        let defaults = UserDefaults.createMockDefaults()
        let credentials = MemoryAPIKeyStore("saved-key")
        let store = AccountSessionStore(defaults: defaults, credentialStore: credentials)
        defaults.set("legacy-key", forKey: "apiKey")
        XCTAssertTrue(store.updateAPIKey("saved-key"))
        XCTAssertNil(defaults.string(forKey: "apiKey"))
        XCTAssertEqual(credentials.get(), "saved-key")
    }

    func testFailedCredentialWriteKeepsCurrentAccountAndGeneration() {
        let credentials = RefusingAPIKeyStore()
        let store = AccountSessionStore(defaults: UserDefaults.createMockDefaults(), credentialStore: credentials)
        let identity = store.identity
        store.isHalted = true

        XCTAssertFalse(store.updateAPIKey("new-key"))
        XCTAssertEqual(store.identity, identity)
        XCTAssertTrue(store.isHalted)
        XCTAssertEqual(credentials.get(), "saved-key")
    }

    func testFailedMigrationPreservesLegacyCopyAndExistingCredential() {
        let defaults = UserDefaults.createMockDefaults()
        defaults.set("legacy-key", forKey: "apiKey")
        let store = AccountSessionStore(defaults: defaults, credentialStore: RefusingAPIKeyStore())

        XCTAssertEqual(defaults.string(forKey: "apiKey"), "legacy-key")
        XCTAssertEqual(store.apiKey, "saved-key")
    }

    func testExplicitlySavingHaltedKeyStartsANewSession() {
        let store = AccountSessionStore(defaults: UserDefaults.createMockDefaults(), credentialStore: MemoryAPIKeyStore("saved-key"))
        let oldIdentity = store.identity
        store.isHalted = true

        XCTAssertTrue(store.updateAPIKey("saved-key"))
        XCTAssertFalse(store.isHalted)
        XCTAssertFalse(store.isCurrent(oldIdentity))
    }

    func testMigratesLegacyKeyAndRemovesUserDefaultsCopy() {
        let defaults = UserDefaults.createMockDefaults()
        defaults.set("legacy-key", forKey: "apiKey")
        let credentials = MemoryAPIKeyStore()

        let store = AccountSessionStore(
            defaults: defaults,
            credentialStore: credentials
        )

        XCTAssertEqual(store.apiKey, "legacy-key")
        XCTAssertEqual(credentials.get(), "legacy-key")
        XCTAssertNil(defaults.string(forKey: "apiKey"))
    }

    func testChangingKeyAdvancesGenerationAndRejectsOldIdentity() {
        let credentials = MemoryAPIKeyStore("old-key")
        let store = AccountSessionStore(
            defaults: UserDefaults.createMockDefaults(),
            credentialStore: credentials
        )
        let oldIdentity = store.identity
        store.isHalted = true

        XCTAssertTrue(store.updateAPIKey("new-key"))
        XCTAssertEqual(store.apiKey, "new-key")
        XCTAssertEqual(store.identity.generation, oldIdentity.generation + 1)
        XCTAssertFalse(store.isCurrent(oldIdentity))
        XCTAssertFalse(store.isHalted)
        XCTAssertEqual(credentials.get(), "new-key")
        XCTAssertFalse(store.updateAPIKey("new-key"))
        XCTAssertEqual(store.identity.generation, oldIdentity.generation + 1)
    }

    func testChangingKeyCancelsRegisteredAccountTask() async {
        let store = AccountSessionStore(
            defaults: UserDefaults.createMockDefaults(),
            credentialStore: MemoryAPIKeyStore("old-key")
        )
        let cancelled = expectation(description: "account task cancelled")

        store.startTask(.userSnapshot) {
            do {
                try await Task.sleep(for: .seconds(10))
            } catch {
                cancelled.fulfill()
            }
        }

        store.updateAPIKey("new-key")
        await fulfillment(of: [cancelled], timeout: 1)
    }

    func testCanTalkToTornRequiresKeyUnhaltedSessionAndConnectivity() {
        let connectivity = ControllableConnectivity(connected: true)
        let store = AccountSessionStore(
            defaults: UserDefaults.createMockDefaults(),
            credentialStore: MemoryAPIKeyStore()
        )

        XCTAssertFalse(store.canTalkToTorn(using: connectivity), "empty key cannot talk to Torn")

        store.updateAPIKey("valid_key")
        XCTAssertTrue(store.canTalkToTorn(using: connectivity))

        store.isHalted = true
        XCTAssertFalse(store.canTalkToTorn(using: connectivity), "halted session cannot talk to Torn")

        store.isHalted = false
        connectivity.goOffline()
        XCTAssertFalse(store.canTalkToTorn(using: connectivity), "offline session cannot talk to Torn")

        connectivity.goOnline()
        XCTAssertTrue(store.canTalkToTorn(using: connectivity))
    }

    /// Regression pin for GitHub issue #62.
    ///
    /// `KeychainStore.set` deliberately writes the API key with
    /// `kSecAttrAccessibleAfterFirstUnlock` so background polling, countdown timers and
    /// notifications keep working while the Mac is locked, and deliberately never sets
    /// `kSecAttrSynchronizable`, so the key never reaches iCloud Keychain.
    ///
    /// This is a source-literal check, not a live Keychain round-trip: a standalone probe
    /// (`SecItemAdd` + `SecItemCopyMatching` with `kSecReturnAttributes`) confirmed that on
    /// this machine's default (non-data-protection) Keychain, `kSecAttrAccessible` is never
    /// echoed back on read — `AfterFirstUnlock` and `WhenUnlocked` are indistinguishable via
    /// `SecItemCopyMatching`, with or without app sandboxing, so a live assertion would fail
    /// unconditionally and prove nothing about which constant is actually in effect. Scanning
    /// the source is therefore the only reliable way to pin the choice: if a future edit
    /// "fixes" this to `kSecAttrAccessibleWhenUnlocked` (the more common default), or adds
    /// `kSecAttrSynchronizable`, this test fails loudly instead of background polling (or key
    /// sync) silently breaking.
    func testKeychainStoreSourceKeepsAfterFirstUnlockAndNonSynchronizableAccessibility() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let sourceFileURL = testFileURL
            .deletingLastPathComponent() // ViewModels
            .deletingLastPathComponent() // MacTornTests
            .deletingLastPathComponent() // MacTorn/ (Xcode project root, sibling of MacTorn/ and MacTornTests/)
            .appendingPathComponent("MacTorn")
            .appendingPathComponent("ViewModels")
            .appendingPathComponent("AccountSessionStore.swift")

        let source = try String(contentsOf: sourceFileURL, encoding: .utf8)

        XCTAssertTrue(
            source.contains("kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock"),
            "KeychainStore must keep writing kSecAttrAccessibleAfterFirstUnlock so polling/notifications survive a locked Mac"
        )
        // These match the assignment expressions, not bare identifiers: the comment above
        // the production code deliberately names both rejected alternatives in prose, and
        // a substring search would make documenting the choice fail the test that guards it.
        XCTAssertFalse(
            source.contains("kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked"),
            "KeychainStore must not switch to the WhenUnlocked accessibility class — that breaks background polling while locked"
        )
        XCTAssertFalse(
            source.contains("kSecAttrSynchronizable as String:"),
            "KeychainStore must not set the synchronizable attribute — the API key must never sync to iCloud Keychain"
        )
    }
}

private final class MemoryAPIKeyStore: APIKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    init(_ value: String? = nil) {
        self.value = value
    }

    func get() -> String? {
        lock.withLock { value }
    }

    @discardableResult func set(_ value: String) -> Bool {
        lock.withLock {
            self.value = value.isEmpty ? nil : value
        }
        return true
    }
}

private struct RefusingAPIKeyStore: APIKeyStoring {
    func get() -> String? { "saved-key" }
    func set(_ value: String) -> Bool { false }
}
