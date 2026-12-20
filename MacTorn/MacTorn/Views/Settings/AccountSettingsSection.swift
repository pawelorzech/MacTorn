import SwiftUI

struct AccountSettingsSection: View {
    @Environment(AppState.self) private var appState
    @Bindable var coordinator: SettingsCoordinator
    var settingsFocus: FocusState<SettingsFocus?>.Binding

    private var isFirstRun: Bool { appState.apiKey.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !isFirstRun, let player = appState.player.data, let name = player.name {
                ValueRow(label: "Connected as", value: name, isFigure: false)
                if let id = player.playerId {
                    ValueRow(label: "Player ID", value: String(id))
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                SecureField("Torn API Key", text: $coordinator.inputKey)
                    .textFieldStyle(.board)
                    .focused(settingsFocus, equals: .apiKey)
                    .accessibilityLabel("Torn API Key")
                    .uiTestID("uitest.apiKeyField")
                    // Return in the key field does what "Save & Connect" does, so first-run
                    // setup completes from the keyboard alone.
                    .onSubmit {
                        if coordinator.canSaveKey {
                            Task { await coordinator.saveAndConnect() }
                        }
                    }

                HStack(spacing: 8) {
                    Button {
                        Task { await coordinator.saveAndConnect() }
                    } label: {
                        if coordinator.isConnecting && appState.keyValidation == .validating {
                            HStack(spacing: 5) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Validating…")
                            }
                        } else if appState.accountSession.isSavingAPIKey {
                            HStack(spacing: 5) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Saving…")
                            }
                        } else {
                            Text(isFirstRun ? "Connect" : "Save & Connect")
                        }
                    }
                    .buttonStyle(.boardPrimary)
                    .disabled(!coordinator.canSaveKey)
                    .uiTestID("uitest.saveKey")

                    if !isFirstRun {
                        Button {
                            Task { await coordinator.testConnection() }
                        } label: {
                            if appState.keyValidation == .validating && !coordinator.isConnecting {
                                HStack(spacing: 5) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Testing…")
                                }
                            } else {
                                Text("Re-test Key")
                            }
                        }
                        .buttonStyle(.board)
                        .disabled(!coordinator.canTestConnection)
                        .uiTestID("uitest.testConnection")
                    }
                }

                keyValidationResult

                if let error = appState.accountSession.persistenceError {
                    BoardNotice(tone: .alert, message: error)
                        .uiTestID("uitest.keyPersistenceError")
                }

                // Button + BrowserManager rather than `Link`, so the Preferred Browser setting
                // is honoured.
                Button("Get API Key from Torn") {
                    BrowserManager.shared.open(TornLink.createAPIKey())
                }
                .buttonStyle(.boardInline)
            }
            .padding(.top, Board.Space.m)
        }
        .onChange(of: appState.keyValidation) { _, newState in
            announceValidationState(newState)
        }
    }

    @ViewBuilder
    private var keyValidationResult: some View {
        switch appState.keyValidation {
        case .idle, .validating:
            EmptyView()
        case .success(let result):
            let blocked = result.availability.filter { !$0.available }
            VStack(alignment: .leading, spacing: 8) {
                BoardNotice(
                    tone: blocked.isEmpty ? .ready : .counting,
                    message: "\(result.accessType), player ID \(result.playerID)",
                    detail: blocked.isEmpty
                        ? "All MacTorn features are available with this key."
                        : "Limited by your key. These features won't load: \(blocked.map(\.name).joined(separator: ", ")). Use a key with higher access to get them."
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .uiTestID("uitest.keyValidationSuccess")

                if !blocked.isEmpty && coordinator.isAwaitingLimitedKeyConfirmation {
                    Button("Connect Anyway") {
                        Task { await coordinator.confirmLimitedKeyAndConnect() }
                    }
                    .buttonStyle(.board)
                    .disabled(coordinator.isConnecting || appState.accountSession.isSavingAPIKey)
                    .uiTestID("uitest.confirmLimitedKey")
                }
            }
        case .failure(let message):
            BoardNotice(tone: .alert, message: message)
                .frame(maxWidth: .infinity, alignment: .leading)
                .uiTestID("uitest.keyValidationFailure")
        }
    }

    private func announceValidationState(_ state: KeyValidationState) {
        switch state {
        case .idle, .validating:
            break
        case .success(let result):
            let blocked = result.availability.filter { !$0.available }
            let announcement = blocked.isEmpty
                ? "\(result.accessType), player ID \(result.playerID). All MacTorn features are available with this key."
                : "\(result.accessType), player ID \(result.playerID). Limited by your key. These features won't load: \(blocked.map(\.name).joined(separator: ", "))."
            AccessibilityNotification.Announcement(announcement).post()
        case .failure(let message):
            AccessibilityNotification.Announcement(message).post()
        }
    }
}
