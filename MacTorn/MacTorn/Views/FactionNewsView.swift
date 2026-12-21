import SwiftUI

// MARK: - Faction News

struct FactionNewsView: View {
    let news: [FactionNews]

    var body: some View {
        BoardSection("Faction news") {
            ForEach(news.prefix(5)) { item in
                BoardRow {
                    Text(item.plainText)
                        .font(.boardCaption)
                        .foregroundStyle(Board.ink)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
