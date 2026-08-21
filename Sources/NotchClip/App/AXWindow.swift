import AppKit
import ApplicationServices
import NotchClipCore

// ============================================================
// AXWindow — мост к чужим окнам через ПУБЛИЧНЫЙ Accessibility API.
//
// Приватных символов здесь нет и быть не должно. В частности, `_AXUIElementGetWindow`
// (получение CGWindowID по AX-элементу) запрещён ограничениями проекта, хотя на него
// опираются и Rectangle, и Loop. Замена — ключ из pid + самого AXUIElement (см. WindowKey).
//
// ПРОСТРАНСТВО КООРДИНАТ. Всё, что здесь читается и пишется, — AX-координаты: начало
// в ВЕРХНЕМ левом углу screens[0], Y вниз. Геометрия раскладки в NotchClipCore считается
// в том же пространстве, поэтому по дороге ничего не конвертируется — флип нужен ровно
// один раз, на входе (NSScreen.axVisibleFrame в конце файла).
//
// ЦЕНА ВЫЗОВА. Каждое чтение/запись атрибута — синхронный mach-IPC в чужой процесс.
// Отсюда два обязательных следствия: AXUIElementSetMessagingTimeout на каждом элементе
// приложения (иначе одно зависшее Electron-приложение вешает главный поток на секунды)
// и полный запрет на AX-вызовы в горячих циклах и покадровой анимации.
// ============================================================

// MARK: - Имена атрибутов

/// Атрибут AX. Не enum: raw value у enum обязан быть литералом, а kAX*-константы SDK —
/// это `let`-строки, литералами их не сделать. Обёртка даёт ту же краткость записи
/// (`isValueSettable(.size)`) и не даёт перепутать атрибут со случайной строкой.
struct AXAttribute: RawRepresentable, Hashable {
    let rawValue: String
    init(rawValue: String) { self.rawValue = rawValue }

    static let position = AXAttribute(rawValue: kAXPositionAttribute)
    static let size = AXAttribute(rawValue: kAXSizeAttribute)
    static let role = AXAttribute(rawValue: kAXRoleAttribute)
    static let subrole = AXAttribute(rawValue: kAXSubroleAttribute)
    static let minimized = AXAttribute(rawValue: kAXMinimizedAttribute)
    static let windows = AXAttribute(rawValue: kAXWindowsAttribute)
    static let focusedWindow = AXAttribute(rawValue: kAXFocusedWindowAttribute)
    static let fullScreenButton = AXAttribute(rawValue: kAXFullScreenButtonAttribute)

    /// Строки нет в публичных заголовках, но это обычная строка для публичной функции
    /// AXUIElementCopyAttributeValue, а не приватный символ. Тот же приём у Rectangle,
    /// Loop, yabai и Hammerspoon.
    static let enhancedUserInterface = AXAttribute(rawValue: "AXEnhancedUserInterface")
}

// MARK: - Обёртки над AXUIElement / AXValue

extension AXUIElement {

    /// Сырое значение атрибута. nil — атрибута нет либо приложение не ответило.
    func getValue(_ attribute: AXAttribute) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, attribute.rawValue as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    /// Значение, упакованное в AXValue (CGPoint, CGSize, CGRect, CFRange).
    ///
    /// Проверка CFGetTypeID обязательна: AXValueGetValue пишет по указателю, ничего не
    /// проверяя, и на чужом типе испортит стек вызывающего.
    func getWrappedValue<T>(_ attribute: AXAttribute, type: AXValueType) -> T? {
        guard let raw = getValue(attribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let boxed = raw as! AXValue
        guard AXValueGetType(boxed) == type else { return nil }
        let storage = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { storage.deallocate() }
        guard AXValueGetValue(boxed, type, storage) else { return nil }
        return storage.pointee
    }

    func stringValue(_ attribute: AXAttribute) -> String? {
        getValue(attribute) as? String
    }

    func boolValue(_ attribute: AXAttribute) -> Bool? {
        guard let raw = getValue(attribute), CFGetTypeID(raw) == CFBooleanGetTypeID() else { return nil }
        return CFBooleanGetValue((raw as! CFBoolean))
    }

    func elementValue(_ attribute: AXAttribute) -> AXUIElement? {
        guard let raw = getValue(attribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    func elementsValue(_ attribute: AXAttribute) -> [AXUIElement]? {
        getValue(attribute) as? [AXUIElement]
    }

    @discardableResult
    func setValue(_ attribute: AXAttribute, point: CGPoint) -> Bool {
        var value = point
        guard let boxed = AXValueCreate(.cgPoint, &value) else { return false }
        return AXUIElementSetAttributeValue(self, attribute.rawValue as CFString, boxed) == .success
    }

    @discardableResult
    func setValue(_ attribute: AXAttribute, size: CGSize) -> Bool {
        var value = size
        guard let boxed = AXValueCreate(.cgSize, &value) else { return false }
        return AXUIElementSetAttributeValue(self, attribute.rawValue as CFString, boxed) == .success
    }

    @discardableResult
    func setValue(_ attribute: AXAttribute, bool value: Bool) -> Bool {
        let boxed: CFBoolean = value ? kCFBooleanTrue : kCFBooleanFalse
        return AXUIElementSetAttributeValue(self, attribute.rawValue as CFString, boxed) == .success
    }

    /// Атрибут вообще принимает запись. У окон с фиксированным размером `.size` не settable —
    /// попытка записи туда стоит лишнего IPC и всё равно ничего не меняет.
    func isValueSettable(_ attribute: AXAttribute) -> Bool {
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(self, attribute.rawValue as CFString, &settable) == .success else {
            return false
        }
        return settable.boolValue
    }

    @discardableResult
    func perform(_ action: String) -> Bool {
        AXUIElementPerformAction(self, action as CFString) == .success
    }

    var processIdentifier: pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(self, &pid) == .success else { return nil }
        return pid
    }
}

// MARK: - Сериализация операций по PID

/// Блокировка «одна операция раскладки на процесс».
///
/// Нужна из-за AXEnhancedUserInterface: снять флаг → изменить фрейм → вернуть флаг — это
/// не атомарная тройка. Если две операции над окнами ОДНОГО приложения переплетутся,
/// вторая снимет флаг, пока первая его уже вернула, и приложение останется либо со
/// сломанной раскладкой, либо без флага вовсе. Мейнтейнер Amethyst закрыл свой PR ровно
/// на этом («не получается без блокировок на элементах»), так что блокировку делаем сразу.
///
/// Рекурсивная: вложенный вызов setFrame внутри уже идущей операции не должен встать намертво.
final class AXPidSerializer: @unchecked Sendable {
    static let shared = AXPidSerializer()

    private let tableLock = NSLock()
    private var locks: [pid_t: NSRecursiveLock] = [:]
    /// Процессы, для которых строка про AXEnhancedUserInterface уже написана в лог.
    /// Без этого удержание хоткея превращает одну диагностическую строку в поток.
    private var loggedEnhancedUI: Set<pid_t> = []

    private init() {}

    func withLock<T>(_ pid: pid_t, _ body: () throws -> T) rethrows -> T {
        tableLock.lock()
        let lock = locks[pid] ?? {
            let fresh = NSRecursiveLock()
            locks[pid] = fresh
            return fresh
        }()
        tableLock.unlock()

        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Первое обнаружение флага у процесса — true, дальше false.
    func shouldLogEnhancedUI(for pid: pid_t) -> Bool {
        tableLock.lock()
        defer { tableLock.unlock() }
        return loggedEnhancedUI.insert(pid).inserted
    }

    /// Процесс завершился — забыть о нём, чтобы таблица не росла всю сессию.
    func forget(pid: pid_t) {
        tableLock.lock()
        locks[pid] = nil
        loggedEnhancedUI.remove(pid)
        tableLock.unlock()
    }
}

// MARK: - Журнал снятых флагов AXEnhancedUserInterface
//
// Единственная задача: пережить аварийное завершение НАШЕГО процесса между снятием
// флага и его возвратом. defer в этом случае не выполняется, и пользователь остаётся
// с чужим приложением, у которого выключена реальная функция доступности —
// не работает VoiceOver и автозаполнение паролей менеджером.
//
// Пишем bundle ID, а не pid: pid система переиспользует, bundle ID — нет.

enum EnhancedUIJournal {
    private static let key = "enhancedUICleared"

    static func remember(bundleID: String?) {
        guard let bundleID else { return }
        var list = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        guard list.insert(bundleID).inserted else { return }
        UserDefaults.standard.set(Array(list), forKey: key)
    }

    static func forget(bundleID: String?) {
        guard let bundleID else { return }
        var list = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        guard list.remove(bundleID) != nil else { return }
        UserDefaults.standard.set(Array(list), forKey: key)
    }

    /// Вернуть флаг всем приложениям из журнала, которые ещё живы. Зовётся раз при старте.
    @MainActor
    static func restorePending() {
        let pending = UserDefaults.standard.stringArray(forKey: key) ?? []
        guard !pending.isEmpty else { return }
        for app in NSWorkspace.shared.runningApplications {
            guard let bundleID = app.bundleIdentifier, pending.contains(bundleID) else { continue }
            let element = AXWindow.applicationElement(for: app.processIdentifier)
            // Приложение могло вернуть флаг само — тогда писать нечего.
            guard element.boolValue(.enhancedUserInterface) != true else { continue }
            NSLog("AXWindow: возвращаю AXEnhancedUserInterface приложению %@ — прошлый сеанс завершился аварийно",
                  bundleID)
            element.setValue(.enhancedUserInterface, bool: true)
        }
        // Список разбираем целиком: до закрытых приложений нам уже не дотянуться,
        // а при их следующем запуске флаг выставит тот, кому он нужен.
        UserDefaults.standard.removeObject(forKey: key)
    }
}

// MARK: - Ключ окна

/// Ключ окна для истории раскладок и циклов.
///
/// Публичного способа получить CGWindowID у AX-элемента нет: `_AXUIElementGetWindow`
/// приватный. Берём сам элемент — AXUIElement это CFType, Swift выводит Hashable через
/// CFHash/CFEqual. Комментарий в самом Rectangle подтверждает пригодность:
/// хеш постоянен для одного окна между выборками и не меняется при move/resize.
///
/// pid в ключе — страховка от коллизии хешей между процессами и заодно позволяет
/// чистить историю по завершении приложения.
struct WindowKey: Hashable {
    let pid: pid_t
    let element: AXUIElement
}

// MARK: - Окно

/// Одно управляемое окно чужого приложения.
@MainActor
struct AXWindow {
    let element: AXUIElement
    let pid: pid_t
    /// Элемент приложения держим рядом с окном: на нём (а НЕ на окне) живёт
    /// AXEnhancedUserInterface, и на нём же выставлен таймаут обмена сообщениями.
    let appElement: AXUIElement

    var key: WindowKey { WindowKey(pid: pid, element: element) }

    init(element: AXUIElement, pid: pid_t) {
        self.element = element
        self.pid = pid
        self.appElement = AXWindow.applicationElement(for: pid)
    }

    /// Окно, найденное «откуда-то» (например, под курсором) — pid спрашиваем у самого элемента.
    init?(element: AXUIElement) {
        guard let pid = element.processIdentifier else { return nil }
        self.init(element: element, pid: pid)
    }

    /// Элемент приложения с обязательным таймаутом.
    ///
    /// Системный дефолт — несколько секунд: зависшее приложение подвесило бы главный поток
    /// вместе с панелью. 0.5 с — величина Rectangle и Loop.
    static func applicationElement(for pid: pid_t) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.5)
        return element
    }

    // MARK: Чтение

    var position: CGPoint? { element.getWrappedValue(.position, type: .cgPoint) }
    var size: CGSize? { element.getWrappedValue(.size, type: .cgSize) }

    /// Фрейм окна в AX-координатах. kAXFrame у окон не settable, поэтому собираем из двух
    /// атрибутов — и по той же причине поставить рект одним вызовом нельзя (см. setFrame).
    var frame: CGRect? {
        guard let position, let size else { return nil }
        return CGRect(origin: position, size: size)
    }

    var role: String? { element.stringValue(.role) }
    var subrole: String? { element.stringValue(.subrole) }
    var isMinimized: Bool { element.boolValue(.minimized) ?? false }

    // MARK: Пригодность к раскладке

    /// Окно, которое вообще имеет смысл двигать.
    ///
    /// Порядок проверок — от самых дешёвых (один AX-атрибут) к самым дорогим (список окон
    /// CoreGraphics), чтобы типовой отказ стоил одного IPC.
    var isManageable: Bool {
        // Лист (sheet) приклеен к родительскому окну — своей позиции у него нет.
        if role == kAXSheetRole { return false }
        // Системный диалог (запрос разрешения и т.п.) — не пользовательское окно.
        if subrole == kAXSystemDialogSubrole { return false }
        // У минимизированного окна kAXPosition возвращает мусор: его сначала надо развернуть.
        if isMinimized { return false }
        guard let frame, !frame.isNull, frame.width > 0, frame.height > 0 else { return false }
        if AXWindowFilter.isBlockedBundle(pid: pid) { return false }
        if let level = AXWindowFilter.level(forPid: pid, frame: frame),
           !AXWindowFilter.isOrdinaryLevel(level) {
            return false
        }
        return true
    }

    // MARK: Fullscreen

    /// Окно в нативном полноэкранном режиме.
    ///
    /// Детект только по публичным константам: в обычном состоянии саброль кнопки —
    /// AXFullScreenButton, в fullscreen она меняется на AXZoomButton. Приватного
    /// атрибута "AXFullScreen" не касаемся.
    /// nil — у окна вообще нет кнопки полноэкранного режима (панель, палитра, диалог).
    var isFullScreen: Bool? {
        guard let button = element.elementValue(.fullScreenButton),
              let subrole = button.stringValue(.subrole) else { return nil }
        return subrole == kAXZoomButtonSubrole
    }

    /// Bundle ID процесса — ключ журнала снятых флагов.
    static func bundleID(for pid: pid_t) -> String? {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    /// Вернуть AXEnhancedUserInterface с проверкой результата.
    ///
    /// Проверка обязательна: у элемента приложения выставлен таймаут обмена 0.5 с,
    /// а Chrome, Firefox и Electron — ровно тот класс приложений, который регулярно
    /// перестаёт отвечать на AX-IPC на секунды. Молча проглоченный отказ означает,
    /// что мы навсегда сломали пользователю доступность в чужой программе.
    private func restoreEnhancedUI() {
        let bundle = AXWindow.bundleID(for: pid)
        for attempt in 0..<2 {
            appElement.setValue(.enhancedUserInterface, bool: true)
            if appElement.boolValue(.enhancedUserInterface) == true {
                EnhancedUIJournal.forget(bundleID: bundle)
                return
            }
            // Второй заход после короткой паузы: приложение могло быть занято именно
            // в момент записи. Синхронно — мы всё ещё под замком pid, уходить нельзя.
            if attempt == 0 { usleep(50_000) }
        }
        NSLog("AXWindow: не удалось вернуть AXEnhancedUserInterface процессу %d (%@); флаг восстановится при следующем запуске",
              pid, bundle ?? "?")
        // Запись в журнале остаётся — её разберёт restorePending() при следующем старте.
    }

    /// Пауза на анимацию Spaces после выхода из fullscreen. До её конца kAXPosition
    /// возвращает промежуточные значения, и раскладка попадёт мимо.
    static let fullScreenExitDelay: UInt64 = 400_000_000   // 400 мс

    /// Нажать кнопку полноэкранного режима. Синхронная часть: сама анимация ещё идёт.
    @discardableResult
    func toggleFullScreen() -> Bool {
        guard let button = element.elementValue(.fullScreenButton) else { return false }
        return button.perform(kAXPressAction)
    }

    /// Вывести окно из fullscreen и дождаться конца анимации.
    /// true — окно готово к раскладке (в том числе если оно и не было полноэкранным).
    @discardableResult
    func leaveFullScreenIfNeeded() async -> Bool {
        guard isFullScreen == true else { return true }
        guard toggleFullScreen() else { return false }
        try? await Task.sleep(nanoseconds: AXWindow.fullScreenExitDelay)
        return isFullScreen != true
    }

    // MARK: Запись фрейма

    /// Поставить окну целевой прямоугольник и вернуть фрейм, который ФАКТИЧЕСКИ получился.
    ///
    /// Возвращать нужно именно фактический: история отката и детект «пользователь подвинул
    /// сам» сравнивают текущий фрейм с запомненным, и у зажатых окон (терминал, FaceTime)
    /// запрошенный фрейм не совпал бы никогда.
    ///
    /// - Parameters:
    ///   - sizeFirst: окно переезжает на другой экран. Только тогда нужен первый setSize.
    ///   - workArea: рабочая область целевого экрана. Задана — включается якорение
    ///     для окон, не принявших запрошенный размер.
    @discardableResult
    func setFrame(_ target: CGRect, sizeFirst: Bool = false, workArea: CGRect? = nil) -> CGRect? {
        AXPidSerializer.shared.withLock(pid) {
            // Флаг читаем РОВНО ОДИН РАЗ за операцию и держим в локальной переменной.
            // Перечитывать нельзя: Firefox переставляет флаг себе сам, когда у него читают
            // AXRole у элемента приложения, — второе чтение вернуло бы уже другое значение.
            let hadEnhancedUI = appElement.boolValue(.enhancedUserInterface) ?? false
            if hadEnhancedUI {
                if AXPidSerializer.shared.shouldLogEnhancedUI(for: pid) {
                    NSLog("""
                          AXWindow: у процесса %d включён AXEnhancedUserInterface \
                          (его выставляет какое-то из установленных приложений — диктовка, \
                          экранная клавиатура, Grammarly, VoiceOver). Штатный шаг: снимаем на \
                          время раскладки и сразу возвращаем. Это не ошибка и не причина сбоев.
                          """, pid)
                }
                appElement.setValue(.enhancedUserInterface, bool: false)
                // Запоминаем на диске, что сняли флаг у этого приложения. Нужно ровно на
                // один случай: нас убили (SIGKILL, паника, вылет) между снятием и возвратом.
                // defer этого не переживает, и у пользователя навсегда осталось бы чужое
                // приложение со сломанным VoiceOver и автозаполнением паролей.
                EnhancedUIJournal.remember(bundleID: AXWindow.bundleID(for: pid))
            }
            defer {
                // Возврат ИМЕННО через defer. Ни Rectangle, ни yabai так не делают, и у них
                // падение между двумя записями оставляет пользователя с приложением, у которого
                // навсегда выключена реальная функция доступности.
                // Возвращаем ТОЛЬКО то, что сами сняли: писать true по своей инициативе нельзя —
                // именно включённый флаг и ломает позиционирование.
                if hadEnhancedUI { restoreEnhancedUI() }
            }

            // У окон с фиксированным размером оба setSize — лишний IPC без эффекта.
            let sizeSettable = element.isValueSettable(.size)
            apply(target, sizeFirst: sizeFirst, sizeSettable: sizeSettable)

            guard var actual = frame else { return nil }

            // Сеттеры AX асинхронны относительно приложения-цели: вызов вернул success,
            // а приложение ещё не применило. Ровно одна повторная попытка — как в Loop;
            // бесконечный ретрай на «упрямом» окне (терминал) крутился бы вечно.
            if !actual.approximatelyEqual(to: target) {
                apply(target, sizeFirst: sizeFirst, sizeSettable: sizeSettable)
                actual = frame ?? actual
            }

            // Окно не приняло размер (терминал шагает по символу, FaceTime держит пропорции,
            // у многих окон есть минимум). Без якорения оно осталось бы в левом верхнем углу
            // целевой зоны с дырой у края экрана.
            if let workArea, !Self.sameSize(actual.size, target.size) {
                let anchored = WindowAnchoring.anchored(actualSize: actual.size,
                                                        target: target,
                                                        workArea: workArea)
                element.setValue(.position, point: anchored.origin)
                actual = frame ?? anchored
            }

            return actual
        }
    }

    /// Порядок size → position → size.
    ///
    /// Канон, к которому независимо пришли Rectangle, Loop и Hammerspoon: WindowServer
    /// клампит запрошенный размер по ТЕКУЩЕМУ экрану окна. Значит, при переезде на другой
    /// экран размер надо задать до перемещения (чтобы окно влезло) и повторить после
    /// (потому что первый раз его обрезали по старому экрану).
    /// В пределах одного экрана первый setSize не нужен — это лишний IPC и мерцание.
    private func apply(_ target: CGRect, sizeFirst: Bool, sizeSettable: Bool) {
        if sizeFirst && sizeSettable {
            element.setValue(.size, size: target.size)
        }
        element.setValue(.position, point: target.origin)
        if sizeSettable {
            element.setValue(.size, size: target.size)
        }
    }

    private static func sameSize(_ lhs: CGSize, _ rhs: CGSize, tolerance: CGFloat = 2) -> Bool {
        abs(lhs.width - rhs.width) <= tolerance && abs(lhs.height - rhs.height) <= tolerance
    }
}

// MARK: - Фильтры окон

enum AXWindowFilter {

    /// Приложения, чьи окна раскладывать нельзя. Оба рисуют поверх всего и на запись
    /// позиции отвечают мусором: PiP-оверлей видео и Центр уведомлений.
    /// Список Loop; Rectangle отсеивает те же процессы по имени.
    static let blockedBundleIDs: Set<String> = [
        "com.apple.PIPAgent",
        "com.apple.notificationcenterui",
    ]

    static func isBlockedBundle(pid: pid_t) -> Bool {
        guard let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else {
            return false
        }
        return blockedBundleIDs.contains(bundleID)
    }

    /// Обычный уровень окна — тот, на котором живут документы и утилиты приложений.
    ///
    /// Порог Rectangle (`level < 21`): всё от 21 и выше — это статус-бар, меню и оверлеи,
    /// включая нашу собственную панель (.statusBar + 8 = 33). Нижняя граница отсекает
    /// подложку рабочего стола и иконки, у которых уровень глубоко отрицательный.
    static func isOrdinaryLevel(_ level: Int) -> Bool {
        level >= Int(kCGNormalWindowLevel) && level < 21
    }

    /// Уровень окна из публичного CGWindowListCopyWindowInfo.
    ///
    /// Публичного способа сопоставить AX-элемент с записью в списке CoreGraphics нет
    /// (`_AXUIElementGetWindow` запрещён), поэтому ищем по pid + совпадению границ —
    /// тот же приём, которым Rectangle матчит окна без windowId.
    ///
    /// nil означает «не нашли», а НЕ «нельзя»: окна на других Spaces в onScreen-список
    /// не попадают вовсе, и отказывать им было бы неверно.
    static func level(forPid pid: pid_t, frame: CGRect) -> Int? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            guard let owner = info[kCGWindowOwnerPID as String] as? Int, pid_t(owner) == pid else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.approximatelyEqual(to: frame) else { continue }
            return info[kCGWindowLayer as String] as? Int
        }
        return nil
    }
}

// MARK: - Экраны в AX-координатах

extension NSScreen {

    /// Опорная величина флипа — maxY фрейма screens[0].
    ///
    /// Именно screens[0] («zero screen» по заголовку AppKit), а НЕ NSScreen.main:
    /// main — это «экран с key-окном», и на двух мониторах конвертация уехала бы
    /// на разницу их высот.
    static var axZeroMaxY: CGFloat {
        NSScreen.screens.first?.frame.maxY ?? 0
    }

    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    /// Фрейм экрана в AX-координатах.
    ///
    /// CGDisplayBounds по документации CoreGraphics уже отдаёт «screen origin in global
    /// coordinates», то есть готовое AX-пространство — флип не нужен и был бы ошибкой.
    /// Проверено на экране с отрицательными координатами (-2560, -333): CGDisplayBounds
    /// даёт origin.y = 0, ровно как и ручной флип.
    var axFrame: CGRect {
        if let displayID { return CGDisplayBounds(displayID) }
        return AXCoordinates.flip(frame, zeroScreenMaxY: NSScreen.axZeroMaxY)
    }

    /// Рабочая область экрана в AX-координатах (без menu bar и Dock).
    /// CG-аналога у visibleFrame нет — только флип.
    var axVisibleFrame: CGRect {
        AXCoordinates.flip(visibleFrame, zeroScreenMaxY: NSScreen.axZeroMaxY)
    }

    /// Высота полосы меню. НЕ равна safeAreaInsets.top: на экране с вырезом это
    /// разные числа (34 против 33), подменять одно другим нельзя.
    var menuBarHeight: CGFloat {
        frame.maxY - visibleFrame.maxY
    }
}
