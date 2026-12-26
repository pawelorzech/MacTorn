import Foundation
import Observation

/// Owns the cached Command Palette catalog, filtered results, grouped sections, and
/// ID-based selection state on the main actor so pointer hover and arrow-key navigation
/// never rebuild the catalog or re-run search and grouping.
@MainActor
@Observable
final class CommandPaletteViewModel {
    struct SelectionAnnouncementPayload: Equatable, Sendable {
        let item: CommandPaletteItem
        let index: Int
        let total: Int
    }

    struct ExpiredSelectionFeedback: Equatable, Sendable {
        let expiredTitle: String?
        let remainingCount: Int
    }

    enum ActivationResult: Equatable, Sendable {
        case execute(CommandPaletteItem)
        case expired(ExpiredSelectionFeedback)
        case noop
    }

    @ObservationIgnored private let engine: CommandPaletteEngine
    @ObservationIgnored private var lastInput: CommandPaletteInput?
    @ObservationIgnored private(set) var cachedCatalog: [CommandPaletteItem] = []

    /// Diagnostic counters used by unit tests to verify caching invariants.
    @ObservationIgnored private(set) var catalogBuildCount: Int = 0
    @ObservationIgnored private(set) var searchCount: Int = 0
    @ObservationIgnored private(set) var groupCount: Int = 0

    private(set) var query: String = ""
    private(set) var selection = CommandPaletteSelectionState()
    private(set) var groupedResults: [CommandPaletteGroup] = []
    var statusNotice: String?

    var displayedResults: [CommandPaletteItem] {
        selection.displayedItems
    }

    var activeID: String? {
        selection.hasSynced ? selection.selectedID : selection.displayedItems.first?.id
    }

    init(engine: CommandPaletteEngine = CommandPaletteEngine()) {
        self.engine = engine
    }

    /// Initializes the palette when it appears: builds the catalog if needed,
    /// runs a single search and grouping pass, and resets selection to the first item.
    func syncOnAppear(input: CommandPaletteInput) {
        statusNotice = nil
        rebuildCatalogIfNeeded(for: input)
        let results = runSearch()
        selection.reset(with: results)
        groupedResults = runGrouped(results)
    }

    /// Refreshes the cached catalog and reconciles displayed results when live app state
    /// changes while the palette is open. Skips all work when `input` is unchanged.
    @discardableResult
    func updateInput(_ input: CommandPaletteInput) -> ExpiredSelectionFeedback? {
        guard lastInput != input else { return nil }
        lastInput = input
        cachedCatalog = engine.items(from: input)
        catalogBuildCount += 1

        let results = runSearch()
        let didExpireSelection = selection.reconcile(with: results)
        groupedResults = runGrouped(results)

        guard didExpireSelection else { return nil }
        return ExpiredSelectionFeedback(
            expiredTitle: selection.expiredItemTitle,
            remainingCount: results.count
        )
    }

    /// Updates the search query and runs exactly one search and one grouping pass
    /// against the cached catalog. Returns the new result count when the query changed.
    @discardableResult
    func updateQuery(_ newQuery: String) -> Int? {
        guard newQuery != query else { return nil }
        query = newQuery
        statusNotice = nil
        let results = runSearch()
        selection.reset(with: results)
        groupedResults = runGrouped(results)
        return results.count
    }

    /// Clears the active search query and resets selection.
    @discardableResult
    func clearSearch() -> Int? {
        statusNotice = nil
        if let count = updateQuery("") {
            return count
        }
        return nil
    }

    /// Moves keyboard selection within the already-computed `displayedResults` without
    /// rebuilding the catalog or re-running search/grouping.
    @discardableResult
    func moveSelection(by delta: Int) -> SelectionAnnouncementPayload? {
        let previousID = selection.selectedID
        selection.moveSelection(by: delta)
        statusNotice = nil
        guard let newID = selection.selectedID,
              newID != previousID,
              let index = selection.displayedItems.firstIndex(where: { $0.id == newID }) else {
            return nil
        }
        return SelectionAnnouncementPayload(
            item: selection.displayedItems[index],
            index: index,
            total: selection.displayedItems.count
        )
    }

    /// Synchronously validates keyboard or pointer activation against the latest live input
    /// so pressing Return or clicking a row never activates a stale or expired item.
    func resolveForActivation(
        targetID: String?,
        freshInput: CommandPaletteInput
    ) -> ActivationResult {
        let inputChanged = rebuildCatalogIfNeeded(for: freshInput)
        let liveResults: [CommandPaletteItem]
        if inputChanged || !selection.hasSynced {
            liveResults = runSearch()
        } else {
            liveResults = selection.displayedItems
        }

        let hadTarget = targetID != nil || selection.selectedID != nil
        let resolved: CommandPaletteItem?
        if let targetID {
            resolved = selection.resolveForActivation(id: targetID, in: liveResults)
        } else {
            resolved = selection.resolveSelectedForActivation(in: liveResults)
        }

        guard let item = resolved else {
            if inputChanged || groupedResults.isEmpty != liveResults.isEmpty {
                groupedResults = runGrouped(liveResults)
            }
            if hadTarget || selection.expiredItemTitle != nil {
                return .expired(
                    ExpiredSelectionFeedback(
                        expiredTitle: selection.expiredItemTitle,
                        remainingCount: liveResults.count
                    )
                )
            }
            return .noop
        }

        statusNotice = nil
        return .execute(item)
    }

    // MARK: - Private Helpers

    @discardableResult
    private func rebuildCatalogIfNeeded(for input: CommandPaletteInput) -> Bool {
        guard lastInput != input else { return false }
        lastInput = input
        cachedCatalog = engine.items(from: input)
        catalogBuildCount += 1
        return true
    }

    private func runSearch() -> [CommandPaletteItem] {
        searchCount += 1
        return engine.search(query: query, in: cachedCatalog)
    }

    private func runGrouped(_ items: [CommandPaletteItem]) -> [CommandPaletteGroup] {
        groupCount += 1
        return engine.grouped(items)
    }
}
