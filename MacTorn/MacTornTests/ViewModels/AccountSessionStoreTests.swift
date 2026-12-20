import XCTest
@testable import MacTorn

@MainActor
final class AccountSessionStoreTests: XCTestCase {
    func testFailedCredentialWriteDoesNotResetVisibleData() async {
        let defaults = UserDefaults.createMockDefaults()
        let store = AccountSessionStore(defaults: defaults, credentialStore: RefusingAPIKeyStore(), hydrateSynchronously: true)
        let app = AppState(session: MockNetworkSession(), defaults: defaults, accountSession: store)
        app.player.moneyData = MoneyData(cash: 123)
        let updated = await app.updateAPIKey("new-key")
        XCTAssertFalse(updated)
        XCTAssertEqual(app.apiKey, "saved-key")
        XCTAssertEqual(app.player.moneyData?.cash, 123)
        XCTAssertNotNil(store.persistenceError)
    }

    func testFailedDeletionKeepsStoredAccount() async {
        let store = AccountSessionStore(defaults: UserDefaults.createMockDefaults(), credentialStore: RefusingAPIKeyStore(), hydrateSynchronously: true)
        let identity = store.identity
        let deleted = await store.updateAPIKey("")
        XCTAssertFalse(deleted)
        XCTAssertEqual(store.identity, identity)
        XCTAssertNotNil(store.persistenceError)
    }

    func testSavingCurrentKeyFinishesPendingMigration() async {
        let defaults = UserDefaults.createMockDefaults()
        let credentials = MemoryAPIKeyStore("saved-key")
        let store = AccountSessionStore(defaults: defaults, credentialStore: credentials, hydrateSynchronously: true)
        defaults.set("legacy-key", forKey: "apiKey")
        let updated = await store.updateAPIKey("saved-key")
        XCTAssertTrue(updated)
        XCTAssertNil(defaults.string(forKey: "apiKey"))
        XCTAssertEqual(credentials.get(), "saved-key")
    }

    func testFailedCredentialWriteKeepsCurrentAccountAndGeneration() async {
        let credentials = RefusingAPIKeyStore()
        let store = AccountSessionStore(defaults: UserDefaults.createMockDefaults(), credentialStore: credentials, hydrateSynchronously: true)
        let identity = store.identity
        store.isHalted = true

        let updated = await store.updateAPIKey("new-key")
        XCTAssertFalse(updated)
        XCTAssertEqual(store.identity, identity)
        XCTAssertTrue(store.isHalted)
        XCTAssertEqual(credentials.get(), "saved-key")
    }

    func testFailedMigrationPreservesLegacyCopyAndExistingCredential() async {
        let defaults = UserDefaults.createMockDefaults()
        defaults.set("legacy-key", forKey: "apiKey")
        let store = AccountSessionStore(defaults: defaults, credentialStore: RefusingAPIKeyStore())
        await store.hydrateCredentials()

        XCTAssertEqual(defaults.string(forKey: "apiKey"), "legacy-key")
        XCTAssertEqual(store.apiKey, "saved-key")
    }

    func testExplicitlySavingHaltedKeyStartsANewSession() async {
        let store = AccountSessionStore(defaults: UserDefaults.createMockDefaults(), credentialStore: MemoryAPIKeyStore("saved-key"), hydrateSynchronously: true)
        let oldIdentity = store.identity
        store.isHalted = true

        let updated = await store.updateAPIKey("saved-key")
        XCTAssertTrue(updated)
        XCTAssertFalse(store.isHalted)
        XCTAssertFalse(store.isCurrent(oldIdentity))
    }

    func testMigratesLegacyKeyAndRemovesUserDefaultsCopy() async {
        let defaults = UserDefaults.createMockDefaults()
        defaults.set("legacy-key", forKey: "apiKey")
        let credentials = MemoryAPIKeyStore()

        let store = AccountSessionStore(
            defaults: defaults,
            credentialStore: credentials
        )
        XCTAssertTrue(store.isHydratingCredentials)
        XCTAssertEqual(store.apiKey, "")
        await store.hydrateCredentials()

        XCTAssertFalse(store.isHydratingCredentials)
        XCTAssertEqual(store.apiKey, "legacy-key")
        XCTAssertEqual(credentials.get(), "legacy-key")
        XCTAssertNil(defaults.string(forKey: "apiKey"))
    }

    func testChangingKeyAdvancesGenerationAndRejectsOldIdentity() async {
        let credentials = MemoryAPIKeyStore("old-key")
        let store = AccountSessionStore(
            defaults: UserDefaults.createMockDefaults(),
            credentialStore: credentials,
            hydrateSynchronously: true
        )
        let oldIdentity = store.identity
        store.isHalted = true

        let firstUpdate = await store.updateAPIKey("new-key")
        XCTAssertTrue(firstUpdate)
        XCTAssertEqual(store.apiKey, "new-key")
        XCTAssertEqual(store.identity.generation, oldIdentity.generation + 1)
        XCTAssertFalse(store.isCurrent(oldIdentity))
        XCTAssertFalse(store.isHalted)
        XCTAssertEqual(credentials.get(), "new-key")
        let duplicateUpdate = await store.updateAPIKey("new-key")
        XCTAssertFalse(duplicateUpdate)
        XCTAssertEqual(store.identity.generation, oldIdentity.generation + 1)
    }

    func testChangingKeyCancelsRegisteredAccountTask() async {
        let store = AccountSessionStore(
            defaults: UserDefaults.createMockDefaults(),
            credentialStore: MemoryAPIKeyStore("old-key"),
            hydrateSynchronously: true
        )
        let cancelled = expectation(description: "account task cancelled")

        store.startTask(.userSnapshot) {
            do {
                try await Task.sleep(for: .seconds(10))
            } catch {
                cancelled.fulfill()
            }
        }

        _ = await store.updateAPIKey("new-key")
        await fulfillment(of: [cancelled], timeout: 1)
    }

    func testCanTalkToTornRequiresKeyUnhaltedSessionAndConnectivity() async {
        let connectivity = ControllableConnectivity(connected: true)
        let store = AccountSessionStore(
            defaults: UserDefaults.createMockDefaults(),
            credentialStore: MemoryAPIKeyStore(),
            hydrateSynchronously: true
        )

        XCTAssertFalse(store.canTalkToTorn(using: connectivity), "empty key cannot talk to Torn")

        _ = await store.updateAPIKey("valid_key")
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
