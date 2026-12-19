import Foundation

extension AppState {
    @discardableResult
    func addWatchedThread(input: String) -> Bool {
        guard let threadId = forumWatch.add(input: input) else { return false }
        let identity = accountSession.identity
        Task {
            await checkThread(threadId)
            if accountSession.isCurrent(identity) { forumWatch.save() }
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

    func refreshForumWatch() {
        accountSession.startTask(.forum) {
            await self.fetchForumUpdates()
        }
    }

    private func fetchForumUpdates() async {
        guard canTalkToTorn else { return }
        // Nothing to watch: no request, and no re-encoding two unchanged blobs every poll.
        guard !forumWatch.threads.isEmpty || forumWatch.config.factionForumAutoMonitor else {
            lastForumFetchAt = time.now
            return
        }
        let identity = accountSession.identity
        await ConcurrencyLimiter.run(forumWatch.threads.map(\.id), limit: ConcurrencyLimiter.defaultLimit) { [weak self] threadID in
            await self?.checkThread(threadID)
        }
        await checkFactionForumForNewThreads()
        guard !Task.isCancelled, accountSession.isCurrent(identity) else { return }
        lastForumFetchAt = time.now
        forumWatch.save()
    }

    /// Announces threads that appeared in the watched category since the last listing.
    private func checkFactionForumForNewThreads() async {
        guard forumWatch.config.factionForumAutoMonitor,
              let categoryID = forumWatch.config.factionForumCategoryId, categoryID > 0,
              let threads = await requester.fetch("forum.threads", parameter: categoryID,
                                                  decode: ForumWatchService.decodeCategoryThreads).value
        else { return }
        for thread in forumWatch.applyCategory(threads, for: categoryID) {
            sendAlert(title: "New forum thread", body: thread.title, type: .factionNewThread,
                      url: TornLink.forumThread(thread.id))
        }
    }

    /// Reads one thread's post count. A thread just added has no previous count, so its
    /// first read only records one and never announces.
    private func checkThread(_ threadID: Int) async {
        switch await requester.fetch("forum.thread", parameter: threadID, decode: ForumWatchService.decodeThread) {
        case .loaded(let snapshot):
            if let update = forumWatch.apply(snapshot, to: threadID) {
                sendAlert(title: "Forum: \(update.title)",
                          body: "\(update.count) new post\(update.count == 1 ? "" : "s")",
                          type: .forumNewPosts,
                          url: TornLink.forumThread(threadID))
            }
        case .failed(let failure):
            forumWatch.setError(failure.userMessage, for: threadID)
        case .skipped(let denial?):
            forumWatch.setError(denial.userExplanation, for: threadID)
        case .skipped(nil), .nothingToServe, .superseded:
            break
        }
    }
}
