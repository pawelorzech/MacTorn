import SwiftUI

extension StockProfitLoss {
    var boardTone: Board.Tone? {
        switch direction {
        case .gain: return .ready
        case .loss: return .alert
        case .flat: return nil
        }
    }
}

/// Compact badge showing active buy-below / sell-above targets on a stock row.
struct StockAlertBadge: View {
    let summary: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "bell.fill")
                .font(.system(size: 9, weight: .semibold))
            Text(summary)
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(Board.accent)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.small)
                .strokeBorder(Board.outline, lineWidth: 1)
        }
        .accessibilityLabel("Price alert \(summary)")
    }
}

/// The destructive stock price alert actions that can be undone via `PendingUndoBanner`.
enum PendingStockAlertUndo: Equatable {
    case targetsCleared(label: String, previousRule: StockPriceAlertRule)
    case watchRemoved(label: String, previousRule: StockPriceAlertRule)

    var message: String {
        switch self {
        case .targetsCleared(let label, _):
            return "\(label) price alerts cleared"
        case .watchRemoved(let label, _):
            return "\(label) removed from watched stocks"
        }
    }

    var scheduleAnnouncement: String {
        "\(message). Undo available."
    }

    var restoreAnnouncement: String {
        switch self {
        case .targetsCleared(let label, _):
            return "\(label) price alerts restored."
        case .watchRemoved(let label, _):
            return "\(label) restored to watched stocks."
        }
    }

    var previousRule: StockPriceAlertRule {
        switch self {
        case .targetsCleared(_, let rule), .watchRemoved(_, let rule):
            return rule
        }
    }

    var stockId: Int {
        previousRule.stockId
    }

    var undoExpectation: StockPriceAlertUndoExpectation {
        switch self {
        case .targetsCleared(_, let rule):
            return rule.isWatched ? .watchedWithoutTargets : .removed
        case .watchRemoved:
            return .removed
        }
    }
}

extension UndoController where Pending == PendingStockAlertUndo {
    /// Dismisses a pending undo banner when the same stock is edited or re-added,
    /// preventing a stale Undo from overwriting the newer alert rule.
    func invalidate(forStockId stockId: Int) {
        guard pending?.stockId == stockId else { return }
        reset()
    }
}

/// Row of percentage preset chips (`-5%`, `-10%`, `-15%` or `+5%`, `+10%`, `+15%`) that
/// populate a target price field from the live share price.
private struct StockTargetPresetRow: View {
    let currentPrice: Double
    let deltas: [Int]
    let onSelect: (Double) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(deltas, id: \.self) { delta in
                if let preset = StockTargetPriceInput.presetPrice(from: currentPrice, percentDelta: delta) {
                    let sign = delta > 0 ? "+" : ""
                    let directionWord = delta > 0 ? "above" : "below"
                    let fieldWord = delta > 0 ? "sell above" : "buy below"
                    Button("\(sign)\(delta)%") {
                        onSelect(preset)
                    }
                    .buttonStyle(.boardFill)
                    .accessibilityLabel(
                        "Set \(fieldWord) target to \(abs(delta)) percent \(directionWord) current price, \(TornFormatter.formatStockPrice(preset))"
                    )
                }
            }
        }
    }
}

/// Recessed inline editor for configuring buy-below and sell-above price targets on a stock row.
struct StockPriceAlertEditor: View {
    let stockId: Int
    let rule: StockPriceAlertRule?
    var currentPrice: Double? = nil
    var showsRemoveWatch: Bool = false
    let onSave: (Double?, Double?) -> Void
    let onClear: () -> Void
    var onRemoveWatch: (() -> Void)? = nil

    @State private var buyBelowText: String
    @State private var sellAboveText: String
    @State private var validationError: String?

    init(
        stockId: Int,
        rule: StockPriceAlertRule?,
        currentPrice: Double? = nil,
        showsRemoveWatch: Bool = false,
        onSave: @escaping (Double?, Double?) -> Void,
        onClear: @escaping () -> Void,
        onRemoveWatch: (() -> Void)? = nil
    ) {
        self.stockId = stockId
        self.rule = rule
        self.currentPrice = currentPrice
        self.showsRemoveWatch = showsRemoveWatch
        self.onSave = onSave
        self.onClear = onClear
        self.onRemoveWatch = onRemoveWatch
        _buyBelowText = State(initialValue: StockTargetPriceInput.formatForEditor(rule?.priceFalls))
        _sellAboveText = State(initialValue: StockTargetPriceInput.formatForEditor(rule?.priceReaches))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Board.Space.s) {
            HStack(alignment: .top, spacing: Board.Space.s) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Buy below ($)")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                    if let price = currentPrice, price.isFinite, price > 0 {
                        StockTargetPresetRow(currentPrice: price, deltas: [-5, -10, -15]) { preset in
                            buyBelowText = StockTargetPriceInput.formatForEditor(preset)
                            validationError = nil
                        }
                    }
                    TextField("e.g. 690.00", text: $buyBelowText)
                        .textFieldStyle(.board)
                        .monospacedDigit()
                        .accessibilityLabel("Buy below price in dollars")
                        .onChange(of: buyBelowText) { _, _ in
                            validationError = nil
                        }
                        .onSubmit {
                            save()
                        }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Sell above ($)")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                    if let price = currentPrice, price.isFinite, price > 0 {
                        StockTargetPresetRow(currentPrice: price, deltas: [5, 10, 15]) { preset in
                            sellAboveText = StockTargetPriceInput.formatForEditor(preset)
                            validationError = nil
                        }
                    }
                    TextField("e.g. 750.00", text: $sellAboveText)
                        .textFieldStyle(.board)
                        .monospacedDigit()
                        .accessibilityLabel("Sell above price in dollars")
                        .onChange(of: sellAboveText) { _, _ in
                            validationError = nil
                        }
                        .onSubmit {
                            save()
                        }
                }
            }

            if let validationError {
                BoardNotice(tone: .alert, message: validationError)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Validation error: \(validationError)")
            }

            HStack(spacing: Board.Space.m) {
                Button("Save alert") {
                    save()
                }
                .buttonStyle(.boardPrimary)

                Button("Clear") {
                    buyBelowText = ""
                    sellAboveText = ""
                    validationError = nil
                    onClear()
                }
                .buttonStyle(.boardInline)
                .disabled(rule?.hasAnyTarget != true)

                Spacer(minLength: 0)

                if showsRemoveWatch, let onRemoveWatch {
                    Button("Remove") {
                        onRemoveWatch()
                    }
                    .buttonStyle(.boardInline)
                    .accessibilityLabel("Remove watched stock")
                }
            }
        }
        .padding(.horizontal, Board.Space.s)
        .padding(.vertical, Board.Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Board.well)
        .overlay(alignment: .top) {
            Board.hairline.frame(height: 1)
        }
        .overlay(alignment: .bottom) {
            Board.hairline.frame(height: 1)
        }
    }

    private func save() {
        switch StockTargetPriceInput.validatePair(
            buyBelow: buyBelowText,
            sellAbove: sellAboveText,
            requireAtLeastOne: true
        ) {
        case .success(let pair):
            validationError = nil
            onSave(pair.priceFalls, pair.priceReaches)
        case .failure(let error):
            // Keep typed input intact so the player can correct typos without retyping.
            validationError = error.message
        }
    }
}

/// "What are my shares worth": portfolio P/L and holdings; with the Stocks module on, inline
/// price targets and watched unowned stocks.
struct StocksView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var expandedStockId: Int?
    @State private var showAddWatch = false
    @State private var watchSearchQuery = ""
    @State private var selectedWatchStock: StockPickerEntry?
    @State private var watchBuyBelowText = ""
    @State private var watchSellAboveText = ""
    @State private var watchAddError: String?
    @State private var undo = UndoController<PendingStockAlertUndo>()

    var body: some View {
        BoardPage(showsBanner: appState.companion.enabled.contains(.stocks) && undo.pending != nil) {
            ModuleStateView(
                state: appState.presentationState(for: .stocks, hasContent: !appState.player.stocksData.isEmpty),
                onRetry: appState.refreshNow
            )

            // With the stocks module on, the bonus panel replaces the plain holdings list.
            if !appState.companion.enabled.contains(.stocks) {
                holdings
            }

            StockBonusPanel(undo: undo)

            if appState.companion.enabled.contains(.stocks) {
                watchedStocksSection
            } else {
                BoardSection("Price alerts") {
                    BoardEmptyState(
                        title: "Price alerts are off",
                        detail: "Turn on Stocks to watch unowned stocks and set buy-below or sell-above price targets."
                    ) {
                        Button("Turn on Stocks") {
                            appState.companion.setEnabled(.stocks, true)
                            appState.companion.start()
                        }
                        .buttonStyle(.boardPrimary)
                        .accessibilityLabel("Turn on Stocks module")
                    }
                }
            }

            BoardSection("Open in Torn") {
                TornLinks(links: [TornLinks.Link(title: "Stock market", url: TornLink.stocks)], columns: 2)
                    .padding(.top, Board.Space.s)
            }
        } banner: {
            if appState.companion.enabled.contains(.stocks) {
                PendingUndoBanner(controller: undo, message: \.message) {
                    undoPending()
                }
            }
        }
        .accessibilityIdentifier("account.stocks")
        .onDisappear {
            undo.reset()
        }
    }

    // MARK: - Holdings (Basic Mode)

    @ViewBuilder
    private var holdings: some View {
        if appState.player.stocksData.isEmpty {
            BoardSection("Stocks") {
                BoardEmptyState(
                    title: "No stocks found",
                    detail: "Shares you buy on the Torn stock market appear here after the next refresh."
                )
            }
        } else {
            BoardSection("Portfolio") {
                ValueRow(label: "Market value", value: TornFormatter.formatMoney(totalMarketValue))
                if totalCostBasis == nil || (totalCostBasis ?? 0) > 0 {
                    ValueRow(label: "Cost basis", value: TornFormatter.formatMoney(totalCostBasis))
                }
                if let totalProfitLoss {
                    ValueRow(
                        label: "Unrealized P/L",
                        value: totalProfitLoss.formatted,
                        tone: totalProfitLoss.boardTone
                    )
                }
            }

            let stocks = appState.player.stocksData
            BoardSection("Holdings", note: stocks.count == 1 ? "1 stock" : "\(stocks.count) stocks") {
                ForEach(stocks) { stock in
                    holdingRow(stock)
                }
            }
        }
    }

    private func holdingRow(_ stock: StockHolding) -> some View {
        let metadata = appState.stocksMetadata[stock.stockId]
        let sharePrice = metadata?.currentPrice
        let marketValue = stock.marketValue(using: appState.stocksMetadata)
        let value = TornFormatter.formatMoney(marketValue)
        let profitLoss = StockProfitLoss.compute(marketValue: marketValue, costBasis: stock.totalCostBasis)
        let shares = "\(TornFormatter.formatNumber(stock.totalShares)) \(stock.totalShares == 1 ? "share" : "shares")"
        let detailLine: String = {
            if let sharePrice, sharePrice > 0 {
                return "\(shares) · \(TornFormatter.formatStockPrice(sharePrice))/sh"
            }
            return shares
        }()

        return BoardRow {
            HStack(alignment: .top, spacing: Board.Space.m) {
                VStack(alignment: .leading, spacing: 2) {
                    if let metadata {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(metadata.acronym)
                                .font(.boardStrong)
                                .foregroundStyle(Board.ink)
                            Text(metadata.name)
                                .font(.boardCaption)
                                .foregroundStyle(Board.inkSecondary)
                                .lineLimit(1)
                        }
                    } else {
                        Text("Stock details unavailable")
                            .font(.boardStrong)
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                    }
                    Text(detailLine)
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .monospacedDigit()
                }

                Spacer(minLength: Board.Space.s)

                VStack(alignment: .trailing, spacing: 2) {
                    Text(value)
                        .font(.figureValue)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                    if let profitLoss {
                        Text(profitLoss.formatted)
                            .font(.boardDetail)
                            .monospacedDigit()
                            .foregroundStyle(profitLoss.boardTone?.ink ?? Board.inkSecondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(holdingAccessibilityLabel(
            name: metadata?.name ?? "Stock details unavailable",
            shares: shares,
            value: value,
            profitLoss: profitLoss
        ))
    }

    // MARK: - Watched Stocks (Unowned)

    private var ownedStockIDs: Set<Int> {
        Set(appState.companion.stocks.map(\.id))
    }

    private var watchedRules: [StockPriceAlertRule] {
        appState.companion.watchedStockRules(excluding: ownedStockIDs)
    }

    private var watchedStocksSection: some View {
        BoardSection(title: "Watched stocks", trailing: {
            IconButton(
                systemImage: showAddWatch ? "minus" : "plus",
                label: showAddWatch ? "Close add watched stock" : "Add watched stock"
            ) {
                withAnimation(reduceMotion ? nil : .default) {
                    showAddWatch.toggle()
                    if !showAddWatch {
                        selectedWatchStock = nil
                        watchBuyBelowText = ""
                        watchSellAboveText = ""
                        watchAddError = nil
                    }
                }
            }
        }) {
            if showAddWatch {
                addWatchedStockPanel
            }

            if watchedRules.isEmpty && !showAddWatch {
                BoardEmptyState(
                    title: "No watched stocks",
                    detail: "Use the plus button to watch an unowned stock and set buy-below or sell-above targets."
                )
            } else {
                ForEach(watchedRules) { rule in
                    watchedStockRow(rule)
                }
            }
        }
    }

    private var addWatchedStockPanel: some View {
        VStack(alignment: .leading, spacing: Board.Space.s) {
            if let selected = selectedWatchStock {
                let livePrice = appState.companion.stockReferenceByID[selected.id]?.market.price
                    ?? appState.stocksMetadata[selected.id]?.currentPrice
                    ?? selected.price

                HStack(alignment: .center, spacing: Board.Space.s) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(selected.acronym)
                                .font(.boardStrong)
                                .foregroundStyle(Board.ink)
                            Text(selected.name)
                                .font(.boardCaption)
                                .foregroundStyle(Board.inkSecondary)
                                .lineLimit(1)
                        }
                        Text("\(TornFormatter.formatStockPrice(livePrice))/sh")
                            .font(.boardDetail)
                            .monospacedDigit()
                            .foregroundStyle(Board.inkSecondary)
                    }

                    Spacer(minLength: Board.Space.s)

                    Button("Change") {
                        withAnimation(reduceMotion ? nil : .default) {
                            selectedWatchStock = nil
                            watchBuyBelowText = ""
                            watchSellAboveText = ""
                            watchAddError = nil
                        }
                    }
                    .buttonStyle(.boardInline)
                    .accessibilityLabel("Change selected stock")
                }

                HStack(alignment: .top, spacing: Board.Space.s) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Buy below ($)")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                        if livePrice.isFinite, livePrice > 0 {
                            StockTargetPresetRow(currentPrice: livePrice, deltas: [-5, -10, -15]) { preset in
                                watchBuyBelowText = StockTargetPriceInput.formatForEditor(preset)
                                watchAddError = nil
                            }
                        }
                        TextField("Optional", text: $watchBuyBelowText)
                            .textFieldStyle(.board)
                            .monospacedDigit()
                            .accessibilityLabel("Optional buy below target price")
                            .onChange(of: watchBuyBelowText) { _, _ in
                                watchAddError = nil
                            }
                            .onSubmit {
                                addWatchedStock(selected)
                            }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Sell above ($)")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                        if livePrice.isFinite, livePrice > 0 {
                            StockTargetPresetRow(currentPrice: livePrice, deltas: [5, 10, 15]) { preset in
                                watchSellAboveText = StockTargetPriceInput.formatForEditor(preset)
                                watchAddError = nil
                            }
                        }
                        TextField("Optional", text: $watchSellAboveText)
                            .textFieldStyle(.board)
                            .monospacedDigit()
                            .accessibilityLabel("Optional sell above target price")
                            .onChange(of: watchSellAboveText) { _, _ in
                                watchAddError = nil
                            }
                            .onSubmit {
                                addWatchedStock(selected)
                            }
                    }
                }

                if let watchAddError {
                    BoardNotice(tone: .alert, message: watchAddError)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Watch stock error: \(watchAddError)")
                }

                Button("Watch stock") {
                    addWatchedStock(selected)
                }
                .buttonStyle(.boardPrimary)
            } else {
                TextField("Search acronym or name", text: $watchSearchQuery)
                    .textFieldStyle(.board)
                    .accessibilityLabel("Search Torn stocks by acronym or name")
                    .onChange(of: watchSearchQuery) { _, _ in
                        watchAddError = nil
                    }

                if let watchAddError {
                    BoardNotice(tone: .alert, message: watchAddError)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Watch stock error: \(watchAddError)")
                }

                let candidates = pickerCandidates
                if !candidates.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(candidates) { entry in
                            Button {
                                withAnimation(reduceMotion ? nil : .default) {
                                    selectedWatchStock = entry
                                    watchBuyBelowText = ""
                                    watchSellAboveText = ""
                                    watchAddError = nil
                                }
                            } label: {
                                BoardRow(verticalPadding: 6) {
                                    HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                                        Text(entry.acronym)
                                            .font(.boardStrong)
                                            .foregroundStyle(Board.ink)
                                        Text(entry.name)
                                            .font(.boardCaption)
                                            .foregroundStyle(Board.inkSecondary)
                                            .lineLimit(1)
                                        Spacer(minLength: Board.Space.s)
                                        Text("\(TornFormatter.formatStockPrice(entry.price))/sh")
                                            .font(.boardDetail)
                                            .monospacedDigit()
                                            .foregroundStyle(Board.ink)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Select \(entry.acronym) \(entry.name) at \(TornFormatter.formatStockPrice(entry.price)) per share")
                        }
                    }
                } else if !hasStockCatalog {
                    Text("Stock catalog will appear after the next refresh.")
                        .font(.boardCaption)
                        .foregroundStyle(Board.inkSecondary)
                        .padding(.vertical, Board.Space.xs)
                } else {
                    let trimmed = watchSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                    Text(trimmed.isEmpty
                         ? "All available stocks are already owned or watched."
                         : "No stock matches \u{201C}\(trimmed)\u{201D}.")
                        .font(.boardCaption)
                        .foregroundStyle(Board.inkSecondary)
                        .padding(.vertical, Board.Space.xs)
                }
            }
        }
        .padding(.top, Board.Space.s)
        .padding(.bottom, Board.Space.m)
        .overlay(alignment: .bottom) {
            Board.hairline.frame(height: 1)
        }
    }

    private func watchedStockRow(_ rule: StockPriceAlertRule) -> some View {
        let reference = appState.companion.stockReferenceByID[rule.stockId]
        let metadata = appState.stocksMetadata[rule.stockId]
        let acronym = reference?.acronym ?? metadata?.acronym ?? rule.acronym ?? "Stock #\(rule.stockId)"
        let name = reference?.name ?? metadata?.name ?? rule.name ?? ""
        let livePrice = reference?.market.price ?? metadata?.currentPrice
        let priceText = livePrice.map { "\(TornFormatter.formatStockPrice($0))/sh" } ?? "Unavailable"
        let isExpanded = expandedStockId == rule.stockId

        return VStack(spacing: 0) {
            Button {
                toggleExpanded(rule.stockId)
            } label: {
                BoardRow {
                    HStack(alignment: .center, spacing: Board.Space.m) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(acronym)
                                    .font(.boardStrong)
                                    .foregroundStyle(Board.ink)
                                if !name.isEmpty {
                                    Text(name)
                                        .font(.boardCaption)
                                        .foregroundStyle(Board.inkSecondary)
                                        .lineLimit(1)
                                }
                            }
                            Text(rule.watchedDetailSummary)
                                .font(.boardDetail)
                                .foregroundStyle(Board.inkSecondary)
                                .monospacedDigit()
                        }

                        Spacer(minLength: Board.Space.s)

                        Text(priceText)
                            .font(.figureValue)
                            .foregroundStyle(Board.ink)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(acronym) \(name), \(rule.watchedDetailSummary), current price \(priceText)")
            .accessibilityHint(isExpanded ? "Collapse price alert editor" : "Expand to edit price alerts or remove")

            if isExpanded {
                StockPriceAlertEditor(
                    stockId: rule.stockId,
                    rule: rule,
                    currentPrice: livePrice,
                    showsRemoveWatch: true,
                    onSave: { falls, reaches in
                        undo.invalidate(forStockId: rule.stockId)
                        appState.companion.setStockPriceAlert(
                            stockId: rule.stockId,
                            acronym: acronym,
                            name: name,
                            priceFalls: falls,
                            priceReaches: reaches,
                            isWatched: true
                        )
                        toggleExpanded(rule.stockId)
                    },
                    onClear: {
                        clearWatchedTargetsWithUndo(rule, label: acronym)
                        toggleExpanded(rule.stockId)
                    },
                    onRemoveWatch: {
                        removeWatchedStockWithUndo(rule, label: acronym)
                        expandedStockId = nil
                    }
                )
            }
        }
    }

    // MARK: - Picker Helpers

    private struct StockPickerEntry: Identifiable {
        let id: Int
        let acronym: String
        let name: String
        let price: Double
    }

    private var hasStockCatalog: Bool {
        !appState.companion.stockReferences.isEmpty || !appState.stocksMetadata.isEmpty
    }

    private var pickerCandidates: [StockPickerEntry] {
        let excluded = ownedStockIDs.union(watchedRules.map(\.stockId))
        if !appState.companion.stockReferences.isEmpty {
            return appState.companion
                .searchStockReferences(query: watchSearchQuery, excluding: excluded, limit: 6)
                .map { StockPickerEntry(id: $0.id, acronym: $0.acronym, name: $0.name, price: $0.market.price) }
        }
        // Fallback to v1 stocksMetadata when the companion stocks module has not loaded v2 references yet.
        let trimmed = watchSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let eligible = appState.stocksMetadata.values.filter { !excluded.contains($0.id) }
        let filtered = trimmed.isEmpty
            ? eligible
            : eligible.filter { $0.acronym.lowercased().contains(trimmed) || $0.name.lowercased().contains(trimmed) }
        return filtered
            .sorted { $0.acronym.localizedCaseInsensitiveCompare($1.acronym) == .orderedAscending }
            .prefix(6)
            .map { StockPickerEntry(id: $0.id, acronym: $0.acronym, name: $0.name, price: $0.currentPrice) }
    }

    private func addWatchedStock(_ entry: StockPickerEntry) {
        switch appState.companion.commitWatchedStock(
            stockId: entry.id,
            acronym: entry.acronym,
            name: entry.name,
            buyBelow: watchBuyBelowText,
            sellAbove: watchSellAboveText,
            ownedStockIDs: ownedStockIDs
        ) {
        case .watched:
            undo.invalidate(forStockId: entry.id)
            selectedWatchStock = nil
            watchSearchQuery = ""
            watchBuyBelowText = ""
            watchSellAboveText = ""
            watchAddError = nil
            withAnimation(reduceMotion ? nil : .default) {
                showAddWatch = false
            }
        case .alreadyOwned:
            withAnimation(reduceMotion ? nil : .default) {
                selectedWatchStock = nil
            }
            watchBuyBelowText = ""
            watchSellAboveText = ""
            watchAddError = "\(entry.acronym) is now in your holdings. Set its price alerts under Holdings above."
        case .alreadyWatched:
            withAnimation(reduceMotion ? nil : .default) {
                selectedWatchStock = nil
            }
            watchBuyBelowText = ""
            watchSellAboveText = ""
            watchAddError = "\(entry.acronym) is already in Watched stocks. Edit its targets from the list below."
        case .invalidPrice(let message):
            watchAddError = message
        }
    }

    private func clearWatchedTargetsWithUndo(_ rule: StockPriceAlertRule, label: String) {
        guard rule.hasAnyTarget else { return }
        let pending = PendingStockAlertUndo.targetsCleared(label: label, previousRule: rule)
        undo.schedule(
            pending,
            reduceMotion: reduceMotion,
            announcement: pending.scheduleAnnouncement
        ) {
            appState.companion.clearStockPriceTargets(stockId: rule.stockId)
        }
    }

    private func removeWatchedStockWithUndo(_ rule: StockPriceAlertRule, label: String) {
        let pending = PendingStockAlertUndo.watchRemoved(label: label, previousRule: rule)
        undo.schedule(
            pending,
            reduceMotion: reduceMotion,
            announcement: pending.scheduleAnnouncement
        ) {
            appState.companion.unwatchStock(stockId: rule.stockId)
        }
    }

    private func undoPending() {
        var didRestore = false
        undo.undo(
            reduceMotion: reduceMotion,
            announcement: { didRestore ? $0.restoreAnnouncement : "" }
        ) { pending in
            didRestore = appState.companion.restoreStockPriceAlertRule(
                pending.previousRule,
                expecting: pending.undoExpectation
            )
        }
    }

    private func toggleExpanded(_ stockId: Int) {
        withAnimation(reduceMotion ? nil : .default) {
            expandedStockId = expandedStockId == stockId ? nil : stockId
        }
    }

    private func holdingAccessibilityLabel(
        name: String,
        shares: String,
        value: String,
        profitLoss: StockProfitLoss?
    ) -> String {
        var parts = [name, shares, "market value \(value)"]
        if let profitLoss {
            parts.append("unrealized P/L \(profitLoss.formatted)")
        }
        return parts.joined(separator: ", ")
    }

    private var totalMarketValue: Int? {
        NumericSafety.optionalTotal(appState.player.stocksData.map { $0.marketValue(using: appState.stocksMetadata) })
    }

    private var totalCostBasis: Int? {
        NumericSafety.optionalTotal(appState.player.stocksData.map(\.totalCostBasis))
    }

    private var totalProfitLoss: StockProfitLoss? {
        StockProfitLoss.compute(marketValue: totalMarketValue, costBasis: totalCostBasis)
    }
}
