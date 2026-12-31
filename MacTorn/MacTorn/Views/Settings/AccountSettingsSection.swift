import SwiftUI

struct AccountSettingsSection: View {
    @Environment(AppState.self) private var appState
    @Bindable var coordinator: SettingsCoordinator
    var settingsFocus: FocusState<SettingsFocus?>.Binding

    private var isFirstRun: Bool { appState.apiKey.isEmpty }

    private var hasKeyValidationResult: Bool {
        switch appState.keyValidation {
        case .idle, .validating:
            return false
        case .success, .failure:
            return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !isFirstRun, let player = appState.player.data, let name = player.name {
                ValueRow(label: "Connected as", value: name, isFigure: false)
                if let id = player.playerId {
                    ValueRow(label: "Player ID", value: String(id))
                }
            }

            VStack(alignment: .leading, spacing: 0) {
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
                .padding(.top, 10)

                BoardDisclosure(isPresented: hasKeyValidationResult, value: appState.keyValidation) {
                    keyValidationResult
                        .padding(.top, 10)
                }

                BoardDisclosure(item: appState.accountSession.persistenceError) { error in
                    BoardNotice(tone: .alert, message: error)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 10)
                        .uiTestID("uitest.keyPersistenceError")
                }

                // Button + BrowserManager rather than `Link`, so the Preferred Browser setting
                // is honoured.
                Button("Get API Key from Torn") {
                    BrowserManager.shared.open(TornLink.createAPIKey())
                }
                .buttonStyle(.boardInline)
                .padding(.top, 10)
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
            let presentation = KeyValidationPresentation(result: result)
            VStack(alignment: .leading, spacing: 8) {
                BoardNotice(
                    tone: presentation.tone,
                    message: presentation.message,
                    detail: presentation.detail
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .uiTestID("uitest.keyValidationSuccess")

                if presentation.hasKeyLimits && coordinator.isAwaitingLimitedKeyConfirmation {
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
            let presentation = KeyValidationPresentation(result: result)
            AccessibilityNotification.Announcement(presentation.announcement).post()
        case .failure(let message):
            AccessibilityNotification.Announcement(message).post()
        }
    }
}

/// Shared presentation model for the key-validation `BoardNotice` and VoiceOver announcement.
struct KeyValidationPresentation: Equatable {
    let tone: Board.Tone
    let message: String
    let detail: String
    let announcement: String
    let hasKeyLimits: Bool

    init(result: KeyValidationResult) {
        let message = "\(result.accessType), player ID \(result.playerID)"
        let keyLimited = result.keyLimitedEndpoints
        let keyScope = keyLimited.filter { $0.unavailabilityReason == .keyScope }
        let factionAPIDisabled = keyLimited.filter { $0.unavailabilityReason == .factionAPIAccessDisabled }
        let factionUnavailable = result.factionUnavailableEndpoints
        let companyUnavailable = result.companyUnavailableEndpoints
        var companySkipped: String?
        if companyUnavailable.contains(where: { $0.unavailabilityReason == .notInCompany }) {
            companySkipped = "You are not in a company, so company features are skipped."
        } else if !companyUnavailable.isEmpty {
            companySkipped = "This key has no company access (directors only), so director features are skipped."
        }

        self.message = message
        self.hasKeyLimits = !keyLimited.isEmpty

        if keyLimited.isEmpty {
            self.tone = .ready
            if factionUnavailable.isEmpty && companySkipped == nil {
                self.detail = "All MacTorn features are available with this key."
            } else {
                var parts = ["All available MacTorn features work with this key."]
                if !factionUnavailable.isEmpty {
                    let skipped = factionUnavailable.map(\.name).joined(separator: ", ")
                    parts.append("You are not in a faction, so faction features are skipped: \(skipped).")
                }
                if let companySkipped {
                    parts.append(companySkipped)
                }
                self.detail = parts.joined(separator: " ")
            }
            self.announcement = "\(message). \(self.detail)"
        } else {
            self.tone = .counting
            var detailParts: [String] = []
            var announcementParts: [String] = []

            if !keyScope.isEmpty {
                let names = keyScope.map(\.name).joined(separator: ", ")
                detailParts.append("Limited by your key. These features won't load: \(names). Use a key with higher access to get them.")
                announcementParts.append("Limited by your key. These features won't load: \(names).")
            }
            if !factionAPIDisabled.isEmpty {
                let names = factionAPIDisabled.map(\.name).joined(separator: ", ")
                detailParts.append("Faction API access is disabled for this key. These features won't load: \(names). Enable faction API access for this key in Torn to get them.")
                announcementParts.append("Faction API access is disabled for this key. These features won't load: \(names).")
            }
            if !factionUnavailable.isEmpty {
                detailParts.append("You are not in a faction, so faction features are skipped.")
                announcementParts.append("You are not in a faction, so faction features are skipped.")
            }
            if let companySkipped {
                detailParts.append(companySkipped)
                announcementParts.append(companySkipped)
            }

            self.detail = detailParts.joined(separator: " ")
            self.announcement = "\(message). \(announcementParts.joined(separator: " "))"
        }
    }
}
