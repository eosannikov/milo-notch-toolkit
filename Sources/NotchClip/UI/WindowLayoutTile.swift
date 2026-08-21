import SwiftUI
import NotchClipCore

// MARK: - Каталог раскладок для интерфейса
//
// Русские названия, символы и превью живут ЗДЕСЬ, а не в NotchClipCore.WindowDirection.
// Причина: ядро — чистая геометрия под детерминированным гейтом NotchClipSelfCheck,
// и строки интерфейса дали бы ему второй, совершенно посторонний повод меняться.
//
// Namespace, а не extension на WindowDirection: вкладку и радиальное меню собирают
// параллельно, и два файла с одноимённым `var title` в extension'ах одного типа
// не соберутся вовсе.
@MainActor
enum WindowLayoutCatalog {

    /// Полное название — уходит в подсказку при наведении.
    static func title(for direction: WindowDirection) -> String {
        switch direction {
        case .leftHalf:              return "Левая половина"
        case .rightHalf:             return "Правая половина"
        case .topHalf:               return "Верхняя половина"
        case .bottomHalf:            return "Нижняя половина"

        case .topLeftQuarter:        return "Левая верхняя четверть"
        case .topRightQuarter:       return "Правая верхняя четверть"
        case .bottomLeftQuarter:     return "Левая нижняя четверть"
        case .bottomRightQuarter:    return "Правая нижняя четверть"

        case .leftThird:             return "Левая треть"
        case .centerThirdHorizontal: return "Центральная треть"
        case .rightThird:            return "Правая треть"
        case .leftTwoThirds:         return "Левые две трети"
        case .rightTwoThirds:        return "Правые две трети"

        case .topThird:              return "Верхняя треть"
        case .centerThirdVertical:   return "Средняя треть"
        case .bottomThird:           return "Нижняя треть"
        case .topTwoThirds:          return "Верхние две трети"
        case .bottomTwoThirds:       return "Нижние две трети"

        case .maximize:              return "Развернуть на весь экран"
        case .almostMaximize:        return "Почти развернуть"
        case .center:                return "По центру экрана"
        case .macOSCenter:           return "По центру, как в macOS"
        case .maximizeHeight:        return "Во всю высоту"
        case .maximizeWidth:         return "Во всю ширину"

        case .larger:                return "Увеличить окно"
        case .smaller:               return "Уменьшить окно"

        case .nextScreen:            return "На следующий экран"
        case .previousScreen:        return "На предыдущий экран"

        case .undo:                  return "Отменить последнюю раскладку"
        case .initialFrame:          return "Вернуть исходный размер"

        case .leftCycle:             return "Цикл влево"
        case .rightCycle:            return "Цикл вправо"
        case .topCycle:              return "Цикл вверх"
        case .bottomCycle:           return "Цикл вниз"
        }
    }

    /// Короткая подпись под плиткой. Нужна только там, где вместо схемы экрана
    /// нарисован значок: «стрелка влево» без слова не отличима от «уменьшить».
    static func caption(for direction: WindowDirection) -> String {
        switch direction {
        case .previousScreen: return "Пред. экран"
        case .nextScreen:     return "След. экран"
        case .larger:         return "Увеличить"
        case .smaller:        return "Уменьшить"
        case .undo:           return "Отменить"
        case .initialFrame:   return "Исходный"
        default:              return title(for: direction)
        }
    }

    /// Значок для раскладок, которые схемой экрана не выражаются: они меняют не долю
    /// экрана, а сам характер действия (перенести, шагнуть, откатить).
    static func symbol(for direction: WindowDirection) -> String {
        switch direction {
        case .previousScreen: return "arrow.left.to.line"
        case .nextScreen:     return "arrow.right.to.line"
        case .larger:         return "plus.magnifyingglass"
        case .smaller:        return "minus.magnifyingglass"
        case .undo:           return "arrow.uturn.backward"
        case .initialFrame:   return "clock.arrow.circlepath"
        default:              return "rectangle"
        }
    }

    /// Доля рабочей области для превью-схемы; nil — рисуем значок.
    ///
    /// Для `center`, `maximizeHeight` и `maximizeWidth` `unitRect` пуст: движок берёт
    /// размер у самого окна, и «правильной» доли у них нет. Плитке всё равно есть что
    /// показать — условное окно среднего размера в нужном месте: читателю важно
    /// направление, а не точность.
    static func previewRect(for direction: WindowDirection) -> CGRect? {
        switch direction {
        case .center:         return CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        case .macOSCenter:    return CGRect(x: 0.25, y: 0.17, width: 0.5, height: 0.5)
        case .maximizeHeight: return CGRect(x: 0.3, y: 0, width: 0.4, height: 1)
        case .maximizeWidth:  return CGRect(x: 0, y: 0.3, width: 1, height: 0.4)
        default:              return direction.unitRect
        }
    }
}

// MARK: - Плитка раскладки

/// Одна раскладка: маленькая схема экрана с залитой областью, куда встанет окно.
/// Подписи у схем нет намеренно — доля экрана читается быстрее любого текста,
/// а полное название и комбинация клавиш приходят подсказкой при наведении.
@MainActor
struct WindowLayoutTile: View {

    let direction: WindowDirection
    /// Текущая комбинация («⌃⌥←») или nil. Приходит готовой строкой: `binding(for:)`
    /// каждый раз разбирает JSON из UserDefaults, а плиток на вкладке три десятка.
    let hotkey: String?
    /// Комбинацию перехватил кто-то другой — говорим об этом прямо, а не молчим.
    let conflict: WindowHotkeyConflict?
    /// Показывать подпись под значком (для плиток без схемы).
    let showsCaption: Bool
    let isEnabled: Bool
    let action: () -> Void

    @State private var hovered = false

    /// Размер схемы экрана. Пропорции близки к 16:10 — плитка должна читаться
    /// как экран, а не как квадратная кнопка.
    private static let screenWidth: CGFloat = 42
    private static let screenHeight: CGFloat = 27

    /// Минимальная ширина колонки в сетке — снаружи она нужна, чтобы посчитать,
    /// сколько плиток влезет в ряд.
    static let columnWidth: CGFloat = 52
    static let captionedColumnWidth: CGFloat = 70

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                preview
                if showsCaption {
                    Text(WindowLayoutCatalog.caption(for: direction))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    // macOS 26: NSHostingView теряет клики над полностью прозрачным
                    // фоном, поэтому «пустое» состояние — не .clear, а почти невидимый
                    // белый (см. TabRailView и MediaTabView).
                    .fill(hovered && isEnabled
                          ? Color.primary.opacity(0.10)
                          : Color.white.opacity(0.001))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.35)
        .help(helpText)
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.12)) { hovered = inside }
        }
    }

    // MARK: - Превью

    @ViewBuilder private var preview: some View {
        if let unit = WindowLayoutCatalog.previewRect(for: direction) {
            schema(unit)
        } else {
            symbolBox
        }
    }

    /// Схема: рамка — рабочая область экрана, заливка — доля, которую займёт окно.
    private func schema(_ unit: CGRect) -> some View {
        // Внутренняя рамка в 3pt: без неё заливка «развернуть» садится ровно на контур
        // и плитка перестаёт читаться как экран с окном внутри.
        let inset: CGFloat = 3
        let innerWidth = Self.screenWidth - inset * 2
        let innerHeight = Self.screenHeight - inset * 2
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.primary.opacity(0.06))
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(fillStyle)
                .frame(width: max(3, unit.width * innerWidth),
                       height: max(3, unit.height * innerHeight))
                .offset(x: inset + unit.minX * innerWidth,
                        y: inset + unit.minY * innerHeight)
        }
        .frame(width: Self.screenWidth, height: Self.screenHeight)
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.22), lineWidth: 1)
        )
    }

    private var symbolBox: some View {
        Image(systemName: WindowLayoutCatalog.symbol(for: direction))
            .font(.system(size: 14, weight: .regular))
            .foregroundStyle(fillStyle)
            .frame(width: Self.screenWidth, height: Self.screenHeight)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
    }

    /// Под курсором заливка берёт системный акцент: так видно, какая именно плитка
    /// сработает, даже когда подсказка ещё не всплыла.
    private var fillStyle: Color {
        hovered && isEnabled
            ? Color(nsColor: .controlAccentColor)
            : Color.primary.opacity(0.45)
    }

    // MARK: - Подсказка
    //
    // Главная претензия пользователей к таким приложениям — «поставил и забыл хоткеи».
    // Поэтому комбинация всегда рядом с плиткой, а не спрятана в настройках.

    private var helpText: String {
        var text = WindowLayoutCatalog.title(for: direction)
        if let hotkey, !hotkey.isEmpty { text += " · " + hotkey }
        guard isEnabled else { return text + "\nНужен второй монитор." }
        switch conflict {
        case .takenByAnotherApp:
            text += "\nКомбинацию занимает другая программа — раскладка работает по клику."
        case .duplicate(let other):
            text += "\nТа же комбинация назначена раскладке «\(WindowLayoutCatalog.title(for: other))»."
        case .failed:
            text += "\nСистема не приняла комбинацию — раскладка работает по клику."
        case .none:
            break
        }
        return text
    }
}

// MARK: - Кнопка вкладки

/// Кнопка со своим фоном и hover: системные `.bordered`/`.borderedProminent` в тёмной
/// панели у выреза выглядят чужеродно, а голый `.plain` без фона на macOS 26 теряет
/// клики над прозрачной областью.
@MainActor
struct WindowsTextButton: View {

    let title: String
    /// Основное действие экрана — подсвечено акцентом и плотнее по фону.
    var prominent: Bool = false
    /// Уменьшенный вариант для баннера.
    var compact: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(compact ? .caption : .callout)
                .fontWeight(prominent ? .semibold : .regular)
                .foregroundStyle(prominent ? Color(nsColor: .controlAccentColor) : Color.primary)
                .padding(.horizontal, compact ? 8 : 12)
                .padding(.vertical, compact ? 3 : 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(background)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(prominent ? 0 : 0.15), lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.12)) { hovered = inside }
        }
    }

    private var background: Color {
        let active = hovered && !disabled
        if prominent { return Color.primary.opacity(active ? 0.20 : 0.12) }
        // Не .clear: прозрачный фон съедает клик (см. комментарий в плитке).
        return active ? Color.primary.opacity(0.10) : Color.white.opacity(0.001)
    }
}
