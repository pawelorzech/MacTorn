import SwiftUI

/// Editor for the Status tab's "Open in Torn" quick links inside Settings → Quick Links.
struct QuickLinksEditorView: View {
    private enum CustomLinkField: Hashable {
        case name
        case url
    }

    @Environment(QuickLinksStore.self) private var quickLinksStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var editingLinkID: String?
    @State private var editName = ""
    @State private var editURL = ""

    @State private var customName = ""
    @State private var customURL = ""
    @State private var attemptedAdd = false
    @State private var hasFinishedEditingCustomURL = false
    @FocusState private var focusedCustomField: CustomLinkField?

    @State private var undo = UndoController<PendingQuickLinkUndo>()

    var body: some View {
        VStack(alignment: .leading, spacing: Board.Space.m) {
            PendingUndoBanner(controller: undo, message: \.message) {
                undoPending()
            }

            BoardSection(title: "Quick Links", trailing: {
                Button("Reset to Defaults") {
                    resetWithUndo()
                }
                .buttonStyle(.boardInline)
                .accessibilityIdentifier("settings.quickLinks.reset")
            }) {
                toolbarRow

                if quickLinksStore.quickLinks.isEmpty {
                    BoardEmptyState(
                        title: "No quick links",
                        detail: "Add a preset or custom link below, or reset to defaults."
                    )
                } else {
                    ForEach(Array(quickLinksStore.quickLinks.enumerated()), id: \.element.id) { index, link in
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
        .onChange(of: focusedCustomField) { oldValue, newValue in
            if oldValue == .url && newValue != .url {
                let hasInput = !customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !customURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if hasInput {
                    hasFinishedEditingCustomURL = true
                }
            }
        }
        .onDisappear {
            undo.reset()
        }
    }

    // MARK: - Toolbar

    private var toolbarRow: some View {
        BoardRow {
            HStack(spacing: Board.Space.s) {
                Menu {
                    ForEach(QuickLinks.presets) { preset in
                        let isAdded = quickLinksStore.isQuickLinkPresetAdded(preset)
                        Button {
                            quickLinksStore.addQuickLinkPreset(preset)
                        } label: {
                            if isAdded {
                                Label("\(preset.name) (Added)", systemImage: "checkmark")
                            } else {
                                Text(preset.name)
                            }
                        }
                        .disabled(isAdded)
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
        let count = quickLinksStore.quickLinks.count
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
                    quickLinksStore.moveQuickLinkUp(id: link.id)
                }
                .disabled(index == 0)

                IconButton(systemImage: "arrow.down", label: "Move \(link.name) down") {
                    quickLinksStore.moveQuickLinkDown(id: link.id)
                }
                .disabled(index == quickLinksStore.quickLinks.count - 1)

                IconButton(systemImage: "trash", label: "Remove \(link.name)", tone: .alert) {
                    removeWithUndo(link)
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
                        .focused($focusedCustomField, equals: .name)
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
                        .focused($focusedCustomField, equals: .url)
                        .onSubmit(submitCustomLink)
                        .accessibilityIdentifier("settings.quickLinks.customURL")
                }
                .frame(maxWidth: .infinity)

                Button("Add", action: submitCustomLink)
                    .buttonStyle(.boardPrimary)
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

    private var customFormErrorMessage: String? {
        QuickLinks.customFormValidationError(
            name: customName,
            url: customURL,
            attemptedSubmit: attemptedAdd,
            hasFinishedEditingURL: hasFinishedEditingCustomURL
        )?.localizedDescription
    }

    private func beginEditing(_ link: KeyboardShortcut) {
        editingLinkID = link.id
        editName = link.name
        editURL = link.url
    }

    private func saveEdit(for id: String) {
        if case .success = quickLinksStore.updateQuickLink(id: id, name: editName, url: editURL) {
            editingLinkID = nil
        }
    }

    private func submitCustomLink() {
        attemptedAdd = true
        if case .success = quickLinksStore.addQuickLink(name: customName, url: customURL) {
            customName = ""
            customURL = ""
            attemptedAdd = false
            hasFinishedEditingCustomURL = false
        }
    }

    private func removeWithUndo(_ link: KeyboardShortcut) {
        guard let index = quickLinksStore.quickLinks.firstIndex(where: { $0.id == link.id }) else {
            return
        }
        let removedLink = quickLinksStore.quickLinks[index]
        undo.schedule(.linkRemoved(link: removedLink, index: index), reduceMotion: reduceMotion) {
            if editingLinkID == link.id {
                editingLinkID = nil
            }
            quickLinksStore.removeQuickLink(id: link.id)
        }
    }

    private func resetWithUndo() {
        let previousLinks = quickLinksStore.quickLinks
        undo.schedule(.resetToDefaults(previous: previousLinks), reduceMotion: reduceMotion) {
            editingLinkID = nil
            quickLinksStore.resetQuickLinks()
        }
    }

    private func undoPending() {
        undo.undo(reduceMotion: reduceMotion) { pending in
            switch pending {
            case .linkRemoved(let link, let index):
                quickLinksStore.restoreQuickLink(link, at: index)
            case .resetToDefaults(let previous):
                editingLinkID = nil
                quickLinksStore.restoreQuickLinks(previous)
            }
        }
    }
}

private enum PendingQuickLinkUndo {
    case linkRemoved(link: KeyboardShortcut, index: Int)
    case resetToDefaults(previous: [KeyboardShortcut])

    var message: String {
        switch self {
        case .linkRemoved(let link, _):
            return "\(link.name) removed"
        case .resetToDefaults:
            return "Quick links reset to defaults"
        }
    }
}
