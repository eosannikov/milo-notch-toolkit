import CoreGraphics
import Foundation

// MARK: - Настройки вкладки «Окна»
//
// Продолжение enum Settings из Models.swift — отдельным файлом, чтобы вкладка не размывала
// настройки буфера. Значения читаются лениво при каждом обращении: пользователь меняет
// их в UI через @AppStorage, и движок подхватывает новое значение на следующем действии,
// без перезапуска и без явной перерегистрации.

extension Settings {

    // MARK: Ключи

    public static let windowsEnabledKey = "windowsEnabled"
    public static let windowsPaddingEnabledKey = "windowsPaddingEnabled"
    public static let windowsPaddingOuterKey = "windowsPaddingOuter"
    public static let windowsPaddingGapKey = "windowsPaddingGap"
    public static let windowsSizeIncrementKey = "windowsSizeIncrement"
    public static let windowsRespectStageManagerKey = "windowsRespectStageManager"
    public static let windowsStageStripSizeKey = "windowsStageStripSize"
    public static let windowsIgnoreNotchKey = "windowsIgnoreNotch"
    public static let windowsHotkeysEnabledKey = "windowsHotkeysEnabled"
    public static let windowsHotkeysKey = "windowsHotkeys"
    public static let radialMenuEnabledKey = "radialMenuEnabled"
    public static let radialMenuTriggerKey = "radialMenuTrigger"
    public static let radialMenuTriggerDelayKey = "radialMenuTriggerDelay"
    public static let radialMenuRadiusKey = "radialMenuRadius"
    public static let radialMenuThicknessKey = "radialMenuThickness"
    public static let windowsDidExplainAccessKey = "windowsDidExplainAccess"

    // MARK: Значения по умолчанию

    public static let defaultWindowsPaddingOuter: CGFloat = 8
    public static let defaultWindowsPaddingGap: CGFloat = 8
    public static let defaultWindowsSizeIncrement: CGFloat = 20
    /// 150pt — та же величина, что резервирует Loop под полосу Stage Manager.
    public static let defaultStageStripSize: CGFloat = 150
    public static let defaultRadialMenuRadius: CGFloat = 50
    public static let defaultRadialMenuThickness: CGFloat = 22
    /// Задержка открытия кольца по умолчанию.
    ///
    /// Не ноль, потому что триггер по умолчанию — Control, а он занят: ⌃C в терминале,
    /// ⌃Tab, ⌃-клик, наши же ⌃⌥+стрелки. При нулевой задержке кольцо моргало бы на
    /// каждом из них. За 0,25 с человек успевает дожать вторую клавишу, и ветка
    /// «поверх триггера появилась чужая клавиша» отменяет открытие до показа.
    /// Кому триггером служит Fn, задержку можно вернуть в ноль ползунком.
    public static let defaultRadialMenuTriggerDelay: Double = 0.25

    // MARK: Чтение

    /// Вкладка «Окна» включена пользователем. По умолчанию — да; выключение полностью
    /// снимает мониторы событий и хоткеи (нулевая нагрузка, если функция не нужна).
    public static var windowsEnabled: Bool {
        UserDefaults.standard.object(forKey: windowsEnabledKey) as? Bool ?? true
    }

    /// Отступы раскладки. Внешние отступы одинаковы со всех сторон — отдельные значения
    /// по сторонам модель поддерживает, UI пока даёт один слайдер.
    public static var windowPadding: WindowPadding {
        let enabled = UserDefaults.standard.object(forKey: windowsPaddingEnabledKey) as? Bool ?? false
        let outer = clamp(cgFloat(windowsPaddingOuterKey, default: defaultWindowsPaddingOuter), 0, 100)
        let gap = clamp(cgFloat(windowsPaddingGapKey, default: defaultWindowsPaddingGap), 0, 100)
        return WindowPadding(enabled: enabled, top: outer, bottom: outer,
                             left: outer, right: outer, window: gap)
    }

    /// Шаг «увеличить»/«уменьшить», 5...50 pt.
    public static var windowsSizeIncrement: CGFloat {
        clamp(cgFloat(windowsSizeIncrementKey, default: defaultWindowsSizeIncrement), 5, 50)
    }

    public static var windowsRespectStageManager: Bool {
        UserDefaults.standard.object(forKey: windowsRespectStageManagerKey) as? Bool ?? true
    }

    public static var windowsStageStripSize: CGFloat {
        clamp(cgFloat(windowsStageStripSizeKey, default: defaultStageStripSize), 50, 250)
    }

    /// Не отступать от выреза камеры при раскладке на встроенном экране.
    /// По умолчанию выключено: окно под камерой выглядит сломанным.
    public static var windowsIgnoreNotch: Bool {
        UserDefaults.standard.object(forKey: windowsIgnoreNotchKey) as? Bool ?? false
    }

    public static var windowsHotkeysEnabled: Bool {
        UserDefaults.standard.object(forKey: windowsHotkeysEnabledKey) as? Bool ?? true
    }

    public static var radialMenuEnabled: Bool {
        UserDefaults.standard.object(forKey: radialMenuEnabledKey) as? Bool ?? true
    }

    /// Задержка перед открытием кольца, 0...1 с. Ноль = мгновенно.
    /// Ненулевая задержка нужна тем, у кого триггер — обычный модификатор: иначе
    /// каждое ⌃C моргало бы оверлеем.
    public static var radialMenuTriggerDelay: Double {
        min(max(UserDefaults.standard.object(forKey: radialMenuTriggerDelayKey) as? Double
                ?? defaultRadialMenuTriggerDelay, 0), 1)
    }

    /// Радиус кольца, 30...50 pt.
    public static var radialMenuRadius: CGFloat {
        clamp(cgFloat(radialMenuRadiusKey, default: defaultRadialMenuRadius), 30, 50)
    }

    /// Толщина кольца, 10...35 pt. Инвариант `thickness <= radius - 1` держит UI.
    public static var radialMenuThickness: CGFloat {
        let value = clamp(cgFloat(radialMenuThicknessKey, default: defaultRadialMenuThickness), 10, 35)
        return min(value, radialMenuRadius - 1)
    }

    // MARK: Вспомогательные

    private static func cgFloat(_ key: String, default fallback: CGFloat) -> CGFloat {
        guard let value = UserDefaults.standard.object(forKey: key) as? Double else { return fallback }
        return CGFloat(value)
    }

    private static func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
        min(max(value, low), high)
    }
}
