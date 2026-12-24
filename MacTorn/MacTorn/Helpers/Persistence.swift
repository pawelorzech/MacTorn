import Foundation

/// Result of decoding a `PersistedList` blob off `@MainActor`.
enum PersistedListDecodeResult<Element: Sendable>: Sendable {
    case missing
    case decoded([Element])
    case unreadable(Data)
}

/// A user-curated list stored as JSON in UserDefaults. A stored blob that no longer
/// decodes (corruption, or a newer build's format) is copied to `<key>.unreadable` and
/// background saves leave it alone, so a poll can never replace the user's list with an
/// empty one. The first deliberate edit takes the list over again.
struct PersistedList<Element: Codable & Equatable> {
    let key: String
    private var isLocked = false
    private let encoder = JSONEncoder()
    private var lastPersisted: [Element]?
    private var lastEncodedData: Data?

    init(key: String) { self.key = key }

    /// Decodes a raw `UserDefaults` blob without touching `UserDefaults`, safe to run off `@MainActor`.
    static func decode(from data: Data?) -> PersistedListDecodeResult<Element> where Element: Sendable {
        guard let data else { return .missing }
        guard let decoded = try? JSONDecoder().decode([Element].self, from: data) else {
            return .unreadable(data)
        }
        return .decoded(decoded)
    }

    /// Applies a pre-decoded result on the caller's actor, preserving the exact `.unreadable`
    /// backup and lock contract of `load(from:)`.
    mutating func applyDecoded(
        _ result: PersistedListDecodeResult<Element>,
        to defaults: UserDefaults
    ) -> [Element]? where Element: Sendable {
        switch result {
        case .missing:
            isLocked = false
            lastPersisted = nil
            lastEncodedData = nil
            return nil
        case .unreadable(let data):
            isLocked = true
            lastPersisted = nil
            lastEncodedData = nil
            defaults.set(data, forKey: "\(key).unreadable")
            return nil
        case .decoded(let decoded):
            isLocked = false
            lastPersisted = decoded
            lastEncodedData = nil
            return decoded
        }
    }

    /// The stored list, or nil when there is none or it cannot be read.
    mutating func load(from defaults: UserDefaults) -> [Element]? {
        guard let data = defaults.data(forKey: key) else {
            isLocked = false
            lastPersisted = nil
            lastEncodedData = nil
            return nil
        }
        guard let decoded = try? JSONDecoder().decode([Element].self, from: data) else {
            isLocked = true
            lastPersisted = nil
            lastEncodedData = nil
            defaults.set(data, forKey: "\(key).unreadable")
            return nil
        }
        isLocked = false
        lastPersisted = decoded
        lastEncodedData = data
        return decoded
    }

    @discardableResult
    mutating func save(_ elements: [Element], to defaults: UserDefaults) -> Bool {
        guard !isLocked else { return false }
        if let lastPersisted, lastPersisted == elements { return false }
        guard let data = try? encoder.encode(elements) else { return false }
        if let lastEncodedData, lastEncodedData == data {
            lastPersisted = elements
            return false
        }
        defaults.set(data, forKey: key)
        lastPersisted = elements
        lastEncodedData = data
        return true
    }

    mutating func userEdited() { isLocked = false }

    struct BackupState {
        let rawEntry: UserDefaultsBackupEntry
        let unreadableEntry: UserDefaultsBackupEntry
        let storage: PersistedList<Element>
    }

    func captureBackupState(from defaults: UserDefaults) -> BackupState {
        BackupState(
            rawEntry: defaults.captureBackupEntry(forKey: key),
            unreadableEntry: defaults.captureBackupEntry(forKey: "\(key).unreadable"),
            storage: self
        )
    }

    @discardableResult
    mutating func writePreEncoded(_ data: Data, elements: [Element], to defaults: UserDefaults) -> Bool {
        isLocked = false
        defaults.set(data, forKey: key)
        lastPersisted = elements
        lastEncodedData = data
        return UserDefaults.backupValuesEqual(defaults.object(forKey: key), data)
    }

    @discardableResult
    mutating func restoreBackupState(_ state: BackupState, to defaults: UserDefaults) -> Bool {
        self = state.storage
        let restoredPrimary = defaults.restoreBackupEntry(state.rawEntry)
        let restoredUnreadable = defaults.restoreBackupEntry(state.unreadableEntry)
        return restoredPrimary && restoredUnreadable
    }
}

struct UserDefaultsBackupEntry {
    let key: String
    let rawValue: Any?
}

extension UserDefaults {
    func decoded<Value: Decodable>(_ type: Value.Type, forKey key: String) -> Value? {
        data(forKey: key).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }

    func setEncoded<Value: Encodable>(_ value: Value, forKey key: String) {
        if let data = try? JSONEncoder().encode(value) { set(data, forKey: key) }
    }

    func captureBackupEntry(forKey key: String) -> UserDefaultsBackupEntry {
        UserDefaultsBackupEntry(key: key, rawValue: object(forKey: key))
    }

    @discardableResult
    func restoreBackupEntry(_ entry: UserDefaultsBackupEntry) -> Bool {
        if let rawValue = entry.rawValue {
            set(rawValue, forKey: entry.key)
        } else {
            removeObject(forKey: entry.key)
        }
        return Self.backupValuesEqual(object(forKey: entry.key), entry.rawValue)
    }

    static func backupValuesEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (.some(let left), .some(let right)):
            guard let leftObj = left as? NSObject, let rightObj = right as? NSObject else {
                return false
            }
            return leftObj.isEqual(rightObj)
        default:
            return false
        }
    }
}

extension Array where Element: Identifiable {
    /// Puts back an element that was removed from `index`, unless it is already present.
    mutating func reinsert(_ element: Element, at index: Int) -> Bool {
        guard !contains(where: { $0.id == element.id }) else { return false }
        insert(element, at: Swift.min(Swift.max(index, 0), count))
        return true
    }
}
