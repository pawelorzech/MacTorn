import Foundation

/// Implemented by account-scoped domain stores so `AppState.resetAccountScopedState()`
/// can delegate teardown in a predictable order instead of mutating subsystem fields directly.
@MainActor
protocol AccountResettable: AnyObject {
    func resetForAccountChange()
}
