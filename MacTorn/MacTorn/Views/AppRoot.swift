import SwiftUI

/// What every MacTorn window hands its content: the shared state, navigation, the
/// effective reduce-transparency setting and the appearance the user picked.
private struct AppRootModifier: ViewModifier {
    let appState: AppState
    let navigation: AppNavigationState
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency

    func body(content: Content) -> some View {
        let preferences = appState.preferences
        content
            .environment(appState)
            .environment(preferences)
            .environment(navigation)
            .environment(\.openMacTornSettings, OpenMacTornSettingsAction(navigation: navigation))
            .environment(\.reduceTransparency,
                          TransparencyPolicy.effective(system: systemReduceTransparency,
                                                       userOverride: preferences.reduceTransparency))
            .onAppear { apply(preferences.appearanceMode) }
            .onChange(of: preferences.appearanceMode) { _, mode in apply(mode) }
    }

    private func apply(_ mode: AppearanceMode) {
        switch mode {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

extension View {
    func macTornRoot(_ appState: AppState, navigation: AppNavigationState) -> some View {
        modifier(AppRootModifier(appState: appState, navigation: navigation))
    }
}
