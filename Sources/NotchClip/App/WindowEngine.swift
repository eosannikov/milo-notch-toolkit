import AppKit
import NotchClipCore

// MARK: - Движок раскладки окон
//
// Связывает три вещи: чистую геометрию из NotchClipCore, AX-мост (AXWindow) и историю
// окон. Наружу — один метод apply(_:), который дёргают хоткеи, плитки вкладки и
// радиальное меню.
//
// Путь раскладки асинхронный: выход из нативного fullscreen требует паузы на анимацию
// Spaces, и без неё окно попадает мимо (kAXPosition до конца анимации отдаёт
// промежуточные значения).

@MainActor
final class WindowEngine {
    static let shared = WindowEngine()

    /// Что мы помним про каждое окно.
    ///
    /// Обзёрверы AX здесь сознательно не используются: kAXWindowMoved приходит и от НАШИХ
    /// собственных изменений, пришлось бы вести флаг «сейчас двигаю я». Подход Rectangle
    /// проще и надёжнее — запоминаем фрейм, который выставили сами, и при следующем
    /// действии сравниваем его с текущим.
    private struct Record {
        /// Фрейм до нашего ПЕРВОГО вмешательства. Сюда возвращает «Исходный размер».
        var initialFrame: CGRect
        /// Фрейм прямо перед последним действием. Сюда возвращает «Отменить».
        var previousFrame: CGRect
        /// Фрейм, который мы выставили сами. Расхождение с текущим = пользователь трогал окно.
        var lastAppliedFrame: CGRect
        /// Последняя применённая раскладка — нужна, чтобы понять, что цикл продолжается.
        var lastDirection: WindowDirection?
        /// Позиция в цикле. Помнится ДЛЯ КАЖДОГО ОКНА отдельно (как в Loop).
        var cycleIndex: Int
    }

    private var records: [WindowKey: Record] = [:]
    private var terminationObserver: NSObjectProtocol?

    private init() {
        // История живёт в памяти и растёт, пока работают приложения. Чистим по их завершении,
        // иначе за сутки словарь накопит записи по всем когда-либо открытым окнам.
        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil, queue: .main
        ) { note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .processIdentifier
            Task { @MainActor in
                guard let pid else { return }
                WindowEngine.shared.forget(pid: pid)
            }
        }
    }

    /// Потолок истории.
    ///
    /// Записи чистятся по завершении приложения, но окна закрываются и внутри живущего
    /// процесса: у Chrome или Preview за неделю работы словарь набирает записи по всем
    /// когда-либо открытым окнам, и каждая держит живой AXUIElement. 512 — заведомо
    /// больше, чем одновременно открыто у человека, но конечно.
    private static let maxRecords = 512

    private func pruneRecordsIfNeeded() {
        guard records.count > Self.maxRecords else { return }
        // Дёшево и достаточно: выкидываем записи мёртвых окон. У живого окна
        // kAXRole читается, у закрытого — нет.
        records = records.filter { key, _ in
            key.element.stringValue(.role) != nil
        }
    }

    private func forget(pid: pid_t) {
        records = records.filter { $0.key.pid != pid }
        AXPidSerializer.shared.forget(pid: pid)
    }

    // MARK: - Точка входа

    /// Применить раскладку к окну последнего активного приложения.
    /// Возвращает false, если делать было нечего (нет разрешения, нет подходящего окна).
    /// - Parameter preferredScreen: экран, на который раскладывать, даже если окно
    ///   сейчас на другом. Нужен радиальному меню: пользователь открыл кольцо на том
    ///   экране, где курсор, и ждёт раскладку именно там (у Loop это поведение
    ///   «Move window to cursor's screen», включённое по умолчанию).
    @discardableResult
    func apply(_ direction: WindowDirection, preferredScreen: NSScreen? = nil) async -> Bool {
        guard NotchClipCore.Settings.windowsEnabled else { return false }
        guard AccessibilityAccess.shared.isGranted else { return false }
        guard let window = FrontAppTracker.shared.manageableTargetWindow() else { return false }
        return await apply(direction, to: window, preferredScreen: preferredScreen)
    }

    /// Синхронная обёртка для колбэков (хоткеи, кнопки, кольцо) — они не async.
    func applyAsync(_ direction: WindowDirection, preferredScreen: NSScreen? = nil) {
        Task { await apply(direction, preferredScreen: preferredScreen) }
    }

    @discardableResult
    func apply(_ direction: WindowDirection,
               to window: AXWindow,
               preferredScreen: NSScreen? = nil) async -> Bool {
        // Полноэкранное окно двигать нельзя — сначала выводим и ждём анимацию Spaces.
        guard await window.leaveFullScreenIfNeeded() else { return false }
        guard let currentFrame = window.frame else { return false }

        let key = window.key
        var record = records[key] ?? Record(
            initialFrame: currentFrame,
            previousFrame: currentFrame,
            lastAppliedFrame: currentFrame,
            lastDirection: nil,
            cycleIndex: 0
        )

        // Пользователь сам подвинул или изменил окно с прошлого раза?
        // Сравниваем с ФАКТИЧЕСКИМ фреймом, который получился у нас, а не с запрошенным:
        // у зажатых окон (терминал, FaceTime) запрошенный не совпадал бы никогда.
        let movedExternally = !currentFrame.approximatelyEqual(to: record.lastAppliedFrame)
        if movedExternally {
            // Новая точка отката и сброс цикла: продолжать чужой цикл бессмысленно.
            record.initialFrame = currentFrame
            record.cycleIndex = 0
            record.lastDirection = nil
        }
        // Цель отката снимаем ДО перезаписи: resolve получает record как inout и увидел
        // бы уже обновлённое значение, то есть «Отменить» возвращало бы окно ровно туда,
        // где оно и стоит.
        let undoTarget = record.previousFrame
        record.previousFrame = currentFrame

        guard let resolved = resolve(direction, record: &record, window: window,
                                     currentFrame: currentFrame,
                                     undoTarget: undoTarget,
                                     preferredScreen: preferredScreen) else {
            return false
        }

        let actual = window.setFrame(resolved.target,
                                     sizeFirst: resolved.changesScreen,
                                     workArea: resolved.workArea)
        guard let actual else { return false }

        record.lastAppliedFrame = actual
        record.lastDirection = direction
        records[key] = record
        pruneRecordsIfNeeded()
        return true
    }

    // MARK: - Разрешение раскладки в конкретный прямоугольник

    private struct Resolved {
        let target: CGRect
        let workArea: CGRect
        let changesScreen: Bool
    }

    private func resolve(_ direction: WindowDirection,
                         record: inout Record,
                         window: AXWindow,
                         currentFrame: CGRect,
                         undoTarget: CGRect,
                         preferredScreen: NSScreen?) -> Resolved? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        let screenFrames = screens.map(\.axFrame)
        let windowIndex = AXCoordinates.bestScreenIndex(for: currentFrame,
                                                        screenFrames: screenFrames) ?? 0
        // Экран под курсором имеет приоритет над экраном окна: кольцо открыли там,
        // где курсор, и раскладку ждут именно там.
        let currentIndex = preferredScreen.flatMap { screens.firstIndex(of: $0) } ?? windowIndex
        let currentArea = workArea(for: screens[currentIndex])
        // Окно переезжает на другой экран — тогда нужен предварительный setSize,
        // иначе macOS зажмёт размер по старому дисплею.
        let movesToOtherScreen = currentIndex != windowIndex

        switch direction {
        // Возврат по истории: считать нечего, берём запомненный прямоугольник.
        case .undo:
            return Resolved(target: undoTarget, workArea: currentArea,
                            changesScreen: movesToOtherScreen)
        case .initialFrame:
            return Resolved(target: record.initialFrame, workArea: currentArea,
                            changesScreen: movesToOtherScreen)

        // Перенос на другой экран: пропорции сохраняем, иначе окно с большого монитора
        // приезжает на маленький «обрезком», а обратно — марочкой в углу.
        case .nextScreen, .previousScreen:
            guard screens.count > 1 else { return nil }
            let step = direction == .nextScreen ? 1 : -1
            let targetIndex = ((currentIndex + step) % screens.count + screens.count) % screens.count
            let targetArea = workArea(for: screens[targetIndex])
            let target = WindowScreenTransfer.proportionalFrame(currentFrame,
                                                                 from: currentArea,
                                                                 to: targetArea)
            return Resolved(target: target, workArea: targetArea, changesScreen: true)

        default:
            break
        }

        // Циклы: повторное нажатие той же комбинации шагает по списку.
        // Позиция цикла — своя для каждого окна, поэтому живёт в record.
        var effective = direction
        if direction.isCycle {
            let members = direction.cycleMembers
            let index: Int
            if record.lastDirection == direction {
                index = (record.cycleIndex + 1) % members.count
            } else {
                index = 0
            }
            record.cycleIndex = index
            effective = members[index]
        } else {
            record.cycleIndex = 0
        }

        let ctx = LayoutContext(
            workArea: currentArea,
            currentFrame: currentFrame,
            padding: NotchClipCore.Settings.windowPadding,
            sizeIncrement: NotchClipCore.Settings.windowsSizeIncrement
        )
        guard let target = effective.frame(in: ctx) else { return nil }
        return Resolved(target: target, workArea: currentArea, changesScreen: movesToOtherScreen)
    }

    // MARK: - Рабочая область экрана

    /// visibleFrame в AX-координатах за вычетом полосы Stage Manager и, при необходимости,
    /// зоны выреза камеры.
    func workArea(for screen: NSScreen) -> CGRect {
        // Stage Manager включают из Центра управления, не заходя в нашу вкладку.
        // Снимок системного состояния обновляем перед раскладкой, но не чаще раза
        // в секунду: чтение чужого домена настроек не бесплатное, а хоткей могут
        // держать зажатым.
        AccessibilityAccess.shared.refreshSystemStateIfStale()

        var area = screen.axVisibleFrame

        // Полоса Stage Manager. visibleFrame её НЕ учитывает — вычитаем сами.
        // Сторона противоположна положению Dock: Dock слева -> полоса справа.
        let stage = AccessibilityAccess.shared.stageManager
        if NotchClipCore.Settings.windowsRespectStageManager, stage.occupiesSpace {
            let strip = min(NotchClipCore.Settings.windowsStageStripSize, area.width / 2)
            switch stage.side {
            case .left:
                area.origin.x += strip
                area.size.width -= strip
            case .right:
                area.size.width -= strip
            }
        }

        // Вырез камеры. В обычной ситуации ничего делать не нужно: visibleFrame уже
        // исключает полосу меню (34pt на этой машине), а вырез ниже неё (33pt).
        // Но если пользователь включил автоскрытие полосы меню, visibleFrame дотягивается
        // до самого верха экрана — и раскладка загнала бы окно под камеру.
        if !NotchClipCore.Settings.windowsIgnoreNotch {
            let notchHeight = screen.safeAreaInsets.top
            if notchHeight > 0 {
                let screenTopAX = screen.axFrame.minY
                let overlap = (screenTopAX + notchHeight) - area.minY
                if overlap > 0 {
                    area.origin.y += overlap
                    area.size.height -= overlap
                }
            }
        }

        return area
    }

}
