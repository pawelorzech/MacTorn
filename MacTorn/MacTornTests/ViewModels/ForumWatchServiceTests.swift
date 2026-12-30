import XCTest
@testable import MacTorn

@MainActor
final class ForumWatchServiceTests: XCTestCase {
    func testOwnsParsingStateConfigAndPersistence() throws {
        let defaults = UserDefaults.createMockDefaults()
        let service = ForumWatchService(
            defaults: defaults
        )

        XCTAssertEqual(service.parseThreadInput(" 12345 "), 12345)
        XCTAssertEqual(
            service.parseThreadInput("https://www.torn.com/forums.php#/p=threads&t=16532308"),
            16_532_308
        )
        XCTAssertNil(service.parseThreadInput("invalid"))
        XCTAssertEqual(service.parseThreadInput("https://www.torn.com/forums.php?t=12345"), 12345)
        for rejected in ["abc", "", "https://www.torn.com/forums.php", "0", "-42", "https://www.torn.com/forums.php?t=0"] {
            XCTAssertNil(service.parseThreadInput(rejected), rejected)
        }
        XCTAssertEqual(service.add(input: "12345"), 12345)
        XCTAssertNil(service.add(input: "12345"))
        service.config.pollingIntervalSeconds = 300
        service.save()

        let reloaded = ForumWatchService(
            defaults: defaults
        )
        reloaded.load()
        XCTAssertEqual(reloaded.threads.map(\.id), [12345])
        XCTAssertEqual(reloaded.config.pollingIntervalSeconds, 300)
    }

    func testParseCategoryInputAcceptsRawIDsAndTornCategoryURLs() {
        let service = ForumWatchService(defaults: UserDefaults.createMockDefaults())

        XCTAssertEqual(service.parseCategoryInput("4"), 4)
        XCTAssertEqual(service.parseCategoryInput(" 42 "), 42)
        XCTAssertEqual(service.parseCategoryInput("torn.com/forums.php#/p=forums&f=4"), 4)
        XCTAssertEqual(service.parseCategoryInput("https://www.torn.com/forums.php#/p=forums&f=999&b=1&a=12345"), 999)
        XCTAssertEqual(service.parseCategoryInput("https://www.torn.com/forums.php?f=17"), 17)
        XCTAssertEqual(service.parseCategoryInput("https://www.torn.com/forums.php#f=8"), 8)
        XCTAssertEqual(service.parseCategoryInput("https://www.torn.com/forums.php#/p=threads&f=4&t=16532308"), 4)

        for rejected in [
            "",
            "   ",
            "0",
            "-4",
            "abc",
            "https://www.torn.com/forums.php",
            "https://www.torn.com/forums.php#/p=forums&f=0",
            "https://www.torn.com/forums.php#/p=threads&t=16532308",
        ] {
            XCTAssertNil(service.parseCategoryInput(rejected), "Expected nil for '\(rejected)'")
        }
    }

    func testLoadNormalizesUnsafePollingInterval() throws {
        let defaults = UserDefaults.createMockDefaults()
        defaults.set(
            try JSONEncoder().encode(ForumWatchConfig(pollingIntervalSeconds: 0)),
            forKey: "forumWatchConfig"
        )
        let service = ForumWatchService(
            defaults: defaults
        )

        service.load()

        XCTAssertEqual(service.config.pollingIntervalSeconds, 180)
    }

    func testLoadAndHydrationNormalizeLegacyForumPollingIntervalsToDefault() throws {
        XCTAssertEqual(ForumWatchConfig.pollingIntervals, [ForumWatchConfig.defaultPollingInterval])

        for legacyInterval in [120, 300] {
            let defaults = UserDefaults.createMockDefaults()
            let encoded = try JSONEncoder().encode(
                ForumWatchConfig(
                    factionForumAutoMonitor: true,
                    factionForumCategoryId: 42,
                    pollingIntervalSeconds: legacyInterval
                )
            )
            defaults.set(encoded, forKey: "forumWatchConfig")

            let service = ForumWatchService(defaults: defaults)
            service.load()
            XCTAssertEqual(service.config.pollingIntervalSeconds, ForumWatchConfig.defaultPollingInterval)
            XCTAssertTrue(service.config.factionForumAutoMonitor)
            XCTAssertEqual(service.config.factionForumCategoryId, 42)

            let hydratedService = ForumWatchService(defaults: UserDefaults.createMockDefaults())
            let decoded = try JSONDecoder().decode(ForumWatchConfig.self, from: encoded)
            hydratedService.applyHydratedConfig(.decoded(decoded), expectedGeneration: hydratedService.configHydrationGeneration)
            XCTAssertEqual(hydratedService.config.pollingIntervalSeconds, ForumWatchConfig.defaultPollingInterval)
            XCTAssertEqual(hydratedService.config.factionForumCategoryId, 42)
        }
    }

    func testRestoreToggleAndMarkReadMutateOwnedState() {
        let defaults = UserDefaults.createMockDefaults()
        let service = ForumWatchService(defaults: defaults)
        service.threads = [
            WatchedThread(id: 1, title: "One"),
            WatchedThread(id: 3, title: "Three")
        ]
        let restored = WatchedThread(
            id: 2,
            title: "Two",
            notificationsEnabled: true,
            lastKnownPostCount: 12,
            error: "old"
        )

        XCTAssertTrue(service.restore(restored, at: 1))
        service.toggleNotifications(threadID: 2)
        service.markAsRead(threadID: 2)

        XCTAssertEqual(service.threads.map(\.id), [1, 2, 3])
        XCTAssertFalse(service.threads[1].notificationsEnabled)
        XCTAssertNil(service.threads[1].error)
        XCTAssertFalse(service.restore(restored, at: 0))

        // A restore is persisted without an explicit save.
        let reloaded = ForumWatchService(defaults: defaults)
        reloaded.load()
        XCTAssertEqual(reloaded.threads.map(\.id), [1, 2, 3])
    }

    func testRemoveDropsOnlyTheNamedThread() {
        let service = ForumWatchService(defaults: .createMockDefaults())
        service.threads = [WatchedThread(id: 111, title: "A"), WatchedThread(id: 222, title: "B")]

        service.remove(threadID: 999)
        XCTAssertEqual(service.threads.map(\.id), [111, 222])

        service.remove(threadID: 111)
        XCTAssertEqual(service.threads.map(\.id), [222])
    }

    func testApplyUpdatesThreadAndReturnsOnlyEnabledPostIncrease() {
        let service = ForumWatchService(
            defaults: .createMockDefaults()
        )
        service.threads = [
            WatchedThread(
                id: 123,
                title: "Old",
                notificationsEnabled: true,
                lastKnownPostCount: 40,
                error: "old"
            )
        ]

        let update = service.apply(
            ForumThreadSnapshot(title: "Updated", postCount: 43),
            to: 123
        )
        let unchanged = service.apply(
            ForumThreadSnapshot(title: "Updated", postCount: 43),
            to: 123
        )

        XCTAssertEqual(
            update,
            ForumNewPosts(threadID: 123, title: "Updated", count: 3)
        )
        XCTAssertNil(unchanged)
        XCTAssertEqual(service.threads[0].lastKnownPostCount, 43)
        XCTAssertNil(service.threads[0].error)
    }

    func testFetchThreadDecodesNestedPayload() async throws {
        let mock = MockNetworkSession()
        try mock.setSuccessResponse(json: TornAPIFixtures.forumThreadSuccess)
        let service = ForumWatchService(
            defaults: .createMockDefaults()
        )

        let result = try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com/v2/forum/12345/thread")!, session: mock, decode: ForumWatchService.decodeThread)

        guard case .success(let snapshot, _) = result else {
            return XCTFail("Expected thread payload")
        }
        XCTAssertEqual(snapshot.title, "Test Forum Thread")
        XCTAssertEqual(snapshot.postCount, 42)
    }

    func testFetchThreadSurfacesV2APIError() async throws {
        let mock = MockNetworkSession()
        try mock.setTornAPIErrorV2(code: 5, message: "Too many requests")
        let service = ForumWatchService(
            defaults: .createMockDefaults()
        )

        let result = try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com/v2/forum/12345/thread")!, session: mock, decode: ForumWatchService.decodeThread)

        guard case .apiError(let error, _) = result else {
            return XCTFail("Expected API error")
        }
        XCTAssertEqual(error.userMessage, "Too many requests — backing off.")
    }

    func testPersistedListSkipsUnchangedWritesAndForumServiceSplitsSaves() {
        let recording = UserDefaults.createRecordingDefaults()
        var list = PersistedList<WatchedThread>(key: "forumWatchedThreads")
        let initial = [WatchedThread(id: 1, title: "One", lastKnownPostCount: 5)]

        XCTAssertTrue(list.save(initial, to: recording))
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchedThreads"), 1)

        // Saving the exact same array skips UserDefaults.set.
        XCTAssertFalse(list.save(initial, to: recording))
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchedThreads"), 1)

        // ForumWatchService separates thread edits from config edits.
        let serviceDefaults = UserDefaults.createRecordingDefaults()
        let service = ForumWatchService(defaults: serviceDefaults)
        XCTAssertEqual(service.add(input: "123"), 123)
        XCTAssertEqual(serviceDefaults.writeCount(forKey: "forumWatchedThreads"), 1)
        XCTAssertEqual(serviceDefaults.writeCount(forKey: "forumWatchConfig"), 0)

        service.setPollingInterval(300)
        XCTAssertEqual(serviceDefaults.writeCount(forKey: "forumWatchedThreads"), 1)
        XCTAssertEqual(serviceDefaults.writeCount(forKey: "forumWatchConfig"), 1)

        // First apply marks threads dirty; subsequent identical apply updates lastChecked without dirtying.
        serviceDefaults.resetWriteCounts()
        _ = service.apply(ForumThreadSnapshot(title: "Topic", postCount: 10), to: 123)
        service.saveThreadsIfDirty()
        XCTAssertEqual(serviceDefaults.writeCount(forKey: "forumWatchedThreads"), 1)
        XCTAssertEqual(serviceDefaults.writeCount(forKey: "forumWatchConfig"), 0)

        let checkedAfterFirst = service.threads.first?.lastChecked
        _ = service.apply(ForumThreadSnapshot(title: "Topic", postCount: 10), to: 123)
        service.saveThreadsIfDirty()
        XCTAssertEqual(serviceDefaults.writeCount(forKey: "forumWatchedThreads"), 1)
        XCTAssertNotNil(checkedAfterFirst)
        XCTAssertNotNil(service.threads.first?.lastChecked)
    }
}

// MARK: - Corrupted store + partial responses (audit 2026-08-01, D-01 / D-02)

@MainActor
final class ForumWatchResilienceTests: XCTestCase {

    private func makeService(_ defaults: UserDefaults) -> ForumWatchService {
        ForumWatchService(defaults: defaults)
    }

    func testUnreadableThreadBlobIsNotOverwritten() {
        let defaults = UserDefaults.createMockDefaults()
        let corrupt = Data("]]not json[[".utf8)
        defaults.set(corrupt, forKey: "forumWatchedThreads")

        let service = makeService(defaults)
        service.load()
        service.save()   // the forum poll saves on its own schedule

        XCTAssertEqual(defaults.data(forKey: "forumWatchedThreads"), corrupt)
        XCTAssertEqual(defaults.data(forKey: "forumWatchedThreads.unreadable"), corrupt)
    }

    func testConfigStillPersistsWhileThreadBlobIsUnreadable() throws {
        let defaults = UserDefaults.createMockDefaults()
        defaults.set(Data("]]not json[[".utf8), forKey: "forumWatchedThreads")

        let service = makeService(defaults)
        service.load()
        service.config.pollingIntervalSeconds = 300
        service.save()

        let reloaded = makeService(defaults)
        reloaded.load()
        XCTAssertEqual(reloaded.config.pollingIntervalSeconds, 300,
                       "a regenerable preference is not blocked by the thread guard")
    }

    func testAddingAThreadResumesPersistence() {
        let defaults = UserDefaults.createMockDefaults()
        defaults.set(Data("]]not json[[".utf8), forKey: "forumWatchedThreads")

        let service = makeService(defaults)
        service.load()
        XCTAssertEqual(service.add(input: "12345"), 12345)

        let reloaded = makeService(defaults)
        reloaded.load()
        XCTAssertEqual(reloaded.threads.map(\.id), [12345])
    }

    // D-02: a response carrying a title but no post count used to be accepted as a
    // success with `postCount: 0`. That zero was written to `lastKnownPostCount`, and
    // the `previousCount > 0` guard in `apply` then swallowed the next genuine increase
    // — the "new posts" alert was lost permanently and the counter silently jumped.
    func testApplyStillDetectsNewPostsAfterAPartialResponse() {
        let service = makeService(.createMockDefaults())
        _ = service.add(input: "12345")

        XCTAssertNil(service.apply(ForumThreadSnapshot(title: "Thread", postCount: 340),
                                   to: 12345),
                     "first real reading only seeds the baseline")

        let alert = service.apply(ForumThreadSnapshot(title: "Thread", postCount: 345),
                                  to: 12345)
        XCTAssertEqual(alert?.count, 5, "a genuine increase must still alert")
    }
}

@MainActor
final class ForumThreadParseTests: XCTestCase {

    private func parse(_ json: [String: Any]) async throws -> TornServiceResult<ForumThreadSnapshot> {
        let mock = MockNetworkSession()
        try mock.setSuccessResponse(json: json)
        let service = ForumWatchService(defaults: .createMockDefaults())
        return try await TornAPIClient.loadJSON(from: URL(string: "https://api.torn.com/v2/forum/12345/thread")!, session: mock, decode: ForumWatchService.decodeThread)
    }

    func testResponseWithoutPostCountIsMalformedNotSuccess() async throws {
        let result = try await parse(["thread": ["title": "Test Forum Thread"]])
        guard case .malformed = result else {
            return XCTFail("a response with no usable post count must not count as success: \(result)")
        }
    }

    func testStringifiedPostCountIsTolerated() async throws {
        let result = try await parse(["thread": ["title": "Test", "posts": "42"]])
        guard case .success(let snapshot, _) = result else {
            return XCTFail("Expected success, got \(result)")
        }
        XCTAssertEqual(snapshot.postCount, 42)
    }

    func testEmptyTitleFallsBackWithoutLosingThePostCount() async throws {
        let result = try await parse(["thread": ["title": "", "posts": 7]])
        guard case .success(let snapshot, _) = result else {
            return XCTFail("Expected success, got \(result)")
        }
        XCTAssertEqual(snapshot.postCount, 7)
        XCTAssertEqual(snapshot.title, "Unknown")
    }
}
