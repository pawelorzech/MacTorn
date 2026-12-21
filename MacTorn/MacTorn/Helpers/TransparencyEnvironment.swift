import SwiftUI

private struct ReduceTransparencyKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

/// The system Reduce Transparency setting is a floor; the in-app toggle can only add to it.
enum TransparencyPolicy {
    static func effective(system: Bool, userOverride: Bool) -> Bool {
        system || userOverride
    }
}

struct OpenMacTornSettingsAction: @unchecked Sendable {
    private let action: (SettingsSection?) -> Void

    init(_ action: @escaping (SettingsSection?) -> Void = { _ in }) {
        self.action = action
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
