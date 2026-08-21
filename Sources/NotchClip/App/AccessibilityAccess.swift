import AppKit
import ApplicationServices
import Observation
import NotchClipCore

// ============================================================
// AccessibilityAccess — единственное системное разрешение вкладки «Окна»
// (kTCCServiceAccessibility) плюс разведка системных настроек, с которыми
// раскладка окон конкурирует.
//
// ПОЧЕМУ ОТДЕЛЬНЫЙ КЛАСС. До вкладки «Окна» приложение не просило Accessibility
// вообще: единственным разрешением был доступ к буферу обмена. Менеджер буфера,
// внезапно требующий «управление компьютером», выглядит подозрительно — поэтому
// вся работа с разрешением собрана в одном месте и построена вокруг честного
// порядка: сначала наш экран с объяснением (UI зовёт markExplained()), только
// потом системный промпт (requestAccess()). Спека, AC1.
//
// КАК ЛОВИМ ВЫДАЧУ БЕЗ ПЕРЕЗАПУСКА (AC2 — не дольше 2 секунд). Два механизма:
//   * основной — DistributedNotificationCenter на недокументированное имя
//     "com.apple.accessibility.api". Уведомление приходит при изменении
//     разрешения у ЛЮБОГО приложения и ОПЕРЕЖАЕТ обновление AXIsProcessTrusted(),
//     поэтому перед перечитыванием ждём 250 мс и доверяем не факту уведомления,
//     а перечитанному значению;
//   * страховочный — поллинг раз в 1.5 с, живущий ТОЛЬКО пока разрешение
//     не выдано. Как только выдано — останавливается (панель в покое = 0% CPU,
//     AC15). Если разрешение потом отзовут — поллинг поднимется обратно.
// Худший случай выдачи: ~1.5 с поллинга или 0.25 с по уведомлению — в бюджет AC2 влезаем.
//
// ЧЕГО КЛАСС СОЗНАТЕЛЬНО НЕ ДЕЛАЕТ.
//   * Не пишет в com.apple.WindowManager. Конфликт с нативным тайлингом мы
//     определяем и объясняем, а тумблер двигает пользователь — принципиальное
//     решение спеки (AC17). Rectangle гасит системные ключи молча; мы так не делаем,
//     поэтому здесь нет ни одного сеттера в чужой домен.
//   * Не зовёт tccutil молча на старте. Loop сбрасывает запись TCC перед каждым
//     повторным запросом (лечит протухшую подпись), но у пользователя, у которого
//     всё работало, молчаливый сброс — это регресс: разрешение исчезает без спроса.
//     У нас это отдельный явный метод resetAndRequestAccess() под кнопкой
//     «не помогло — сбросить и запросить заново».
//   * Не вычитает ширину полосы Stage Manager из рабочей области — отдаёт только
//     факты (включён / полоса видна / с какой стороны), арифметику делает движок.
// ============================================================

@MainActor
@Observable
final class AccessibilityAccess {

    static let shared = AccessibilityAccess()

    // MARK: - Вложенные типы
    //
    // Типы намеренно вложены в класс: вкладку «Окна» собирают несколько
    // параллельных фаз, и короткие имена вроде StageStripSide на верхнем уровне
    // рискуют столкнуться с одноимёнными типами движка раскладки.

    /// Сторона экрана, на которой сидит полоса Stage Manager.
    enum StageStripSide: String, Sendable, Equatable {
        case left
        case right
    }

    /// Снимок настроек нативного тайлинга macOS 15+ (домен `com.apple.WindowManager`).
    struct NativeTilingState: Sendable, Equatable {
        /// `EnableTilingByEdgeDrag` — «Перетягивать окна к левому или правому краю экрана».
        var dragToSide: Bool
        /// `EnableTopTilingByEdgeDrag` — «Перетягивать окна к строке меню, чтобы заполнить экран».
        var dragToTop: Bool
        /// `EnableTilingOptionAccelerator` — «Создавать плитки при перетягивании с ⌥».
        var optionAccelerator: Bool
        /// `EnableTiledWindowMargins` — «Отображать окна-плитки с полями». На наши
        /// раскладки не влияет, но объясняет, откуда у нативных плиток берётся зазор.
        var tiledMargins: Bool

        /// Хотя бы один способ нативного снаппинга включён — есть о чём предупредить.
        var conflicts: Bool { dragToSide || dragToTop || optionAccelerator }

        /// Что именно включено — готовый список для баннера, чтобы UI не разбирал флаги.
        var enabledOptionTitles: [String] {
            var titles: [String] = []
            if dragToSide { titles.append("Перетягивание к левому или правому краю") }
            if dragToTop { titles.append("Перетягивание к строке меню") }
            if optionAccelerator { titles.append("Перетягивание с клавишей ⌥") }
            return titles
        }

        /// Состояние «как из коробки»: все четыре тумблера в System Settings включены.
        /// Это же значение — безопасный дефолт до первого refresh().
        static let allEnabled = NativeTilingState(dragToSide: true, dragToTop: true,
                                                  optionAccelerator: true, tiledMargins: true)
    }

    /// Снимок Stage Manager — сырые факты для движка раскладки.
    struct StageManagerState: Sendable, Equatable {
        /// `GloballyEnabled` — Stage Manager включён.
        var enabled: Bool
        /// Полоса миниатюр показана (то есть `AutoHide` выключен).
        var stripVisible: Bool
        /// С какой стороны экрана полоса.
        var side: StageStripSide

        /// Полоса реально отъедает место: только в этом случае движку есть что вычитать.
        /// `visibleFrame` полосу Stage Manager не учитывает — это известная дыра AppKit.
        var occupiesSpace: Bool { enabled && stripVisible }

        static let disabled = StageManagerState(enabled: false, stripVisible: false, side: .left)
    }

    // MARK: - Наблюдаемое состояние

    /// Доступ выдан прямо сейчас. Источник истины — `AXIsProcessTrusted()`, а не факт
    /// уведомления и не наша память о том, что когда-то разрешали.
    private(set) var isGranted: Bool = AXIsProcessTrusted()

    /// Наш экран объяснения уже показывали хотя бы раз. Переживает перезапуск:
    /// объяснять одно и то же при каждом открытии вкладки — навязчиво.
    private(set) var didExplain: Bool = UserDefaults.standard.bool(forKey: Settings.windowsDidExplainAccessKey)

    /// Системный промпт уже вызывали хотя бы раз. Важно для UI: macOS показывает
    /// диалог «Открыть настройки» ровно один раз на запись в TCC — повторный
    /// `AXIsProcessTrustedWithOptions` не покажет ничего, и кнопка «Разрешить доступ»
    /// будет выглядеть сломанной. После первого раза ведём в настройки сами.
    private(set) var didPrompt: Bool = UserDefaults.standard.bool(forKey: AccessibilityAccess.didPromptKey)

    /// Идёт сброс записи TCC — UI гасит кнопку крайнего средства на это время.
    private(set) var isResetting: Bool = false

    /// Настройки нативного тайлинга. Обновляется в `refresh()`.
    private(set) var nativeTiling: NativeTilingState = .allEnabled

    /// Состояние Stage Manager. Обновляется в `refresh()`.
    private(set) var stageManager: StageManagerState = .disabled

    // MARK: - Константы для UI

    /// Deep link в «Универсальный доступ».
    static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")

    /// Текстовый фолбэк к deep link. Обязателен: схема `x-apple.systempreferences`
    /// не бросает исключений и возвращает true даже когда панель не нашлась, так что
    /// «не открылось» мы обнаружить не можем — пользователь должен видеть путь словами.
    static let accessibilitySettingsPath =
        "Системные настройки → Конфиденциальность и безопасность → Универсальный доступ"

    /// Deep link в «Рабочий стол и Dock» — там живут тумблеры нативного тайлинга.
    static let tilingSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.Desktop-Settings.extension")

    static let tilingSettingsPath = "Системные настройки → Рабочий стол и Dock → Окна"

    /// Честная подпись к кнопке крайнего средства — пользователь должен понимать,
    /// что нажатие удалит существующую запись, а не «починит» её.
    static let resetExplanation = """
        Удалит запись M.I.L.O. Toolkit из списка «Универсальный доступ» и запросит \
        разрешение заново. Нужно только в одном случае: тумблер в системных настройках \
        включён, а доступа всё равно нет — так бывает, когда после обновления приложения \
        сменилась подпись и старая запись перестала действовать, оставшись в списке.
        """

    // MARK: - Внутреннее

    /// Недокументированное уведомление: система шлёт его при изменении списка
    /// доверенных приложений. Не является API — поэтому оно у нас страхуется поллингом,
    /// а не заменяет его.
    private static let accessibilityChangedNotification = Notification.Name("com.apple.accessibility.api")

    /// Уведомление опережает обновление `AXIsProcessTrusted()`: без паузы перечитаем
    /// старое значение и решим, что разрешения нет.
    private static let notificationSettleDelay: Duration = .milliseconds(250)

    /// Интервал страховочного поллинга. 1.5 с укладывается в бюджет AC2 (2 с)
    /// и при этом не будит систему чаще, чем нужно.
    private static let pollInterval: Duration = .milliseconds(1500)

    private static let windowManagerDomain = "com.apple.WindowManager"
    private static let dockDomain = "com.apple.dock"

    /// Ключ только для этого класса — в NotchClipCore.Settings ему делать нечего:
    /// это не пользовательская настройка, а служебная отметка о показе системного диалога.
    private static let didPromptKey = "windowsDidPromptAccess"

    /// Бандл-ID фиксирован в scripts/build_and_package.sh и менять его нельзя
    /// (к нему привязано выданное разрешение на буфер обмена). Фолбэк нужен для
    /// запуска через `swift run`, где бандла нет.
    private static let fallbackBundleID = "com.notchclip.app"

    private var notificationObserver: NSObjectProtocol?
    private var pollTask: Task<Void, Never>?
    /// Наблюдение запущено. Пока false — поллинг не поднимаем даже после requestAccess().
    private var isWatching = false

    private init() {}

    // MARK: - Жизненный цикл

    /// Начать отслеживание. Идемпотентен. Зовётся один раз при старте приложения
    /// (имеет смысл только когда вкладка «Окна» включена в настройках).
    func start() {
        guard !isWatching else { return }
        isWatching = true

        notificationObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.accessibilityChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Уведомление приходит на изменение у любого приложения и раньше, чем
            // обновится AXIsProcessTrusted() — ждём и перечитываем реальное значение.
            Task { @MainActor in
                try? await Task.sleep(for: Self.notificationSettleDelay)
                self?.refreshGranted()
            }
        }

        refresh()
        startPollingIfNeeded()
    }

    /// Снять наблюдение и погасить поллинг (например, если пользователь выключил
    /// вкладку «Окна» в настройках — незачем будить систему ради выключенной функции).
    func stop() {
        isWatching = false
        pollTask?.cancel()
        pollTask = nil
        if let observer = notificationObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            notificationObserver = nil
        }
    }

    /// Перечитать всё разом. Дёшево; UI зовёт при открытии вкладки, чтобы баннеры
    /// не показывали вчерашнюю картину.
    func refresh() {
        refreshGranted()
        refreshSystemState()
    }

    // MARK: - Статус разрешения

    /// Тихая проверка без побочных эффектов: `AXIsProcessTrusted()` ничего не показывает
    /// пользователю и её можно звать сколько угодно.
    private func refreshGranted() {
        let granted = AXIsProcessTrusted()
        guard granted != isGranted else { return }
        isGranted = granted
        if granted {
            // Разрешение есть — поллинг больше не нужен никогда.
            pollTask?.cancel()
            pollTask = nil
        } else {
            // Разрешение отозвали в системных настройках — возвращаем страховку.
            startPollingIfNeeded()
        }
    }

    /// Страховочный поллинг живёт ровно до момента выдачи разрешения.
    private func startPollingIfNeeded() {
        guard isWatching, !isGranted, pollTask == nil else { return }
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard !Task.isCancelled, let self, self.isWatching else { return }
                self.refreshGranted()
                if self.isGranted { return }
            }
        }
    }

    // MARK: - Запрос разрешения

    /// UI зовёт это, когда показал собственный экран объяснения. Отдельный метод,
    /// а не сайд-эффект requestAccess(): порядок «объяснили → попросили» должен быть
    /// виден в коде вьюхи, а не подразумеваться.
    func markExplained() {
        guard !didExplain else { return }
        didExplain = true
        UserDefaults.standard.set(true, forKey: Settings.windowsDidExplainAccessKey)
    }

    /// Системный промпт. Вызывать только после собственного объяснения (AC1).
    func requestAccess() {
        guard !isGranted else { return }
        markExplained()

        // takeUnretainedValue, а не takeRetainedValue: kAXTrustedCheckOptionPrompt —
        // глобальная константа фреймворка, ссылка не наша, освобождать её нельзя
        // (Rectangle здесь делает takeRetainedValue — это лишний release).
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        // Возвращаемое значение сознательно игнорируем: AXUIElement.h прямым текстом —
        // "Prompting occurs asynchronously and does not affect the return value",
        // то есть здесь всё ещё старый статус. Реальную выдачу ловят наблюдатель и поллинг.
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)

        if !didPrompt {
            didPrompt = true
            UserDefaults.standard.set(true, forKey: Self.didPromptKey)
        }
        startPollingIfNeeded()
    }

    /// Крайнее средство: удалить запись приложения в TCC и запросить разрешение заново.
    /// UI показывает это только как «не помогло — сбросить и запросить заново», с
    /// текстом `resetExplanation`. Молча на старте не звать никогда.
    func resetAndRequestAccess() {
        guard !isResetting else { return }
        isResetting = true
        let bundleID = Bundle.main.bundleIdentifier ?? Self.fallbackBundleID

        Task { @MainActor [weak self] in
            await Self.runTCCReset(bundleID: bundleID)
            // Та же пауза, что и после уведомления: даём tccd разнести изменение,
            // иначе AXIsProcessTrusted() может отдать ещё старое true, и requestAccess()
            // молча выйдет по своему guard, не показав промпт.
            try? await Task.sleep(for: Self.notificationSettleDelay)
            guard let self else { return }
            self.isResetting = false
            // После сброса запись исчезла — статус заведомо false, перечитываем и просим.
            self.refreshGranted()
            // Сброс возвращает нас в состояние «промпта ещё не было»: система снова
            // покажет диалог, и кнопка «Разрешить доступ» опять имеет смысл.
            self.didPrompt = false
            UserDefaults.standard.set(false, forKey: Self.didPromptKey)
            self.requestAccess()
        }
    }

    /// tccutil запускается вне главного потока: это внешний процесс, и блокировать
    /// им UI нельзя. Ошибки глотаем — сброс либо сработал, либо нет, и в обоих случаях
    /// следующий шаг один и тот же (системный промпт).
    private nonisolated static func runTCCReset(bundleID: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                process.arguments = ["reset", "Accessibility", bundleID]
                // Вывод в /dev/null: tccutil пишет в stdout служебные строки,
                // засорять ими лог приложения незачем.
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    process.waitUntilExit()
                } catch {
                    NSLog("AccessibilityAccess: tccutil reset не запустился: \(error)")
                }
                continuation.resume()
            }
        }
    }

    // MARK: - Системные настройки

    /// Открыть панель «Универсальный доступ». Возврат `false` означает только то,
    /// что URL не удалось разобрать: успешное открытие панели проверить нельзя —
    /// см. комментарий к `accessibilitySettingsPath`.
    @discardableResult
    func openAccessibilitySettings() -> Bool {
        guard let url = Self.accessibilitySettingsURL else { return false }
        return NSWorkspace.shared.open(url)
    }

    /// Открыть «Рабочий стол и Dock» — раздел «Окна» с тумблерами нативного тайлинга.
    /// Переключает их пользователь: приложение системные настройки не меняет (AC17).
    @discardableResult
    func openTilingSettings() -> Bool {
        guard let url = Self.tilingSettingsURL else { return false }
        return NSWorkspace.shared.open(url)
    }

    // MARK: - Разведка чужих доменов

    /// Момент последнего чтения системного состояния — для TTL ниже.
    @ObservationIgnored private var systemStateReadAt: ContinuousClock.Instant?

    /// Перечитать состояние Stage Manager и нативного тайлинга, но не чаще раза в секунду.
    ///
    /// Движок раскладки зовёт это перед каждой раскладкой: Stage Manager включают из
    /// Центра управления, не заходя в нашу вкладку, и без обновления окно заехало бы
    /// под полосу миниатюр. Дроссель нужен, потому что хоткей могут держать зажатым,
    /// а чтение чужого домена настроек стоит похода в cfprefsd.
    func refreshSystemStateIfStale(ttl: Duration = .seconds(1)) {
        let now = ContinuousClock.now
        if let last = systemStateReadAt, now - last < ttl { return }
        systemStateReadAt = now
        refreshSystemState()
    }

    private func refreshSystemState() {
        // Домены чужие, и cfprefsd отдаёт процессу закешированный снимок: без
        // синхронизации мы будем показывать состояние на момент первого чтения,
        // хотя пользователь уже сходил в системные настройки и всё переключил.
        _ = CFPreferencesAppSynchronize(Self.windowManagerDomain as CFString)
        _ = CFPreferencesAppSynchronize(Self.dockDomain as CFString)

        let windowManager = UserDefaults(suiteName: Self.windowManagerDomain)
        let dock = UserDefaults(suiteName: Self.dockDomain)

        // КРИТИЧНО: отсутствие ключа означает ВКЛЮЧЕНО, а не выключено. Тумблеры
        // в System Settings включены из коробки, и ключ появляется в домене только
        // когда пользователь их трогал: на этой машине ключей EnableTiling* физически
        // нет, а фича работает. Loop здесь пишет `?? false` и считает системный
        // снаппинг выключенным, когда он включён — этот баг не копируем.
        nativeTiling = NativeTilingState(
            dragToSide: Self.flag(windowManager, "EnableTilingByEdgeDrag", missing: true),
            dragToTop: Self.flag(windowManager, "EnableTopTilingByEdgeDrag", missing: true),
            optionAccelerator: Self.flag(windowManager, "EnableTilingOptionAccelerator", missing: true),
            tiledMargins: Self.flag(windowManager, "EnableTiledWindowMargins", missing: true)
        )

        // У Stage Manager дефолты обратные: сам он выключен, пока GloballyEnabled не
        // появился, а отсутствующий AutoHide трактуем как «полоса скрыта». Это
        // безопасная сторона ошибки — не вычесть лишнего из рабочей области.
        let stageEnabled = Self.flag(windowManager, "GloballyEnabled", missing: false)
        let autoHide = Self.flag(windowManager, "AutoHide", missing: true)

        // Полоса Stage Manager становится напротив Dock: Dock слева — полоса справа.
        // При нижнем (и любом неожиданном) положении Dock полоса слева.
        let side: StageStripSide = (dock?.string(forKey: "orientation") == "left") ? .right : .left

        stageManager = StageManagerState(enabled: stageEnabled,
                                         stripVisible: !autoHide,
                                         side: side)
    }

    /// Чтение булева ключа из чужого домена. `missing` — значение при отсутствии ключа;
    /// у каждого ключа оно своё, поэтому дефолт задаётся вызывающим, а не здесь.
    /// NSNumber разбираем явно: в plist тумблер может лежать и как bool, и как 0/1.
    private static func flag(_ defaults: UserDefaults?, _ key: String, missing: Bool) -> Bool {
        guard let raw = defaults?.object(forKey: key) else { return missing }
        if let value = raw as? Bool { return value }
        if let number = raw as? NSNumber { return number.boolValue }
        return missing
    }
}
