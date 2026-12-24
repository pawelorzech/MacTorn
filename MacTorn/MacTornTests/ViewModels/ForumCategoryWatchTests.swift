import XCTest
@testable import MacTorn

/// Watching a forum category for new threads.
///
/// Two behaviours carry the weight here, and the first version of this suite got the
/// second one backwards.
///
/// The first check must be silent: the seen list starts empty, so treating "not in the
/// list" as "new" would greet anyone switching the feature on with a page of
/// notifications about months-old conversations.
///
/// And the seen list must be cumulative. Torn returns one capped page, not the category,
/// so replacing the list with each page made it a sliding window: a thread that scrolled
/// past the cut was forgotten, and the next reply that bumped it back to the top was
/// announced as new. In an activity-ordered listing that is the steady state.
@MainActor
final class ForumCategoryWatchTests: XCTestCase {

    private let category = 4

    private func makeService(watching categoryID: Int? = 4) -> ForumWatchService {
        let service = ForumWatchService(defaults: UserDefaults.createMockDefaults())
        service.config.factionForumCategoryId = categoryID
        return service
    }

    private func threads(_ ids: [Int]) -> [ForumCategoryThread] {
        ids.map { ForumCategoryThread(id: $0, title: "Thread \($0)") }
    }

    @discardableResult
    private func apply(_ service: ForumWatchService,
                       _ ids: [Int],
                       category: Int? = nil) -> [ForumCategoryThread] {
        service.applyCategory(threads(ids), for: category ?? self.category)
    }

    // MARK: - Seeding

    func testTheFirstListingIsLearnedNotAnnounced() {
        let service = makeService()
        XCTAssertTrue(apply(service, [1, 2, 3]).isEmpty,
                      "switching the watch on must not announce the existing backlog")
        XCTAssertEqual(Set(service.config.seenFactionThreadIds), [1, 2, 3])
        XCTAssertEqual(service.config.seededCategoryId, category)
    }

    func testAnEmptyFirstListingStillCountsAsSeeded() {
        let service = makeService()
        XCTAssertTrue(apply(service, []).isEmpty)
        XCTAssertEqual(apply(service, [7]).map(\.id), [7],
                       "the first thread in a quiet category is the one most worth hearing about")
    }

    // MARK: - Diffing

    func testOnlyUnseenThreadsAreAnnounced() {
        let service = makeService()
        apply(service, [1, 2])
        XCTAssertEqual(Set(apply(service, [1, 2, 3, 4]).map(\.id)), [3, 4])
    }

    func testTheSameThreadIsAnnouncedOnlyOnce() {
        let service = makeService()
        apply(service, [1])
        XCTAssertEqual(apply(service, [1, 2]).map(\.id), [2])
        XCTAssertTrue(apply(service, [1, 2]).isEmpty)
    }

    /// The regression this suite previously asserted the wrong way round. A thread
    /// dropping off a capped page has not gone away, and the reply that bumps it back is
    /// not news.
    func testAThreadThatScrollsOffAndComesBackIsNotAnnouncedAgain() {
        let service = makeService()
        apply(service, [1, 2, 3])

        XCTAssertTrue(apply(service, [2, 3]).isEmpty, "losing a row is not an event")
        XCTAssertTrue(apply(service, [1, 2, 3]).isEmpty,
                      "thread 1 was seen three polls ago and must stay seen")
    }

    func testAnnouncedThreadsCarryTheirTitle() {
        let service = makeService()
        apply(service, [1])
        let new = service.applyCategory([
            ForumCategoryThread(id: 1, title: "Thread 1"),
            ForumCategoryThread(id: 99, title: "Raid tonight"),
        ], for: category)
        XCTAssertEqual(new.map(\.title), ["Raid tonight"])
    }

    // MARK: - Bounds

    func testTheSeenListIsBoundedAndEvictsTheLeastRecentlySeen() {
        let service = makeService()
        let cap = ForumWatchConfig.maximumSeenThreadIds
        apply(service, Array(1...20))
        var newest = 0
        for start in stride(from: 21, through: cap + 200, by: 20) {
            apply(service, Array(start..<(start + 20)))
            newest = start + 19
        }

        XCTAssertLessThanOrEqual(service.config.seenFactionThreadIds.count, cap)
        XCTAssertTrue(service.config.seenFactionThreadIds.contains(newest),
                      "the most recently seen ids must survive eviction")
    }

    // MARK: - Category identity

    /// A listing already in flight when the user changes the category describes a category
    /// nobody is watching. Writing its ids under the new category's seed made the next poll
    /// announce a whole page of old threads.
    func testAListingForAnotherCategoryIsDiscarded() {
        let service = makeService(watching: 7)
        XCTAssertTrue(service.applyCategory(threads([1, 2, 3]), for: 4).isEmpty)
        XCTAssertTrue(service.config.seenFactionThreadIds.isEmpty,
                      "category 4's ids must not be stored against category 7")
        XCTAssertFalse(service.config.hasSeededFactionThreads)
        XCTAssertNil(service.config.seededCategoryId)
    }

    func testPointingTheWatchAtANewCategorySeedsAgainRatherThanAnnouncing() {
        let service = makeService()
        apply(service, [1, 2, 3])

        service.config.factionForumCategoryId = 7
        XCTAssertTrue(apply(service, [10, 11], category: 7).isEmpty,
                      "a different category starts over instead of announcing its backlog")
        XCTAssertEqual(service.config.seededCategoryId, 7)
        XCTAssertEqual(apply(service, [10, 11, 12], category: 7).map(\.id), [12])
    }

    func testForgetSeenThreadsClearsEverySeedingField() {
        let service = makeService()
        apply(service, [1, 2, 3])
        service.config.forgetSeenThreads()

        XCTAssertTrue(service.config.seenFactionThreadIds.isEmpty)
        XCTAssertNil(service.config.seededCategoryId)
        XCTAssertFalse(service.config.hasSeededFactionThreads)
    }

    // MARK: - Persistence and migration

    func testSeenThreadsSurviveARestart() {
        let defaults = UserDefaults.createMockDefaults()
        let first = ForumWatchService(defaults: defaults)
        first.config.factionForumCategoryId = category
        first.applyCategory(threads([1, 2]), for: category)

        let second = ForumWatchService(defaults: defaults)
        second.load()
        XCTAssertEqual(Set(second.config.seenFactionThreadIds), [1, 2])
        XCTAssertEqual(second.applyCategory(threads([1, 2, 3]), for: category).map(\.id), [3],
                       "a restart must not re-announce the whole category")
    }

    /// A config written by 1.12.0 or 1.12.1 stored an unordered `Set` under a different
    /// key. Those installs must not re-announce their category after upgrading.
    func testAConfigFromTheSetEraMigratesWithoutReannouncing() throws {
        let legacy: [String: Any] = [
            "factionForumAutoMonitor": true,
            "factionForumCategoryId": 4,
            "pollingIntervalSeconds": 300,
            "knownFactionThreadIds": [1, 2, 3],
            "hasSeededFactionThreads": true,
        ]
        let data = try JSONSerialization.data(withJSONObject: legacy)
        let config = try JSONDecoder().decode(ForumWatchConfig.self, from: data)

        XCTAssertEqual(Set(config.seenFactionThreadIds), [1, 2, 3])
        XCTAssertEqual(config.seededCategoryId, 4, "the ids belong to the watched category")
        XCTAssertTrue(config.hasSeededFactionThreads)
        XCTAssertEqual(config.pollingIntervalSeconds, 300)
        XCTAssertTrue(config.factionForumAutoMonitor)
    }

    /// The case the seeded flag was introduced for, carried across the migration.
    ///
    /// A 1.12.1 install that had seeded an *empty* category stored the flag as true with no
    /// ids. Inferring `seededCategoryId` from list emptiness left it nil, so `applyCategory`
    /// recomputed `wasSeeded` as false and re-seeded silently — swallowing the first thread
    /// posted to a quiet category, which is precisely the announcement the flag protects.
    func testASeededButEmptyCategoryStillAnnouncesItsFirstThreadAfterMigration() throws {
        let legacy: [String: Any] = [
            "factionForumAutoMonitor": true,
            "factionForumCategoryId": 4,
            "pollingIntervalSeconds": 180,
            "knownFactionThreadIds": [Int](),
            "hasSeededFactionThreads": true,
        ]
        let data = try JSONSerialization.data(withJSONObject: legacy)
        let config = try JSONDecoder().decode(ForumWatchConfig.self, from: data)

        XCTAssertTrue(config.hasSeededFactionThreads)
        XCTAssertEqual(config.seededCategoryId, 4,
                       "seeding is recorded by the flag, not by the list being non-empty")

        let service = makeService()
        service.config = config
        XCTAssertEqual(service.applyCategory(threads([7]), for: 4).map(\.id), [7],
                       "the first thread in a quiet category must not be swallowed")
    }

    /// `limit=20` is a request parameter, and what a server honours is not a guarantee.
    /// A listing longer than the seen-list cap would make the page and eviction oscillate,
    /// re-announcing the tail every poll forever.
    func testAnOversizedListingIsCappedFarBelowTheSeenListCeiling() async throws {
        let rows = (1...5_000).map { ["id": $0, "title": "Thread \($0)"] }
        let session = try respond(["threads": rows])
        guard case .success(let threads, _) = try await TornAPIClient.loadJSON(from: url(), session: session, decode: ForumWatchService.decodeCategoryThreads) else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(threads.count, ForumWatchService.maximumThreadsPerListing)
        XCTAssertLessThan(ForumWatchService.maximumThreadsPerListing,
                          ForumWatchConfig.maximumSeenThreadIds,
                          "the seen list must hold several pages or eviction fights the page")
    }

    /// Directly: feed the largest listing the parser will accept, repeatedly, and assert the
    /// announcements stop instead of cycling.
    func testRepeatedFullSizeListingsStopAnnouncing() {
        let service = makeService()
        let page = Array(1...ForumWatchService.maximumThreadsPerListing)
        apply(service, page)
        for poll in 2...6 {
            XCTAssertTrue(apply(service, page).isEmpty,
                          "poll \(poll) re-announced threads it had already seen")
        }
    }

    /// The pre-`hasSeededFactionThreads` shape, from before 1.12.0.
    func testAnOlderConfigWithoutTheSeededFlagStillLoads() throws {
        let legacy: [String: Any] = [
            "factionForumAutoMonitor": true,
            "factionForumCategoryId": 4,
            "pollingIntervalSeconds": 300,
            "knownFactionThreadIds": [1, 2],
        ]
        let data = try JSONSerialization.data(withJSONObject: legacy)
        let config = try JSONDecoder().decode(ForumWatchConfig.self, from: data)

        XCTAssertTrue(config.factionForumAutoMonitor)
        XCTAssertEqual(config.factionForumCategoryId, 4)
        XCTAssertTrue(config.hasSeededFactionThreads,
                      "a config that already knows thread ids was seeded by an older build")
    }

    func testAFreshConfigIsNotSeeded() throws {
        let data = try JSONSerialization.data(withJSONObject: ["pollingIntervalSeconds": 180])
        let config = try JSONDecoder().decode(ForumWatchConfig.self, from: data)
        XCTAssertFalse(config.hasSeededFactionThreads)
        XCTAssertNil(config.seededCategoryId)
        XCTAssertTrue(config.seenFactionThreadIds.isEmpty)
    }

    func testRoundTripsThroughItsOwnEncoder() throws {
        var config = ForumWatchConfig(factionForumAutoMonitor: true,
                                      factionForumCategoryId: 4,
                                      pollingIntervalSeconds: 300)
        config.seenFactionThreadIds = [3, 2, 1]
        config.seededCategoryId = 4
        config.hasSeededFactionThreads = true

        let decoded = try JSONDecoder().decode(ForumWatchConfig.self,
                                               from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded.seenFactionThreadIds, [3, 2, 1], "order is meaningful")
        XCTAssertEqual(decoded.seededCategoryId, 4)
        XCTAssertTrue(decoded.hasSeededFactionThreads)
        XCTAssertEqual(decoded.pollingIntervalSeconds, 300)
    }

    // MARK: - Decoding

    private func respond(_ object: [String: Any], statusCode: Int = 200) throws -> MockNetworkSession {
        let session = MockNetworkSession()
        try session.setSuccessResponse(json: object)
        if statusCode != 200 {
            session.mockResponse = HTTPURLResponse(url: url(), statusCode: statusCode,
                                                   httpVersion: nil, headerFields: nil)
        }
        return session
    }

    private func url() -> URL { URL(string: "https://api.torn.com/v2/forum/4/threads")! }

    func testDecodesTheSpecShape() async throws {
        let session = try respond(["threads": [
            ["id": 16_532_308, "title": "Raid tonight", "posts": 12],
            ["id": 16_532_309, "title": "Recruitment", "posts": 3],
        ]])
        guard case .success(let threads, _) = try await TornAPIClient.loadJSON(from: url(), session: session, decode: ForumWatchService.decodeCategoryThreads) else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(threads.map(\.id), [16_532_308, 16_532_309])
        XCTAssertEqual(threads.first?.title, "Raid tonight")
    }

    func testOneUnusableRowDoesNotCostTheRestOfTheListing() async throws {
        let session = try respond(["threads": [
            ["title": "No id"],
            ["id": 5, "title": "Fine"],
            ["id": 6],
        ]])
        guard case .success(let threads, _) = try await TornAPIClient.loadJSON(from: url(), session: session, decode: ForumWatchService.decodeCategoryThreads) else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(threads.map(\.id), [5, 6])
        XCTAssertEqual(threads.last?.title, "Untitled thread",
                       "a thread with no title is still trackable")
    }

    /// Titles reach the persisted `forumWatchedThreads` blob, so they get the same cap a
    /// typed watchlist name does.
    func testTitlesAreCappedBeforeTheyCanBePersisted() async throws {
        let session = try respond(["threads": [["id": 1,
                                                "title": String(repeating: "A", count: 10_000)]]])
        guard case .success(let threads, _) = try await TornAPIClient.loadJSON(from: url(), session: session, decode: ForumWatchService.decodeCategoryThreads) else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(threads.first?.title.count, WatchlistItem.maximumNameLength)
    }

    func testAnErrorEnvelopeIsClassifiedNotTreatedAsAnEmptyCategory() async throws {
        let session = try respond(["code": 5, "error": "Too many requests"])
        guard case .apiError(let error, _) = try await TornAPIClient.loadJSON(from: url(), session: session, decode: ForumWatchService.decodeCategoryThreads) else {
            return XCTFail("expected an API error")
        }
        XCTAssertEqual(error.classification, .rateLimit)
    }

    /// Reading a missing `threads` array as "no threads" would seed an empty set and then
    /// announce the whole category on the next successful call.
    func testAMissingThreadsArrayIsMalformedNotEmpty() async throws {
        let session = try respond(["unexpected": true])
        guard case .malformed = try await TornAPIClient.loadJSON(from: url(), session: session, decode: ForumWatchService.decodeCategoryThreads) else {
            return XCTFail("expected malformed")
        }
    }

    func testNon200IsReportedAsAnHTTPError() async throws {
        let session = try respond(["threads": []], statusCode: 503)
        guard case .httpError(let statusCode, _) = try await TornAPIClient.loadJSON(from: url(), session: session, decode: ForumWatchService.decodeCategoryThreads) else {
            return XCTFail("expected an HTTP error")
        }
        XCTAssertEqual(statusCode, 503)
    }

    // MARK: - Dirty-tracked config persistence

    func testApplyCategoryWritesConfigOnlyOnChangeAndNeverWritesWatchedThreads() {
        let recording = UserDefaults.createRecordingDefaults()
        let service = ForumWatchService(defaults: recording)
        service.config.factionForumCategoryId = category
        recording.resetWriteCounts()

        // First listing seeds and writes forumWatchConfig once without touching forumWatchedThreads.
        XCTAssertTrue(apply(service, [1, 2, 3]).isEmpty)
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 1)
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchedThreads"), 0)

        // Repeated identical listings perform zero writes.
        recording.resetWriteCounts()
        for _ in 0..<20 {
            XCTAssertTrue(apply(service, [1, 2, 3]).isEmpty)
        }
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 0)
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchedThreads"), 0)

        // A genuinely new thread updates seenFactionThreadIds and writes config once.
        XCTAssertEqual(apply(service, [4, 1, 2, 3]).map(\.id), [4])
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 1)
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchedThreads"), 0)
    }

    // MARK: - Explicit category input commit

    func testCommitCategoryInputAcceptsRawIDsAndCategoryURLs() {
        let recording = UserDefaults.createRecordingDefaults()
        let service = ForumWatchService(defaults: recording)
        recording.resetWriteCounts()

        XCTAssertEqual(service.commitCategoryInput(" 46 "), .saved(46))
        XCTAssertEqual(service.config.factionForumCategoryId, 46)
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 1)

        // Re-committing an equivalent category URL performs zero additional writes.
        XCTAssertEqual(
            service.commitCategoryInput("https://www.torn.com/forums.php#/p=forums&f=46"),
            .saved(46)
        )
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 1)

        // Committing a different category URL updates the category and writes once.
        XCTAssertEqual(
            service.commitCategoryInput("https://www.torn.com/forums.php#/p=forums&f=999&b=1&a=12345"),
            .saved(999)
        )
        XCTAssertEqual(service.config.factionForumCategoryId, 999)
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 2)
    }

    func testCommitCategoryInputRejectsInvalidValuesWithoutMutatingConfig() {
        let recording = UserDefaults.createRecordingDefaults()
        let service = ForumWatchService(defaults: recording)
        service.setCategory(4)
        apply(service, [1, 2, 3], category: 4)
        recording.resetWriteCounts()

        let invalidInputs = [
            "https://www.torn.com/forums.php#/p=threads&t=12345",
            "not-a-category",
            "0",
            "-12",
            "https://www.torn.com/forums.php",
        ]

        for invalid in invalidInputs {
            XCTAssertEqual(
                service.commitCategoryInput(invalid),
                .invalid(ForumWatchService.invalidCategoryMessage),
                "Expected validation error for '\(invalid)'"
            )
            XCTAssertEqual(service.config.factionForumCategoryId, 4)
            XCTAssertEqual(Set(service.config.seenFactionThreadIds), [1, 2, 3])
            XCTAssertTrue(service.config.hasSeededFactionThreads)
            XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 0)
        }
    }

    func testCommitCategoryInputClearsActiveCategoryOnEmptyInput() {
        let recording = UserDefaults.createRecordingDefaults()
        let service = ForumWatchService(defaults: recording)
        service.setCategory(4)
        apply(service, [1, 2, 3], category: 4)
        recording.resetWriteCounts()

        XCTAssertEqual(service.commitCategoryInput("   "), .cleared)
        XCTAssertNil(service.config.factionForumCategoryId)
        XCTAssertTrue(service.config.seenFactionThreadIds.isEmpty)
        XCTAssertNil(service.config.seededCategoryId)
        XCTAssertFalse(service.config.hasSeededFactionThreads)
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 1)

        // Clearing when already empty does not write config again.
        XCTAssertEqual(service.commitCategoryInput(""), .cleared)
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 1)
    }

    func testExplicitCommitAvoidsIntermediateWritesForMultiDigitEntry() {
        let recording = UserDefaults.createRecordingDefaults()
        let service = ForumWatchService(defaults: recording)
        service.setCategory(7)
        apply(service, [10, 11], category: 7)
        recording.resetWriteCounts()

        // While typing "4" -> "46", drafts differ from stored #7 without mutating config or seen threads.
        XCTAssertTrue(service.hasUnsavedCategoryInput("4"))
        XCTAssertEqual(service.config.factionForumCategoryId, 7)
        XCTAssertEqual(Set(service.config.seenFactionThreadIds), [10, 11])
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 0)

        // Committing the finished multi-digit ID writes config and forgets seen threads once.
        XCTAssertEqual(service.commitCategoryInput("46"), .saved(46))
        XCTAssertEqual(service.config.factionForumCategoryId, 46)
        XCTAssertTrue(service.config.seenFactionThreadIds.isEmpty)
        XCTAssertFalse(service.config.hasSeededFactionThreads)
        XCTAssertEqual(recording.writeCount(forKey: "forumWatchConfig"), 1)
    }

    func testHasUnsavedCategoryInputMatchesStoredCategorySemantics() {
        let service = makeService(watching: nil)

        XCTAssertFalse(service.hasUnsavedCategoryInput(""))
        XCTAssertFalse(service.hasUnsavedCategoryInput("   "))
        XCTAssertTrue(service.hasUnsavedCategoryInput("4"))
        XCTAssertTrue(service.hasUnsavedCategoryInput("invalid"))
        XCTAssertTrue(service.hasUnsavedCategoryInput("https://www.torn.com/forums.php#/p=threads&t=12345"))

        service.setCategory(4)
        XCTAssertFalse(service.hasUnsavedCategoryInput("4"))
        XCTAssertFalse(service.hasUnsavedCategoryInput(" 4 "))
        XCTAssertFalse(service.hasUnsavedCategoryInput("https://www.torn.com/forums.php#/p=forums&f=4"))
        XCTAssertTrue(service.hasUnsavedCategoryInput(""))
        XCTAssertTrue(service.hasUnsavedCategoryInput("46"))
        XCTAssertTrue(service.hasUnsavedCategoryInput("invalid"))
    }

    // MARK: - Category check status

    func testApplyCategoryRecordsLastCheckedAndClearsError() {
        let service = makeService(watching: 4)
        let checkedAt = Date(timeIntervalSince1970: 1_700_000_123)
        service.setCategoryError("Temporary error", for: 4)
        XCTAssertEqual(service.categoryError, "Temporary error")

        _ = service.applyCategory(threads([1, 2]), for: 4, checkedAt: checkedAt)

        XCTAssertEqual(service.categoryLastChecked, checkedAt)
        XCTAssertNil(service.categoryError)
    }

    func testSetCategoryErrorPreservesLastCheckedAndIgnoresMismatchedCategory() {
        let service = makeService(watching: 4)
        let checkedAt = Date(timeIntervalSince1970: 1_700_000_456)
        _ = service.applyCategory(threads([1]), for: 4, checkedAt: checkedAt)

        service.setCategoryError("Stale category error", for: 99)
        XCTAssertNil(service.categoryError)

        service.setCategoryError("Server error (503). Please try again.", for: 4)
        XCTAssertEqual(service.categoryError, "Server error (503). Please try again.")
        XCTAssertEqual(service.categoryLastChecked, checkedAt)
    }

    func testCategoryStatusClearsOnDisableCategoryChangeClearAndAccountReset() {
        let service = makeService(watching: 4)
        service.setCategoryMonitoring(true)
        let checkedAt = Date(timeIntervalSince1970: 1_700_000_789)

        _ = service.applyCategory(threads([1]), for: 4, checkedAt: checkedAt)
        service.setCategoryError("Error", for: 4)
        service.setCategoryMonitoring(false)
        XCTAssertNil(service.categoryLastChecked)
        XCTAssertNil(service.categoryError)
        XCTAssertFalse(service.isCheckingCategory)

        service.setCategoryMonitoring(true)
        _ = service.applyCategory(threads([1]), for: 4, checkedAt: checkedAt)
        service.setCategoryError("Error", for: 4)
        service.setCategory(7)
        XCTAssertNil(service.categoryLastChecked)
        XCTAssertNil(service.categoryError)

        _ = service.applyCategory(threads([2]), for: 7, checkedAt: checkedAt)
        service.setCategoryError("Error", for: 7)
        XCTAssertEqual(service.commitCategoryInput(""), .cleared)
        XCTAssertNil(service.categoryLastChecked)
        XCTAssertNil(service.categoryError)

        service.setCategory(9)
        _ = service.applyCategory(threads([3]), for: 9, checkedAt: checkedAt)
        service.setCategoryError("Account A error", for: 9)
        service.resetForAccountChange()
        XCTAssertNil(service.categoryLastChecked)
        XCTAssertNil(service.categoryError)
        XCTAssertFalse(service.isCheckingCategory)
        XCTAssertEqual(service.config.factionForumCategoryId, 9,
                       "account reset clears transient status while keeping local preferences")
    }

    func testBeginAndEndCategoryCheckIgnoreStaleTokens() throws {
        let service = makeService(watching: 4)
        XCTAssertNil(service.beginCategoryCheck(for: 4), "inactive monitoring must not begin a check")

        service.setCategoryMonitoring(true)
        let first = try XCTUnwrap(service.beginCategoryCheck(for: 4))
        XCTAssertTrue(service.isCheckingCategory)
        XCTAssertTrue(service.isCurrentCategoryCheck(first))

        let second = try XCTUnwrap(service.beginCategoryCheck(for: 4))
        XCTAssertFalse(service.isCurrentCategoryCheck(first))
        XCTAssertTrue(service.isCurrentCategoryCheck(second))

        service.endCategoryCheck(first)
        XCTAssertTrue(service.isCheckingCategory, "an older check finishing must not clear a newer check")
        XCTAssertTrue(service.isCurrentCategoryCheck(second))

        service.endCategoryCheck(second)
        XCTAssertFalse(service.isCheckingCategory)
        XCTAssertFalse(service.isCurrentCategoryCheck(second))

        // Disable + re-enable same ID invalidates an in-flight token.
        let beforeDisable = try XCTUnwrap(service.beginCategoryCheck(for: 4))
        service.setCategoryMonitoring(false)
        service.setCategoryMonitoring(true)
        XCTAssertFalse(service.isCurrentCategoryCheck(beforeDisable))

        // Switching A -> B -> A invalidates an in-flight token for A.
        let beforeSwitch = try XCTUnwrap(service.beginCategoryCheck(for: 4))
        service.setCategory(7)
        service.setCategory(4)
        XCTAssertFalse(service.isCurrentCategoryCheck(beforeSwitch))
    }
}
