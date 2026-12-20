import Foundation
import Observation

/// Owns user-configured quick links and their persistence in `UserDefaults`.
@MainActor
@Observable
final class QuickLinksStore {
    var quickLinks: [KeyboardShortcut]

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.quickLinks = QuickLinks.load(from: defaults)
    }

    @discardableResult
    func addQuickLink(name: String, url: String) -> Result<KeyboardShortcut, QuickLinkValidationError> {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return .failure(.emptyName) }
        switch QuickLinks.normalizedURL(from: url) {
        case .failure(let error):
            return .failure(error)
        case .success(let normalized):
            let shortcut = KeyboardShortcut(
                id: UUID().uuidString,
                name: trimmedName,
                url: normalized.absoluteString,
                keyEquivalent: "",
                modifiers: []
            )
            quickLinks.append(shortcut)
            QuickLinks.save(quickLinks, to: defaults)
            return .success(shortcut)
        }
    }

    func isQuickLinkPresetAdded(_ preset: QuickLinkPreset) -> Bool {
        QuickLinks.containsPreset(preset, in: quickLinks)
    }

    @discardableResult
    func addQuickLinkPreset(_ preset: QuickLinkPreset) -> KeyboardShortcut? {
        guard !isQuickLinkPresetAdded(preset) else { return nil }
        let shortcut = KeyboardShortcut(
            id: UUID().uuidString,
            name: preset.name,
            url: preset.url,
            keyEquivalent: "",
            modifiers: []
        )
        quickLinks.append(shortcut)
        QuickLinks.save(quickLinks, to: defaults)
        return shortcut
    }

    @discardableResult
    func updateQuickLink(id: String, name: String, url: String) -> Result<KeyboardShortcut, QuickLinkValidationError> {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return .failure(.emptyName) }
        switch QuickLinks.normalizedURL(from: url) {
        case .failure(let error):
            return .failure(error)
        case .success(let normalized):
            guard let index = quickLinks.firstIndex(where: { $0.id == id }) else {
                return .failure(.invalidURL)
            }
            quickLinks[index].name = trimmedName
            quickLinks[index].url = normalized.absoluteString
            QuickLinks.save(quickLinks, to: defaults)
            return .success(quickLinks[index])
        }
    }

    func moveQuickLinkUp(id: String) {
        guard let index = quickLinks.firstIndex(where: { $0.id == id }), index > 0 else { return }
        quickLinks.swapAt(index, index - 1)
        QuickLinks.save(quickLinks, to: defaults)
    }

    func moveQuickLinkDown(id: String) {
        guard let index = quickLinks.firstIndex(where: { $0.id == id }), index + 1 < quickLinks.count else { return }
        quickLinks.swapAt(index, index + 1)
        QuickLinks.save(quickLinks, to: defaults)
    }

    func removeQuickLink(id: String) {
        guard let index = quickLinks.firstIndex(where: { $0.id == id }) else { return }
        quickLinks.remove(at: index)
        QuickLinks.save(quickLinks, to: defaults)
    }

    func restoreQuickLink(_ shortcut: KeyboardShortcut, at index: Int) {
        guard !quickLinks.contains(where: { $0.id == shortcut.id }) else { return }
        let targetIndex = min(max(index, 0), quickLinks.count)
        quickLinks.insert(shortcut, at: targetIndex)
        QuickLinks.save(quickLinks, to: defaults)
    }

    func resetQuickLinks() {
        QuickLinks.reset(in: defaults)
        quickLinks = KeyboardShortcut.defaults
    }

    func restoreQuickLinks(_ shortcuts: [KeyboardShortcut]) {
        quickLinks = shortcuts
        QuickLinks.save(quickLinks, to: defaults)
    }
}
