import SwiftUI
import NotchClipCore

// MARK: - Корневая view панели: двухфазная анимация «Dynamic Island» (референс: boring.notch)
// Фаза 1: форма пружинит между closedNotchSize и openSize (радиусы морфят через animatableData).
// Фаза 2: контент появляется на собственной кривой (scale 0.8 от верха + opacity, .smooth 0.35).
// Раскрытие/сворачивание задаёт HoverController через appState.expanded — здесь только tap-шорткат.
// Frame окна НИКОГДА не анимируется: окно фиксированного размера, анимация чисто в SwiftUI.
//
// Темы: цветовую схему задаёт appearance окна (AppState.applyTheme):
// системная/тёмная/светлая. Закрытая «крышка» ВСЕГДА чёрная — она сливается
// с физическим вырезом; в тёмной теме и раскрытая панель полностью чёрная.
@MainActor
struct NotchRootView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    // Локальный hover — ТОЛЬКО для тени; логика открытия по hover живёт в HoverController.
    @State private var isHovering = false

    // Пружины boring.notch — точные значения.
    private let openSpring = Animation.spring(response: 0.42, dampingFraction: 0.8, blendDuration: 0)
    // Закрытие полностью задемпфировано: undershoot ниже размера выреза мигнул бы обоями на кадр.
    private let closeSpring = Animation.spring(response: 0.45, dampingFraction: 1.0, blendDuration: 0)
    private let hoverSpring = Animation.interactiveSpring(response: 0.38, dampingFraction: 0.8, blendDuration: 0)

    init() {}

    // Размер формы: закрыто — «крышка» выреза, открыто — панель.
    private var panelSize: CGSize {
        appState.expanded ? NotchGeometry.openSize : appState.closedNotchSize
    }

    private var shape: NotchShape {
        NotchShape(
            topCornerRadius: appState.expanded
                ? NotchGeometry.openedTopRadius : NotchGeometry.closedTopRadius,
            bottomCornerRadius: appState.expanded
                ? NotchGeometry.openedBottomRadius : NotchGeometry.closedBottomRadius
        )
    }

    /// Фон панели. Чистый цвет, НЕ material — иначе рушится иллюзия выреза.
    /// Закрытое состояние всегда чёрное (продолжение физического выреза).
    private var panelBackground: Color {
        if !appState.expanded || colorScheme == .dark { return .black }
        return Color(nsColor: .windowBackgroundColor)   // светлая тема раскрытой панели
    }

    var body: some View {
        // Всё вне формы — строго alpha 0: WindowServer пропускает клики сквозь окно.
        ZStack(alignment: .top) {
            notchBody
        }
        .frame(
            maxWidth: NotchGeometry.windowSize.width,
            maxHeight: NotchGeometry.windowSize.height,
            alignment: .top
        )
        .compositingGroup()
    }

    // MARK: - Форма (обе стадии)

    private var notchBody: some View {
        ZStack(alignment: .top) {
            if appState.expanded {
                expandedContent
                    // Фаза 2: контент на собственной кривой ПОСЛЕ раскрытия формы.
                    .transition(
                        .scale(scale: 0.8, anchor: .top)
                            .combined(with: .opacity)
                            .animation(.smooth(duration: 0.35))
                    )
                if appState.tourStep != nil {
                    TourOverlayView()
                        .transition(.opacity.animation(.smooth(duration: 0.25)))
                }
            }
        }
        .frame(width: panelSize.width, height: panelSize.height)
        // Хит-зона: НЕ .clear — на macOS 26 NSHostingView теряет жесты над прозрачным фоном;
        // 0.001 — минимальная alpha, которую WindowServer ещё хит-тестит.
        .background(Color.white.opacity(0.001))
        .background(panelBackground)
        .clipShape(shape)
        // 1px полоса сверху прячет antialiasing-шов между формой и menu bar.
        .overlay(alignment: .top) {
            Rectangle()
                .fill(panelBackground)
                .frame(height: 1)
                .padding(
                    .horizontal,
                    appState.expanded ? NotchGeometry.openedTopRadius : NotchGeometry.closedTopRadius
                )
        }
        // Тень рисует SwiftUI (у окна hasShadow=false) — и только когда открыто или hover.
        .shadow(
            color: (appState.expanded || isHovering)
                ? Color.black.opacity(colorScheme == .dark ? 0.7 : 0.35)
                : .clear,
            radius: 6
        )
        // Фаза 1: сама форма пружинит между размерами (радиусы морфят через animatableData).
        .animation(appState.expanded ? openSpring : closeSpring, value: appState.expanded)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(hoverSpring) { isHovering = hovering }
        }
        .onTapGesture {
            // Мгновенное открытие по клику; hover-открытие с задержкой делает HoverController.
            appState.expanded = true
        }
    }

    // MARK: - Контент раскрытой панели

    private var expandedContent: some View {
        HStack(spacing: 0) {
            TabRailView()
            // Разделитель rail / контент.
            Rectangle()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 1)
                .padding(.vertical, 6)
            Group {
                switch appState.activeTab {
                case .clipboard:
                    HistoryListView()
                case .windows:
                    WindowsTabView()
                case .media:
                    MediaTabView()
                case .settings:
                    SettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Отступы: сверху — высота физического выреза (контент не прячется под камерой),
        // по бокам и снизу — с учётом открытых радиусов формы.
        .padding(.top, appState.closedNotchSize.height)
        .padding(.horizontal, NotchGeometry.openedTopRadius)
        .padding(.bottom, 12)
        .frame(width: NotchGeometry.openSize.width, height: NotchGeometry.openSize.height)
    }
}
