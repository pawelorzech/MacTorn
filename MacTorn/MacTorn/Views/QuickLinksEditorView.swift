import SwiftUI

/// Editor for the Status tab's "Open in Torn" quick links inside Settings → General.
struct QuickLinksEditorView: View {
    @Environment(AppState.self) private var appState

    @State private var editingLinkID: String?
    @State private var editName = ""
    @State private var editURL = ""

    @State private var customName = ""
    @State private var customURL = ""
    @State private var attemptedAdd = false

    var body: some View {
        BoardSection(title: "Quick Links", trailing: {
            Button("Reset to Defaults") {
                editingLinkID = nil
                appState.resetQuickLinks()
            }
            .buttonStyle(.boardInline)
            .accessibilityIdentifier("settings.quickLinks.reset")
        }) {
            toolbarRow

            if appState.quickLinks.isEmpty {
                BoardEmptyState(
                    title: "No quick links",
                    detail: "Add a preset or custom link below, or reset to defaults."
                )
            } else {
                ForEach(Array(appState.quickLinks.enumerated()), id: \.element.id) { index, link in
                    BoardRow {
                        if editingLinkID == link.id {
                            inlineEditRow(for: link)
                        } else {
                            linkRow(link, index: index)
                        }
                    }
                }
            }

            addCustomLinkForm
                .padding(.top, Board.Space.m)
        }
    }

    // MARK: - Toolbar

    private var toolbarRow: some View {
        BoardRow {
            HStack(spacing: Board.Space.s) {
                Menu {
                    ForEach(QuickLinks.presets) { preset in
                        Button(preset.name) {
                            appState.addQuickLinkPreset(preset)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("Add Preset")
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Board.inkSecondary)
                    }
                    .font(.boardCaption.weight(.medium))
                    .foregroundStyle(Board.ink)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 28)
                    .background(Board.surface, in: RoundedRectangle(cornerRadius: Board.Radius.control))
                    .overlay {
                        RoundedRectangle(cornerRadius: Board.Radius.control)
                            .strokeBorder(Board.outline, lineWidth: 1)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Add Torn preset link")
                .accessibilityIdentifier("settings.quickLinks.addPreset")

                Spacer(minLength: Board.Space.s)

                Text(linksCountLabel)
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
            }
        }
    }

    private var linksCountLabel: String {
        let count = appState.quickLinks.count
        return count == 1 ? "1 link" : "\(count) links"
    }

    // MARK: - Link Rows

    private func linkRow(_ link: KeyboardShortcut, index: Int) -> some View {
        HStack(spacing: Board.Space.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(link.name)
                    .font(.boardStrong)
                    .foregroundStyle(Board.ink)
                    .lineLimit(1)
                Text(QuickLinks.displayURL(for: link.url))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Board.inkSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 0) {
                IconButton(systemImage: "pencil", label: "Edit \(link.name)") {
                    beginEditing(link)
                }
                IconButton(systemImage: "arrow.up", label: "Move \(link.name) up") {
                    appState.moveQuickLinkUp(id: link.id)
                }
                .disabled(index == 0)

                IconButton(systemImage: "arrow.down", label: "Move \(link.name) down") {
                    appState.moveQuickLinkDown(id: link.id)
                }
                .disabled(index == appState.quickLinks.count - 1)

                IconButton(systemImage: "trash", label: "Remove \(link.name)", tone: .alert) {
                    if editingLinkID == link.id {
                        editingLinkID = nil
                    }
                    appState.removeQuickLink(id: link.id)
                }
            }
        }
    }

    private func inlineEditRow(for link: KeyboardShortcut) -> some View {
        VStack(alignment: .leading, spacing: Board.Space.s) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Label")
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
                TextField("Label", text: $editName)
                    .textFieldStyle(.board)
                    .onSubmit { saveEdit(for: link.id) }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("URL or Torn path")
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
                TextField("URL or Torn path", text: $editURL)
                    .textFieldStyle(.board)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit { saveEdit(for: link.id) }
            }

            if let error = editValidationError {
                Text(error)
                    .font(.boardDetail)
                    .foregroundStyle(Board.Tone.alert.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: Board.Space.s) {
                Spacer(minLength: 0)
                Button("Cancel") {
                    editingLinkID = nil
                }
                .buttonStyle(.board)

                Button("Save") {
                    saveEdit(for: link.id)
                }
                .buttonStyle(.boardPrimary)
                .disabled(editValidationError != nil)
            }
        }
    }

    // MARK: - Add Custom Link

    private var addCustomLinkForm: some View {
        VStack(alignment: .leading, spacing: Board.Space.s) {
            Text("Add Custom Link")
                .font(.boardStrong)
                .foregroundStyle(Board.ink)

            HStack(alignment: .bottom, spacing: Board.Space.xs) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Label")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                    TextField("Bank", text: $customName)
                        .textFieldStyle(.board)
                        .onSubmit(submitCustomLink)
                        .accessibilityIdentifier("settings.quickLinks.customName")
                }
                .frame(width: 84)

                VStack(alignment: .leading, spacing: 3) {
                    Text("URL or Torn path")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                    TextField("bank.php", text: $customURL)
                        .textFieldStyle(.board)
                        .onSubmit(submitCustomLink)
                        .accessibilityIdentifier("settings.quickLinks.customURL")
                }
                .frame(maxWidth: .infinity)

                Button("Add", action: submitCustomLink)
                    .buttonStyle(.boardPrimary)
                    .disabled(!canSubmitCustomLink)
                    .accessibilityIdentifier("settings.quickLinks.addCustom")
            }

            if let error = customFormErrorMessage {
                Text(error)
                    .font(.boardDetail)
                    .foregroundStyle(Board.Tone.alert.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.quickLinks.validationError")
            }
        }
    }

    // MARK: - Validation & Actions

    private var editValidationError: String? {
        if editName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return QuickLinkValidationError.emptyName.localizedDescription
        }
        if case .failure(let error) = QuickLinks.normalizedURL(from: editURL) {
            return error.localizedDescription
        }
        return nil
    }

    private var canSubmitCustomLink: Bool {
        let trimmedName = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return false }
        if case .success = QuickLinks.normalizedURL(from: customURL) {
            return true
        }
        return false
    }

    private var customFormErrorMessage: String? {
        let trimmedName = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = customURL.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedURL.isEmpty {
            if case .failure(let error) = QuickLinks.normalizedURL(from: customURL) {
                return error.localizedDescription
            }
        } else if !trimmedName.isEmpty || attemptedAdd {
            return QuickLinkValidationError.invalidURL.localizedDescription
        }

        if trimmedName.isEmpty && attemptedAdd {
            return QuickLinkValidationError.emptyName.localizedDescription
        }

        return nil
    }

    private func beginEditing(_ link: KeyboardShortcut) {
        editingLinkID = link.id
        editName = link.name
        editURL = link.url
    }

    private func saveEdit(for id: String) {
        if case .success = appState.updateQuickLink(id: id, name: editName, url: editURL) {
            editingLinkID = nil
        }
    }

    private func submitCustomLink() {
        attemptedAdd = true
        if case .success = appState.addQuickLink(name: customName, url: customURL) {
            customName = ""
            customURL = ""
            attemptedAdd = false
        }
    }
}
