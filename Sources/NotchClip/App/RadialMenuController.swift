import AppKit
import Observation
import SwiftUI
import NotchClipCore

// Радиальное меню вокруг курсора: кольцо в панели поверх всех приложений,
// включая полноэкранные, без забора фокуса.
//
// ГЕОМЕТРИЯ ВЫБОРА — как в Loop, с его числами. Позиция курсора снимается ОДИН раз
// при открытии; дальше угол и дистанция считаются от этой исходной точки, а не от
// абсолютной позиции. Это принципиально: пользователь «тянет» от места, где стоял
// курсор, и одинаковый жест даёт одинаковый результат в любом углу экрана.

/// Наблюдаемая модель кольца. Живёт ровно столько, сколько открыто меню.
@MainActor
@Observable
final class RadialMenuModel {
    /// Секторы по кругу, начиная с верхнего, по часовой стрелке.
    var actions: [WindowDirection]
    /// Действие в центре кольца.
    var centerAction: WindowDirection
    /// Что подсвечено сейчас. nil — курсор в мёртвой зоне, действия нет.
    var selection: WindowDirection?
    /// Скругление углов кольца, 30…50pt из настроек (50 = ровный круг).
    var cornerRadius: CGFloat
    /// Толщина кольца, 10…35pt из настроек.
    var thickness: CGFloat

    init(actions: [WindowDirection],
         centerAction: WindowDirection,
         cornerRadius: CGFloat,
         thickness: CGFloat) {
        self.actions = actions
        self.centerAction = centerAction
        self.cornerRadius = cornerRadius
        self.thickness = thickness
    }
}

/// Панель кольца.
///
/// На macOS 26 панель неактивного приложения рисуется тусклой — акцентный цвет
/// выцветает до серого, и подсветка сектора перестаёт читаться. Лечится тем же
/// приёмом, что и в Loop: объявить собственные свойства с этими именами.
/// Приватных символов здесь не используется — мы не ссылаемся на чужой метод,
/// а определяем свой, который AppKit найдёт через ObjC-диспетчеризацию.
private final class RadialMenuPanel: NSPanel {
    @objc dynamic var hasKeyAppearance: Bool { true }
    @objc dynamic var hasActiveAppearance: Bool { true }

    // Кольцо не должно получать фокус ни при каких условиях: фронтовое приложение
    // обязано остаться фронтовым, иначе раскладывать будет нечего.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class RadialMenuController {

    // MARK: - Колбэки для интеграции

    /// Выделение сменилось (в том числе на nil). Вызывается только при фактической
    /// смене, не на каждое движение мыши.
    ///
    /// Закрытие меню этот колбэк СОЗНАТЕЛЬНО не дёргает: иначе close() обнулял бы
    /// выделение ровно перед тем, как его прочитает onCommit триггера.
    var onSelectionChange: ((WindowDirection?) -> Void)?

    // MARK: - Настраиваемый набор действий

    /// 8 секторов по кругу с верха по часовой стрелке — раскладка Loop
    /// по умолчанию, из которой пришла мышечная память пользователей.
    static let defaultActions: [WindowDirection] = [
        .topHalf, .topRightQuarter, .rightHalf, .bottomRightQuarter,
        .bottomHalf, .bottomLeftQuarter, .leftHalf, .topLeftQuarter
    ]

    var actions: [WindowDirection] = RadialMenuController.defaultActions
    var centerAction: WindowDirection = .maximize

    // MARK: - Состояние

    private(set) var isOpen = false
    private(set) var selection: WindowDirection?
    /// Точка, от которой считаются угол и дистанция (глобальные координаты Cocoa).
    private(set) var origin: CGPoint = .zero
    /// Экран, на котором открыли меню. Нужен движку: раскладка применяется
    /// к экрану под курсором, а не к экрану окна.
    private(set) var originScreen: NSScreen?

    private var panel: RadialMenuPanel?
    private var model: RadialMenuModel?
    private var mouseMonitors: [Any] = []

    // MARK: - Константы геометрии
    //
    // Сторона кольца — 100pt, ровно как у Loop, и она НЕ настраивается: от её
    // половины отсчитываются пороги выбора. Настройка radialMenuRadius управляет
    // только скруглением углов (50 = круг, 30 = скруглённый квадрат), а
    // radialMenuThickness — толщиной обода.

    /// Сторона кольца. Единственный источник истины: от её половины отсчитываются
    /// и порог выбора сектора здесь, и размер отрисовки в RadialMenuView.
    /// Раньше константа была объявлена в двух местах независимо — правка одной
    /// стороны тихо разъехалась бы с другой.
    static let menuSide: CGFloat = 100
    /// Запас вокруг кольца — под тень и подсветку, чтобы их не срезало окном.
    private static let panelInset: CGFloat = 12
    /// Мёртвая зона в центре: ближе этого расстояния действия нет.
    private static let centerThreshold: CGFloat = 10

    init() {}

    // MARK: - Открытие и закрытие

    func open() {
        guard !isOpen else { return }

        origin = NSEvent.mouseLocation
        // NSMouseInRect, а НЕ frame.contains: у CGRect.contains полуоткрытые
        // интервалы, и курсор ровно на верхней или правой границе экрана
        // не попал бы никуда.
        originScreen = NSScreen.screens.first { NSMouseInRect(origin, $0.frame, false) } ?? NSScreen.main
        selection = nil

        let model = RadialMenuModel(actions: actions,
                                    centerAction: centerAction,
                                    cornerRadius: NotchClipCore.Settings.radialMenuRadius,
                                    thickness: NotchClipCore.Settings.radialMenuThickness)
        self.model = model

        let side = RadialMenuController.menuSide + RadialMenuController.panelInset * 2
        let frame = CGRect(x: origin.x - side / 2, y: origin.y - side / 2, width: side, height: side)

        let panel = RadialMenuPanel(contentRect: frame,
                                    styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered,
                                    defer: false)
        panel.isFloatingPanel = true
        // .screenSaver, а не .floating: уровня floating (3) не хватает, чтобы
        // оказаться поверх приложения в нативном полноэкранном режиме.
        panel.level = .screenSaver
        // .fullScreenAuxiliary обязателен рядом с .canJoinAllSpaces: у последнего
        // известная проблема — окно не появляется на Space'ах, созданных ПОСЛЕ
        // запуска приложения.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        // Курсор проходит насквозь: кольцо — индикатор, а не мишень.
        // (Поэтому здесь не нужен приём с Color.white.opacity(0.001) для хит-зон,
        //  которым лечится потеря кликов над прозрачным фоном на macOS 26.)
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.worksWhenModal = true
        // Тему не навязываем: кольцо появляется поверх чужого контента где угодно,
        // и системный вид уместнее, чем тема панели у выреза.

        let hosting = NSHostingView(rootView: RadialMenuView(model: model))
        hosting.sizingOptions = []
        hosting.frame = CGRect(origin: .zero, size: frame.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        // orderFrontRegardless, а НЕ makeKeyAndOrderFront: последний украл бы
        // фокус у приложения, окно которого мы собираемся двигать.
        panel.orderFrontRegardless()

        self.panel = panel
        isOpen = true
        startMouseObservation()
        // Курсор мог уехать между нажатием триггера и появлением панели
        // (особенно при ненулевой задержке) — считаем выделение сразу.
        updateSelectionFromCursor()
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        stopMouseObservation()
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        model = nil
        selection = nil
        originScreen = nil
    }

    // MARK: - Слежение за курсором

    /// Мониторы живут только пока меню открыто — в покое кольцо не стоит ничего.
    /// Оба обязательны: глобальный монитор молчит для событий собственного
    /// приложения, локальный — для чужих.
    private func startMouseObservation() {
        stopMouseObservation()
        let matching: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged
        ]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: matching, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.updateSelectionFromCursor() }
        }) {
            mouseMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: matching, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.updateSelectionFromCursor() }
            return event
        }) {
            mouseMonitors.append(local)
        }
    }

    private func stopMouseObservation() {
        mouseMonitors.forEach(NSEvent.removeMonitor)
        mouseMonitors.removeAll()
    }

    // MARK: - Выбор сектора

    /// Пороги и формула — из Loop:
    /// - `distance > 50 − thickness` (по умолчанию 50 − 22 = 28pt) → сегмент кольца
    ///   по углу, `index = ((angle + halfSpan) / span) % N`;
    /// - `distance > 10pt` → центральное действие;
    /// - `distance ≤ 10pt` → без действия.
    ///
    /// ИЗВЕСТНОЕ ОГРАНИЧЕНИЕ: если курсор упёрся в край экрана, macOS его «пиннит»,
    /// и вектор от исходной точки перестаёт расти в эту сторону. Loop лечит это
    /// интегрированием дельт событий; здесь взята простая абсолютная позиция —
    /// в остальные семь направлений жест доступен всегда.
    private func updateSelectionFromCursor() {
        guard isOpen else { return }

        let point = NSEvent.mouseLocation
        let dx = point.x - origin.x
        let dy = point.y - origin.y
        let distance = hypot(dx, dy)
        let thickness = model?.thickness ?? NotchClipCore.Settings.radialMenuThickness

        let next: WindowDirection?
        if distance > RadialMenuController.menuSide / 2 - thickness, !actions.isEmpty {
            let count = actions.count
            // Угол по часовой стрелке от «вверх». В координатах Cocoa Y растёт вверх,
            // поэтому именно atan2(dx, dy): (0,1) → 0 вверх, (1,0) → π/2 вправо,
            // (0,−1) → π вниз, (−1,0) → 3π/2 влево.
            var angle = atan2(Double(dx), Double(dy))
            if angle < 0 { angle += 2 * .pi }
            let span = 2 * Double.pi / Double(count)
            let shifted = (angle + span / 2).truncatingRemainder(dividingBy: 2 * .pi)
            next = actions[Int(shifted / span) % count]
        } else if distance > RadialMenuController.centerThreshold {
            next = centerAction
        } else {
            next = nil
        }

        guard next != selection else { return }
        selection = next
        model?.selection = next
        // Обратная связь ровно как у Loop: тактильный «alignment» на каждой смене
        // действия. Звука нет — Loop свой удалил, и это правильно для оверлея,
        // который открывается десятки раз в день.
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        onSelectionChange?(next)
    }
}
