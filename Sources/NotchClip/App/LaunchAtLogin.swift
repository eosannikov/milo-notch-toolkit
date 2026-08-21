import AppKit
import ServiceManagement

// Автозапуск через SMAppService.mainApp (macOS 13+).
// Работает и для ad-hoc-подписанных LSUIElement-приложений в /Applications.
enum LaunchAtLogin {
    /// SMAppService — источник истины (UserDefaults хранит только предпочтение пользователя).
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status == .requiresApproval {
                    // Пользователь запретил в System Settings — register() не поможет,
                    // ведём его в General > Login Items.
                    SMAppService.openSystemSettingsLoginItems()
                } else {
                    try SMAppService.mainApp.register()   // одноразовое BTM-уведомление системы
                }
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("LaunchAtLogin: переключение не удалось: \(error)")
        }
    }

    /// Вызывать при каждом запуске приложения. Ad-hoc CDHash меняется при каждой
    /// пересборке и может «протухнуть» в BTM — повторный register() идемпотентен и лечит это.
    static func refreshAtLaunch(userPrefEnabled: Bool) {
        guard userPrefEnabled, SMAppService.mainApp.status != .enabled else { return }
        try? SMAppService.mainApp.register()
    }
}
