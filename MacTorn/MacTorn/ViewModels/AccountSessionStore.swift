import Foundation
import Observation
import Security
import os.log

private let accountLogger = Logger(
    subsystem: TornConstants.logSubsystem,
    category: "AccountSessionStore"
)

struct AccountIdentity: Equatable, Sendable {
    let apiKey: String
    let generation: UInt
}

enum AccountTaskKind: Hashable, Sendable {
    case userSnapshot
    case watchlist
    case forum
    case forumCategory
    case stockMetadata
    case itemCatalog
    /// The background price-alert refresh. Separate from `.watchlist` so a timer tick
    /// never cancels a refresh the user started from the Watchlist tab, or vice versa.
    case priceAlerts
    case stakeouts
    case enemyRoster
}

protocol APIKeyStoring: Sendable {
    func get() -> String?
    @discardableResult func set(_ value: String) -> Bool
    @discardableResult func delete() -> Bool

    func getAsync() async -> String?
    @discardableResult func setAsync(_ value: String) async -> Bool
    @discardableResult func deleteAsync() async -> Bool
}

extension APIKeyStoring {
    @discardableResult func delete() -> Bool {
        set("")
    }

    func getAsync() async -> String? {
        await Task.detached(priority: .userInitiated) {
            self.get()
        }.value
    }

    @discardableResult func setAsync(_ value: String) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            self.set(value)
        }.value
    }

    @discardableResult func deleteAsync() async -> Bool {
        await Task.detached(priority: .userInitiated) {
            self.delete()
        }.value
    }
}

struct KeychainAPIKeyStore: APIKeyStoring {
    var service = "com.mactorn.app"

    func get() -> String? { KeychainStore.get(service: service) }
    @discardableResult func set(_ value: String) -> Bool { KeychainStore.set(value, service: service) }
    @discardableResult func delete() -> Bool { KeychainStore.delete(service: service) }

    func getAsync() async -> String? {
        let service = self.service
        return await Task.detached(priority: .userInitiated) {
            KeychainStore.get(service: service)
        }.value
    }

    @discardableResult func setAsync(_ value: String) async -> Bool {
        let service = self.service
        return await Task.detached(priority: .userInitiated) {
            KeychainStore.set(value, service: service)
        }.value
    }

    @discardableResult func deleteAsync() async -> Bool {
        let service = self.service
        return await Task.detached(priority: .userInitiated) {
            KeychainStore.delete(service: service)
        }.value
    }
}

/// Keeps the key in memory only. The default wherever a store is not chosen explicitly,
/// so nothing but the app itself ever touches the login Keychain.
final class InMemoryAPIKeyStore: APIKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    init(_ value: String? = nil) { self.value = value }

    func get() -> String? { lock.withLock { value } }

    @discardableResult func set(_ value: String) -> Bool {
        lock.withLock { self.value = value.isEmpty ? nil : value }
        return true
    }

    @discardableResult func delete() -> Bool {
        lock.withLock { self.value = nil }
        return true
    }
}

/// Owns authenticated-account identity and task invalidation. Feature state still lives
/// behind `AppState`, but every account-scoped service shares this generation contract.
@MainActor
@Observable
final class AccountSessionStore: AccountResettable {
    private(set) var apiKey: String
    private(set) var generation: UInt = 0
    var isHalted = false
    private(set) var persistenceError: String?
    /// True until `hydrateCredentials()` resolves (or when constructed synchronously for tests).
    private(set) var isHydratingCredentials: Bool
    private(set) var hasHydratedCredentials: Bool
    /// True while an async Keychain write/delete from `updateAPIKey(_:)` is in flight.
    private(set) var isSavingAPIKey: Bool = false

    @ObservationIgnored private let credentialStore: APIKeyStoring
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var tasks: [AccountTaskKind: Task<Void, Never>] = [:]
    @ObservationIgnored private var hydrationGeneration: UInt = 0
    /// Called once the asynchronous Keychain read has published the saved key, so stores that
    /// scope persisted data by key can load it.
    @ObservationIgnored var onCredentialsHydrated: (() -> Void)?
    @ObservationIgnored private var credentialHydrationTask: Task<Void, Never>?

    init(
        defaults: UserDefaults,
        credentialStore: APIKeyStoring,
        hydrateSynchronously: Bool = false
    ) {
        self.credentialStore = credentialStore
        self.defaults = defaults

        if hydrateSynchronously {
            if let legacy = defaults.string(forKey: "apiKey"), !legacy.isEmpty {
                if credentialStore.set(legacy) {
                    defaults.removeObject(forKey: "apiKey")
                    accountLogger.info("Migrated API key from UserDefaults to Keychain")
                } else {
                    persistenceError = "Could not move your saved key to Keychain. Unlock Keychain and save the key again."
                }
            }
            self.apiKey = credentialStore.get() ?? ""
            self.isHydratingCredentials = false
            self.hasHydratedCredentials = true
        } else {
            self.apiKey = ""
            self.isHydratingCredentials = true
            self.hasHydratedCredentials = false
        }
    }

    var identity: AccountIdentity {
        AccountIdentity(apiKey: apiKey, generation: generation)
    }

    /// Hydrates credentials and performs legacy `UserDefaults` migration off `@MainActor`.
    /// Safe to call multiple times: concurrent callers await the same in-flight task, and
    /// calls after hydration completes return immediately.
    func hydrateCredentials() async {
        if hasHydratedCredentials { return }
        if let existing = credentialHydrationTask {
            await existing.value
            return
        }

        let expectedGeneration = hydrationGeneration
        isHydratingCredentials = true
        let legacy = defaults.string(forKey: "apiKey")
        let store = credentialStore

        let task = Task<Void, Never> { @MainActor [weak self] in
            var migratedLegacy = false
            var migrationFailed = false
            if let legacy, !legacy.isEmpty {
                if await store.setAsync(legacy) {
                    migratedLegacy = true
                } else {
                    migrationFailed = true
                }
            }
            let resolvedKey = await store.getAsync() ?? ""

            guard let self else { return }
            guard self.hydrationGeneration == expectedGeneration else {
                self.hasHydratedCredentials = true
                self.isHydratingCredentials = false
                self.credentialHydrationTask = nil
                return
            }

            if migratedLegacy {
                self.defaults.removeObject(forKey: "apiKey")
                accountLogger.info("Migrated API key from UserDefaults to Keychain")
            } else if migrationFailed {
                self.persistenceError = "Could not move your saved key to Keychain. Unlock Keychain and save the key again."
            }
            self.apiKey = resolvedKey
            self.hasHydratedCredentials = true
            self.isHydratingCredentials = false
            self.credentialHydrationTask = nil
            self.onCredentialsHydrated?()
        }
        credentialHydrationTask = task
        await task.value
    }

    @discardableResult
    func updateAPIKey(_ newValue: String) async -> Bool {
        guard !isSavingAPIKey else { return false }
        persistenceError = nil
        guard newValue != apiKey || isHalted || defaults.string(forKey: "apiKey") != nil else { return false }

        isSavingAPIKey = true
        defer { isSavingAPIKey = false }

        let persisted: Bool
        if newValue.isEmpty {
            persisted = await credentialStore.deleteAsync()
        } else {
            persisted = await credentialStore.setAsync(newValue)
        }

        guard persisted else {
            persistenceError = "Could not save your API key in Keychain. Your previous account is unchanged. Unlock Keychain and try again."
            return false
        }
        defaults.removeObject(forKey: "apiKey")
        hydrationGeneration &+= 1
        hasHydratedCredentials = true
        isHydratingCredentials = false
        generation &+= 1
        cancelAllTasks()
        apiKey = newValue
        isHalted = false
        return true
    }

    /// Synchronous credential update kept for deterministic in-memory unit tests.
    /// Production UI flows must use `await updateAPIKey(_:)`.
    @discardableResult
    func updateAPIKeySynchronously(_ newValue: String) -> Bool {
        persistenceError = nil
        guard newValue != apiKey || isHalted || defaults.string(forKey: "apiKey") != nil else { return false }
        let persisted = newValue.isEmpty ? credentialStore.delete() : credentialStore.set(newValue)
        guard persisted else {
            persistenceError = "Could not save your API key in Keychain. Your previous account is unchanged. Unlock Keychain and try again."
            return false
        }
        defaults.removeObject(forKey: "apiKey")
        hydrationGeneration &+= 1
        hasHydratedCredentials = true
        isHydratingCredentials = false
        generation &+= 1
        cancelAllTasks()
        apiKey = newValue
        isHalted = false
        return true
    }

    func recordPersistenceError(_ message: String) {
        persistenceError = message
    }

    func isCurrent(_ identity: AccountIdentity) -> Bool {
        self.identity == identity
    }

    func canTalkToTorn(using connectivity: NetworkConnectivity) -> Bool {
        !apiKey.isEmpty && !isHalted && connectivity.isConnected
    }

    func startTask(
        _ kind: AccountTaskKind,
        operation: @escaping @MainActor () async -> Void
    ) {
        tasks[kind]?.cancel()
        tasks[kind] = Task { await operation() }
    }

    func cancelTask(_ kind: AccountTaskKind) {
        tasks.removeValue(forKey: kind)?.cancel()
    }

    func resetForAccountChange() {
        cancelAllTasks()
    }

    func cancelAllTasks() {
        for task in tasks.values {
            task.cancel()
        }
        tasks.removeAll(keepingCapacity: true)
    }
}

/// Generic-password Keychain access for the single Torn API key.
enum KeychainStore {
    static let account = "apiKey"

    static func get(service: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        return string
    }

    @discardableResult
    static func set(_ value: String, service: String) -> Bool {
        guard !value.isEmpty else {
            return delete(service: service)
        }
        guard let data = value.data(using: .utf8) else { return false }
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // `kSecAttrAccessibleAfterFirstUnlock` is DELIBERATE, not an oversight.
        // MacTorn must keep polling the Torn API, running countdown timers and posting
        // notifications while the Mac is locked (menu bar apps run headless in that state).
        // `kSecAttrAccessibleWhenUnlocked` would make the Keychain item unreadable while
        // locked and silently break all of that background work — do not "fix" this to
        // `WhenUnlocked`, even though it looks like the more conservative default.
        //
        // We also deliberately do NOT set `kSecAttrSynchronizable` here: the API key must
        // stay device-local and never sync to iCloud Keychain.
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(
            baseQuery as CFDictionary,
            updateAttributes as CFDictionary
        )
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery.merge(updateAttributes) { _, new in new }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus != errSecSuccess {
                accountLogger.error("Keychain add failed: OSStatus \(addStatus)")
            }
            return addStatus == errSecSuccess
        } else if updateStatus != errSecSuccess {
            accountLogger.error("Keychain update failed: OSStatus \(updateStatus)")
        }
        return updateStatus == errSecSuccess
    }

    @discardableResult
    static func delete(service: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            accountLogger.error("Keychain delete failed: OSStatus \(status)")
        }
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
