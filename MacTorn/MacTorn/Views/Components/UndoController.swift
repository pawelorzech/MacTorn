import SwiftUI

/// Holds one pending, undoable action and dismisses it after `window` seconds.
/// Used by every list that offers an "Undo" banner after a destructive change.
@MainActor
@Observable
final class UndoController<Pending> {
    nonisolated static var window: Duration { .seconds(6) }

    private(set) var pending: Pending?
    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private let window: Duration
    @ObservationIgnored private let announce: @MainActor (String) -> Void

    init(
        window: Duration = UndoController.window,
        announce: @escaping @MainActor (String) -> Void = { message in
            AccessibilityNotification.Announcement(message).post()
        }
    ) {
        self.window = window
        self.announce = announce
    }

    /// Performs `action`, shows the banner for `pending`, posts an optional VoiceOver
    /// announcement, and schedules its dismissal.
    func schedule(
        _ pending: Pending,
        reduceMotion: Bool,
        announcement: String? = nil,
        action: () -> Void
    ) {
        dismissTask?.cancel()
        action()
        withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
            self.pending = pending
        }
        if let announcement, !announcement.isEmpty {
            announce(announcement)
        }
        let duration = window
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
                self.pending = nil
            }
        }
    }

    /// Hands the pending value to `restore`, posts an optional VoiceOver announcement,
    /// then hides the banner.
    func undo(
        reduceMotion: Bool,
        announcement: ((Pending) -> String)? = nil,
        restore: (Pending) -> Void
    ) {
        guard let pending else { return }
        dismissTask?.cancel()
        dismissTask = nil
        restore(pending)
        withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
            self.pending = nil
        }
        if let text = announcement?(pending), !text.isEmpty {
            announce(text)
        }
    }

    /// Drops the banner without animation (view disappearing).
    func reset() {
        dismissTask?.cancel()
        dismissTask = nil
        pending = nil
    }
}

/// The Undo banner for a controller's pending action, with the shared transition.
struct PendingUndoBanner<Pending>: View {
    let controller: UndoController<Pending>
    let message: (Pending) -> String
    let onUndo: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let pending = controller.pending {
            UndoBanner(message: message(pending), onUndo: onUndo)
                .transition(reduceMotion
                            ? .opacity
                            : .move(edge: .bottom).combined(with: .opacity))
        }
    }
}
