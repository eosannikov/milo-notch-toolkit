import AppKit

// ============================================================
// FrontAppTracker — какое приложение считать целью раскладки.
//
// ЗАЧЕМ ОТДЕЛЬНЫЙ ТРЕКЕР, ЕСЛИ ЕСТЬ frontmostApplication.
// Наша панель — nonactivatingPanel с canBecomeMain = false и политикой .accessory,
// то есть фокус она действительно не забирает, и в 99% случаев frontmostApplication
// показывает именно рабочее приложение пользователя. Но:
//   * на этой машине frontmostApplication вполне возвращает com.apple.ScreenContinuity —
//     системный агент, у которого нет ни одного управляемого окна;
//   * фронтовым может оказаться Dock или WindowManager во время своих жестов;
//   * мы сами станем фронтовыми на путях, которые нельзя закрыть полностью:
//     системный промпт Accessibility, NSAlert, окно настроек SwiftUI.
// Поэтому цель — не «кто сейчас фронтовой», а «кто последним был фронтовым
// из НАСТОЯЩИХ приложений».
//
// Фильтр `activationPolicy == .regular` + отсев своего pid закрывает все три случая
// разом: агенты и мы сами — .accessory, Dock и WindowManager — .prohibited.
// ============================================================

@MainActor
final class FrontAppTracker {
    static let shared = FrontAppTracker()

    /// Последнее приложение, прошедшее фильтр. Страховка на моменты, когда фронтовым
    /// стал агент или мы сами.
    private var remembered: NSRunningApplication?
    private var observers: [NSObjectProtocol] = []
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    private init() {}

    // MARK: - Жизненный цикл

    func start() {
        guard observers.isEmpty else { return }

        // Первичное значение: без него первый же хоткей после запуска не нашёл бы цели —
        // уведомление об активации приходит только на СМЕНУ приложения.
        if let front = NSWorkspace.shared.frontmostApplication, isEligible(front) {
            remembered = front
        }

        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // Через границу задачи передаём только pid: NSRunningApplication не Sendable,
            // а по pid приложение восстанавливается тут же и без затрат.
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                       as? NSRunningApplication)?.processIdentifier
            Task { @MainActor in self?.applicationActivated(pid: pid) }
        })

        observers.append(center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                       as? NSRunningApplication)?.processIdentifier
            Task { @MainActor in self?.applicationTerminated(pid: pid) }
        })
    }

    func stop() {
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach(center.removeObserver)
        observers.removeAll()
        remembered = nil
    }

    // MARK: - Цель

    /// Приложение, к окну которого применяем раскладку.
    /// Фронтовое, если оно настоящее; иначе — последнее настоящее.
    var target: NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication, isEligible(front) {
            return front
        }
        if let remembered, !remembered.isTerminated {
            return remembered
        }
        return nil
    }

    /// Окно цели.
    ///
    /// kAXFocusedWindow отсутствует чаще, чем кажется (kAXErrorNoValue, −25212): у приложения
    /// может не быть окна с фокусом клавиатуры, хотя окна есть. Поэтому фолбэк на первое окно
    /// из kAXWindows обязателен — без него раскладка молча ничего не делает.
    /// Порядок в kAXWindows примерно совпадает с z-order, но системой не гарантирован;
    /// лучшего публичного способа выбрать «главное» окно нет.
    func targetWindow() -> AXWindow? {
        guard let app = target else { return nil }
        let pid = app.processIdentifier
        let appElement = AXWindow.applicationElement(for: pid)

        if let focused = appElement.elementValue(.focusedWindow) {
            return AXWindow(element: focused, pid: pid)
        }
        if let first = appElement.elementsValue(.windows)?.first {
            return AXWindow(element: first, pid: pid)
        }
        return nil
    }

    /// Окно цели, пригодное к раскладке. nil — цели нет либо её окно двигать нельзя
    /// (лист, системный диалог, минимизированное, оверлей).
    func manageableTargetWindow() -> AXWindow? {
        guard let window = targetWindow(), window.isManageable else { return nil }
        return window
    }

    // MARK: - Реакция на уведомления

    private func applicationActivated(pid: pid_t?) {
        guard let pid, let app = NSRunningApplication(processIdentifier: pid) else { return }
        // Активировался агент или мы сами — прошлую цель НЕ трогаем: именно ради этого
        // случая трекер и существует.
        guard isEligible(app) else { return }
        remembered = app
    }

    private func applicationTerminated(pid: pid_t?) {
        guard let pid else { return }
        if remembered?.processIdentifier == pid { remembered = nil }
        // Заодно чистим таблицу блокировок AX: иначе она растёт весь сеанс работы.
        AXPidSerializer.shared.forget(pid: pid)
    }

    // MARK: - Фильтр

    /// Настоящее пользовательское приложение, а не агент, не Dock и не мы.
    private func isEligible(_ app: NSRunningApplication) -> Bool {
        app.processIdentifier != ownPID
            && app.activationPolicy == .regular
            && !app.isTerminated
    }
}
