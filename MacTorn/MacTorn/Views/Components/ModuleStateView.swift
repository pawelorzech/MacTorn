import SwiftUI

/// What a module says about its own data when that is not simply "fresh": loading, stale,
/// offline, blocked by the key, rate limited, failed. Cached content stays on screen
/// underneath; this line adds the reason and one way out.
///
/// A fresh module with nothing to explain renders nothing — the header already shows when
/// the panel last updated, and a green "all good" above every screen is noise.
struct ModuleStateView: View {
    let state: ModulePresentationState
    let onRetry: () -> Void
    /// The concrete reason behind the state (e.g. "Your API key is paused"), shown
    /// under the status line so a module never needs a second, separate error row.
    var detail: String? = nil

    @Environment(\.openMacTornSettings) private var openSettings

    var body: some View {
        if state.kind != .fresh || detail != nil {
            BoardNotice(tone: tone, message: label, detail: detail, detailTestID: "uitest.error") {
                switch state.recovery {
                case .retry:
                    Button("Retry", action: onRetry)
                        .buttonStyle(.boardInline)
                        .uiTestID("uitest.moduleState.recovery")
                case .settings:
                    Button("Settings") { openSettings(.account) }
                        .buttonStyle(.boardInline)
                        .uiTestID("uitest.moduleState.recovery")
                case .none:
                    EmptyView()
                }
            }
            .accessibilityElement(children: .contain)
        }
    }

    /// A message with a fresh module means another endpoint failed; the line is a warning
    /// then, so "Updated" does not contradict the reason underneath.
    private var tone: Board.Tone {
        if state.kind == .fresh { return .counting }
        switch state.kind {
        case .fresh, .loading, .empty: return .idle
        case .stale, .offline, .rateLimited: return .counting
        case .permission, .error: return .alert
        }
    }

    private var label: String {
        switch state.kind {
        case .loading:
            return "Loading data"
        case .empty:
            return state.updatedAt == nil ? "No data yet" : "No records"
        case .fresh:
            return state.updatedAt.map { "Updated \(relativeDate($0))" } ?? "Data available"
        case .stale:
            return state.updatedAt.map { "Stale, updated \(relativeDate($0))" } ?? "Data may be stale"
        case .offline:
            return state.hasContent ? "Offline, showing last data" : "No internet connection"
        case .permission:
            return state.hasContent ? "Permission changed, showing last data" : "API permission required"
        case .rateLimited:
            return state.hasContent ? "Rate limited, showing last data" : "Rate limited, retry shortly"
        case .error:
            return "Couldn’t refresh this module"
        }
    }

    private func relativeDate(_ date: Date) -> String {
        TornFormatter.relativeDate(date, abbreviated: true)
    }
}

#if DEBUG
private struct TabModuleStateEvaluationHandlerKey: EnvironmentKey {
    static let defaultValue: (@MainActor (ModulePresentationState, String?) -> Void)? = nil
}

extension EnvironmentValues {
    var tabModuleStateEvaluationHandler: (@MainActor (ModulePresentationState, String?) -> Void)? {
        get { self[TabModuleStateEvaluationHandlerKey.self] }
        set { self[TabModuleStateEvaluationHandlerKey.self] = newValue }
    }
}
#endif

/// Scoped leaf view that reads `AppState.presentationState(for:hasContent:)` (and optional
/// global `errorMsg`) inside its own body so routine `EndpointHealthCell` updates on
/// background polls only re-evaluate this banner instead of the full parent tab view tree.
struct TabModuleStateView: View {
    let tab: AppTab
    let hasContent: Bool
    let onRetry: () -> Void
    var showsGlobalErrorDetail: Bool = false

    @Environment(AppState.self) private var appState

    #if DEBUG
    @Environment(\.tabModuleStateEvaluationHandler) private var environmentBodyEvaluation
    private let onBodyEvaluation: (@MainActor (ModulePresentationState, String?) -> Void)?

    init(
        tab: AppTab,
        hasContent: Bool,
        onRetry: @escaping () -> Void,
        showsGlobalErrorDetail: Bool = false,
        onBodyEvaluation: (@MainActor (ModulePresentationState, String?) -> Void)? = nil
    ) {
        self.tab = tab
        self.hasContent = hasContent
        self.onRetry = onRetry
        self.showsGlobalErrorDetail = showsGlobalErrorDetail
        self.onBodyEvaluation = onBodyEvaluation
    }
    #endif

    @MainActor
    private func recordBodyEvaluation(state: ModulePresentationState, detail: String?) {
        #if DEBUG
        onBodyEvaluation?(state, detail)
        environmentBodyEvaluation?(state, detail)
        #endif
    }

    var body: some View {
        let state = appState.presentationState(for: tab, hasContent: hasContent)
        let detail = showsGlobalErrorDetail ? appState.errorMsg : nil
        let _ = recordBodyEvaluation(state: state, detail: detail)
        ModuleStateView(state: state, onRetry: onRetry, detail: detail)
    }
}
