import SwiftUI
import NotchClipCore

/// Вертикальный rail вкладок слева (~52pt): иконки PanelTab.allCases.
/// Активная — .primary на primary.opacity(0.12), неактивные — .secondary (адаптивно к теме).
struct TabRailView: View {
    @Environment(AppState.self) private var appState
    @State private var hoveredTab: PanelTab?

    /// «Плеер» показывается только когда в системе что-то играет,
    /// «Окна» — только если функция не выключена в настройках.
    private var visibleTabs: [PanelTab] {
        PanelTab.allCases.filter { tab in
            switch tab {
            case .media: return appState.nowPlaying != nil
            case .windows: return appState.windowsTabVisible
            default: return true
            }
        }
    }

    var body: some View {
        VStack(spacing: 6) {
            // Future-proof: новые вкладки добавляются новым case в PanelTab
            ForEach(visibleTabs) { tab in
                tabButton(tab)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 10)
        .padding(.bottom, 8)
        .frame(width: 52)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: visibleTabs)
    }

    private func tabButton(_ tab: PanelTab) -> some View {
        Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                appState.activeTab = tab
            }
        } label: {
            Image(systemName: tab.symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(appState.activeTab == tab ? Color.primary : Color.secondary)
                .frame(width: 36, height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(backgroundColor(for: tab))
                )
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(tab.title)
        .onHover { inside in
            if inside {
                hoveredTab = tab
            } else if hoveredTab == tab {
                hoveredTab = nil
            }
        }
    }

    private func backgroundColor(for tab: PanelTab) -> Color {
        if appState.activeTab == tab { return .primary.opacity(0.12) }
        if hoveredTab == tab { return .primary.opacity(0.06) }
        // macOS 26: жесты над полностью прозрачным фоном в NSHostingView не работают
        return .white.opacity(0.001)
    }
}
