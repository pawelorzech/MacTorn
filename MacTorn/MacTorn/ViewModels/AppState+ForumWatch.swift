import Foundation

private enum ForumPollWork: Sendable {
    case thread(Int)
    case factionCategory
}

extension AppState {
    @discardableResult
    func addWatchedThread(input: String) -> Bool {
        guard let threadId = forumWatch.add(input: input) else { return false }
        let identity = accountSession.identity
        Task {
            await checkThread(threadId)
            if accountSession.isCurrent(identity) { forumWatch.saveThreadsIfDirty() }
        }
        return true
    }

    func startForumPolling() {
        polling.startForumPolling()
    }

    func installForumTimer() {
        polling.installForumTimer()
    }

    func stopForumPolling() {
        polling.stopForumPolling()
    }

    @discardableResult
    func commitCategoryInput(_ input: String) -> ForumWatchService.CategoryCommitResult {
        let result = forumWatch.commitCategoryInput(input)
        retainCategoryHealth()
        switch result {
        case .saved:
            if forumWatch.activeCategoryID != nil {
                refreshCategoryWatch()
            } else {
                accountSession.cancelTask(.forumCategory)
            }
        case .cleared:
            accountSession.cancelTask(.forumCategory)
        case .invalid:
            break
        }
        return result
    }

    func setCategoryMonitoring(_ enabled: Bool) {
        forumWatch.setCategoryMonitoring(enabled)
        retainCategoryHealth()
        if enabled, forumWatch.activeCategoryID != nil {
            refreshCategoryWatch()
        } else if !enabled {
            accountSession.cancelTask(.forumCategory)
        }
    }

    func refreshCategoryWatch() {
        guard canTalkToTorn, forumWatch.activeCategoryID != nil else { return }
        accountSession.startTask(.forumCategory) {
            await self.checkFactionForumForNewThreads()
        }
    }

    private func retainCategoryHealth() {
        let activeCategories: Set<Int> = forumWatch.activeCategoryID.map { [$0] } ?? []
        requester.health.retain(endpointID: "forum.threads", items: activeCategories)
    }

    func refreshForumWatch() {
        accountSession.startTask(.forum) {
            await self.fetchForumUpdates()
        }
    }

    func fetchForumUpdates() async {
        guard canTalkToTorn else { return }
        // Nothing to watch: no request, and no re-encoding two unchanged blobs every poll.
        guard !forumWatch.threads.isEmpty || forumWatch.config.factionForumAutoMonitor else {
            lastForumFetchAt = time.now
            return
        }
        let identity = accountSession.identity
        var work: [ForumPollWork] = forumWatch.threads.map { .thread($0.id) }
        if forumWatch.activeCategoryID != nil {
            work.append(.factionCategory)
        }
        await ConcurrencyLimiter.run(work, limit: ConcurrencyLimiter.defaultLimit) { [weak self] item in
            switch item {
            case .thread(let threadID):
                await self?.checkThread(threadID)
            case .factionCategory:
                await self?.checkFactionForumForNewThreads()
            }
        }
        guard !Task.isCancelled, accountSession.isCurrent(identity) else { return }
        lastForumFetchAt = time.now
        forumWatch.saveThreadsIfDirty()
    }

    /// Announces threads that appeared in the watched category since the last listing.
    func checkFactionForumForNewThreads() async {
        guard canTalkToTorn,
              let categoryID = forumWatch.activeCategoryID else { return }
        let identity = accountSession.identity
        guard let token = forumWatch.beginCategoryCheck(for: categoryID) else { return }
        defer { forumWatch.endCategoryCheck(token) }

        let result = await requester.fetch(
            "forum.threads",
            parameter: categoryID,
            decode: ForumWatchService.decodeCategoryThreads
        )
        guard !Task.isCancelled,
              accountSession.isCurrent(identity),
              forumWatch.isCurrentCategoryCheck(token),
              forumWatch.activeCategoryID == categoryID else { return }

        switch result {
        case .loaded(let threads):
            for thread in forumWatch.applyCategory(threads, for: categoryID, checkedAt: time.now) {
                sendAlert(title: "New forum thread", body: thread.title, type: .factionNewThread,
                          url: TornLink.forumThread(thread.id))
            }
        case .failed, .skipped:
            if let message = result.userErrorMessage {
                forumWatch.setCategoryError(message, for: categoryID)
            }
        case .nothingToServe, .superseded:
            break
        }
    }

    /// Reads one thread's post count. A thread just added has no previous count, so its
    /// first read only records one and never announces.
    private func checkThread(_ threadID: Int) async {
        let result = await requester.fetch("forum.thread", parameter: threadID, decode: ForumWatchService.decodeThread)
        switch result {
        case .loaded(let snapshot):
            if let update = forumWatch.apply(snapshot, to: threadID) {
                sendAlert(title: "Forum: \(update.title)",
                          body: "\(update.count) new post\(update.count == 1 ? "" : "s")",
                          type: .forumNewPosts,
                          url: TornLink.forumThread(threadID))
            }
        default:
            if let message = result.userErrorMessage {
                forumWatch.setError(message, for: threadID)
            }
        }
    }
}
