import SwiftUI
import AppKit

private struct ReduceTransparencyKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

/// The system Reduce Transparency setting is a floor; the in-app toggle can only add to it.
enum TransparencyPolicy {
    static func effective(system: Bool, userOverride: Bool) -> Bool {
        system || userOverride
    }
}

/// Live view of the macOS accessibility display options this app reacts to.
@MainActor
@Observable
final class SystemAccessibilitySettings {
    private(set) var reduceTransparency: Bool

    @ObservationIgnored private var observer: NSObjectProtocol?

    init() {
        reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        // The setting can be flipped while the app runs; without this the window keeps
        // whatever it sampled at launch.
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reduceTransparency =
                    NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            }
        }
    }

    deinit {
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }
}

struct OpenMacTornSettingsAction: Equatable, @unchecked Sendable {
    private enum Identity: Equatable, Sendable {
        case noop
        case navigation(ObjectIdentifier)
        case custom(UUID)
    }

    private let identity: Identity
    private let action: (SettingsSection?) -> Void

    init() {
        self.identity = .noop
        self.action = { _ in }
    }

    init(_ action: @escaping (SettingsSection?) -> Void) {
        self.identity = .custom(UUID())
        self.action = action
    }

    init(navigation: AppNavigationState) {
        self.identity = .navigation(ObjectIdentifier(navigation))
        self.action = { section in
            navigation.showSettings(section)
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity
    }

    func callAsFunction(_ section: SettingsSection? = nil) {
        action(section)
    }
}

private struct OpenMacTornSettingsKey: EnvironmentKey {
    static let defaultValue = OpenMacTornSettingsAction()
}

extension EnvironmentValues {
    var reduceTransparency: Bool {
        get { self[ReduceTransparencyKey.self] }
        set { self[ReduceTransparencyKey.self] = newValue }
    }

    var openMacTornSettings: OpenMacTornSettingsAction {
        get { self[OpenMacTornSettingsKey.self] }
        set { self[OpenMacTornSettingsKey.self] = newValue }
    }
}
