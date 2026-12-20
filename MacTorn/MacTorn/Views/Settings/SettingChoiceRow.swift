import SwiftUI

/// A setting that is a choice rather than a switch: its name, an optional explanation, and
/// the control under them on its own line.
struct SettingChoiceRow<Control: View>: View {
    let title: String
    var detail: String? = nil
    @ViewBuilder var control: () -> Control

    var body: some View {
        BoardRow {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.boardBody)
                    .foregroundStyle(Board.ink)
                control()
                if let detail {
                    Text(detail)
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// Icon + markdown caption line shared by onboarding welcome copy and the Privacy disclosure.
struct SettingsDisclosureLine: View {
    let icon: String
    let markdown: String

    init(_ icon: String, _ markdown: String) {
        self.icon = icon
        self.markdown = markdown
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: icon)
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(.init(markdown))
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
