import SwiftUI

// The pieces every screen is assembled from. See `Theme.swift` for the reasoning.

// MARK: - Page

/// Identifies an anchor inside a `BoardPage` scroll view to bring into view.
struct BoardScrollRequest: Equatable {
    let id: AnyHashable
    let anchor: UnitPoint
    let token: UUID

    init(id: AnyHashable, anchor: UnitPoint = .bottom, token: UUID = UUID()) {
        self.id = id
        self.anchor = anchor
        self.token = token
    }
}

/// A module's scrolling body: one column, sections separated by generous space.
/// An optional bottom banner stays pinned outside the scroll view via `safeAreaInset`.
struct BoardPage<Banner: View, Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let showsBanner: Bool
    private let scrollRequest: BoardScrollRequest?
    @ViewBuilder var content: () -> Content
    @ViewBuilder var banner: () -> Banner

    init(
        showsBanner: Bool = true,
        scrollRequest: BoardScrollRequest? = nil,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder banner: @escaping () -> Banner
    ) {
        self.showsBanner = showsBanner
        self.scrollRequest = scrollRequest
        self.content = content
        self.banner = banner
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    content()
                }
                .padding(.horizontal, Board.gutter)
                .padding(.top, 2)
                .padding(.bottom, Board.Space.l)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: scrollRequest) { _, request in
                guard let request else { return }
                let animation = Board.Motion.scroll(reduceMotion: reduceMotion)
                DispatchQueue.main.async {
                    if let animation {
                        withAnimation(animation) {
                            proxy.scrollTo(request.id, anchor: request.anchor)
                        }
                    } else {
                        proxy.scrollTo(request.id, anchor: request.anchor)
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if showsBanner {
                VStack(spacing: 0) {
                    Board.hairline.frame(height: 1)
                    banner()
                        .padding(.horizontal, Board.gutter)
                        .padding(.vertical, Board.Space.s)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Board.surface)
                .transition(reduceMotion
                            ? .opacity
                            : .move(edge: .bottom).combined(with: .opacity))
            }
        }
    }
}

extension BoardPage where Banner == EmptyView {
    init(
        scrollRequest: BoardScrollRequest? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.init(
            showsBanner: false,
            scrollRequest: scrollRequest,
            content: content,
            banner: { EmptyView() }
        )
    }
}

// MARK: - Motion

/// Collapsing container for layout-shifting banners and disclosures.
///
/// Reads `@Environment(\.accessibilityReduceMotion)` internally so every adopter
/// applies a clipped top-edge move and opacity transition when Reduce Motion is off,
/// and an opacity transition without vertical sliding when Reduce Motion is on.
struct BoardDisclosure<Value: Equatable, Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let isPresented: Bool
    private let animationValue: Value
    @ViewBuilder private let content: () -> Content

    init(
        isPresented: Bool,
        value: Value,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isPresented = isPresented
        self.animationValue = value
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isPresented {
                content()
                    .transition(transition)
            }
        }
        .clipped()
        .animation(Board.Motion.disclosure(reduceMotion: reduceMotion), value: animationValue)
    }

    private var transition: AnyTransition {
        reduceMotion
            ? .opacity
            : .move(edge: .top).combined(with: .opacity)
    }
}

extension BoardDisclosure where Value == Bool {
    init(
        isPresented: Bool,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.init(isPresented: isPresented, value: isPresented, content: content)
    }
}

extension BoardDisclosure {
    init<Item: Equatable, ItemContent: View>(
        item: Item?,
        @ViewBuilder content: @escaping (Item) -> ItemContent
    ) where Value == Item?, Content == ItemContent? {
        self.init(isPresented: item != nil, value: item) {
            if let item {
                content(item)
            }
        }
    }
}

// MARK: - Scrim

/// Full-panel backdrop behind a modal prompt: the one translucent thing in the app, and
/// opaque under Reduce Transparency.
struct BoardScrim: View {
    @Environment(\.reduceTransparency) private var reduceTransparency

    var body: some View {
        reduceTransparency ? Board.surface : Color.black.opacity(0.4)
    }
}

// MARK: - Section

/// A heading over a strong rule, then its rows. The rule is the only "container" a section
/// has: there is no card, fill or border around it.
struct BoardSection<Trailing: View, Content: View>: View {
    let title: String
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                Text(title)
                    .font(.boardSection)
                    .foregroundStyle(Board.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: Board.Space.s)
                trailing()
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
            }
            .padding(.bottom, 6)

            Board.ink.frame(height: 1)

            content()
        }
    }
}

extension BoardSection where Trailing == EmptyView {
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, trailing: { EmptyView() }, content: content)
    }
}

extension BoardSection where Trailing == Text {
    /// A section with a short note on the right of its heading ("soonest first").
    init(_ title: String, note: String, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, trailing: { Text(note) }, content: content)
    }
}

/// A collapsible section whose full-width header row toggles an animated `BoardDisclosure` body.
///
/// The 1px `Board.ink` section rule renders only while expanded so collapsed sections do not
/// leave an orphaned divider above empty space. Hover (`Board.well`), keyboard focus
/// (`Board.accent`), and disclosure/chevron motion honor `@Environment(\.accessibilityReduceMotion)`.
struct CollapsibleBoardSection<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    private let title: String
    private let summary: String
    private let expandedSummary: String
    @Binding private var isExpanded: Bool
    private let accessibilityLabel: String?
    private let toggleTestID: String?
    @ViewBuilder private let content: () -> Content

    init(
        title: String,
        summary: String,
        expandedSummary: String = "Hide",
        isExpanded: Binding<Bool>,
        accessibilityLabel: String? = nil,
        toggleTestID: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.summary = summary
        self.expandedSummary = expandedSummary
        self._isExpanded = isExpanded
        self.accessibilityLabel = accessibilityLabel
        self.toggleTestID = toggleTestID
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerButton

            BoardDisclosure(isPresented: isExpanded) {
                VStack(alignment: .leading, spacing: 0) {
                    Board.ink.frame(height: 1)
                    content()
                }
            }
        }
    }

    @ViewBuilder
    private var headerButton: some View {
        let button = Button {
            withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
                isExpanded.toggle()
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                Text(title)
                    .font(.boardSection)
                    .foregroundStyle(Board.ink)
                Spacer(minLength: Board.Space.s)
                HStack(spacing: Board.Space.xs) {
                    Text(isExpanded ? expandedSummary : summary)
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Board.inkSecondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(reduceMotion ? nil : Board.Motion.disclosure, value: isExpanded)
                        .transaction { transaction in
                            if reduceMotion {
                                transaction.animation = nil
                            }
                        }
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isHovered ? Board.well : Color.clear,
                in: RoundedRectangle(cornerRadius: Board.Radius.small)
            )
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: Board.Radius.small)
                        .strokeBorder(Board.accent, lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
        }
        .accessibilityLabel(accessibilityLabel ?? "\(title), \(summary)")
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityHint(isExpanded ? "Collapse section" : "Expand section")
        .accessibilityAddTraits(.isHeader)

        if let toggleTestID {
            button.uiTestID(toggleTestID)
        } else {
            button
        }
    }
}

/// A collapsible row inside an existing `BoardSection` whose full-width trigger toggles an
/// animated `BoardDisclosure` body above a bottom `Board.hairline` divider.
///
/// Unlike `CollapsibleBoardSection`, this primitive uses row-level `.boardStrong` typography,
/// omits `.isHeader` accessibility traits, and does not draw a 1px `Board.ink` section rule.
/// Hover (`Board.well`), keyboard focus (`Board.accent`), and disclosure/chevron motion honor
/// `@Environment(\.accessibilityReduceMotion)`.
struct CollapsibleBoardRow<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    private let title: String
    private let summary: String
    private let expandedSummary: String
    @Binding private var isExpanded: Bool
    private let verticalPadding: CGFloat
    private let accessibilityLabel: String?
    private let toggleTestID: String?
    @ViewBuilder private let content: () -> Content

    init(
        title: String,
        summary: String,
        expandedSummary: String = "Hide",
        isExpanded: Binding<Bool>,
        verticalPadding: CGFloat = 8,
        accessibilityLabel: String? = nil,
        toggleTestID: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.summary = summary
        self.expandedSummary = expandedSummary
        self._isExpanded = isExpanded
        self.verticalPadding = verticalPadding
        self.accessibilityLabel = accessibilityLabel
        self.toggleTestID = toggleTestID
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerButton

            BoardDisclosure(isPresented: isExpanded) {
                content()
                    .padding(.top, Board.Space.xs)
                    .padding(.bottom, verticalPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Board.hairline.frame(height: 1)
        }
    }

    @ViewBuilder
    private var headerButton: some View {
        let button = Button {
            withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
                isExpanded.toggle()
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                Text(title)
                    .font(.boardStrong)
                    .foregroundStyle(Board.ink)
                Spacer(minLength: Board.Space.s)
                HStack(spacing: Board.Space.xs) {
                    Text(isExpanded ? expandedSummary : summary)
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Board.inkSecondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(reduceMotion ? nil : Board.Motion.disclosure, value: isExpanded)
                        .transaction { transaction in
                            if reduceMotion {
                                transaction.animation = nil
                            }
                        }
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isHovered ? Board.well : Color.clear,
                in: RoundedRectangle(cornerRadius: Board.Radius.small)
            )
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: Board.Radius.small)
                        .strokeBorder(Board.accent, lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
        }
        .accessibilityLabel(accessibilityLabel ?? "\(title), \(summary)")
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityHint(isExpanded ? "Collapse" : "Expand")

        if let toggleTestID {
            button.uiTestID(toggleTestID)
        } else {
            button
        }
    }
}

// MARK: - Rows

/// Anything laid out as a line in a section, closed by a hairline.
struct BoardRow<Content: View>: View {
    var verticalPadding: CGFloat = 8
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            content()
                .padding(.vertical, verticalPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
            Board.hairline.frame(height: 1)
        }
    }
}

/// A plain row button with `Board.well` hover highlight (`0.12s` ease-out, respecting
/// Reduce Motion), `Board.accent` keyboard focus ring, full-row hit target, and split
/// VoiceOver label and hint semantics.
///
/// Use `InteractiveBoardRow` for standard `BoardRow` items. Use `InteractiveRowButton`
/// directly when the row content (such as `CountdownRow`) already draws its own rail and hairline.
struct InteractiveRowButton<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    let accessibilityLabel: String
    let accessibilityHint: String?
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    init(
        accessibilityLabel: String,
        accessibilityHint: String? = nil,
        action: @escaping () -> Void,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityHint = accessibilityHint
        self.action = action
        self.content = content
    }

    var body: some View {
        Button(action: action) {
            content()
                .background(
                    isHovered ? Board.well : Color.clear,
                    in: RoundedRectangle(cornerRadius: Board.Radius.small)
                )
                .overlay {
                    if isFocused {
                        RoundedRectangle(cornerRadius: Board.Radius.small)
                            .strokeBorder(Board.accent, lineWidth: 1)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
        }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(accessibilityHint ?? "")
    }
}

/// An interactive `BoardRow` wrapped in `InteractiveRowButton` with optional trailing
/// destination cue and split VoiceOver label and hint semantics.
struct InteractiveBoardRow<Content: View>: View {
    let destinationCue: CountdownRow.DestinationCue?
    let verticalPadding: CGFloat
    let accessibilityLabel: String
    let accessibilityHint: String?
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    init(
        destinationCue: CountdownRow.DestinationCue? = nil,
        verticalPadding: CGFloat = 8,
        accessibilityLabel: String,
        accessibilityHint: String? = nil,
        action: @escaping () -> Void,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.destinationCue = destinationCue
        self.verticalPadding = verticalPadding
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityHint = accessibilityHint
        self.action = action
        self.content = content
    }

    var body: some View {
        InteractiveRowButton(
            accessibilityLabel: accessibilityLabel,
            accessibilityHint: accessibilityHint,
            action: action
        ) {
            BoardRow(verticalPadding: verticalPadding) {
                HStack(alignment: .center, spacing: Board.Space.s) {
                    content()
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let destinationCue {
                        Image(systemName: destinationCue.systemImage)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Board.inkSecondary)
                            .frame(width: 12, alignment: .center)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
    }
}

/// "Label …… value". The value is a numeral unless told otherwise.
struct ValueRow: View {
    let label: String
    let value: String
    var detail: String? = nil
    var tone: Board.Tone? = nil
    /// `false` for values that are words ("Scissors"), which should not be condensed.
    var isFigure = true

    var body: some View {
        BoardRow {
            HStack(alignment: .firstTextBaseline, spacing: Board.Space.m) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                        .font(.boardBody)
                        .foregroundStyle(Board.ink)
                    if let detail {
                        Text(detail)
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: Board.Space.s)
                Text(value)
                    .font(isFigure ? .figureValue : .boardBody)
                    .foregroundStyle(tone?.ink ?? Board.ink)
                    .multilineTextAlignment(.trailing)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label): \(value)")
    }
}

/// One line of the board: a state rail, what it is, and how long until it happens.
/// A countdown that knows how far along it is draws that as a hairline under the row.
struct CountdownRow: View {
    enum DestinationCue: Equatable {
        case inAppTab
        case externalLink

        var systemImage: String {
            switch self {
            case .inAppTab: return "chevron.right"
            case .externalLink: return "arrow.up.right"
            }
        }
    }

    let tone: Board.Tone
    let title: String
    var detail: String? = nil
    /// The countdown or state word, already formatted.
    let value: String
    /// 0…1 when the row can honestly say how far along it is; `nil` otherwise.
    var progress: Double? = nil
    /// Optional trailing affordance for interactive rows (in-app tab vs external browser link).
    var destinationCue: DestinationCue? = nil

    private var valueColor: Color {
        switch tone {
        case .counting: return Board.ink
        case .ready, .alert, .idle: return tone.ink
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: Board.Space.s) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.boardStrong)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                    if let detail {
                        Text(detail)
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: Board.Space.s)
                Text(value)
                    .font(.figureRow)
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .fixedSize()
                if let destinationCue {
                    Image(systemName: destinationCue.systemImage)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Board.inkSecondary)
                        .frame(width: 12, alignment: .center)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, 13)
            .padding(.vertical, 8)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(tone.fill)
                    .frame(width: 3)
                    .padding(.vertical, 8)
            }

            if let progress {
                ProgressLine(progress: progress, color: tone.fill, height: 2)
                    .padding(.leading, 13)
            } else {
                Board.hairline.frame(height: 1)
            }
        }
        // A ticking countdown must never animate its own layout.
        .transaction { $0.animation = nil }
    }
}

// MARK: - Meters

/// A flat progress line: the filled part in `color`, the rest in the track colour.
struct ProgressLine: View {
    let progress: Double
    let color: Color
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { geometry in
            let clamped = min(max(progress, 0), 1)
            ZStack(alignment: .leading) {
                Capsule().fill(Board.track)
                if clamped > 0 {
                    Capsule()
                        .fill(color)
                        .frame(width: max(height, geometry.size.width * clamped))
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// One Torn bar on a single line: name, line, reading.
struct MeterReading: Identifiable {
    let name: String
    let current: Int
    let maximum: Int
    let color: Color

    var id: String { name }
    var progress: Double { NumericSafety.progress(current: current, maximum: maximum) }
}

/// The bars as aligned rows, so the lines share one left and one right edge whatever the
/// numbers. Each row is one accessibility element: the bar's name, then "51 of 150, 34
/// percent". (A `Grid` would align the columns for free, but modifiers on a `GridRow`
/// land on every cell, which made three elements per bar.)
struct MeterGrid: View {
    let meters: [MeterReading]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(meters) { meter in
                HStack(spacing: 10) {
                    // Every row lays out all the names and readings invisibly, so each
                    // column is as wide as its widest entry in any row.
                    ZStack(alignment: .leading) {
                        ForEach(meters) { name($0).hidden() }
                        name(meter)
                    }
                    ProgressLine(progress: meter.progress, color: meter.color)
                    ZStack(alignment: .trailing) {
                        ForEach(meters) { reading($0).hidden() }
                        reading(meter)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(meter.name)
                .accessibilityValue("\(meter.current) of \(meter.maximum), \(Int(meter.progress * 100)) percent")
            }
        }
    }

    private func name(_ meter: MeterReading) -> some View {
        Text(meter.name)
            .font(.boardBody)
            .foregroundStyle(Board.ink)
            .lineLimit(1)
            .fixedSize()
    }

    private func reading(_ meter: MeterReading) -> some View {
        (Text(TornFormatter.formatNumber(meter.current)).font(.figureValue).foregroundStyle(Board.ink)
         + Text(" / \(TornFormatter.formatNumber(meter.maximum))").font(.figure(16, weight: .regular))
            .foregroundStyle(Board.inkSecondary))
            .lineLimit(1)
            .fixedSize()
    }
}

// MARK: - Small parts

struct StateDot: View {
    let tone: Board.Tone

    var body: some View {
        Circle()
            .fill(tone.fill)
            .frame(width: 7, height: 7)
            .accessibilityHidden(true)
    }
}

/// A number with its unit beside it: "2 messages".
struct CountLabel: View {
    let count: Int
    let noun: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(TornFormatter.formatNumber(count))
                .font(.figure(20))
                .foregroundStyle(Board.ink)
            Text(count == 1 ? noun : "\(noun)s")
                .font(.boardCaption)
                .foregroundStyle(Board.inkSecondary)
        }
    }
}

/// A line of state that needs saying in words: stale data, an error, a warning. Rail in the
/// state's colour, the message, and at most one way out.
struct BoardNotice<Action: View>: View {
    let tone: Board.Tone
    let message: String
    var detail: String? = nil
    /// UI-test identifier for the detail line, when a test needs to find the reason.
    var detailTestID: String? = nil
    @ViewBuilder var action: () -> Action

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(message)
                    .font(.boardCaption.weight(.medium))
                    .foregroundStyle(tone.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail)
                        .font(.boardDetail)
                        .foregroundStyle(Board.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .uiTestID(detailTestID ?? "notice.detail")
                }
            }
            Spacer(minLength: Board.Space.s)
            action()
        }
        .padding(.leading, 13)
        .padding(.vertical, 2)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5).fill(tone.fill).frame(width: 3)
        }
    }
}

extension BoardNotice where Action == EmptyView {
    init(tone: Board.Tone, message: String, detail: String? = nil) {
        self.init(tone: tone, message: message, detail: detail, action: { EmptyView() })
    }
}

/// "Nothing here" said plainly, with what to do about it when there is something to do.
struct BoardEmptyState<Action: View>: View {
    let title: String
    var detail: String? = nil
    @ViewBuilder var action: () -> Action

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.boardStrong)
                .foregroundStyle(Board.ink)
            if let detail {
                Text(detail)
                    .font(.boardCaption)
                    .foregroundStyle(Board.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if Action.self != EmptyView.self {
                action()
                    .padding(.top, Board.Space.xs)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Board.Space.m)
    }
}

extension BoardEmptyState where Action == EmptyView {
    init(title: String, detail: String? = nil) {
        self.init(title: title, detail: detail, action: { EmptyView() })
    }
}
