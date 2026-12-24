import SwiftUI

/// Compact wrapping strip of active Torn player status icons shown below the resource bars
/// on `StatusView`. Each icon uses opaque `Board.Tone` semantics, displays Torn's description
/// string in a native tooltip and VoiceOver label, and opens the mapped Torn page on click.
struct StatusIconStripView: View {
    let items: [StatusIconItem]
    let onEdit: () -> Void

    private static let columns = [
        GridItem(.adaptive(minimum: 28, maximum: 28), spacing: 6)
    ]

    var body: some View {
        BoardSection(title: "Status icons", trailing: {
            Button("Edit", action: onEdit)
                .buttonStyle(.boardInline)
                .accessibilityLabel("Edit status icon filters")
        }) {
            LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 6) {
                ForEach(items) { item in
                    StatusIconChip(item: item)
                }
            }
            .padding(.top, Board.Space.s)
        }
    }
}

private struct StatusIconChip: View {
    let item: StatusIconItem
    @State private var isHovered = false

    var body: some View {
        Button {
            BrowserManager.shared.open(item.destination)
        } label: {
            Image(systemName: item.systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(item.tone.ink)
                .frame(width: 28, height: 28)
                .background(
                    item.tone.wash,
                    in: RoundedRectangle(cornerRadius: Board.Radius.control)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: Board.Radius.control)
                        .strokeBorder(
                            isHovered ? item.tone.fill : item.tone.outline,
                            lineWidth: 1
                        )
                }
                .contentShape(RoundedRectangle(cornerRadius: Board.Radius.control))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(item.description)
        .accessibilityLabel(item.description)
        .accessibilityHint("Opens Torn in your browser")
    }
}
