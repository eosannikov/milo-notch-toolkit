import AppKit
import NotchClipCore

// Наведение на вырез. Механика NotchDrop + boring.notch:
// - Глобальный И локальный мониторы mouseMoved — ОБА обязательны: глобальный
//   монитор молчит для событий собственного приложения (когда курсор над панелью).
// - Задержка раскрытия — отменяемый Task; Settings.hoverDelay читается заново
//   при каждом наведении, поэтому настройки применяются вживую.
// - Гистерезис: закрытая цель расширена на -4pt; сворачивание — только когда
//   курсор покинул openedRect.insetBy(-8) И нет живой drag-сессии; дебаунс 100 мс.
// - expanded ставится напрямую, БЕЗ withAnimation: NotchRootView анимирует сам
//   через .animation(value:).
@MainActor
final class HoverController {
    private weak var appState: AppState?
    private var monitors: [Any] = []
    private var expandTask: Task<Void, Never>?
    private var collapseTask: Task<Void, Never>?

    /// Закрытая hover-цель (глобальные координаты, bottom-left origin — как NSEvent.mouseLocation).
    var notchRectProvider: () -> CGRect = { .zero }
    /// Область раскрытой панели (глобальные координаты).
    var openedRectProvider: () -> CGRect = { .zero }

    init(appState: AppState) {
        self.appState = appState
    }

    func start() {
        stop()
        // Глобальный монитор mouseMoved НЕ требует Accessibility-доверия
        // (разрешение нужно только key-событиям).
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] _ in
            Task { @MainActor in self?.mouseMoved() }
        }) {
            monitors.append(global)
        }
        // Локальный близнец: события над собственным окном видит только он.
        if let local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
            Task { @MainActor in self?.mouseMoved() }
            return event
        }) {
            monitors.append(local)
        }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        expandTask?.cancel(); expandTask = nil
        collapseTask?.cancel(); collapseTask = nil
    }

    // Держать обработчик лёгким: пара rect-проверок, mouseMoved летит очень часто.
    private func mouseMoved() {
        guard let appState else { return }
        let p = NSEvent.mouseLocation   // глобальные bottom-left координаты, Y НЕ переворачивать

        if !appState.expanded {
            collapseTask?.cancel(); collapseTask = nil
            if notchRectProvider().insetBy(dx: -4, dy: -4).contains(p) {
                guard expandTask == nil else { return }   // таймер уже тикает
                expandTask = Task { [weak self] in
                    // Задержка читается на момент наведения — live-применение настроек.
                    try? await Task.sleep(for: .seconds(Settings.hoverDelay))
                    guard !Task.isCancelled, let self, let state = self.appState else { return }
                    self.expandTask = nil
                    // Перепроверка после сна: курсор мог уже уйти.
                    guard !state.expanded,
                          self.notchRectProvider().insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation)
                    else { return }
                    state.expanded = true
                }
            } else {
                expandTask?.cancel(); expandTask = nil
            }
        } else {
            expandTask?.cancel(); expandTask = nil
            let inside = openedRectProvider().insetBy(dx: -8, dy: -8).contains(p)
            if inside || appState.holdOpenForDrag || appState.tourStep != nil {
                collapseTask?.cancel(); collapseTask = nil
            } else {
                guard collapseTask == nil else { return }   // дебаунс уже запущен
                collapseTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(100))   // дебаунс от мерцания на границе
                    guard !Task.isCancelled, let self, let state = self.appState else { return }
                    self.collapseTask = nil
                    guard state.expanded,
                          !state.holdOpenForDrag,
                          state.tourStep == nil,   // тургайд держит панель открытой
                          !self.openedRectProvider().insetBy(dx: -8, dy: -8).contains(NSEvent.mouseLocation)
                    else { return }
                    state.expanded = false
                }
            }
        }
    }
}
