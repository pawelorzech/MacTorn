import SwiftUI

/// The panel's navigation: every module one click away, down the left edge. Groups are
/// separated by a short rule rather than named — the icons carry the meaning, and the name
/// is in the tooltip, the accessibility label and the header of the screen it opens.
struct ModuleRail: View {
    @Environment(AppNavigationState.self) private var navigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 4) {
            ForEach(AppGroup.allCases, id: \.self) { group in
                if group != AppGroup.allCases.first {
                    Board.outline
                        .frame(width: 20, height: 1)
                        .padding(.vertical, 4)
                        .accessibilityHidden(true)
                }
                ForEach(group.tabs, id: \.self) { tab in
                    moduleButton(tab)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Modules")

            Spacer(minLength: Board.Space.s)

            commandPaletteButton
            settingsButton
        }
        .padding(.vertical, 10)
        .frame(width: Board.railWidth)
        .frame(maxHeight: .infinity)
        .background(Board.rail)
        .overlay(alignment: .trailing) {
            Board.hairline.frame(width: 1)
        }
    }

    private func isSelected(_ tab: AppTab) -> Bool {
        !navigation.isShowingSettings && navigation.selectedTab == tab
    }

    private func railButton(
        systemImage: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            RailGlyph(systemImage: systemImage, isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .boardInteractiveChrome(
            cornerRadius: 8,
            baseFill: isSelected ? Board.accent : Color.clear,
            hoverFill: isSelected ? Board.accent : Board.surface,
            focusRingOutset: isSelected ? 2 : 0
        )
        .animation(Board.Motion.panel(reduceMotion: reduceMotion), value: isSelected)
    }

    private func moduleButton(_ tab: AppTab) -> some View {
        let selected = isSelected(tab)
        return railButton(systemImage: tab.icon, isSelected: selected) {
            navigation.select(tab)
        }
        .help(tab.rawValue)
        .accessibilityLabel(tab.rawValue)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .uiTestID("uitest.tab.\(tab.rawValue)")
    }

    private var commandPaletteButton: some View {
        railButton(systemImage: "magnifyingglass", isSelected: navigation.isShowingCommandPalette) {
            navigation.toggleCommandPalette()
        }
        .help("Command Palette (⌘K)")
        .accessibilityLabel("Command Palette")
        .accessibilityHint("Search modules, settings, timers, and quick links")
        .accessibilityAddTraits(navigation.isShowingCommandPalette ? .isSelected : [])
        .uiTestID("uitest.openCommandPalette")
    }

    private var settingsButton: some View {
        railButton(systemImage: "slider.horizontal.3", isSelected: navigation.isShowingSettings) {
            navigation.toggleSettings()
        }
        .help("Settings")
        .accessibilityLabel("Settings")
        .accessibilityAddTraits(navigation.isShowingSettings ? .isSelected : [])
        .uiTestID("uitest.openSettings")
    }
}

extension View {
    @ViewBuilder
    func optionalCommandShortcut(_ key: Character?) -> some View {
        if let key {
            self.keyboardShortcut(KeyEquivalent(key), modifiers: .command)
        } else {
            self
        }
    }
}

private struct RailGlyph: View {
    let systemImage: String
    let isSelected: Bool

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 14, weight: isSelected ? .semibold : .regular))
            .foregroundStyle(isSelected ? Board.onAccent : Board.inkSecondary)
            .frame(width: 36, height: 32)
    }
}
