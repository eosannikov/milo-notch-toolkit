import CoreGraphics
import Foundation

// MARK: - Геометрия раскладки окон
//
// ВЕСЬ ФАЙЛ — чистые вычисления над CGRect. Никакого AppKit-состояния, никаких AX-вызовов.
// Причина: это самая хрупкая математика во вкладке «Окна» (мультимонитор, отрицательные
// координаты, два разных пространства координат), и она обязана быть покрыта
// детерминированным гейтом NotchClipSelfCheck.
//
// ПРОСТРАНСТВО КООРДИНАТ. Всё здесь — в координатах Accessibility: начало в ВЕРХНЕМ левом
// углу главного экрана, Y растёт ВНИЗ. Именно в них работают kAXPosition/kAXSize и
// CGDisplayBounds, поэтому раскладку считаем сразу в них и не конвертируем результат.
// Конвертация из AppKit-пространства (начало внизу слева) — в AXCoordinates ниже.

// MARK: - Отступы

/// Отступы раскладки. Внешние — от краёв рабочей области, `window` — зазор МЕЖДУ окнами.
///
/// Механика зазора (как в Loop): половина `window` применяется к каждой стороне фрейма,
/// КОТОРАЯ НЕ КАСАЕТСЯ края рабочей области. Два соседних окна дают по половине —
/// в сумме ровно `window`. Стороны у края экрана получают только внешний отступ,
/// иначе окно отъезжало бы от края на двойное расстояние.
public struct WindowPadding: Sendable, Equatable {
    public var enabled: Bool
    public var top: CGFloat
    public var bottom: CGFloat
    public var left: CGFloat
    public var right: CGFloat
    /// Зазор между окнами (делится пополам между соседями).
    public var window: CGFloat

    public static let none = WindowPadding(
        enabled: false, top: 0, bottom: 0, left: 0, right: 0, window: 0
    )

    public init(enabled: Bool, top: CGFloat, bottom: CGFloat,
                left: CGFloat, right: CGFloat, window: CGFloat) {
        self.enabled = enabled
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
        self.window = window
    }
}

// MARK: - Контекст расчёта

/// Всё, что нужно, чтобы посчитать целевой прямоугольник. Всё — в AX-координатах.
public struct LayoutContext: Sendable, Equatable {
    /// Рабочая область экрана: visibleFrame за вычетом полосы Stage Manager.
    public var workArea: CGRect
    /// Текущий фрейм окна (нужен раскладкам, сохраняющим размер: center, larger, ...).
    public var currentFrame: CGRect
    public var padding: WindowPadding
    /// Шаг для «увеличить»/«уменьшить», points.
    public var sizeIncrement: CGFloat

    public init(workArea: CGRect,
                currentFrame: CGRect = .zero,
                padding: WindowPadding = .none,
                sizeIncrement: CGFloat = 20) {
        self.workArea = workArea
        self.currentFrame = currentFrame
        self.padding = padding
        self.sizeIncrement = sizeIncrement
    }
}

// MARK: - Раскладки

public enum WindowDirection: String, CaseIterable, Identifiable, Sendable, Codable {
    // Половины
    case leftHalf, rightHalf, topHalf, bottomHalf
    // Четверти
    case topLeftQuarter, topRightQuarter, bottomLeftQuarter, bottomRightQuarter
    // Горизонтальные трети
    case leftThird, centerThirdHorizontal, rightThird, leftTwoThirds, rightTwoThirds
    // Вертикальные трети
    case topThird, centerThirdVertical, bottomThird, topTwoThirds, bottomTwoThirds
    // Общие
    case maximize, almostMaximize, center, macOSCenter, maximizeHeight, maximizeWidth
    // Изменение размера
    case larger, smaller
    // Экраны (считает движок — зависит от списка экранов)
    case nextScreen, previousScreen
    // История (считает движок)
    case undo, initialFrame
    // Циклы (разворачиваются в статические раскладки)
    case leftCycle, rightCycle, topCycle, bottomCycle

    public var id: String { rawValue }

    // MARK: Единичный прямоугольник
    //
    // Доля рабочей области в [0,1]×[0,1], начало — верхний левый угол.
    // nil — раскладка не выражается долей (сохраняет размер окна либо требует движок).

    /// Публично: этим же прямоугольником вкладка рисует превью-плитку раскладки.
    public var unitRect: CGRect? {
        let third = 1.0 / 3.0
        let twoThirds = 2.0 / 3.0
        switch self {
        case .leftHalf:              return CGRect(x: 0, y: 0, width: 0.5, height: 1)
        case .rightHalf:             return CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
        case .topHalf:               return CGRect(x: 0, y: 0, width: 1, height: 0.5)
        case .bottomHalf:            return CGRect(x: 0, y: 0.5, width: 1, height: 0.5)

        case .topLeftQuarter:        return CGRect(x: 0, y: 0, width: 0.5, height: 0.5)
        case .topRightQuarter:       return CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)
        case .bottomLeftQuarter:     return CGRect(x: 0, y: 0.5, width: 0.5, height: 0.5)
        case .bottomRightQuarter:    return CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)

        case .leftThird:             return CGRect(x: 0, y: 0, width: third, height: 1)
        case .centerThirdHorizontal: return CGRect(x: third, y: 0, width: third, height: 1)
        case .rightThird:            return CGRect(x: twoThirds, y: 0, width: third, height: 1)
        case .leftTwoThirds:         return CGRect(x: 0, y: 0, width: twoThirds, height: 1)
        case .rightTwoThirds:        return CGRect(x: third, y: 0, width: twoThirds, height: 1)

        case .topThird:              return CGRect(x: 0, y: 0, width: 1, height: third)
        case .centerThirdVertical:   return CGRect(x: 0, y: third, width: 1, height: third)
        case .bottomThird:           return CGRect(x: 0, y: twoThirds, width: 1, height: third)
        case .topTwoThirds:          return CGRect(x: 0, y: 0, width: 1, height: twoThirds)
        case .bottomTwoThirds:       return CGRect(x: 0, y: third, width: 1, height: twoThirds)

        case .maximize:              return CGRect(x: 0, y: 0, width: 1, height: 1)
        case .almostMaximize:        return CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)

        default:                     return nil
        }
    }

    /// Раскладка вычислима здесь и сейчас (не требует списка экранов или истории окна).
    public var isComputable: Bool {
        switch self {
        case .nextScreen, .previousScreen, .undo, .initialFrame: return false
        default: return true
        }
    }

    /// Циклы: повторное нажатие той же комбинации шагает по этому списку.
    /// Пустой список = обычная раскладка.
    public var cycleMembers: [WindowDirection] {
        switch self {
        case .leftCycle:   return [.leftHalf, .leftThird, .leftTwoThirds]
        case .rightCycle:  return [.rightHalf, .rightThird, .rightTwoThirds]
        case .topCycle:    return [.topHalf, .topThird, .topTwoThirds]
        case .bottomCycle: return [.bottomHalf, .bottomThird, .bottomTwoThirds]
        default:           return []
        }
    }

    public var isCycle: Bool { !cycleMembers.isEmpty }

    // MARK: Расчёт целевого прямоугольника

    /// Целевой прямоугольник в AX-координатах. nil — раскладку считает движок
    /// (смена экрана, undo) либо это цикл, который сначала надо развернуть.
    public func frame(in ctx: LayoutContext) -> CGRect? {
        if isCycle { return nil }

        let area = ctx.padding.enabled
            ? ctx.workArea.inset(top: ctx.padding.top, bottom: ctx.padding.bottom,
                                 left: ctx.padding.left, right: ctx.padding.right)
            : ctx.workArea

        // Раскладки-доли: считаем прямоугольник и добавляем внутренний зазор.
        if let unit = unitRect {
            let raw = CGRect(
                x: area.minX + unit.minX * area.width,
                y: area.minY + unit.minY * area.height,
                width: unit.width * area.width,
                height: unit.height * area.height
            )
            // almostMaximize уже отступает от краёв — внутренний зазор ей не нужен,
            // иначе отступ удваивается.
            guard self != .almostMaximize else { return raw.rounded() }
            return Self.applyWindowGap(to: raw, in: area, gap: gapAmount(ctx)).rounded()
        }

        // Раскладки, сохраняющие размер окна.
        let size = ctx.currentFrame.size
        switch self {
        case .center:
            return CGRect(x: area.midX - size.width / 2,
                          y: area.midY - size.height / 2,
                          width: size.width, height: size.height).rounded()

        case .macOSCenter:
            // Как NSWindow.center(): по горизонтали ровно по центру, по вертикали —
            // «несколько выше центра». Свободное место делится в отношении 1:2,
            // то есть сверху остаётся треть зазора, а не половина.
            return CGRect(x: area.midX - size.width / 2,
                          y: area.minY + (area.height - size.height) / 3,
                          width: size.width, height: size.height).rounded()

        case .maximizeHeight:
            // Зазор применяем ТОЛЬКО по вертикали. По горизонтали координата
            // наследуется у самого окна, и внутренний зазор по этой оси делал бы
            // раскладку неидемпотентной: результат каждого нажатия становится входом
            // следующего, окно ползёт вправо и сужается на каждом повторе.
            let raw = CGRect(x: ctx.currentFrame.minX, y: area.minY,
                             width: size.width, height: area.height)
            return Self.applyWindowGap(to: raw, in: area, gap: gapAmount(ctx),
                                       axes: .vertical).rounded()

        case .maximizeWidth:
            // Симметрично: зазор только по горизонтали.
            let raw = CGRect(x: area.minX, y: ctx.currentFrame.minY,
                             width: area.width, height: size.height)
            return Self.applyWindowGap(to: raw, in: area, gap: gapAmount(ctx),
                                       axes: .horizontal).rounded()

        case .larger, .smaller:
            let delta = (self == .larger ? 1 : -1) * ctx.sizeIncrement
            // Растём/сжимаемся от центра окна, затем вдавливаем внутрь рабочей области.
            let grown = ctx.currentFrame.insetBy(dx: -delta / 2, dy: -delta / 2)
            // Минимальный осмысленный размер — не даём схлопнуть окно в точку.
            guard grown.width >= 100, grown.height >= 100 else { return nil }
            return grown.pushedInside(area).rounded()

        default:
            return nil
        }
    }

    private func gapAmount(_ ctx: LayoutContext) -> CGFloat {
        ctx.padding.enabled ? ctx.padding.window : 0
    }

    /// Оси, по которым раскладка сама задаёт координату (и только по ним имеет право
    /// применяться внутренний зазор).
    struct LayoutAxes: OptionSet {
        let rawValue: Int
        static let horizontal = LayoutAxes(rawValue: 1 << 0)
        static let vertical = LayoutAxes(rawValue: 1 << 1)
        static let both: LayoutAxes = [.horizontal, .vertical]
    }

    /// Внутренний зазор: половина `gap` к каждой стороне, которая НЕ касается края
    /// рабочей области. Сторона у края уже получила внешний отступ.
    static func applyWindowGap(to rect: CGRect,
                               in area: CGRect,
                               gap: CGFloat,
                               axes: LayoutAxes = .both) -> CGRect {
        guard gap > 0 else { return rect }
        let half = gap / 2
        let eps: CGFloat = 0.5   // допуск: доли экрана дают дробные координаты
        var result = rect
        if axes.contains(.horizontal) {
            if rect.minX > area.minX + eps { result.origin.x += half; result.size.width -= half }
            if rect.maxX < area.maxX - eps { result.size.width -= half }
        }
        if axes.contains(.vertical) {
            if rect.minY > area.minY + eps { result.origin.y += half; result.size.height -= half }
            if rect.maxY < area.maxY - eps { result.size.height -= half }
        }
        return result
    }
}

// MARK: - Якорение окон, не принявших запрошенный размер
//
// Терминалы меняют размер по шагу символа, FaceTime держит соотношение сторон, у многих
// окон есть минимум. Итог: фактический размер != запрошенному, и наивная реализация
// оставляет окно в левом верхнем углу зоны с дырой у края экрана.
// Лечение (Rectangle ClampedWindowAligner / Loop anchoredFrame): по каждой оси смотрим,
// каких краёв рабочей области касалась ЦЕЛЕВАЯ зона — к тем и прижимаем.

public enum WindowAnchoring {
    /// Прижать фактический размер к тем краям рабочей области, которых касалась целевая зона.
    /// Касается обоих краёв или ни одного — центрируем по этой оси.
    public static func anchored(actualSize: CGSize,
                                target: CGRect,
                                workArea: CGRect,
                                tolerance: CGFloat = 2) -> CGRect {
        let touchesLeft = abs(target.minX - workArea.minX) <= tolerance
        let touchesRight = abs(target.maxX - workArea.maxX) <= tolerance
        let touchesTop = abs(target.minY - workArea.minY) <= tolerance
        let touchesBottom = abs(target.maxY - workArea.maxY) <= tolerance

        let x: CGFloat
        if touchesLeft && !touchesRight { x = target.minX }
        else if touchesRight && !touchesLeft { x = target.maxX - actualSize.width }
        else { x = target.midX - actualSize.width / 2 }

        let y: CGFloat
        if touchesTop && !touchesBottom { y = target.minY }
        else if touchesBottom && !touchesTop { y = target.maxY - actualSize.height }
        else { y = target.midY - actualSize.height / 2 }

        return CGRect(x: x, y: y, width: actualSize.width, height: actualSize.height)
            .pushedInside(workArea)
            .rounded()
    }
}

// MARK: - Перенос окна между экранами

public enum WindowScreenTransfer {
    /// Разложить окно на другом экране так же, как оно лежало на текущем: доли по осям
    /// сохраняются, размер масштабируется под новую рабочую область.
    ///
    /// Без масштабирования окно с монитора 2560pt приезжает на встроенный 1710pt
    /// «обрезком» шире экрана, а обратно — маркой в углу. Loop добавил сохранение
    /// пропорций в 1.4.0 именно по этой жалобе.
    public static func proportionalFrame(_ frame: CGRect,
                                         from: CGRect,
                                         to: CGRect) -> CGRect {
        guard from.width > 0, from.height > 0, to.width > 0, to.height > 0 else { return frame }
        let relX = (frame.minX - from.minX) / from.width
        let relY = (frame.minY - from.minY) / from.height
        // Доли размера зажимаем единицей: окно, вылезавшее за старую рабочую область,
        // не должно вылезать и за новую.
        let relW = min(frame.width / from.width, 1)
        let relH = min(frame.height / from.height, 1)
        return CGRect(x: to.minX + relX * to.width,
                      y: to.minY + relY * to.height,
                      width: relW * to.width,
                      height: relH * to.height)
            .pushedInside(to)
            .rounded()
    }
}

// MARK: - Конвертация координат AppKit <-> Accessibility
//
// AppKit: начало в НИЖНЕМ левом углу ГЛАВНОГО экрана (NSScreen.screens[0]), Y вверх.
// AX/CG:  начало в ВЕРХНЕМ левом углу того же экрана, Y вниз.
//
// Опорный экран — именно screens[0] («zero screen» по заголовку AppKit), а НЕ NSScreen.main:
// main — это «экран с key-окном», и на двух мониторах конвертация уехала бы на разницу высот.
//
// zeroScreenMaxY передаётся параметром, а не читается из NSScreen, — чтобы функция была
// чистой и проверялась в SelfCheck на реальных конфигурациях, включая экраны с
// отрицательными координатами.

public enum AXCoordinates {
    /// Флип прямоугольника между пространствами. Функция САМООБРАТНАЯ.
    ///
    /// Здесь именно `maxY`, а не `minY`: при флипе верхний край становится нижним.
    /// Для точки формула другая (см. ниже) — это классический источник ошибки.
    public static func flip(_ rect: CGRect, zeroScreenMaxY: CGFloat) -> CGRect {
        guard !rect.isNull else { return rect }
        return CGRect(x: rect.origin.x,
                      y: zeroScreenMaxY - rect.maxY,
                      width: rect.width,
                      height: rect.height)
    }

    /// Флип точки. Тоже самообратный.
    public static func flip(_ point: CGPoint, zeroScreenMaxY: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: zeroScreenMaxY - point.y)
    }

    /// Индекс экрана, на котором «в основном» находится окно.
    /// Полное вхождение выигрывает сразу, иначе — максимум площади пересечения.
    /// Все прямоугольники должны быть в ОДНОМ пространстве координат.
    public static func bestScreenIndex(for windowFrame: CGRect,
                                       screenFrames: [CGRect]) -> Int? {
        guard !screenFrames.isEmpty else { return nil }
        var best = 0
        var bestArea: CGFloat = -1
        for (index, frame) in screenFrames.enumerated() {
            if frame.contains(windowFrame) { return index }
            let intersection = frame.intersection(windowFrame)
            guard !intersection.isNull else { continue }
            let area = intersection.width * intersection.height
            if area > bestArea { bestArea = area; best = index }
        }
        // Ни одного пересечения (окно за пределами всех экранов) — отдаём главный.
        return bestArea < 0 ? 0 : best
    }
}

// MARK: - Утилиты CGRect

extension CGRect {
    /// Сжать прямоугольник с каждой стороны на свою величину.
    func inset(top: CGFloat, bottom: CGFloat, left: CGFloat, right: CGFloat) -> CGRect {
        CGRect(x: minX + left,
               y: minY + top,
               width: max(0, width - left - right),
               height: max(0, height - top - bottom))
    }

    /// Целые координаты: субпиксельные позиции окнам не нужны, а дробь плодит
    /// расхождения при сравнении «попали ли мы туда, куда просили».
    ///
    /// Округляем ГРАНИЦЫ, а не origin и size по отдельности. Иначе при нечётной высоте
    /// рабочей области (1019pt на встроенном экране этой машины) нижняя половина
    /// получает origin 543.5 -> 544 и height 509.5 -> 510, то есть maxY = 1054 при
    /// границе 1053 — окно свисает на пункт ниже рабочей области. Округление краёв
    /// заодно гарантирует, что соседние раскладки остаются встык.
    public func rounded() -> CGRect {
        let x0 = minX.rounded(), y0 = minY.rounded()
        let x1 = maxX.rounded(), y1 = maxY.rounded()
        return CGRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
    }

    /// Вдавить прямоугольник целиком внутрь границ, не меняя размер
    /// (если влезает; если нет — обрезать по границам).
    public func pushedInside(_ bounds: CGRect) -> CGRect {
        var result = self
        if result.width > bounds.width { result.size.width = bounds.width }
        if result.height > bounds.height { result.size.height = bounds.height }
        if result.maxX > bounds.maxX { result.origin.x = bounds.maxX - result.width }
        if result.maxY > bounds.maxY { result.origin.y = bounds.maxY - result.height }
        if result.minX < bounds.minX { result.origin.x = bounds.minX }
        if result.minY < bounds.minY { result.origin.y = bounds.minY }
        return result
    }

    /// Совпадение с допуском — AX-сеттеры и клампы ОС дают расхождение в доли пункта.
    public func approximatelyEqual(to other: CGRect, tolerance: CGFloat = 2) -> Bool {
        abs(minX - other.minX) <= tolerance &&
        abs(minY - other.minY) <= tolerance &&
        abs(width - other.width) <= tolerance &&
        abs(height - other.height) <= tolerance
    }
}
