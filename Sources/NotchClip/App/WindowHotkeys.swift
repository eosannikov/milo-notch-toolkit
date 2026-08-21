import Carbon.HIToolbox
import Foundation
import NotchClipCore

// MARK: - Глобальные хоткеи раскладки окон
//
// Механизм — Carbon RegisterEventHotKey. Это выбор из трёх, и два других отпадают
// по существу, а не по вкусу:
//
// 1. NSEvent.addGlobalMonitorForEvents требует ровно того же Accessibility, что и
//    event tap, но физически не умеет поглотить событие — документация Apple прямым
//    текстом: "you cannot modify or otherwise prevent the event from being delivered".
//    То есть ⌃⌥← долетел бы и до нас, и до приложения под курсором.
// 2. CGEventTap поглощать умеет, но требует Accessibility и глохнет при Secure Input:
//    в поле ввода пароля колбэк просто перестаёт вызываться (TN2150), тап при этом
//    рапортует, что он «включён».
// 3. Carbon не требует НИКАКИХ разрешений и продолжает работать при Secure Input —
//    ⌃⌥← разложит окно даже поверх диалога ввода пароля. Плата: нельзя привязать
//    голый модификатор и нельзя Globe/Fn. Ровно для этого в фазе 7 отдельно живёт
//    event tap радиального меню; здесь он не нужен.
//
// «Carbon устарел» — это про Carbon UI, а не про Carbon Events: на SDK macOS 26.2
// RegisterEventHotKey / UnregisterEventHotKey / InstallEventHandler / GetEventParameter /
// GetEventDispatcherTarget компилируются без единого предупреждения об устаревании.

/// Собственная подпись хоткеев: 'MILO' в четырёх байтах ASCII, как принято для OSType.
/// Нужна потому, что общий Carbon-обработчик видит и чужие хоткеи — по подписи мы
/// отличаем свои и не глотаем события, которые нам не принадлежат.
private let windowHotkeySignature: OSType = 0x4D_49_4C_4F

// MARK: - Модель комбинации

/// Одна комбинация в терминах Carbon.
///
/// ВАЖНО: `modifiers` — это Carbon-маски (`controlKey` = 0x1000, `optionKey` = 0x0800,
/// `cmdKey` = 0x0100, `shiftKey` = 0x0200), а НЕ `NSEvent.ModifierFlags`. Значения разные,
/// и перепутать их — самая частая ошибка при работе с RegisterEventHotKey: код соберётся,
/// а хоткей просто не сработает.
struct WindowHotkey: Codable, Equatable, Hashable, Sendable {
    /// Виртуальный код клавиши (kVK_*). Именно код, а не символ: Carbon матчит
    /// физическую кнопку, поэтому комбинация не разъезжается на кириллической раскладке.
    var keyCode: UInt32
    var modifiers: UInt32

    init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// Удобный конструктор из констант Carbon — они приходят как Int.
    init(keyCode: Int, modifiers: Int) {
        self.init(keyCode: UInt32(keyCode), modifiers: UInt32(modifiers))
    }

    /// Человекочитаемое описание для UI: «⌃⌥←».
    ///
    /// Считается, а не хранится: попади оно в JSON — осталась бы копия, которая
    /// протухнет при первом же изменении таблицы символов, и пользователь увидел бы
    /// в настройках не то, что реально нажимает.
    var displayString: String {
        var result = ""
        // Порядок ⌃⌥⇧⌘ — канонический для меню macOS. Любой другой читается как чужой.
        if modifiers & UInt32(controlKey) != 0 { result += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { result += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { result += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { result += "⌘" }
        result += WindowHotkey.symbol(for: keyCode)
        return result
    }

    /// Подпись клавиши. Латиница и ANSI-гравировка сознательно: хоткей привязан
    /// к физической кнопке, и «⌃⌥D» на кириллице означает ту же кнопку, что «⌃⌥В».
    /// Rectangle показывает ровно так же — совпадение с мышечной памятью важнее буквализма.
    static func symbol(for keyCode: UInt32) -> String {
        symbolTable[keyCode] ?? "#\(keyCode)"
    }

    private static let symbolTable: [UInt32: String] = {
        // Таблица строится из массивов с явным типом, а не одним словарным литералом:
        // литерал на полсотни пар заметно тормозит вывод типов.
        var table: [UInt32: String] = [:]
        let special: [(Int, String)] = [
            (kVK_LeftArrow, "←"), (kVK_RightArrow, "→"), (kVK_UpArrow, "↑"), (kVK_DownArrow, "↓"),
            (kVK_Return, "↩"), (kVK_ANSI_KeypadEnter, "⌤"), (kVK_Tab, "⇥"), (kVK_Space, "␣"),
            (kVK_Delete, "⌫"), (kVK_ForwardDelete, "⌦"), (kVK_Escape, "⎋"),
            (kVK_Home, "↖"), (kVK_End, "↘"), (kVK_PageUp, "⇞"), (kVK_PageDown, "⇟"),
            (kVK_ANSI_Equal, "="), (kVK_ANSI_Minus, "-"), (kVK_ANSI_Grave, "`"),
            (kVK_ANSI_LeftBracket, "["), (kVK_ANSI_RightBracket, "]"),
            (kVK_ANSI_Semicolon, ";"), (kVK_ANSI_Quote, "'"), (kVK_ANSI_Comma, ","),
            (kVK_ANSI_Period, "."), (kVK_ANSI_Slash, "/"), (kVK_ANSI_Backslash, "\\"),
        ]
        let letters: [(Int, String)] = [
            (kVK_ANSI_A, "A"), (kVK_ANSI_B, "B"), (kVK_ANSI_C, "C"), (kVK_ANSI_D, "D"),
            (kVK_ANSI_E, "E"), (kVK_ANSI_F, "F"), (kVK_ANSI_G, "G"), (kVK_ANSI_H, "H"),
            (kVK_ANSI_I, "I"), (kVK_ANSI_J, "J"), (kVK_ANSI_K, "K"), (kVK_ANSI_L, "L"),
            (kVK_ANSI_M, "M"), (kVK_ANSI_N, "N"), (kVK_ANSI_O, "O"), (kVK_ANSI_P, "P"),
            (kVK_ANSI_Q, "Q"), (kVK_ANSI_R, "R"), (kVK_ANSI_S, "S"), (kVK_ANSI_T, "T"),
            (kVK_ANSI_U, "U"), (kVK_ANSI_V, "V"), (kVK_ANSI_W, "W"), (kVK_ANSI_X, "X"),
            (kVK_ANSI_Y, "Y"), (kVK_ANSI_Z, "Z"),
        ]
        let digits: [(Int, String)] = [
            (kVK_ANSI_0, "0"), (kVK_ANSI_1, "1"), (kVK_ANSI_2, "2"), (kVK_ANSI_3, "3"),
            (kVK_ANSI_4, "4"), (kVK_ANSI_5, "5"), (kVK_ANSI_6, "6"), (kVK_ANSI_7, "7"),
            (kVK_ANSI_8, "8"), (kVK_ANSI_9, "9"),
        ]
        let functionKeys: [(Int, String)] = [
            (kVK_F1, "F1"), (kVK_F2, "F2"), (kVK_F3, "F3"), (kVK_F4, "F4"),
            (kVK_F5, "F5"), (kVK_F6, "F6"), (kVK_F7, "F7"), (kVK_F8, "F8"),
            (kVK_F9, "F9"), (kVK_F10, "F10"), (kVK_F11, "F11"), (kVK_F12, "F12"),
        ]
        for (code, symbol) in special + letters + digits + functionKeys {
            table[UInt32(code)] = symbol
        }
        return table
    }()
}

// MARK: - Причина, по которой хоткей не работает

/// Разные причины требуют разного текста в UI: «занято другой программой» и
/// «вы назначили одну комбинацию дважды» — это две разные проблемы пользователя,
/// и валить их в один флаг значит врать в половине случаев.
enum WindowHotkeyConflict: Equatable, Sendable {
    /// Комбинацию уже держит другой процесс: RegisterEventHotKey вернул eventHotKeyExistsErr.
    case takenByAnotherApp
    /// Та же комбинация назначена другой нашей раскладке — виноваты мы, не система.
    case duplicate(WindowDirection)
    /// Прочий отказ Carbon. Код сохраняем — без него такое не диагностируется.
    case failed(OSStatus)
}

// MARK: - Регистратор

/// Глобальные хоткеи раскладки окон.
///
/// Экземпляр предполагается один на приложение: хоткеи глобальные, второй регистратор
/// просто конфликтовал бы с первым. Владелец обязан вызвать `stop()` перед тем, как
/// отпустить ссылку — Carbon-регистрации живут в системе, а не в объекте, и deinit
/// у MainActor-класса до них дотянуться не может.
@MainActor
final class WindowHotkeys {

    /// Сюда подключается движок раскладки. Вызывается на главном потоке.
    var onTrigger: ((WindowDirection) -> Void)?

    /// Раскладки, чьи комбинации зарегистрировать не удалось. UI показывает по ним
    /// честное объяснение вместо молчаливо неработающего хоткея.
    private(set) var conflicts: [WindowDirection: WindowHotkeyConflict] = [:]

    /// Дёргается после каждой перерегистрации — чтобы UI не опрашивал `conflicts` в цикле.
    var onConflictsChanged: (([WindowDirection: WindowHotkeyConflict]) -> Void)?

    private(set) var isRunning = false

    private var handler: EventHandlerRef?
    private var registrations: [(identifier: UInt32, ref: EventHotKeyRef)] = []

    // MARK: Общее состояние для C-колбэка
    //
    // @convention(c) запрещает захват контекста: колбэк получает только EventHotKeyID.
    // Значит, соответствие «id → раскладка» обязано жить в статике — другого способа
    // дотянуться из C-функции до объекта нет.

    fileprivate static var routes: [UInt32: WindowDirection] = [:]
    fileprivate static weak var owner: WindowHotkeys?
    /// Счётчик id монотонный и общий: переиспользование id после stop() могло бы
    /// увести уже летящее событие в чужую раскладку.
    private static var nextIdentifier: UInt32 = 1

    fileprivate static func deliver(identifier: UInt32) {
        guard let direction = routes[identifier], let owner else { return }
        owner.onTrigger?(direction)
    }

    // MARK: Жизненный цикл

    /// Регистрирует весь набор. Идемпотентен: сначала снимает предыдущую регистрацию.
    /// Запуск.
    ///
    /// Проверка Accessibility здесь ОБЯЗАТЕЛЬНА, хотя сам Carbon разрешения не требует.
    /// RegisterEventHotKey перехватывает комбинацию системно: приложение под курсором
    /// её больше не получает. Без разрешения движок раскладки всё равно ничего не
    /// сделает, и пользователь получил бы 21 занятую глобальную комбинацию, которые
    /// молча ничего не делают, — например ⌃⌥← перестал бы работать в IDE как
    /// «назад по истории». Регистрируемся только когда действительно можем двигать окна.
    func start() {
        guard AXIsProcessTrusted() else { return }
        stop()
        // Настройки читаются здесь, а не кэшируются: выключение вкладки должно
        // снимать хоткеи, а не оставлять их висеть до перезапуска.
        guard NotchClipCore.Settings.windowsEnabled,
              NotchClipCore.Settings.windowsHotkeysEnabled else { return }
        guard installHandler() else { return }
        WindowHotkeys.owner = self
        register(WindowHotkeys.effectiveBindings())
        isRunning = true
        onConflictsChanged?(conflicts)
    }

    /// Снимает всё: регистрации, маршруты, общий обработчик.
    func stop() {
        for entry in registrations {
            UnregisterEventHotKey(entry.ref)
            // Убираем только свои маршруты — на случай, если в системе всё же
            // окажется второй экземпляр, он не должен потерять свои.
            WindowHotkeys.routes.removeValue(forKey: entry.identifier)
        }
        registrations.removeAll()
        if let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
        if WindowHotkeys.owner === self { WindowHotkeys.owner = nil }
        let hadConflicts = !conflicts.isEmpty
        conflicts.removeAll()
        isRunning = false
        if hadConflicts { onConflictsChanged?(conflicts) }
    }

    /// Пользователь поменял комбинации или переключил тумблер — перерегистрировать.
    /// Отдельное имя, а не `start()`, чтобы на месте вызова читалось намерение.
    func reload() {
        start()
    }

    // MARK: Регистрация

    private func installHandler() -> Bool {
        guard handler == nil else { return true }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        var ref: EventHandlerRef?
        // Один обработчик на все комбинации: Carbon и так отдаёт EventHotKeyID,
        // по которому мы находим раскладку. Отдельный handler на каждый хоткей —
        // лишние объекты в очереди событий приложения без единого плюса.
        let status = InstallEventHandler(GetEventDispatcherTarget(),
                                         windowHotkeyEventHandler,
                                         1, &spec, nil, &ref)
        guard status == noErr, let ref else { return false }
        handler = ref
        return true
    }

    private func register(_ bindings: [WindowDirection: WindowHotkey]) {
        var claimed: [WindowHotkey: WindowDirection] = [:]
        // Порядок обхода фиксирован по rawValue: словарь отдаёт ключи в произвольном
        // порядке, и при дубле комбинации «победитель» менялся бы от запуска к запуску.
        for direction in bindings.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let hotkey = bindings[direction] else { continue }

            // Дубль внутри нашего же набора Carbon вернул бы как eventHotKeyExistsErr,
            // и UI обвинил бы чужое приложение. Ловим до регистрации.
            if let existing = claimed[hotkey] {
                conflicts[direction] = .duplicate(existing)
                continue
            }

            let identifier = WindowHotkeys.nextIdentifier
            var ref: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: windowHotkeySignature, id: identifier)
            let status = RegisterEventHotKey(hotkey.keyCode, hotkey.modifiers, hotKeyID,
                                             GetEventDispatcherTarget(), 0, &ref)
            if status == noErr, let ref {
                WindowHotkeys.nextIdentifier = identifier == UInt32.max ? 1 : identifier + 1
                registrations.append((identifier: identifier, ref: ref))
                WindowHotkeys.routes[identifier] = direction
                claimed[hotkey] = direction
            } else {
                // Не бросаем и не падаем: одна занятая комбинация не повод лишать
                // пользователя остальных двадцати.
                conflicts[direction] = status == OSStatus(eventHotKeyExistsErr)
                    ? .takenByAnotherApp
                    : .failed(status)
            }
        }
    }
}

// MARK: - Дефолты и хранение

extension WindowHotkeys {

    /// Дефолтная раскладка — та же, что у Rectangle (и наследующего ей Spectacle).
    ///
    /// Почему именно она: у миллионов пользователей уже есть мышечная память на ⌃⌥,
    /// а главная претензия к Loop в отзывах — как раз стоимость переучивания.
    /// И почему это безопасно: системные шорткаты тайлинга macOS — это `fn⌃ + стрелки`,
    /// а вовсе не ⌃⌥, так что пересечений нет ни одного.
    ///
    /// Чего здесь сознательно НЕТ: комбинаций на `fn⌃*`, `fn⌃⇧*`, `fn⌃⌥⇧*`. Технически
    /// Carbon перехватил бы их раньше меню, но подпись шортката в меню Window осталась
    /// бы системной — пользователь видел бы в меню клавиши, которые больше не работают.
    ///
    /// Про macOS 15.0–15.1: Apple запрещала регистрацию, где все модификаторы — только
    /// Shift и/или Option. В каждой нашей комбинации есть Control, поэтому набор
    /// регистрируется на любой версии системы.
    static let defaultBindings: [WindowDirection: WindowHotkey] = {
        let base = controlKey | optionKey
        let entries: [(WindowDirection, Int, Int)] = [
            // Половины
            // Стрелки отдают ЦИКЛ, а не половину (критерий AC8 спеки).
            // Первое нажатие всё равно даёт половину — мышечная память пользователей
            // Rectangle не ломается, — а повторное шагает половина -> треть -> две трети,
            // как в Loop. Это ровно та фича, ради которой люди переходят на Loop
            // с Rectangle: «одна комбинация вместо трёх».
            (.leftCycle, kVK_LeftArrow, base),
            (.rightCycle, kVK_RightArrow, base),
            (.topCycle, kVK_UpArrow, base),
            (.bottomCycle, kVK_DownArrow, base),
            // Четверти — буквы U/I/J/K лежат «квадратом» под правой рукой
            (.topLeftQuarter, kVK_ANSI_U, base),
            (.topRightQuarter, kVK_ANSI_I, base),
            (.bottomLeftQuarter, kVK_ANSI_J, base),
            (.bottomRightQuarter, kVK_ANSI_K, base),
            // Общие
            (.maximize, kVK_Return, base),
            (.center, kVK_ANSI_C, base),
            (.undo, kVK_Delete, base),
            (.larger, kVK_ANSI_Equal, base),
            (.smaller, kVK_ANSI_Minus, base),
            (.maximizeHeight, kVK_UpArrow, base | shiftKey),
            // Горизонтальные трети — ряд D/E/F/T/G слева направо по смыслу
            (.leftThird, kVK_ANSI_D, base),
            (.leftTwoThirds, kVK_ANSI_E, base),
            (.centerThirdHorizontal, kVK_ANSI_F, base),
            (.rightTwoThirds, kVK_ANSI_T, base),
            (.rightThird, kVK_ANSI_G, base),
            // Экраны — те же стрелки плюс ⌘
            (.previousScreen, kVK_LeftArrow, base | cmdKey),
            (.nextScreen, kVK_RightArrow, base | cmdKey),
        ]
        var table: [WindowDirection: WindowHotkey] = [:]
        for (direction, key, modifiers) in entries {
            table[direction] = WindowHotkey(keyCode: key, modifiers: modifiers)
        }
        return table
    }()

    /// Переопределения пользователя. Отсутствие записи означает «дефолт», а не
    /// «выключено»: так добавление новых раскладок в будущих версиях не требует миграции
    /// сохранённых настроек.
    static func customBindings() -> [WindowDirection: WindowHotkey] {
        guard let data = UserDefaults.standard.data(forKey: NotchClipCore.Settings.windowsHotkeysKey),
              let raw = try? JSONDecoder().decode([String: WindowHotkey].self, from: data)
        else { return [:] }
        var result: [WindowDirection: WindowHotkey] = [:]
        for (key, hotkey) in raw {
            // Раскладку могли убрать между версиями — молча пропускаем, а не роняем разбор.
            guard let direction = WindowDirection(rawValue: key) else { continue }
            result[direction] = hotkey
        }
        return result
    }

    /// Итоговый набор: дефолты, перекрытые пользовательскими.
    static func effectiveBindings() -> [WindowDirection: WindowHotkey] {
        defaultBindings.merging(customBindings()) { _, custom in custom }
    }

    static func binding(for direction: WindowDirection) -> WindowHotkey? {
        effectiveBindings()[direction]
    }

    /// Сохраняет комбинацию для одной раскладки. Вызывающий затем дёргает `reload()` —
    /// автоматически не перерегистрируем, иначе пакетная правка перерегистрировала бы
    /// весь набор на каждый чих.
    static func setBinding(_ hotkey: WindowHotkey, for direction: WindowDirection) {
        var custom = customBindings()
        custom[direction] = hotkey
        saveCustomBindings(custom)
    }

    /// Полный сброс к дефолтам.
    static func resetBindings() {
        UserDefaults.standard.removeObject(forKey: NotchClipCore.Settings.windowsHotkeysKey)
    }

    static func saveCustomBindings(_ bindings: [WindowDirection: WindowHotkey]) {
        // Совпавшее с дефолтом не сохраняем: иначе смена дефолта в новой версии
        // не доехала бы до тех, кто ничего руками не менял.
        var raw: [String: WindowHotkey] = [:]
        for (direction, hotkey) in bindings where defaultBindings[direction] != hotkey {
            raw[direction.rawValue] = hotkey
        }
        let defaults = UserDefaults.standard
        guard !raw.isEmpty else {
            defaults.removeObject(forKey: NotchClipCore.Settings.windowsHotkeysKey)
            return
        }
        guard let data = try? JSONEncoder().encode(raw) else { return }
        defaults.set(data, forKey: NotchClipCore.Settings.windowsHotkeysKey)
    }
}

// MARK: - C-обработчик Carbon

/// Функция верхнего уровня, а не замыкание в методе: @convention(c) запрещает захват
/// контекста, и такая форма делает ограничение явным — компилятор просто не даст
/// протащить сюда ссылку на объект.
private func windowHotkeyEventHandler(_ callRef: EventHandlerCallRef?,
                                      _ event: EventRef?,
                                      _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(event,
                                   EventParamName(kEventParamDirectObject),
                                   EventParamType(typeEventHotKeyID),
                                   nil,
                                   MemoryLayout<EventHotKeyID>.size,
                                   nil,
                                   &hotKeyID)
    // Чужая подпись — обработчик общий на приложение, и хоткеи не наши бывают.
    // Возвращаем eventNotHandledErr, чтобы событие пошло дальше по цепочке.
    guard status == noErr, hotKeyID.signature == windowHotkeySignature else {
        return OSStatus(eventNotHandledErr)
    }

    let identifier = hotKeyID.id
    // Carbon диспетчеризует kEventHotKeyPressed на главном потоке приложения
    // (GetEventDispatcherTarget — главный диспетчер), поэтому обычный путь синхронный:
    // лишний прыжок через очередь добавил бы задержку к тому, что обязано
    // ощущаться мгновенным. Проверка потока — страховка от неверного предположения:
    // assumeIsolated вне главного потока не ошибается тихо, а падает.
    if Thread.isMainThread {
        MainActor.assumeIsolated { WindowHotkeys.deliver(identifier: identifier) }
    } else {
        DispatchQueue.main.async { WindowHotkeys.deliver(identifier: identifier) }
    }
    return noErr   // хоткей наш — событие поглощено, дальше не идёт
}
