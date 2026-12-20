import XCTest
@testable import MacTorn

final class QuickLinksTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = .createMockDefaults()
    }

    override func tearDown() {
        QuickLinks.reset(in: defaults)
        defaults = nil
        super.tearDown()
    }

    // MARK: - Persistence & Reset

    func testLoadReturnsDefaultsIncludingTRIHubWhenUnset() {
        let loaded = QuickLinks.load(from: defaults)

        XCTAssertEqual(loaded, KeyboardShortcut.defaults)
        XCTAssertTrue(loaded.contains(where: { $0.name == "TRI Hub" && $0.url == "https://hub.tri.ovh" }))
    }

    func testSaveAndLoadRoundTripUsesCustomShortcutsKey() {
        let custom = [
            KeyboardShortcut(id: "racing", name: "Racing", url: TornLink.racing.absoluteString, keyEquivalent: "", modifiers: []),
            KeyboardShortcut(id: "bank", name: "Bank", url: TornLink.bank.absoluteString, keyEquivalent: "b", modifiers: ["command"]),
        ]

        QuickLinks.save(custom, to: defaults)

        XCTAssertNotNil(defaults.data(forKey: "customShortcuts"))
        XCTAssertEqual(QuickLinks.load(from: defaults), custom)
    }

    func testResetClearsStoredCustomShortcutsAndRestoresDefaults() {
        let custom = [
            KeyboardShortcut(id: "only", name: "Only", url: TornLink.bank.absoluteString, keyEquivalent: "", modifiers: []),
        ]
        QuickLinks.save(custom, to: defaults)
        XCTAssertNotNil(defaults.data(forKey: "customShortcuts"))

        QuickLinks.reset(in: defaults)

        XCTAssertNil(defaults.data(forKey: "customShortcuts"))
        XCTAssertEqual(QuickLinks.load(from: defaults), KeyboardShortcut.defaults)
    }

    // MARK: - Normalization & Validation

    func testNormalizedURLNormalizesBareTornPaths() throws {
        let cases: [(String, String)] = [
            ("racing.php", "https://www.torn.com/racing.php"),
            ("/companies.php", "https://www.torn.com/companies.php"),
            ("  page.php?sid=racing  ", "https://www.torn.com/page.php?sid=racing"),
            ("factions.php?step=your#/tab=armoury", "https://www.torn.com/factions.php?step=your#/tab=armoury"),
            ("page.php?time=12:00", "https://www.torn.com/page.php?time=12:00"),
        ]

        for (input, expected) in cases {
            let url = try QuickLinks.normalizedURL(from: input).get()
            XCTAssertEqual(url.absoluteString, expected, "Input: \(input)")
            XCTAssertTrue(BrowserManager.isWebURL(url), "Input: \(input)")
        }
    }

    func testNormalizedURLAcceptsValidHTTPAndHTTPSURLs() throws {
        let httpsURL = try QuickLinks.normalizedURL(from: "https://hub.tri.ovh").get()
        XCTAssertEqual(httpsURL.absoluteString, "https://hub.tri.ovh")
        XCTAssertTrue(BrowserManager.isWebURL(httpsURL))

        let httpURL = try QuickLinks.normalizedURL(from: "http://example.com/path").get()
        XCTAssertEqual(httpURL.absoluteString, "http://example.com/path")
        XCTAssertTrue(BrowserManager.isWebURL(httpURL))
    }

    func testNormalizedURLRejectsInvalidAndNonWebURLs() {
        let invalidInputs = [
            "",
            "   ",
            "javascript:alert(1)",
            "JAVASCRIPT:alert(1)",
            "ftp://example.com/file",
            "file:///etc/passwd",
            "data:text/html,<h1>Hi</h1>",
            "mailto:test@example.com",
            "://www.torn.com",
            "//evil.example.com/path",
            "https://",
            "http://",
            "not a valid url",
        ]

        for input in invalidInputs {
            let result = QuickLinks.normalizedURL(from: input)
            XCTAssertEqual(result, .failure(.invalidURL), "Expected rejection for: \(input)")
        }
    }

    func testDisplayURLFormatsTornAndExternalLinksCompactly() {
        XCTAssertEqual(QuickLinks.displayURL(for: "https://www.torn.com/"), "torn.com")
        XCTAssertEqual(QuickLinks.displayURL(for: "https://www.torn.com/gym.php"), "gym.php")
        XCTAssertEqual(QuickLinks.displayURL(for: "https://www.torn.com/page.php?sid=racing"), "page.php?sid=racing")
        XCTAssertEqual(QuickLinks.displayURL(for: "https://hub.tri.ovh"), "hub.tri.ovh")
        XCTAssertEqual(QuickLinks.displayURL(for: "https://hub.tri.ovh/"), "hub.tri.ovh")
    }

    // MARK: - Presets

    func testPresetsIncludeRequiredTornPagesAndPassWebURLValidation() {
        let requiredNames = [
            "Racing", "Company", "Bazaar", "Bank", "Stock Market",
            "Item Market", "Faction Armory", "Properties", "Education",
            "Casino", "TRI Hub",
        ]
        let presetNames = Set(QuickLinks.presets.map(\.name))

        for name in requiredNames {
            XCTAssertTrue(presetNames.contains(name), "Missing preset: \(name)")
        }

        for preset in QuickLinks.presets {
            guard let url = URL(string: preset.url) else {
                XCTFail("Preset \(preset.name) has invalid URL: \(preset.url)")
                continue
            }
            XCTAssertTrue(BrowserManager.isWebURL(url), "Preset \(preset.name) failed BrowserManager.isWebURL")
        }
    }

    // MARK: - Legacy Compatibility & Identity

    func testLegacyCustomShortcutsWithoutModifiersLoadViaQuickLinks() throws {
        let legacyJSON = try JSONSerialization.data(withJSONObject: [
            ["id": "home", "name": "My Home", "url": "https://www.torn.com/", "keyEquivalent": "h"],
            ["id": "custom_1", "name": "Forum", "url": "https://www.torn.com/forums.php"],
        ])
        defaults.set(legacyJSON, forKey: "customShortcuts")

        let loaded = QuickLinks.load(from: defaults)

        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[0].name, "My Home")
        XCTAssertEqual(loaded[0].keyEquivalent, "h")
        XCTAssertEqual(loaded[0].modifiers, ["command", "shift"])
        XCTAssertEqual(loaded[1].name, "Forum")
        XCTAssertEqual(loaded[1].keyEquivalent, "")
        XCTAssertEqual(loaded[1].modifiers, [])
    }

    func testTornLinksLinkUsesUniqueIDsEvenForDuplicateTitles() {
        let urlA = TornLink.bank
        let urlB = TornLink.bazaar
        let linkA = TornLinks.Link(id: "id-a", title: "Daily", url: urlA)
        let linkB = TornLinks.Link(id: "id-b", title: "Daily", url: urlB)

        XCTAssertNotEqual(linkA.id, linkB.id)

        let autoA = TornLinks.Link(title: "Daily", url: urlA)
        let autoB = TornLinks.Link(title: "Daily", url: urlB)
        XCTAssertNotEqual(autoA.id, autoB.id)
    }

    // MARK: - AppState Mutations

    @MainActor
    func testAppStateQuickLinksLifecyclePreservesHotkeysAndUpdatesLive() throws {
        let appState = AppState(session: MockNetworkSession(), defaults: defaults)
        XCTAssertEqual(appState.quickLinks, KeyboardShortcut.defaults)

        // Add custom link with bare Torn path
        let added = try appState.addQuickLink(name: "Racing", url: "racing.php").get()
        XCTAssertEqual(added.url, "https://www.torn.com/racing.php")
        XCTAssertEqual(appState.quickLinks.last, added)
        XCTAssertEqual(QuickLinks.load(from: defaults).last, added)

        // Duplicate label gets a distinct id
        let duplicate = try appState.addQuickLink(name: "Racing", url: "page.php?sid=racing").get()
        XCTAssertNotEqual(added.id, duplicate.id)
        XCTAssertEqual(appState.quickLinks.filter { $0.name == "Racing" }.count, 2)

        // Invalid URL is rejected without mutating state
        let countBefore = appState.quickLinks.count
        XCTAssertEqual(appState.addQuickLink(name: "Bad", url: "javascript:alert(1)"), .failure(.invalidURL))
        XCTAssertEqual(appState.quickLinks.count, countBefore)

        // Editing an existing link preserves its legacy keyEquivalent and modifiers
        let updatedHome = try appState.updateQuickLink(id: "home", name: "Torn Home", url: "index.php").get()
        XCTAssertEqual(updatedHome.name, "Torn Home")
        XCTAssertEqual(updatedHome.url, "https://www.torn.com/index.php")
        XCTAssertEqual(updatedHome.keyEquivalent, "h")
        XCTAssertEqual(updatedHome.modifiers, ["command", "shift"])

        // Reorder up and down
        appState.moveQuickLinkDown(id: "home")
        XCTAssertEqual(appState.quickLinks[1].id, "home")
        appState.moveQuickLinkUp(id: "home")
        XCTAssertEqual(appState.quickLinks[0].id, "home")

        // Remove link
        appState.removeQuickLink(id: duplicate.id)
        XCTAssertFalse(appState.quickLinks.contains(where: { $0.id == duplicate.id }))

        // Reset restores defaults and clears customShortcuts key from UserDefaults
        appState.resetQuickLinks()
        XCTAssertEqual(appState.quickLinks, KeyboardShortcut.defaults)
        XCTAssertNil(defaults.data(forKey: "customShortcuts"))
    }

    // MARK: - Preset Deduplication & Canonical URL Matching

    func testCanonicalURLKeyNormalizesCaseAndRootTrailingSlash() {
        XCTAssertEqual(
            QuickLinks.canonicalURLKey(for: "https://hub.tri.ovh"),
            QuickLinks.canonicalURLKey(for: "https://hub.tri.ovh/")
        )
        XCTAssertEqual(
            QuickLinks.canonicalURLKey(for: "HTTPS://HUB.TRI.OVH/"),
            QuickLinks.canonicalURLKey(for: "https://hub.tri.ovh")
        )
        XCTAssertEqual(
            QuickLinks.canonicalURLKey(for: "bank.php"),
            QuickLinks.canonicalURLKey(for: "https://www.torn.com/bank.php")
        )
        XCTAssertNil(QuickLinks.canonicalURLKey(for: "javascript:alert(1)"))
    }

    @MainActor
    func testAddQuickLinkPresetDetectsNormalizedDuplicatesAndDoesNotAppendCopies() throws {
        let appState = AppState(session: MockNetworkSession(), defaults: defaults)
        let triHubPreset = try XCTUnwrap(QuickLinks.presets.first(where: { $0.id == "tri_hub" }))
        let bankPreset = try XCTUnwrap(QuickLinks.presets.first(where: { $0.id == "bank" }))

        // TRI Hub is already in KeyboardShortcut.defaults
        XCTAssertTrue(appState.isQuickLinkPresetAdded(triHubPreset))
        let countBefore = appState.quickLinks.count
        XCTAssertNil(appState.addQuickLinkPreset(triHubPreset))
        XCTAssertEqual(appState.quickLinks.count, countBefore)

        // Adding a custom link with a bare Torn path matches the corresponding preset
        XCTAssertFalse(appState.isQuickLinkPresetAdded(bankPreset))
        _ = try appState.addQuickLink(name: "My Bank", url: "bank.php").get()
        XCTAssertTrue(appState.isQuickLinkPresetAdded(bankPreset))
        let countAfterCustom = appState.quickLinks.count
        XCTAssertNil(appState.addQuickLinkPreset(bankPreset))
        XCTAssertEqual(appState.quickLinks.count, countAfterCustom)

        // Removing the custom link allows adding the preset again
        let bankLink = try XCTUnwrap(appState.quickLinks.first(where: { $0.name == "My Bank" }))
        appState.removeQuickLink(id: bankLink.id)
        XCTAssertFalse(appState.isQuickLinkPresetAdded(bankPreset))
        let addedPreset = appState.addQuickLinkPreset(bankPreset)
        XCTAssertNotNil(addedPreset)
        XCTAssertTrue(appState.isQuickLinkPresetAdded(bankPreset))
    }

    // MARK: - Deferred Custom Form Validation

    func testCustomFormValidationDefersMissingURLUntilSubmitOrURLBlur() {
        // Untouched form
        XCTAssertNil(QuickLinks.customFormValidationError(
            name: "",
            url: "",
            attemptedSubmit: false,
            hasFinishedEditingURL: false
        ))

        // Typing a single character in Label while URL is untouched shows no error
        XCTAssertNil(QuickLinks.customFormValidationError(
            name: "B",
            url: "",
            attemptedSubmit: false,
            hasFinishedEditingURL: false
        ))

        // Finishing URL editing with Label filled and URL still empty surfaces invalidURL
        XCTAssertEqual(
            QuickLinks.customFormValidationError(
                name: "Bank",
                url: "",
                attemptedSubmit: false,
                hasFinishedEditingURL: true
            ),
            .invalidURL
        )

        // Submitting with empty Label and empty URL surfaces emptyName
        XCTAssertEqual(
            QuickLinks.customFormValidationError(
                name: "",
                url: "",
                attemptedSubmit: true,
                hasFinishedEditingURL: false
            ),
            .emptyName
        )

        // Submitting with Label filled and empty URL surfaces invalidURL
        XCTAssertEqual(
            QuickLinks.customFormValidationError(
                name: "Bank",
                url: "",
                attemptedSubmit: true,
                hasFinishedEditingURL: false
            ),
            .invalidURL
        )

        // Typing partial web URLs such as https: or https:// shows no error before blur or submit
        XCTAssertNil(QuickLinks.customFormValidationError(
            name: "Bank",
            url: "https:",
            attemptedSubmit: false,
            hasFinishedEditingURL: false
        ))
        XCTAssertNil(QuickLinks.customFormValidationError(
            name: "Bank",
            url: "https://",
            attemptedSubmit: false,
            hasFinishedEditingURL: false
        ))

        // Malformed schemes defer validation until URL blur or submit attempt
        XCTAssertNil(QuickLinks.customFormValidationError(
            name: "Bank",
            url: "javascript:alert(1)",
            attemptedSubmit: false,
            hasFinishedEditingURL: false
        ))
        XCTAssertEqual(
            QuickLinks.customFormValidationError(
                name: "Bank",
                url: "javascript:alert(1)",
                attemptedSubmit: false,
                hasFinishedEditingURL: true
            ),
            .invalidURL
        )
        XCTAssertEqual(
            QuickLinks.customFormValidationError(
                name: "Bank",
                url: "javascript:alert(1)",
                attemptedSubmit: true,
                hasFinishedEditingURL: false
            ),
            .invalidURL
        )
        XCTAssertEqual(
            QuickLinks.customFormValidationError(
                name: "Bank",
                url: "https://",
                attemptedSubmit: false,
                hasFinishedEditingURL: true
            ),
            .invalidURL
        )

        // Fixing URL clears the error immediately
        XCTAssertNil(QuickLinks.customFormValidationError(
            name: "Bank",
            url: "bank.php",
            attemptedSubmit: true,
            hasFinishedEditingURL: true
        ))
        XCTAssertNil(QuickLinks.customFormValidationError(
            name: "Bank",
            url: "https://www.torn.com/bank.php",
            attemptedSubmit: false,
            hasFinishedEditingURL: true
        ))

        // Valid URL with empty Label shows emptyName only after submit attempt
        XCTAssertNil(QuickLinks.customFormValidationError(
            name: "",
            url: "bank.php",
            attemptedSubmit: false,
            hasFinishedEditingURL: true
        ))
        XCTAssertEqual(
            QuickLinks.customFormValidationError(
                name: "",
                url: "bank.php",
                attemptedSubmit: true,
                hasFinishedEditingURL: true
            ),
            .emptyName
        )
    }

    // MARK: - Undo Restore Helpers

    @MainActor
    func testRestoreQuickLinkReinsertsAtOriginalIndexAndPersists() throws {
        let appState = AppState(session: MockNetworkSession(), defaults: defaults)
        let originalLinks = appState.quickLinks
        let targetIndex = 2
        let removed = originalLinks[targetIndex]

        appState.removeQuickLink(id: removed.id)
        XCTAssertEqual(appState.quickLinks.count, originalLinks.count - 1)
        XCTAssertFalse(appState.quickLinks.contains(where: { $0.id == removed.id }))

        appState.restoreQuickLink(removed, at: targetIndex)
        XCTAssertEqual(appState.quickLinks, originalLinks)
        XCTAssertEqual(QuickLinks.load(from: defaults), originalLinks)
    }

    @MainActor
    func testRestoreQuickLinksRestoresFullCustomListAfterReset() throws {
        let appState = AppState(session: MockNetworkSession(), defaults: defaults)
        let added = try appState.addQuickLink(name: "Bank", url: "bank.php").get()
        appState.removeQuickLink(id: "gym")
        let customSnapshot = appState.quickLinks
        XCTAssertTrue(customSnapshot.contains(added))

        appState.resetQuickLinks()
        XCTAssertEqual(appState.quickLinks, KeyboardShortcut.defaults)

        appState.restoreQuickLinks(customSnapshot)
        XCTAssertEqual(appState.quickLinks, customSnapshot)
        XCTAssertEqual(QuickLinks.load(from: defaults), customSnapshot)
    }
}
