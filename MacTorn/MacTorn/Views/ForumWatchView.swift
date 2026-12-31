import SwiftUI

/// Watched forum threads: each with its post count up front, when it was last checked, and
/// the notification switch and remove action kept quiet.
struct ForumWatchView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showAddThread = false
    @State private var threadInput = ""
    @State private var threadInputError: String?
    @State private var categoryInput = ""
    @State private var categoryInputError: String?
    @State private var undo = UndoController<RemovedWatchedThread>()

    var body: some View {
        BoardPage(showsBanner: undo.pending != nil) {
            // With nothing watched there is nothing to fetch; the list's own empty
            // state explains that, so a "No data yet, Retry" strip would contradict it.
            if !appState.forumWatch.threads.isEmpty || appState.forumWatch.activeCategoryID != nil {
                ModuleStateView(state: moduleState) {
                    appState.refreshForumWatch()
                }
            }

            BoardSection(title: "Watched threads", trailing: {
                HStack(spacing: 0) {
                    IconButton(systemImage: "arrow.clockwise", label: "Refresh watched threads") {
                        appState.refreshForumWatch()
                    }
                    IconButton(
                        systemImage: showAddThread ? "minus" : "plus",
                        label: showAddThread ? "Close add thread form" : "Add watched thread"
                    ) {
                        withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
                            showAddThread.toggle()
                        }
                    }
                }
            }) {
                BoardDisclosure(isPresented: showAddThread) {
                    addPanel
                }

                if appState.forumWatch.threads.isEmpty && !showAddThread {
                    BoardEmptyState(
                        title: "No threads watched",
                        detail: "Use the plus button to add a thread and hear about new posts."
                    )
                } else {
                    ForEach(appState.forumWatch.threads) { thread in
                        ForumThreadRow(
                            thread: thread,
                            onOpen: {
                                openThread(thread.id)
                                appState.forumWatch.markAsRead(threadID: thread.id)
                            },
                            onToggleNotifications: {
                                appState.forumWatch.toggleNotifications(threadID: thread.id)
                            },
                            onRemove: {
                                removeWithUndo(thread)
                            }
                        )
                    }
                }
            }

            categoryWatchSection

            if appState.factionData != nil {
                Text("Paste a faction forum thread URL to watch it.")
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
            }

            BoardSection("Open in Torn") {
                TornLinks(links: tornLinks, columns: tornLinks.count)
                    .padding(.top, Board.Space.s)
            }
        } banner: {
            PendingUndoBanner(controller: undo, message: \.message) {
                undoRemoval()
            }
        }
        .onAppear {
            if appState.forumWatch.threads.isEmpty {
                showAddThread = true
            }
            syncCategoryInputFromConfig()
        }
        .onChange(of: appState.forumWatch.config.factionForumCategoryId) { _, _ in
            syncCategoryInputFromConfig()
        }
        .onChange(of: appState.forumWatch.config.factionForumAutoMonitor) { _, isEnabled in
            if !isEnabled {
                syncCategoryInputFromConfig(forceReset: true)
            }
        }
        .onChange(of: appState.accountSession.identity) { _, _ in
            syncCategoryInputFromConfig(forceReset: true)
        }
        .onDisappear {
            undo.reset()
        }
    }

    // MARK: - Add thread

    private var addPanel: some View {
        VStack(alignment: .leading, spacing: Board.Space.s) {
            HStack(spacing: 6) {
                TextField("Thread URL or ID", text: $threadInput)
                    .accessibilityLabel("Thread URL or ID")
                    .textFieldStyle(.board)
                    .onChange(of: threadInput) { _, _ in
                        threadInputError = nil
                    }
                    .onSubmit {
                        addThread()
                    }

                Button("Add") {
                    addThread()
                }
                .buttonStyle(.boardPrimary)
                .disabled(threadInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            VStack(alignment: .leading, spacing: 0) {
                BoardDisclosure(item: threadInputError) { error in
                    BoardNotice(tone: .alert, message: error)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Thread input error: \(error)")
                }

                if threadInputError == nil {
                    Text("A forum link or the number after t= in it, like forums.php…t=12345 or 12345.")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.top, Board.Space.s)
        .padding(.bottom, Board.Space.m)
        .overlay(alignment: .bottom) {
            Board.hairline.frame(height: 1)
        }
    }

    // MARK: - Category watch

    private var categoryMonitoringBinding: Binding<Bool> {
        Binding(
            get: { appState.forumWatch.config.factionForumAutoMonitor },
            set: { newValue in
                withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
                    appState.setCategoryMonitoring(newValue)
                }
            }
        )
    }

    private var categoryWatchSection: some View {
        BoardSection("Category watch") {
            SwitchRow(
                title: "Alert on new threads in a category",
                isOn: categoryMonitoringBinding
            )

            BoardDisclosure(isPresented: appState.forumWatch.config.factionForumAutoMonitor) {
                BoardRow {
                    VStack(alignment: .leading, spacing: Board.Space.s) {
                        HStack(spacing: 6) {
                            TextField("Category URL or ID (e.g. f=4)", text: $categoryInput)
                                .accessibilityLabel("Forum category URL or ID")
                                .textFieldStyle(.board)
                                .onChange(of: categoryInput) { _, _ in
                                    categoryInputError = nil
                                }
                                .onSubmit {
                                    commitCategoryInput()
                                }

                            Button("Save") {
                                commitCategoryInput()
                            }
                            .buttonStyle(.boardInline)
                            .accessibilityLabel("Save forum category")
                            .disabled(!hasUnsavedCategoryDraft)
                        }

                        if let categoryInputError {
                            BoardNotice(tone: .alert, message: categoryInputError)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("Category input error: \(categoryInputError)")
                        } else if hasUnsavedCategoryDraft {
                            Text(unsavedCategoryDraftMessage)
                                .font(.boardDetail)
                                .foregroundStyle(Board.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if let categoryID = appState.forumWatch.config.factionForumCategoryId {
                            categoryStatusView(for: categoryID)
                        } else {
                            BoardNotice(
                                tone: .counting,
                                message: "Paste a category URL or ID — nothing is being watched yet."
                            )
                        }
                    }
                }
            }
        }
    }

    private var hasUnsavedCategoryDraft: Bool {
        appState.forumWatch.hasUnsavedCategoryInput(categoryInput)
    }

    private var unsavedCategoryDraftMessage: String {
        let trimmed = categoryInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty, let categoryID = appState.forumWatch.config.factionForumCategoryId {
            return "Press Return or click Save to stop watching category #\(categoryID)."
        }
        return "Unsaved change — press Return or click Save to apply."
    }

    private func syncCategoryInputFromConfig(forceReset: Bool = false) {
        let storedID = appState.forumWatch.config.factionForumCategoryId
        if forceReset || hasUnsavedCategoryDraft {
            categoryInput = storedID.map(String.init) ?? ""
        }
        categoryInputError = nil
    }

    @ViewBuilder
    private func categoryStatusView(for categoryID: Int) -> some View {
        VStack(alignment: .leading, spacing: Board.Space.xs) {
            if appState.forumWatch.isCheckingCategory {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityHidden(true)
                    Text("Checking category #\(categoryID)…")
                        .foregroundStyle(Board.inkSecondary)
                }
                .font(.boardDetail)
            } else if let error = appState.forumWatch.categoryError {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Board.Tone.alert.ink)
                        .accessibilityLabel("Error: \(error)")
                    if let checked = appState.forumWatch.categoryLastChecked {
                        Text("Watching category #\(categoryID) · Last read " + TornFormatter.relativeDate(checked, abbreviated: true))
                            .foregroundStyle(Board.inkSecondary)
                    } else {
                        Text("Watching category #\(categoryID) · Not read yet")
                            .foregroundStyle(Board.inkSecondary)
                    }
                }
                .font(.boardDetail)
                .fixedSize(horizontal: false, vertical: true)
                .help(error)
            } else if let checked = appState.forumWatch.categoryLastChecked {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Board.Tone.ready.ink)
                        .accessibilityLabel("Last checked successfully")
                    Text("Watching category #\(categoryID) · Checked " + TornFormatter.relativeDate(checked, abbreviated: true))
                        .foregroundStyle(Board.inkSecondary)
                }
                .font(.boardDetail)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Watching category #\(categoryID) · Not checked yet. The first check learns existing threads; alerts start from the next new thread.")
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = appState.forumWatch.categoryError {
                BoardNotice(tone: .alert, message: error) {
                    Button("Retry") {
                        appState.refreshCategoryWatch()
                    }
                    .buttonStyle(.boardInline)
                    .accessibilityLabel("Retry category #\(categoryID) check")
                    .disabled(appState.forumWatch.isCheckingCategory)
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func commitCategoryInput() {
        switch appState.commitCategoryInput(categoryInput) {
        case .saved(let categoryID):
            categoryInput = String(categoryID)
            categoryInputError = nil
        case .cleared:
            categoryInput = ""
            categoryInputError = nil
        case .invalid(let message):
            categoryInputError = message
        }
    }

    private var moduleState: ModulePresentationState {
        appState.forumPresentationState
    }

    private var tornLinks: [TornLinks.Link] {
        var links = [TornLinks.Link(title: "Forums", url: TornLink.forums)]
        if appState.factionData != nil {
            links.append(TornLinks.Link(
                title: "Faction forum",
                url: TornLink.page("forums.php#/p=forums&f=999&b=1&a=\(appState.factionData?.factionId ?? 0)")
            ))
        }
        return links
    }

    private func addThread() {
        guard appState.forumWatch.parseThreadInput(threadInput) != nil else {
            threadInputError = "Enter a positive thread ID or Torn forum URL."
            return
        }
        guard appState.addWatchedThread(input: threadInput) else {
            threadInputError = "This thread is already being watched."
            return
        }
        threadInput = ""
        threadInputError = nil
        withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
            showAddThread = false
        }
    }

    private func openThread(_ threadId: Int) {
        openTorn(TornLink.forumThread(threadId))
    }

    private func removeWithUndo(_ thread: WatchedThread) {
        guard let index = appState.forumWatch.threads.firstIndex(where: { $0.id == thread.id }) else {
            return
        }
        let removed = RemovedWatchedThread(thread: appState.forumWatch.threads[index], index: index)

        undo.schedule(
            removed,
            reduceMotion: reduceMotion,
            announcement: removed.scheduleAnnouncement
        ) {
            appState.forumWatch.remove(threadID: thread.id)
        }
    }

    private func undoRemoval() {
        undo.undo(reduceMotion: reduceMotion, announcement: { $0.restoreAnnouncement }) { removed in
            appState.forumWatch.restore(removed.thread, at: removed.index)
        }
    }
}

private struct RemovedWatchedThread {
    let thread: WatchedThread
    let index: Int

    var message: String {
        "\(thread.title) removed"
    }

    var scheduleAnnouncement: String {
        "\(message). Undo available."
    }

    var restoreAnnouncement: String {
        "\(thread.title) restored."
    }
}

// MARK: - Forum Thread Row

struct ForumThreadRow: View {
    let thread: WatchedThread
    let onOpen: () -> Void
    let onToggleNotifications: () -> Void
    let onRemove: () -> Void

    var body: some View {
        BoardRow {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .center, spacing: Board.Space.s) {
                    VStack(alignment: .leading, spacing: 2) {
                        titleButton
                        checkedLine
                    }

                    Spacer(minLength: Board.Space.s)

                    postCount

                    HStack(spacing: 0) {
                        IconButton(
                            systemImage: thread.notificationsEnabled ? "bell.fill" : "bell.slash",
                            label: thread.notificationsEnabled
                                ? "Notifications on for \(thread.title). Disable notifications"
                                : "Notifications off for \(thread.title). Enable notifications",
                            action: onToggleNotifications
                        )
                        IconButton(
                            systemImage: "xmark",
                            label: "Remove \(thread.title) from watched threads",
                            action: onRemove
                        )
                    }
                }

                if let error = thread.error {
                    BoardNotice(tone: .alert, message: error)
                        .padding(.vertical, 2)
                }
            }
        }
    }

    private var titleButton: some View {
        Button {
            onOpen()
        } label: {
            HStack(spacing: 5) {
                if thread.isFactionThread {
                    Image(systemName: "person.3.fill")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .accessibilityLabel("Faction thread")
                }
                Text(thread.title)
                    .font(.boardStrong)
                    .foregroundStyle(Board.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// When the thread was last read, or that it could not be. The symbol carries the
    /// state next to the words, with its own label for VoiceOver.
    @ViewBuilder
    private var checkedLine: some View {
        if let error = thread.error {
            // The notice under the row carries the reason in words; this keeps the
            // symbol (and its VoiceOver label) next to the timing.
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Board.Tone.alert.ink)
                    .accessibilityLabel("Error: \(error)")
                if let checked = thread.lastChecked {
                    Text("Last read " + TornFormatter.relativeDate(checked, abbreviated: true))
                        .foregroundStyle(Board.inkSecondary)
                } else {
                    Text("Not read yet")
                        .foregroundStyle(Board.inkSecondary)
                }
            }
            .font(.boardDetail)
            .lineLimit(1)
            .help(error)
        } else if let checked = thread.lastChecked {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Board.Tone.ready.ink)
                    .accessibilityLabel("Last checked successfully")
                Text("Checked " + TornFormatter.relativeDate(checked, abbreviated: true))
                    .foregroundStyle(Board.inkSecondary)
            }
            .font(.boardDetail)
        } else {
            Text("Not checked yet")
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
        }
    }

    private var postCount: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(thread.lastKnownPostCount > 0 ? TornFormatter.formatNumber(thread.lastKnownPostCount) : "-")
                .font(.figureValue)
                .foregroundStyle(Board.ink)
                .lineLimit(1)
            Text(thread.lastKnownPostCount == 1 ? "post" : "posts")
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(thread.lastKnownPostCount > 0
                            ? "\(thread.lastKnownPostCount) posts"
                            : "Post count unknown")
    }
}
