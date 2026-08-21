import AppKit
import NotchClipCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var appState: AppState?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Паритет с LSUIElement при запуске голого бинаря через `swift run`.
        NSApplication.shared.setActivationPolicy(.accessory)

        let state = AppState()
        appState = state
        state.start()

        // Ad-hoc CDHash меняется при пересборке — повторная регистрация лечит BTM-запись.
        LaunchAtLogin.refreshAtLaunch(
            userPrefEnabled: UserDefaults.standard.bool(forKey: Settings.launchAtLoginKey)
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Синхронный флаш индекса: мост «актор -> семафор» с коротким таймаутом
        // (колбэки завершения best-effort, вечно ждать нельзя).
        // Task.detached обязателен: главный поток заблокирован wait'ом,
        // унаследованный main-actor Task никогда бы не стартовал.
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            await HistoryStore.shared.flushNow()
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 2.0)
    }
}
