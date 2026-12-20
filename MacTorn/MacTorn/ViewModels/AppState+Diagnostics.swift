import Foundation

extension AppState {
    func makeDiagnosticsReport() async -> DiagnosticsReport {
        await diagnostics.makeDiagnosticsReport()
    }

    func currentEndpointSuppressions() -> (labels: [String: String], explanations: [String: String]) {
        diagnostics.currentEndpointSuppressions()
    }

    func presentationState(
        endpointIDs: [String],
        hasContent: Bool,
        staleAfter: TimeInterval,
        requiredUserSelections: [String] = [],
        rowHealth: [EndpointHealth]? = nil
    ) -> ModulePresentationState {
        diagnostics.presentationState(
            endpointIDs: endpointIDs,
            hasContent: hasContent,
            staleAfter: staleAfter,
            requiredUserSelections: requiredUserSelections,
            rowHealth: rowHealth
        )
    }

    var watchlistPresentationState: ModulePresentationState {
        diagnostics.watchlistPresentationState
    }

    var watchlistStaleAfter: TimeInterval {
        diagnostics.watchlistStaleAfter
    }

    var forumPresentationState: ModulePresentationState {
        diagnostics.forumPresentationState
    }

    func presentationState(for tab: AppTab, hasContent: Bool) -> ModulePresentationState {
        diagnostics.presentationState(for: tab, hasContent: hasContent)
    }
}
