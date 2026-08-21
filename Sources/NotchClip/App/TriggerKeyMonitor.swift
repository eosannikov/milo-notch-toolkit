import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import IOKit.hidsystem
import NotchClipCore

// Клавиша-триггер с удержанием: открывает радиальное меню, пока клавиша зажата.
//
// ПОЧЕМУ CGEventTap, А НЕ CARBON И НЕ NSEvent.
// Carbon RegisterEventHotKey не умеет привязываться к голому модификатору и не видит
// Globe/Fn вообще. NSEvent.addGlobalMonitorForEvents видит всё, но документация Apple
// прямым текстом запрещает менять или задерживать событие — а нам нужно ПОГЛОТИТЬ
// нажатие Globe, иначе поверх кольца откроется эмодзи-пикер. Единственный механизм,
// который умеет и видеть, и глотать, — CGEvent.tapCreate с options: .defaultTap.
//
// РАЗРЕШЕНИЯ. .defaultTap покрывается тем же «Универсальным доступом», который и так
// нужен для управления окнами. Пользователь увидит ОДНУ строку в системных настройках.
// Поэтому здесь СОЗНАТЕЛЬНО НЕ вызывается CGRequestListenEventAccess() и не создаётся
// ни одного .listenOnly-тапа: любой из них добавил бы вторую строку «Мониторинг ввода».
//
// ПОТОК. Тап живёт в runloop EventTapThread (.userInteractive), см. комментарий там.
// Всё состояние ниже, кроме явно помеченного, читается и пишется ТОЛЬКО на этом потоке —
// поэтому локов почти нет. Обращения снаружи маршалятся через EventTapThread.perform.
final class TriggerKeyMonitor: @unchecked Sendable {

    // MARK: - Колбэки для интеграции
    //
    // Все вызываются на главном потоке и в гарантированном порядке
    // (DispatchQueue.main.async держит FIFO, в отличие от Task { @MainActor }).

    /// Меню пора показать: триггер удержан дольше задержки.
    var onOpen: (() -> Void)?
    /// Выделение сменилось. Ретранслируется из updateSelection(_:).
    var onDirectionChange: ((WindowDirection?) -> Void)?
    /// Триггер отпущен — применить раскладку. nil = пользователь ничего не выбрал.
    var onCommit: ((WindowDirection?) -> Void)?
    /// Отмена без перемещения окна: Escape, чужая клавиша, смена Space, сон, watchdog.
    var onCancel: (() -> Void)?
    /// Тап снят окончательно (нет доверия Accessibility либо сработал ограничитель
    /// рестартов). Опционально — чтобы UI мог честно сказать, что триггер не работает.
    var onDisabled: (() -> Void)?

    // MARK: - Клавиша-триггер (хранение)

    /// Триггер по умолчанию — Control.
    ///
    /// Loop берёт Globe/Fn, потому что эта клавиша больше ни для чего не занята.
    /// Control занят, и это осознанный размен: он есть на любой клавиатуре, включая
    /// внешние без Fn, и его удобнее держать большим пальцем. Плата — ненулевая
    /// задержка открытия по умолчанию (см. defaultRadialMenuTriggerDelay), иначе
    /// кольцо моргало бы на каждом ⌃C. Клавиша меняется в настройках.
    static let defaultTriggerKeyCodes: Set<CGKeyCode> = [CGKeyCode(kVK_Control)]

    /// Допустимые триггеры — только модификаторы, как в Loop. Обычная клавиша в роли
    /// триггера означала бы, что её нельзя набрать; а Caps Lock (57) исключён намеренно:
    /// система шлёт его как СОСТОЯНИЕ переключателя, а не как «клавиша нажата».
    static let allowedTriggerKeyCodes: Set<CGKeyCode> = [
        CGKeyCode(kVK_Command), CGKeyCode(kVK_RightCommand),
        CGKeyCode(kVK_Shift), CGKeyCode(kVK_RightShift),
        CGKeyCode(kVK_Option), CGKeyCode(kVK_RightOption),
        CGKeyCode(kVK_Control), CGKeyCode(kVK_RightControl),
        CGKeyCode(kVK_Function)
    ]

    /// Привести правые модификаторы к левым.
    ///
    /// Событие несёт сторону, которую человек реально нажал (маски NX_DEVICE*),
    /// а в настройках триггер хранится в «левой» форме. Без нормализации триггер,
    /// записанный как Control, не срабатывал бы на правом Control — и человек решил
    /// бы, что настройка сломана. Различать стороны специально мы не даём: выигрыш
    /// узкий, а «работает только одна из двух одинаковых клавиш» — плохой сюрприз.
    static func normalizeSides(_ codes: Set<CGKeyCode>) -> Set<CGKeyCode> {
        var result: Set<CGKeyCode> = []
        for code in codes {
            switch Int(code) {
            case kVK_RightCommand: result.insert(CGKeyCode(kVK_Command))
            case kVK_RightShift:   result.insert(CGKeyCode(kVK_Shift))
            case kVK_RightOption:  result.insert(CGKeyCode(kVK_Option))
            case kVK_RightControl: result.insert(CGKeyCode(kVK_Control))
            default:               result.insert(code)
            }
        }
        return result
    }

    /// Максимум клавиш в триггере — столько же, сколько у Loop.
    static let maxTriggerKeys = 5

    /// Текущий триггер из настроек. Хранится массивом keyCode'ов в UserDefaults,
    /// ключ — NotchClipCore.Settings.radialMenuTriggerKey. Мусор и неподдерживаемые
    /// клавиши отбрасываются молча: сломанная настройка не должна выключать функцию.
    static var triggerKeyCodes: Set<CGKeyCode> {
        let raw = UserDefaults.standard.array(forKey: NotchClipCore.Settings.radialMenuTriggerKey) ?? []
        let codes = raw.compactMap { value -> CGKeyCode? in
            guard let number = value as? NSNumber else { return nil }
            let intValue = number.intValue
            guard intValue >= 0, intValue <= Int(CGKeyCode.max) else { return nil }
            let code = CGKeyCode(intValue)
            return allowedTriggerKeyCodes.contains(code) ? code : nil
        }
        let result = Set(codes.prefix(maxTriggerKeys))
        return result.isEmpty ? defaultTriggerKeyCodes : result
    }

    /// Триггер в виде, удобном экрану настроек.
    static var triggerOptions: Set<TriggerKeyOption> {
        TriggerKeyOption.options(from: triggerKeyCodes)
    }

    /// Записать триггер, выбранный на экране настроек. Пустой набор игнорируем:
    /// триггер без клавиш означал бы молча выключенное кольцо при включённом тумблере.
    static func setTriggerOptions(_ options: Set<TriggerKeyOption>) {
        guard !options.isEmpty else { return }
        setTriggerKeyCodes(TriggerKeyOption.codes(from: options))
    }

    /// Записать триггер. Нужен экрану настроек — чтобы формат хранения
    /// знало ровно одно место.
    static func setTriggerKeyCodes(_ codes: Set<CGKeyCode>) {
        let filtered = normalizeSides(codes).filter { allowedTriggerKeyCodes.contains($0) }.prefix(maxTriggerKeys)
        UserDefaults.standard.set(filtered.map { Int($0) }.sorted(), forKey: NotchClipCore.Settings.radialMenuTriggerKey)
    }

    // MARK: - Константы

    /// Globe как «клавиша эмодзи» — 179 (0xB3), приезжает keyDown/keyUp.
    /// Это ОТДЕЛЬНАЯ сущность от Fn-модификатора (keyCode 63, flagsChanged):
    /// одно физическое нажатие 🌐 порождает и то, и другое.
    private static let globeEmojiKey: CGKeyCode = 179
    private static let escapeKey = CGKeyCode(kVK_Escape)

    /// Не более 5 рестартов за скользящее окно в 2 с (AC15). Без ограничителя
    /// системный сбой даёт бесконечный цикл «выключили — включили», который
    /// молча жжёт батарею.
    private static let maxRestarts = 5
    private static let restartWindow: CFTimeInterval = 2
    /// Сколько раз подряд пробовать поднять умерший mach-порт, прежде чем сдаться.
    private static let maxPortRecreates = 3
    /// Health-check раз в 5 с: тап бывает «не nil, но мёртвый» (silent disable race
    /// после переподписи бинарника), и узнать об этом можно только опросом.
    private static let healthCheckInterval: TimeInterval = 5
    /// Опрос живого состояния модификаторов, пока меню открыто.
    private static let watchdogInterval: TimeInterval = 0.5
    /// Абсолютный потолок жизни меню. 15 с удержания — это не задумчивый
    /// пользователь, а потерянный key-up.
    private static let maxOpenDuration: CFTimeInterval = 15
    /// TTL кэша системных шорткатов: CopySymbolicHotKeys недешёвый вызов.
    private static let symbolicHotkeysTTL: CFTimeInterval = 30

    /// Клавиши, которые на клавиатурах Apple ВСЕГДА несут паразитный maskSecondaryFn,
    /// даже когда Fn не нажат. Настоящий Fn приходит через flagsChanged с keyCode 63,
    /// которого в этом наборе нет — на этом и строится нормализация.
    private static let fnSpecialKeys: Set<CGKeyCode> = {
        var keys: Set<CGKeyCode> = [
            CGKeyCode(kVK_LeftArrow), CGKeyCode(kVK_RightArrow),
            CGKeyCode(kVK_UpArrow), CGKeyCode(kVK_DownArrow),
            CGKeyCode(kVK_ForwardDelete), CGKeyCode(kVK_Help)
        ]
        let functionKeys = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
            kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
        ]
        functionKeys.forEach { keys.insert(CGKeyCode($0)) }
        return keys
    }()

    // MARK: - Состояние потока тапа

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var healthTimer: Timer?
    private var watchdogTimer: Timer?
    private var openTimer: Timer?

    /// Клавиши триггера, снятые с настроек на момент старта/reload.
    private var triggerKeys: Set<CGKeyCode> = TriggerKeyMonitor.defaultTriggerKeyCodes
    /// «Истинное» состояние флагов: из него вычитается паразитный Fn.
    private var effectiveFlags: CGEventFlags = []
    /// Обычные (не модификаторы) зажатые клавиши — для точного совпадения множества.
    private var pressedRegularKeys: Set<CGKeyCode> = []
    private var isOpen = false
    private var openPending = false
    /// После принудительного закрытия меню не переоткрывается, пока триггер
    /// физически не отпустят. Иначе отпускание чужой клавиши (⌘ в ⌘⇥) немедленно
    /// вернуло бы кольцо поверх переключателя приложений.
    private var suppressedUntilRelease = false
    private var openedAt: CFAbsoluteTime = 0
    /// Доверяем ли CGEventSource.flagsState для текущего триггера — см. watchdogTick().
    private var liveFlagsTrusted = false
    private var restartTimestamps: [CFAbsoluteTime] = []
    private var portRecreateCount = 0
    private var disabledByUserInput = false
    private var symbolicHotkeys: Set<SymbolicHotkey> = []
    private var symbolicHotkeysStamp: CFAbsoluteTime = 0

    // MARK: - Состояние главного потока

    /// Последнее выделение радиального меню. Пишется и читается ТОЛЬКО на главном
    /// потоке — поэтому в onCommit попадает максимально свежее значение.
    private var currentSelection: WindowDirection?
    private var mouseMonitors: [Any] = []
    private var mouseAnchor: CGPoint = .zero
    /// Токены подписок вместе с их центрами: у NSWorkspace свой центр, снимать
    /// подписку надо в том же, где её ставили.
    private var notificationTokens: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    // MARK: - Общее состояние (два потока)

    private let stateLock = NSLock()
    private var running = false
    /// AC11: следующее событие Globe(179) пропускать насквозь.
    /// Пишется с главного потока (наблюдатель мыши), читается с потока тапа.
    /// Сбрасывается в true только при фактическом потреблении события 179 —
    /// именно поэтому переживает закрытие меню и корректно глотает key-up,
    /// который приходит уже ПОСЛЕ flagsChanged с отпущенным Fn.
    private var canPassthroughNextSpecialEvent = true

    // MARK: - Жизненный цикл

    var isRunning: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return running
    }

    /// Запуск. Тап не создаётся, если функция выключена или нет доверия Accessibility:
    /// tapCreate в этом случае всё равно вернёт nil, а вкладка покажет экран разрешения.
    func start() {
        guard !isRunning else { return }
        guard NotchClipCore.Settings.windowsEnabled, NotchClipCore.Settings.radialMenuEnabled else { return }
        guard AXIsProcessTrusted() else { return }

        setRunning(true)
        registerObservers()
        EventTapThread.shared.perform { [weak self] in
            guard let self else { return }
            // Явный старт — единственный момент, когда счётчики сбоев обнуляются.
            self.restartTimestamps.removeAll()
            self.portRecreateCount = 0
            self.createTap()
        }
    }

    /// Останов.
    ///
    /// Два неочевидных момента, каждый из которых был реальным дефектом.
    ///
    /// Первое: порт тапа инвалидируется ЗДЕСЬ, синхронно, а не блоком на потоке тапа.
    /// tapCreate получает `Unmanaged.passUnretained(self)` и объект не ретейнит,
    /// а вызывающий отпускает последнюю ссылку сразу после stop(). Асинхронный
    /// teardown к тому моменту увидел бы `self == nil` и не выполнился НИКОГДА:
    /// порт остался бы включённым в runloop, и его C-колбэк на каждом нажатии
    /// клавиши воскрешал бы освобождённую память. CFMachPortInvalidate можно
    /// звать с любого потока — этим и пользуемся.
    ///
    /// Второе: снятие подписок БЕЗУСЛОВНОЕ, до guard'а. Пути отказа
    /// (tapCreate вернул nil, порт не оживает, исчерпан бюджет рестартов)
    /// оставляют running == false при уже зарегистрированных обзёрверах —
    /// с guard'ом впереди они пережили бы объект и продолжали будить поток тапа
    /// на каждой смене Space.
    func stop() {
        unregisterObservers()
        endMouseObservation()
        currentSelection = nil

        // Инвалидация порта — синхронно и до потери ссылки на объект.
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }

        guard isRunning else {
            // Даже если формально не запущены, остатки могли остаться после отказа.
            teardownRemnants()
            return
        }
        setRunning(false)

        // Оставшееся снимаем на потоке тапа: source принадлежит его runloop'у.
        // Захват self СИЛЬНЫЙ — он и держит объект живым до конца уборки.
        EventTapThread.shared.perform { self.teardown() }
    }

    /// Уборка того, что могло остаться после неудачного старта.
    private func teardownRemnants() {
        stopHealthCheck()
        if let runLoopSource {
            EventTapThread.shared.remove(source: runLoopSource)
            self.runLoopSource = nil
        }
        tap = nil
    }

    /// Перечитать настройки (клавиша-триггер, задержка, вкл/выкл) без перезапуска
    /// приложения. Вызывается экраном настроек.
    func reload() {
        let shouldRun = NotchClipCore.Settings.windowsEnabled && NotchClipCore.Settings.radialMenuEnabled
        if shouldRun {
            if isRunning {
                EventTapThread.shared.perform { [weak self] in
                    guard let self else { return }
                    self.forceClose(resetState: true)
                    self.triggerKeys = TriggerKeyMonitor.triggerKeyCodes
                }
            } else {
                start()
            }
        } else {
            stop()
        }
    }

    /// Интеграция сообщает о смене выделения в радиальном меню
    /// (RadialMenuController.onSelectionChange). Монитор запоминает направление,
    /// чтобы отдать его в onCommit, и ретранслирует наружу — подписчику достаточно
    /// одного объекта на весь цикл радиального меню. Только главный поток.
    func updateSelection(_ direction: WindowDirection?) {
        guard currentSelection != direction else { return }
        currentSelection = direction
        if direction != nil { markMenuUsed() }
        onDirectionChange?(direction)
    }

    // MARK: - Создание и снос тапа

    private func createTap() {
        guard tap == nil, isRunning else { return }

        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.keyUp.rawValue)
            | CGEventMask(1 << CGEventType.flagsChanged.rawValue)

        // Колбэк тапа — C-указатель: захваты запрещены, поэтому self передаётся
        // через userInfo. passUnretained безопасен: монитор живёт столько же,
        // сколько приложение, а порт инвалидируется раньше в teardown().
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<TriggerKeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            return monitor.handle(type: type, event: event)
        }

        // .defaultTap — единственный вариант, умеющий глотать событие.
        // .cgSessionEventTap хватает для всего, включая Globe(179).
        // .tailAppendEventTap дружелюбнее к Karabiner-Elements: тот вставляется
        // в голову цепочки, и вставая в хвост мы видим уже отремапленные события.
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                           place: .tailAppendEventTap,
                                           options: .defaultTap,
                                           eventsOfInterest: mask,
                                           callback: callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()),
              CFMachPortIsValid(port),
              let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            NSLog("TriggerKeyMonitor: не удалось создать event tap — радиальное меню недоступно")
            setRunning(false)
            notifyDisabled()
            return
        }

        EventTapThread.shared.add(source: source)
        CGEvent.tapEnable(tap: port, enable: true)

        tap = port
        runLoopSource = source
        triggerKeys = TriggerKeyMonitor.triggerKeyCodes
        disabledByUserInput = false
        startHealthCheck()
    }

    /// Снятие source и остатков состояния. Порт к этому моменту уже инвалидирован
    /// в stop() — повторная инвалидация безвредна, но CGEvent.tapEnable на мёртвом
    /// порте логирует ошибку, поэтому его здесь нет.
    private func teardown() {
        forceClose(resetState: true)
        stopHealthCheck()
        if let runLoopSource {
            EventTapThread.shared.remove(source: runLoopSource)
            self.runLoopSource = nil
        }
        tap = nil
        pressedRegularKeys.removeAll()
        effectiveFlags = []
    }

    // MARK: - Обработчик событий (поток тапа)

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout:
            // Система решила, что колбэк отвечает слишком долго. Единственный
            // корректный ответ — включить тап обратно, но под ограничителем.
            // Событие ВОЗВРАЩАЕМ: nil здесь проглотил бы чужое нажатие.
            scheduleRestart()
            return Unmanaged.passUnretained(event)

        case .tapDisabledByUserInput:
            // Тап выключили намеренно (в том числе мы сами в teardown).
            // Перезапускать НЕЛЬЗЯ — получится гонка «выключаем — включаем».
            //
            // Но и молчать нельзя: сам он уже не восстановится (disabledByUserInput
            // сбрасывает только createTap, куда не ведёт ни health-check, ни restartTap),
            // а isRunning остаётся true, поэтому start() и reload() выходят по guard.
            // Без уведомления вкладка продолжала бы учить удерживать клавишу-триггер,
            // которой больше нет.
            disabledByUserInput = true
            notifyDisabled()
            return Unmanaged.passUnretained(event)

        case .keyDown, .keyUp, .flagsChanged:
            break

        default:
            return Unmanaged.passUnretained(event)
        }

        // Событие дошло — значит тап живой, и предыдущие попытки его поднять
        // засчитаны как успешные.
        portRecreateCount = 0

        let rawKeyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = normalizedFlags(event.flags, rawKeyCode: rawKeyCode)
        let keyCode = TriggerKeyMonitor.baseKey(rawKeyCode, flags: flags)

        // 1. Globe как клавиша эмодзи. Обрабатывается ДО всего остального и никогда
        //    не попадает в множество нажатых клавиш: физическое нажатие 🌐 даёт
        //    и flagsChanged(63), и keyDown(179), а триггер — только первое.
        //    Иначе множество {63, 179} никогда не совпало бы с триггером {63}.
        if keyCode == TriggerKeyMonitor.globeEmojiKey {
            // Вмешиваться в 179 имеет смысл ТОЛЬКО когда триггер — сама Fn: тогда одно
            // физическое нажатие 🌐 порождает и наш триггер, и запрос эмодзи-пикера,
            // и надо решить, чей он. При любом другом триггере (по умолчанию Control)
            // Globe нас не касается — пропускаем, не трогая флаг пропуска.
            guard triggerKeys.contains(CGKeyCode(kVK_Function)) else {
                return Unmanaged.passUnretained(event)
            }
            return consumeSpecialEvent(event)
        }

        // 2. Escape отменяет операцию и поглощается — иначе её нечем отменить.
        // Escape поглощаем ТОЛЬКО когда кольцо реально на экране. В состоянии openPending
        // (триггер зажат, задержка ещё не истекла) на экране нет ни пикселя, и проглоченный
        // Escape выглядел бы как «клавиша не работает». Открытие всё равно отменяем.
        // Отдельно: key-up Escape не поглощается никогда, так что съедать key-down
        // в невидимом состоянии значило ещё и слать приложению осиротевший key-up.
        if keyCode == TriggerKeyMonitor.escapeKey, type == .keyDown, openPending, !isOpen {
            forceClose()
            return Unmanaged.passUnretained(event)
        }
        if keyCode == TriggerKeyMonitor.escapeKey, type == .keyDown, isOpen {
            forceClose()
            return nil
        }

        // 3. Учёт обычных клавиш.
        if type == .keyDown {
            // Автоповторы состояние не меняют: клавиша и так уже в множестве.
            guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else {
                return Unmanaged.passUnretained(event)
            }
            pressedRegularKeys.insert(keyCode)
            if isOpen || openPending,
               isSystemHotkey(keyCode: keyCode, flags: flags) {
                // Системная комбинация (⌘⇥, ⌃↑, ⇧⌘4): фокус уходит в WindowServer,
                // и key-up модификаторов мы, скорее всего, уже не увидим.
                // Закрываемся и сбрасываем состояние клавиш целиком.
                forceClose(resetState: true)
                return Unmanaged.passUnretained(event)
            }
        } else if type == .keyUp {
            pressedRegularKeys.remove(keyCode)
        }

        evaluate(flags: flags)
        return Unmanaged.passUnretained(event)
    }

    /// AC11: событие Globe(179) не глушится безусловно. Быстрый тап без движения
    /// мыши уходит системе — эмодзи-пикер открывается как обычно. Глотается только
    /// то нажатие, при котором меню реально использовали.
    ///
    /// ПОБОЧНЫЙ ЭФФЕКТ: диктовка, привязанная к двойному нажатию 🌐, в такой сессии
    /// тоже не сработает — второе нажатие мы проглотили. Сказать об этом в подсказке
    /// у настройки триггера.
    private func consumeSpecialEvent(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        stateLock.lock()
        let canPassthrough = canPassthroughNextSpecialEvent
        canPassthroughNextSpecialEvent = true
        stateLock.unlock()
        return canPassthrough ? Unmanaged.passUnretained(event) : nil
    }

    // MARK: - Нормализация

    /// Снимает паразитный maskSecondaryFn.
    ///
    /// На клавиатурах Apple стрелки, F1…F20, forward-delete и Help ВСЕГДА приходят
    /// с этим битом, даже когда Fn не нажат. Наивная проверка flags.contains(.maskSecondaryFn)
    /// решила бы, что триггер удерживается при любом нажатии ← — и кольцо моргало бы
    /// на каждой навигации по тексту.
    ///
    /// Приём Loop: помнить «истинное» состояние флагов и снимать бит, если до этого
    /// события мы Fn нажатым не считали. Настоящий Fn приходит через flagsChanged
    /// с keyCode 63, который в fnSpecialKeys не входит, — значит бит там сохраняется
    /// и попадает в effectiveFlags.
    private func normalizedFlags(_ flags: CGEventFlags, rawKeyCode: CGKeyCode) -> CGEventFlags {
        var filtered = flags
        if TriggerKeyMonitor.fnSpecialKeys.contains(rawKeyCode),
           !effectiveFlags.contains(.maskSecondaryFn) {
            filtered.remove(.maskSecondaryFn)
        }
        effectiveFlags = filtered
        return filtered
    }

    /// Возвращает базовый keyCode: при зажатом Fn стрелки приезжают как
    /// Home/End/PageUp/PageDown, а Delete — как ForwardDelete.
    private static func baseKey(_ keyCode: CGKeyCode, flags: CGEventFlags) -> CGKeyCode {
        guard flags.contains(.maskSecondaryFn) else { return keyCode }
        switch Int(keyCode) {
        case kVK_Home:          return CGKeyCode(kVK_LeftArrow)
        case kVK_End:           return CGKeyCode(kVK_RightArrow)
        case kVK_PageUp:        return CGKeyCode(kVK_UpArrow)
        case kVK_PageDown:      return CGKeyCode(kVK_DownArrow)
        case kVK_ForwardDelete: return CGKeyCode(kVK_Delete)
        default:                return keyCode
        }
    }

    /// Множество нажатых модификаторов по флагам события.
    ///
    /// Сторона (левый/правый) берётся из device-специфичных битов IOKit. Порядок
    /// важен: сначала device-биты, и только если их нет — обобщённый флаг.
    /// Внешние клавиатуры, виртуальные драйверы и синтетические события device-битов
    /// часто не ставят вовсе, и без фолбэка триггер на них просто не срабатывал бы.
    private func modifierKeys(from flags: CGEventFlags) -> Set<CGKeyCode> {
        var result: Set<CGKeyCode> = []
        let raw = flags.rawValue

        // Маски NX_* объявлены в IOLLEvent.h разными целочисленными типами,
        // поэтому приводим их к UInt64 на месте вызова.
        func resolve(left: Int, right: Int, leftMask: UInt64, rightMask: UInt64, generic: CGEventFlags) {
            var seen = false
            if raw & leftMask != 0 { result.insert(CGKeyCode(left)); seen = true }
            if raw & rightMask != 0 { result.insert(CGKeyCode(right)); seen = true }
            if !seen, flags.contains(generic) { result.insert(CGKeyCode(left)) }
        }

        resolve(left: kVK_Control, right: kVK_RightControl,
                leftMask: UInt64(NX_DEVICELCTLKEYMASK), rightMask: UInt64(NX_DEVICERCTLKEYMASK),
                generic: .maskControl)
        resolve(left: kVK_Shift, right: kVK_RightShift,
                leftMask: UInt64(NX_DEVICELSHIFTKEYMASK), rightMask: UInt64(NX_DEVICERSHIFTKEYMASK),
                generic: .maskShift)
        resolve(left: kVK_Option, right: kVK_RightOption,
                leftMask: UInt64(NX_DEVICELALTKEYMASK), rightMask: UInt64(NX_DEVICERALTKEYMASK),
                generic: .maskAlternate)
        resolve(left: kVK_Command, right: kVK_RightCommand,
                leftMask: UInt64(NX_DEVICELCMDKEYMASK), rightMask: UInt64(NX_DEVICERCMDKEYMASK),
                generic: .maskCommand)

        if flags.contains(.maskSecondaryFn) { result.insert(CGKeyCode(kVK_Function)) }
        // Caps Lock (.maskAlphaShift) сознательно не учитываем: это состояние
        // переключателя, а не удержание. Включённый Caps Lock иначе навсегда
        // ломал бы проверку на точное совпадение множества.
        return result
    }

    // MARK: - Машина состояний триггера

    private func evaluate(flags: CGEventFlags) {
        // Стороны нормализуем с обеих сторон сравнения: пользователь выбирает
        // «Control», а не «левый Control».
        let pressed = TriggerKeyMonitor.normalizeSides(modifierKeys(from: flags))
            .union(pressedRegularKeys)
        let trigger = TriggerKeyMonitor.normalizeSides(triggerKeys)
        guard !trigger.isEmpty else { return }

        if pressed == trigger {
            // Точное совпадение множества — именно множества, а не «содержит».
            guard !suppressedUntilRelease, !isOpen, !openPending else { return }
            scheduleOpen()
        } else if pressed.isSuperset(of: trigger) {
            // Поверх триггера появилась чужая клавиша — операция отменяется.
            if isOpen || openPending { forceClose() }
        } else {
            // Триггер больше не зажат целиком — это отпускание.
            suppressedUntilRelease = false
            if isOpen {
                commit()
            } else if openPending {
                cancelPendingOpen()
            }
        }
    }

    private func scheduleOpen() {
        let delay = NotchClipCore.Settings.radialMenuTriggerDelay
        guard delay > 0 else { open(); return }
        // Ненулевая задержка нужна тем, у кого триггер — обычный модификатор:
        // без неё каждое ⌃C моргало бы оверлеем.
        openPending = true
        openTimer?.invalidate()
        openTimer = makeTimer(interval: delay, repeats: false) { [weak self] in
            guard let self, self.openPending else { return }
            self.open()
        }
    }

    private func cancelPendingOpen() {
        openPending = false
        openTimer?.invalidate()
        openTimer = nil
    }

    private func open() {
        cancelPendingOpen()
        isOpen = true
        openedAt = CFAbsoluteTimeGetCurrent()
        // Обновление кэша системных шорткатов НЕЛЬЗЯ делать здесь синхронно:
        // при нулевой задержке триггера (значение по умолчанию) open() вызывается
        // прямо из C-колбэка event tap, а CopySymbolicHotKeys ходит в HIToolbox и
        // читает конфигурацию. Именно такая работа в колбэке даёт
        // .tapDisabledByTimeout и потерянный key-up. Уходим на главный поток.
        DispatchQueue.main.async { [weak self] in
            self?.refreshSymbolicHotkeysIfNeeded()
        }

        // Выясняем, видит ли CGEventSource.flagsState наш триггер прямо сейчас,
        // когда он заведомо зажат. Если нет (на части систем в этот снимок
        // не попадает Fn) — проверку живого состояния в watchdog отключаем,
        // иначе она убивала бы исправно открытое меню через полсекунды.
        liveFlagsTrusted = modifierKeys(from: CGEventSource.flagsState(.combinedSessionState))
            .isSuperset(of: TriggerKeyMonitor.normalizeSides(triggerKeys))

        startWatchdog()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.currentSelection = nil
            self.beginMouseObservation()
            self.onOpen?()
        }
    }

    private func commit() {
        closeInternal()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.endMouseObservation()
            // Выделение читается на главном потоке, где оно и пишется, —
            // значит в onCommit уходит самое свежее значение, без гонки.
            let selection = self.currentSelection
            self.currentSelection = nil
            self.onCommit?(selection)
        }
    }

    /// Принудительное закрытие без перемещения окна.
    /// - Parameter resetState: дополнительно обнулить «истинные» флаги. Нужно там,
    ///   где поток событий заведомо потерян (системный шорткат, сон, рестарт тапа):
    ///   доверять накопленному состоянию клавиш после этого нельзя.
    private func forceClose(resetState: Bool = false) {
        let wasOpen = isOpen
        let wasPending = openPending
        closeInternal()
        if resetState { effectiveFlags = [] }
        // Пока триггер физически не отпустят, меню не переоткрывается.
        if wasOpen || wasPending { suppressedUntilRelease = true }
        guard wasOpen else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.endMouseObservation()
            self.currentSelection = nil
            self.onCancel?()
        }
    }

    /// Страховка «г»: полный сброс нажатых клавиш при КАЖДОМ закрытии.
    /// Никогда не полагаться на то, что key-up обязательно придёт.
    /// Сброс флага пропуска Globe при закрытии.
    ///
    /// Флаг возвращается в true в consumeSpecialEvent, то есть при следующем событии
    /// keyCode 179. Пока триггер — Globe, событие приходит в той же сессии и всё сходится.
    /// Но триггером может быть любой из девяти разрешённых модификаторов, и тогда событий
    /// 179 в сессии нет вовсе: флаг остался бы false и проглотил следующее нажатие Globe
    /// пользователем — возможно, спустя минуты, в постороннем приложении.
    private func resetSpecialEventPassthrough() {
        canPassthroughNextSpecialEvent = true
    }

    private func closeInternal() {
        cancelPendingOpen()
        stopWatchdog()
        isOpen = false
        resetSpecialEventPassthrough()
        pressedRegularKeys.removeAll()
    }

    /// Закрытие снаружи (главный поток): смена Space, дисплеев, сон, активация
    /// другого приложения.
    private func forceCloseExternally() {
        EventTapThread.shared.perform { [weak self] in self?.forceClose(resetState: true) }
    }

    // MARK: - Наблюдение за мышью (AC11)

    /// Пока меню открыто, следим за движением мыши. Единственная задача —
    /// понять, использовали меню или это был быстрый тап по 🌐.
    /// Мониторы живут только на время открытого меню, поэтому в покое стоят ноль.
    /// Оба монитора обязательны: глобальный молчит для событий собственного
    /// приложения, локальный — для чужих.
    private func beginMouseObservation() {
        endMouseObservation()
        mouseAnchor = NSEvent.mouseLocation
        let matching: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged
        ]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: matching, handler: { [weak self] _ in
            self?.mouseMoved()
        }) {
            mouseMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: matching, handler: { [weak self] event in
            self?.mouseMoved()
            return event
        }) {
            mouseMonitors.append(local)
        }
    }

    private func endMouseObservation() {
        mouseMonitors.forEach(NSEvent.removeMonitor)
        mouseMonitors.removeAll()
    }

    private func mouseMoved() {
        // Порог в 5pt отсекает микродрожание пальца на трекпаде: «мышь двигалась»
        // должно означать намерение, а не шум сенсора.
        let p = NSEvent.mouseLocation
        guard hypot(p.x - mouseAnchor.x, p.y - mouseAnchor.y) > 5 else { return }
        markMenuUsed()
    }

    private func markMenuUsed() {
        stateLock.lock()
        canPassthroughNextSpecialEvent = false
        stateLock.unlock()
    }

    // MARK: - Системные шорткаты (страховка «б»)

    private struct SymbolicHotkey: Hashable {
        let keyCode: CGKeyCode
        let modifiers: UInt32
    }

    /// Кэш включённых системных шорткатов. Обновляется при открытии меню —
    /// не в колбэке тапа: CopySymbolicHotKeys недешёвый, а колбэку нельзя тормозить.
    private func refreshSymbolicHotkeysIfNeeded() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - symbolicHotkeysStamp > TriggerKeyMonitor.symbolicHotkeysTTL else { return }
        symbolicHotkeysStamp = now

        var out: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&out) == noErr,
              let entries = out?.takeRetainedValue() as? [[String: Any]] else {
            symbolicHotkeys.removeAll()
            return
        }
        var result: Set<SymbolicHotkey> = []
        for entry in entries {
            guard entry[kHISymbolicHotKeyEnabled as String] as? Bool == true,
                  let code = entry[kHISymbolicHotKeyCode as String] as? Int,
                  let mods = entry[kHISymbolicHotKeyModifiers as String] as? Int,
                  code >= 0, code <= Int(CGKeyCode.max) else { continue }
            result.insert(SymbolicHotkey(keyCode: CGKeyCode(code), modifiers: UInt32(bitPattern: Int32(mods))))
        }
        symbolicHotkeys = result
    }

    private func isSystemHotkey(keyCode: CGKeyCode, flags: CGEventFlags) -> Bool {
        guard !symbolicHotkeys.isEmpty else { return false }
        var carbon: UInt32 = 0
        if flags.contains(.maskCommand)   { carbon |= UInt32(cmdKey) }
        if flags.contains(.maskShift)     { carbon |= UInt32(shiftKey) }
        if flags.contains(.maskAlternate) { carbon |= UInt32(optionKey) }
        if flags.contains(.maskControl)   { carbon |= UInt32(controlKey) }
        return symbolicHotkeys.contains(SymbolicHotkey(keyCode: keyCode, modifiers: carbon))
    }

    // MARK: - Watchdog (страховка «а»)

    private func startWatchdog() {
        stopWatchdog()
        watchdogTimer = makeTimer(interval: TriggerKeyMonitor.watchdogInterval,
                                  repeats: true, tolerance: 0.1) { [weak self] in
            self?.watchdogTick()
        }
    }

    private func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    private func watchdogTick() {
        guard isOpen else { stopWatchdog(); return }

        if CFAbsoluteTimeGetCurrent() - openedAt > TriggerKeyMonitor.maxOpenDuration {
            NSLog("TriggerKeyMonitor: меню открыто дольше %.0f с — закрываем принудительно",
                  TriggerKeyMonitor.maxOpenDuration)
            forceClose(resetState: true)
            return
        }

        // Независимая от тапа проверка физического состояния модификаторов.
        // Ловит ровно тот случай, ради которого watchdog и нужен: key-up
        // до нас не дошёл, а клавиша уже отпущена.
        //
        // Закрываем именно ОТМЕНОЙ, а не применением: раз поток событий потерян,
        // мы не знаем, чего хотел пользователь, и не двигать окно безопаснее.
        guard liveFlagsTrusted else { return }
        let live = modifierKeys(from: CGEventSource.flagsState(.combinedSessionState))
        if !live.isSuperset(of: TriggerKeyMonitor.normalizeSides(triggerKeys)) {
            forceClose(resetState: true)
        }
    }

    // MARK: - Health-check и ограничитель рестартов (AC15)

    private func startHealthCheck() {
        stopHealthCheck()
        healthTimer = makeTimer(interval: TriggerKeyMonitor.healthCheckInterval,
                                repeats: true, tolerance: 1) { [weak self] in
            self?.healthCheck()
        }
    }

    private func stopHealthCheck() {
        healthTimer?.invalidate()
        healthTimer = nil
    }

    private func healthCheck() {
        guard isRunning, !disabledByUserInput, let tap else { return }
        // «Не nil» не значит «здоровый»: после переподписи бинарника тап бывает
        // валидным и включённым, но колбэк не вызывается (silent disable race).
        // Единственный доступный сигнал — эти две проверки.
        guard CFMachPortIsValid(tap) else {
            // Бюджет рестартов здесь не помощник: его окно 2 с, а health-check
            // тикает раз в 5 с — записи всегда успевают устареть. Поэтому у
            // пересоздания порта свой предел (AC15: не крутиться вечно).
            // Счётчик обнуляется, как только тап доставит хоть одно событие.
            guard portRecreateCount < TriggerKeyMonitor.maxPortRecreates else {
                NSLog("TriggerKeyMonitor: mach-порт тапа не оживает после %d попыток — прекращаем",
                      TriggerKeyMonitor.maxPortRecreates)
                teardown()
                setRunning(false)
                notifyDisabled()
                return
            }
            portRecreateCount += 1
            NSLog("TriggerKeyMonitor: mach-порт тапа стал невалидным — пересоздаём")
            teardown()
            createTap()
            return
        }
        if !CGEvent.tapIsEnabled(tap: tap) { restartTap() }
    }

    private func scheduleRestart() {
        // Не перезапускаем прямо в колбэке: CFRunLoopPerformBlock с того же потока
        // положит блок на следующую итерацию runloop — без реентерантности.
        EventTapThread.shared.perform { [weak self] in self?.restartTap() }
    }

    private func restartTap() {
        guard let tap, isRunning, !disabledByUserInput else { return }
        guard consumeRestartBudget() else { return }

        // После провала тапа накопленное состояние клавиш недостоверно.
        forceClose(resetState: true)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    /// Ограничитель рестартов: не более maxRestarts за скользящее окно restartWindow.
    /// Исчерпание бюджета означает системный сбой, а не разовую икоту, — тап
    /// снимается совсем, иначе получится вечный цикл, жгущий батарею.
    /// - Returns: `true`, если перезапускаться ещё можно.
    private func consumeRestartBudget() -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        restartTimestamps.removeAll { now - $0 > TriggerKeyMonitor.restartWindow }
        guard restartTimestamps.count < TriggerKeyMonitor.maxRestarts else {
            NSLog("TriggerKeyMonitor: тап перезапускался %d раз за %.0f с — снимаем его совсем",
                  TriggerKeyMonitor.maxRestarts, TriggerKeyMonitor.restartWindow)
            teardown()
            setRunning(false)
            notifyDisabled()
            return false
        }
        restartTimestamps.append(now)
        return true
    }

    // MARK: - Внешние события (страховка «в»)

    private func registerObservers() {
        unregisterObservers()
        let workspace = NSWorkspace.shared.notificationCenter
        let names: [(NotificationCenter, Notification.Name)] = [
            (workspace, NSWorkspace.activeSpaceDidChangeNotification),
            (workspace, NSWorkspace.willSleepNotification),
            (workspace, NSWorkspace.didActivateApplicationNotification),
            (NotificationCenter.default, NSApplication.didChangeScreenParametersNotification)
        ]
        for (center, name) in names {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.forceCloseExternally()
            }
            notificationTokens.append((center: center, token: token))
        }
    }

    private func unregisterObservers() {
        for entry in notificationTokens {
            entry.center.removeObserver(entry.token)
        }
        notificationTokens.removeAll()
    }

    // MARK: - Мелочи

    private func setRunning(_ value: Bool) {
        stateLock.lock()
        running = value
        stateLock.unlock()
    }

    private func notifyDisabled() {
        DispatchQueue.main.async { [weak self] in self?.onDisabled?() }
    }

    /// Таймер в runloop потока тапа. Создаётся всегда из кода, уже исполняющегося
    /// на этом потоке, но адресуем runloop явно — так конструкция не сломается,
    /// если однажды её позовут иначе.
    private func makeTimer(interval: TimeInterval,
                           repeats: Bool,
                           tolerance: TimeInterval = 0,
                           _ block: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in block() }
        timer.tolerance = tolerance
        CFRunLoopAddTimer(EventTapThread.shared.runLoop, timer as CFRunLoopTimer, .commonModes)
        return timer
    }
}

// MARK: - Клавиша-триггер для экрана настроек
//
// Пять вариантов вместо девяти keyCode'ов: левая и правая клавиши для человека —
// одна и та же клавиша, и различать их в интерфейсе значило бы объяснять разницу,
// которой он не просил.

enum TriggerKeyOption: String, CaseIterable, Identifiable, Sendable {
    case control, option, command, shift, function

    var id: String { rawValue }

    var keyCode: CGKeyCode {
        switch self {
        case .control:  return CGKeyCode(kVK_Control)
        case .option:   return CGKeyCode(kVK_Option)
        case .command:  return CGKeyCode(kVK_Command)
        case .shift:    return CGKeyCode(kVK_Shift)
        case .function: return CGKeyCode(kVK_Function)
        }
    }

    /// Символ, который macOS рисует на самой клавише.
    var symbol: String {
        switch self {
        case .control:  return "⌃"
        case .option:   return "⌥"
        case .command:  return "⌘"
        case .shift:    return "⇧"
        case .function: return "fn"
        }
    }

    var title: String {
        switch self {
        case .control:  return "Control"
        case .option:   return "Option"
        case .command:  return "Command"
        case .shift:    return "Shift"
        case .function: return "Fn"
        }
    }

    /// Чем эта клавиша занята в системе — чтобы человек выбирал осознанно,
    /// а не узнавал о конфликте на третий день.
    var caution: String? {
        switch self {
        case .control:  return "занят в терминале (⌃C) и в ⌃-клике"
        case .option:   return "занят в перетаскивании окон и вводе спецсимволов"
        case .command:  return "занят почти везде — держать его случайно проще всего"
        case .shift:    return "занят набором заглавных"
        case .function: return "свободен, но есть не на всех клавиатурах"
        }
    }

    /// Порядок, в котором macOS печатает модификаторы в меню: ⌃⌥⇧⌘.
    /// Fn идёт первым, как на самой клавиатуре.
    var displayOrder: Int {
        switch self {
        case .function: return 0
        case .control:  return 1
        case .option:   return 2
        case .shift:    return 3
        case .command:  return 4
        }
    }

    static func options(from codes: Set<CGKeyCode>) -> Set<TriggerKeyOption> {
        let normalized = TriggerKeyMonitor.normalizeSides(codes)
        return Set(allCases.filter { normalized.contains($0.keyCode) })
    }

    static func codes(from options: Set<TriggerKeyOption>) -> Set<CGKeyCode> {
        Set(options.map(\.keyCode))
    }
}
