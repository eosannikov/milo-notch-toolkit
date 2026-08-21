import SwiftUI
import NotchClipCore

// MARK: - Тургайд: пошаговые подсказки поверх раскрытой панели.
// Панель фиксированного размера (NotchGeometry.openSize), поэтому зоны подсветки
// заданы статично в координатах панели. Пока тургайд активен, HoverController
// не сворачивает панель (проверка appState.tourStep).

private struct TourStepInfo {
    let icon: String
    let title: String
    let text: String
    /// Подсвечиваемая зона в координатах панели (nil = без подсветки).
    let highlight: CGRect?
    /// Центр карточки в координатах панели.
    let cardCenter: CGPoint
}

@MainActor
struct TourOverlayView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    private static let W = NotchGeometry.openSize.width    // 720
    private static let H = NotchGeometry.openSize.height   // 360

    private static let steps: [TourStepInfo] = [
        .init(
            icon: "cursorarrow.motionlines",
            title: "Открытие панели",
            text: "Наведите курсор на вырез камеры и подержите полсекунды — панель откроется. Уведите курсор в сторону — закроется сама.",
            highlight: CGRect(x: W / 2 - 110, y: 0, width: 220, height: 34),
            cardCenter: CGPoint(x: W / 2, y: H / 2 + 10)
        ),
        .init(
            icon: "doc.on.clipboard",
            title: "История буфера",
            text: "Всё, что вы копируете (⌘C) — текст, картинки, файлы — появляется здесь в хронологическом порядке. Клик по элементу снова кладёт его в буфер.",
            highlight: CGRect(x: 90, y: 80, width: W - 110, height: H - 100),
            cardCenter: CGPoint(x: W / 2, y: H / 2 - 40)
        ),
        .init(
            icon: "hand.draw",
            title: "Перетаскивание",
            text: "Элементы можно перетаскивать прямо из панели в другие приложения: текст — в редактор, картинку или файл — в Finder, письмо, мессенджер.",
            highlight: CGRect(x: 90, y: 80, width: W - 110, height: H - 100),
            cardCenter: CGPoint(x: W / 2, y: H / 2 - 40)
        ),
        .init(
            icon: "square.grid.2x2",
            title: "Вкладки",
            text: "Слева — вкладки: «Буфер», «Окна», «Настройки». «Плеер» появляется сам, когда что-нибудь играет.",
            highlight: CGRect(x: 14, y: 40, width: 66, height: 160),
            cardCenter: CGPoint(x: W / 2 - 60, y: H / 2 - 30)
        ),
        .init(
            icon: "rectangle.split.2x2",
            title: "Раскладка окон",
            text: "Вкладка «Окна» раскладывает окно активной программы по экрану: половины, четверти, трети. То же самое с клавиатуры — ⌃⌥ и стрелки, повторное нажатие шагает половина → треть → две трети.",
            // Вторая иконка сверху в rail. У шага про настройки — своя зона ниже,
            // одинаковые прямоугольники указывали бы на чужую вкладку.
            highlight: CGRect(x: 14, y: 82, width: 66, height: 44),
            cardCenter: CGPoint(x: W / 2 - 30, y: H / 2 - 20)
        ),
        .init(
            icon: "gearshape",
            title: "Настройки",
            text: "В настройках: размер истории, срок хранения, тема оформления, автозапуск, раскладка окон. Этот тургайд можно запустить оттуда в любой момент.",
            highlight: CGRect(x: 14, y: 168, width: 66, height: 44),
            cardCenter: CGPoint(x: W / 2 - 40, y: H / 2 - 30)
        ),
    ]

    var body: some View {
        let index = min(appState.tourStep ?? 0, Self.steps.count - 1)
        let step = Self.steps[index]

        ZStack {
            // Затемнение с «прожектором» на подсвечиваемой зоне.
            dimming(cutout: step.highlight)
                .allowsHitTesting(true)   // глушим клики по контенту под тургайдом
            card(for: step, index: index)
                .position(step.cardCenter)
        }
        .frame(width: Self.W, height: Self.H)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: index)
    }

    // MARK: - Затемнение + прожектор

    @ViewBuilder
    private func dimming(cutout: CGRect?) -> some View {
        let dim = Color.black.opacity(colorScheme == .dark ? 0.6 : 0.45)
        if let cutout {
            dim.mask {
                ZStack {
                    Rectangle()
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .frame(width: cutout.width, height: cutout.height)
                        .position(x: cutout.midX, y: cutout.midY)
                        .blendMode(.destinationOut)
                }
                .compositingGroup()
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color(nsColor: .controlAccentColor).opacity(0.9), lineWidth: 1.5)
                    .frame(width: cutout.width, height: cutout.height)
                    .position(x: cutout.midX, y: cutout.midY)
            }
        } else {
            dim
        }
    }

    // MARK: - Карточка шага

    private func card(for step: TourStepInfo, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: step.icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .controlAccentColor))
                Text(step.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                Text("\(index + 1)/\(Self.steps.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text(step.text)
                .font(.callout)
                .foregroundStyle(.primary.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button("Пропустить") { appState.endTour() }
                    .buttonStyle(.plain)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                // Точки-прогресс
                HStack(spacing: 5) {
                    ForEach(0..<Self.steps.count, id: \.self) { i in
                        Circle()
                            .fill(i == index
                                  ? Color(nsColor: .controlAccentColor)
                                  : Color.primary.opacity(0.2))
                            .frame(width: 6, height: 6)
                    }
                }
                Spacer()
                if index > 0 {
                    Button("Назад") { appState.tourStep = index - 1 }
                        .buttonStyle(.plain)
                        .font(.callout)
                        .foregroundStyle(.primary)
                }
                Button(index == Self.steps.count - 1 ? "Готово" : "Далее") {
                    if index == Self.steps.count - 1 {
                        appState.endTour()
                    } else {
                        appState.tourStep = index + 1
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(Color(nsColor: .controlAccentColor))
            }
        }
        .padding(14)
        .frame(width: 340)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(colorScheme == .dark ? Color(white: 0.13) : Color(nsColor: .windowBackgroundColor))
                .shadow(color: .black.opacity(0.45), radius: 14, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }
}
