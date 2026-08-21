import AppKit
import SwiftUI
import NotchClipCore

// Менеджер единственного резидентного окна у выреза.
// Окно создаётся ОДИН раз на встроенном экране (fallback: main), с фиксированным
// frame NotchGeometry.windowSize по top-center. Frame после создания не меняется
// и не анимируется — expand/collapse делает SwiftUI внутри окна.
@MainActor
final class NotchWindowManager {
    private weak var appState: AppState?
    private(set) var panel: NotchPanel?
    private var screenObserver: NSObjectProtocol?

    /// Hover-цель закрытого состояния (глобальные координаты, bottom-left origin).
    private(set) var hoverRect: CGRect = .zero
    /// Область раскрытой панели (глобальные координаты, top-center, NotchGeometry.openSize).
    private(set) var openedRect: CGRect = .zero
    /// Retina-масштаб экрана панели — для рендера миниатюр.
    private(set) var screenScale: CGFloat = 2

    init(appState: AppState) {
        self.appState = appState
    }

    func start() {
        rebuild()
        // Смена дисплеев/разрешения/сна экрана — пересобрать панель заново.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.rebuild() }
        }
    }

    func stop() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        panel?.orderOut(nil)
        panel = nil
    }

    // Полная пересборка панели на актуальном экране.
    private func rebuild() {
        panel?.orderOut(nil)
        panel = nil

        guard let screen = NSScreen.builtInOrMain, let appState else { return }

        let size = NotchGeometry.windowSize
        // Top-center экрана; глобальные координаты (origin экрана может быть отрицательным).
        let frame = CGRect(
            x: screen.frame.origin.x + (screen.frame.width - size.width) / 2,
            y: screen.frame.maxY - size.height,
            width: size.width,
            height: size.height
        )

        let newPanel = NotchPanel(contentRect: frame)
        // Тема: nil = системная (автосмена по времени суток работает как у всех приложений).
        newPanel.appearance = Settings.themeMode.nsAppearance
        let hosting = NSHostingView(rootView: NotchRootView().environment(appState))
        // Пустые sizingOptions: окно НИКОГДА не подстраивается под intrinsic size контента.
        hosting.sizingOptions = []
        hosting.frame = CGRect(origin: .zero, size: size)
        hosting.autoresizingMask = [.width, .height]
        newPanel.contentView = hosting
        newPanel.orderFrontRegardless()   // не makeKeyAndOrderFront — LSUIElement не крадёт фокус
        panel = newPanel

        // Геометрия для hover-контроллера.
        hoverRect = screen.notchHoverRect
        openedRect = CGRect(
            x: screen.frame.origin.x + (screen.frame.width - NotchGeometry.openSize.width) / 2,
            y: screen.frame.maxY - NotchGeometry.openSize.height,
            width: NotchGeometry.openSize.width,
            height: NotchGeometry.openSize.height
        )
        screenScale = screen.backingScaleFactor
        appState.closedNotchSize = NotchGeometry.closedNotchSize(on: screen)
    }
}
