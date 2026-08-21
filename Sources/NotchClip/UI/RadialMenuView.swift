import SwiftUI
import AppKit

/// Кольцо радиального меню.
///
/// Рисуется в панели, которая проходит клики насквозь, поэтому здесь нет ни одной
/// хит-зоны — только индикация. Геометрию задаёт RadialMenuController: сторона
/// кольца фиксирована (100pt, как у Loop), из настроек приходят скругление углов
/// и толщина обода.
///
/// Цвета — только семантические: кольцо появляется поверх произвольного контента
/// и обязано читаться и в тёмной, и в светлой теме.
struct RadialMenuView: View {
    let model: RadialMenuModel

    /// Непрерывный угол подсветки в градусах. Именно непрерывный, а не индекс:
    /// иначе переход из последнего сектора в первый прокручивал бы кольцо
    /// через весь круг в обратную сторону.
    @State private var highlightAngle: Double = 0
    /// Индекс подсвеченного сектора; nil — подсветки нет (центр или мёртвая зона).
    @State private var highlightedIndex: Int?

    /// Сторона кольца. Совпадает с RadialMenuController.menuSide — от её половины
    /// отсчитываются пороги выбора сектора.
    private let side: CGFloat = RadialMenuController.menuSide

    private var accent: Color { Color(nsColor: .controlAccentColor) }
    private var spring: Animation { .spring(response: 0.3, dampingFraction: 0.85) }

    init(model: RadialMenuModel) {
        self.model = model
    }

    var body: some View {
        ZStack {
            ringBase
            ringHighlight
            centerIndicator
        }
        .frame(width: side, height: side)
        // Панель чуть больше кольца — центрируем и оставляем запас под тень.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
        .onAppear { syncHighlight() }
        .onChange(of: model.selection) { syncHighlight() }
    }

    // MARK: - Обод

    private var ringBase: some View {
        RoundedRectangle(cornerRadius: model.cornerRadius, style: .continuous)
            .strokeBorder(.regularMaterial, lineWidth: model.thickness)
            .overlay {
                // Внешний контур: без него кольцо теряется на пёстрых обоях.
                RoundedRectangle(cornerRadius: model.cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            }
            .overlay {
                // Внутренний контур: радиус уменьшается ровно на толщину обода.
                RoundedRectangle(cornerRadius: innerCornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                    .padding(model.thickness)
            }
    }

    // MARK: - Подсветка сектора

    private var ringHighlight: some View {
        RoundedRectangle(cornerRadius: model.cornerRadius, style: .continuous)
            .strokeBorder(accent, lineWidth: model.thickness)
            .mask {
                // Маска строится для ВЕРХНЕГО сектора и доворачивается до нужного —
                // так смена сектора анимируется поворотом, а не перерисовкой формы.
                SectorShape(count: max(model.actions.count, 1))
                    .rotationEffect(.degrees(highlightAngle))
            }
            .opacity(highlightedIndex == nil ? 0 : 1)
            .animation(spring, value: highlightAngle)
            .animation(spring, value: highlightedIndex)
    }

    // MARK: - Центр

    private var centerIndicator: some View {
        let selected = model.selection == model.centerAction
        return ZStack {
            RoundedRectangle(cornerRadius: innerCornerRadius, style: .continuous)
                .fill(accent)
                .padding(model.thickness + 3)
                .opacity(selected ? 1 : 0)
            // Точка «домой»: показывает исходную позицию курсора, пока действие
            // не выбрано. Пропадает, когда центр подсвечен целиком.
            Circle()
                .fill(Color.primary.opacity(0.25))
                .frame(width: 6, height: 6)
                .opacity(selected ? 0 : 1)
        }
        .animation(spring, value: selected)
    }

    // MARK: - Вспомогательное

    private var innerCornerRadius: CGFloat {
        max(model.cornerRadius - model.thickness, 2)
    }

    /// Подтягивает угол подсветки к выбранному сектору по кратчайшей дуге.
    private func syncHighlight() {
        let count = max(model.actions.count, 1)
        guard let selection = model.selection,
              let index = model.actions.firstIndex(of: selection) else {
            highlightedIndex = nil
            return
        }

        let step = 360.0 / Double(count)
        var target = Double(index) * step
        // Ближайший эквивалент по кругу: 7 → 0 должен доворачиваться на один шаг
        // вперёд, а не откручиваться назад через весь круг.
        while target - highlightAngle > 180 { target -= 360 }
        while highlightAngle - target > 180 { target += 360 }

        if highlightedIndex == nil {
            // Подсветка появляется из ничего — ставим угол сразу, без прокрутки:
            // анимировать поворот невидимой маски бессмысленно и выглядит рвано.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { highlightAngle = target }
        } else {
            highlightAngle = target
        }
        highlightedIndex = index
    }
}

/// Сектор круга для верхнего (нулевого) элемента кольца.
/// Радиус берётся заведомо больше кольца — форма работает только как маска.
private struct SectorShape: Shape {
    let count: Int

    func path(in rect: CGRect) -> Path {
        let span = 2 * Double.pi / Double(max(count, 1))
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = max(rect.width, rect.height)
        // −π/2 переводит «вверх» в систему SwiftUI, где 0° — направление вправо.
        let start = Angle(radians: -span / 2 - .pi / 2)
        let end = Angle(radians: span / 2 - .pi / 2)

        var path = Path()
        path.move(to: center)
        path.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: false)
        path.closeSubpath()
        return path
    }
}
