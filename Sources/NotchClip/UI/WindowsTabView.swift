import AppKit
import SwiftUI
import NotchClipCore

// Важно: `Settings` из NotchClipCore конфликтует со SwiftUI.Settings (Scene) —
// всегда квалифицируем как NotchClipCore.Settings.

/// Вкладка «Окна»: сетка раскладок, экран запроса разрешения и баннер конфликта
/// с нативным тайлингом macOS.
///
/// Три состояния, взаимоисключающих:
///   1. разрешения нет  → честный экран объяснения (AC1). Раскладки не показываем
///      вовсе: серая сетка, которая молча ничего не делает, — худший вариант из всех;
///   2. разрешение есть → сетка плиток (AC3);
///   3. поверх сетки    → баннер, если включён системный тайлинг (AC17).
///
/// Перерисовка при выдаче разрешения без перезапуска (AC2) держится на том, что
/// `AccessibilityAccess` — `@Observable`, а `isGranted` читается прямо в `body`.
@MainActor
struct WindowsTabView: View {

    @Environment(AppState.self) private var appState

    /// Комбинации читаются один раз при открытии вкладки: `binding(for:)` каждый вызов
    /// разбирает JSON из UserDefaults, а плиток здесь три десятка.
    @State private var hotkeys: [WindowDirection: WindowHotkey] = [:]
    /// Баннер о системном тайлинге скрыт до следующего открытия панели: тому, кто
    /// осознанно живёт с обоими механизмами, он не должен мозолить глаза.
    @State private var bannerDismissed = false
    /// Раскрыт блок «тумблер включён, а доступа нет».
    @State private var resetExpanded = false

    init() {}

    // MARK: - Состав секций
    //
    // Порядок внутри группы — визуальный (слева направо, сверху вниз), а не как
    // в объявлении enum: пользователь ищет плитку глазами по форме.

    private static let halves: [WindowDirection] = [.leftHalf, .rightHalf, .topHalf, .bottomHalf]

    private static let quarters: [WindowDirection] = [
        .topLeftQuarter, .topRightQuarter, .bottomLeftQuarter, .bottomRightQuarter
    ]

    private static let horizontalThirds: [WindowDirection] = [
        .leftThird, .centerThirdHorizontal, .rightThird, .leftTwoThirds, .rightTwoThirds
    ]

    private static let verticalThirds: [WindowDirection] = [
        .topThird, .centerThirdVertical, .bottomThird, .topTwoThirds, .bottomTwoThirds
    ]

    private static let screenLayouts: [WindowDirection] = [
        // macOSCenter — «центр как в macOS»: по горизонтали ровно посередине, по вертикали
        // чуть выше центра, ровно как NSWindow.center(). Отличие от .center заметно глазом,
        // и именно к этому положению приучены пользователи системных окон.
        .maximize, .almostMaximize, .center, .macOSCenter, .maximizeHeight, .maximizeWidth
    ]

    private static let extras: [WindowDirection] = [
        .previousScreen, .nextScreen, .larger, .smaller, .undo, .initialFrame
    ]

    // MARK: - Тело

    var body: some View {
        Group {
            if AccessibilityAccess.shared.isGranted {
                layoutsScreen
            } else {
                permissionScreen
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85),
                   value: AccessibilityAccess.shared.isGranted)
        .onAppear {
            // Пользователь мог сходить в системные настройки между открытиями панели —
            // баннеры не должны показывать вчерашнюю картину.
            AccessibilityAccess.shared.refresh()
            hotkeys = WindowHotkeys.effectiveBindings()
        }
    }

    // MARK: - Сетка раскладок

    private var layoutsScreen: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if showsTilingBanner {
                    tilingBanner
                }
                // Половины и четверти — по четыре плитки: две карточки в ряд
                // ровно заполняют ширину вкладки и экономят высоту, которой мало.
                HStack(alignment: .top, spacing: 10) {
                    section("Половины") { grid(Self.halves) }
                    section("Четверти") { grid(Self.quarters) }
                }
                // Трети разведены на две карточки по пять: десять плиток в один ряд
                // упираются в ширину, а перенос «5 + 5» без подписи читался бы как
                // случайный.
                HStack(alignment: .top, spacing: 10) {
                    section("Трети по горизонтали") { grid(Self.horizontalThirds) }
                    section("Трети по вертикали") { grid(Self.verticalThirds) }
                }
                section("Экран") { grid(Self.screenLayouts) }
                section("Ещё") { grid(Self.extras, captioned: true) }
            }
            .padding(.top, 10)
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
            // Тонкий системный overlay-скроллер вместо толстого legacy.
            .background(ScrollerStyler())
        }
    }

    /// Adaptive-сетка, а не HStack: количество колонок считает сама SwiftUI, поэтому
    /// плитки переносятся корректно и если карточку придётся сузить.
    private func grid(_ directions: [WindowDirection], captioned: Bool = false) -> some View {
        let minimum = captioned ? WindowLayoutTile.captionedColumnWidth : WindowLayoutTile.columnWidth
        return LazyVGrid(
            columns: [GridItem(.adaptive(minimum: minimum, maximum: minimum + 12),
                               spacing: 4, alignment: .center)],
            alignment: .leading,
            spacing: 4
        ) {
            ForEach(directions) { direction in
                WindowLayoutTile(
                    direction: direction,
                    hotkey: hotkeys[direction]?.displayString,
                    conflict: appState.windowHotkeyConflicts[direction],
                    showsCaption: captioned,
                    isEnabled: isEnabled(direction)
                ) {
                    appState.applyWindowLayout(direction)
                }
            }
        }
    }

    /// Перенос между экранами на одном мониторе — пустая операция, движок её отбросит.
    /// Честнее погасить плитку, чем делать вид, что она что-то умеет.
    private func isEnabled(_ direction: WindowDirection) -> Bool {
        switch direction {
        case .nextScreen, .previousScreen: return NSScreen.screens.count > 1
        default: return true
        }
    }

    /// Карточка-секция в стиле «Настроек»: заголовок капителью + контент на подложке.
    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 6) {
                content()
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
        }
    }

    // MARK: - Баннер конфликта с нативным тайлингом (AC17)

    private var showsTilingBanner: Bool {
        !bannerDismissed && AccessibilityAccess.shared.nativeTiling.conflicts
    }

    private var tilingBanner: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.yellow)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text("Системный тайлинг macOS включён: перетаскивание окна к краю экрана запустит его параллельно с этими раскладками.")
                    .font(.caption)
                    .foregroundStyle(.yellow)
                    .multilineTextAlignment(.leading)
                // Перечисляем именно то, что включено: «где-то в настройках что-то не так»
                // — бесполезный совет, а этот список ведёт прямо к нужному тумблеру.
                Text("Включено: " + AccessibilityAccess.shared.nativeTiling
                    .enabledOptionTitles.joined(separator: ", "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 4)

            // Тумблеры двигает пользователь: приложение системные настройки не меняет —
            // принципиальное решение спеки, поэтому здесь только «открыть», не «выключить».
            WindowsTextButton(title: "Открыть настройки", compact: true) {
                AccessibilityAccess.shared.openTilingSettings()
            }

            Button {
                withAnimation(.easeOut(duration: 0.12)) { bannerDismissed = true }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(Color.white.opacity(0.001)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Скрыть до следующего открытия панели")
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.yellow.opacity(0.12))
        )
    }

    // MARK: - Экран разрешения (AC1)

    private var permissionScreen: some View {
        // GeometryReader снаружи ScrollView: пока объяснение влезает в высоту вкладки,
        // minHeight центрирует его по вертикали; когда раскрыт блок про сброс TCC —
        // контент перерастает вкладку, и тот же ScrollView просто начинает скроллиться.
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 9) {
                    Image(systemName: "macwindow.on.rectangle")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(.secondary)

                    Text("Нужен доступ к управлению окнами")
                        .font(.headline)
                        .foregroundStyle(.primary)

                    VStack(spacing: 5) {
                        Text("Двигать и менять размер чужих окон macOS разрешает только приложениям из списка «Универсальный доступ». Другого способа система не даёт.")
                        // Менеджер буфера, который просит «управление компьютером», обязан
                        // объясниться сам: пользователь имеет полное право насторожиться.
                        Text("Содержимое окон при этом не читается и никуда не отправляется — приложению нужны только координаты и размер активного окна.")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)

                    permissionButtons
                        .padding(.top, 2)

                    resetDisclosure
                        .padding(.top, 2)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
                .background(ScrollerStyler())
            }
        }
    }

    @ViewBuilder private var permissionButtons: some View {
        if AccessibilityAccess.shared.didPrompt {
            // Системный диалог показывается ровно один раз на запись в TCC. Повторный
            // запрос не покажет ничего, и кнопка «Разрешить» выглядела бы сломанной —
            // поэтому после первого раза ведём в настройки сами.
            VStack(spacing: 5) {
                WindowsTextButton(title: "Открыть системные настройки", prominent: true) {
                    AccessibilityAccess.shared.markExplained()
                    AccessibilityAccess.shared.openAccessibilitySettings()
                }
                // Путь словами обязателен: схема x-apple.systempreferences возвращает
                // успех даже когда панель не открылась, и проверить это мы не можем.
                Text(AccessibilityAccess.accessibilitySettingsPath)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
        } else {
            HStack(spacing: 8) {
                WindowsTextButton(title: "Разрешить", prominent: true) {
                    // Порядок «сначала объяснили, потом попросили» должен быть виден
                    // в коде вьюхи, а не подразумеваться внутри requestAccess().
                    AccessibilityAccess.shared.markExplained()
                    AccessibilityAccess.shared.requestAccess()
                }
                WindowsTextButton(title: "Открыть системные настройки") {
                    AccessibilityAccess.shared.markExplained()
                    AccessibilityAccess.shared.openAccessibilitySettings()
                }
            }
        }
    }

    /// Крайнее средство — под disclosure. Сброс записи TCC удаляет разрешение, а не
    /// чинит его, поэтому кнопка спрятана и подписана честным текстом.
    @ViewBuilder private var resetDisclosure: some View {
        VStack(spacing: 6) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    resetExpanded.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .rotationEffect(.degrees(resetExpanded ? 90 : 0))
                    Text("Тумблер включён, а доступа всё равно нет")
                        .font(.caption2)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color.white.opacity(0.001))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if resetExpanded {
                VStack(spacing: 6) {
                    Text(AccessibilityAccess.resetExplanation)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                    WindowsTextButton(
                        title: AccessibilityAccess.shared.isResetting
                            ? "Сбрасываю…" : "Сбросить и запросить заново",
                        disabled: AccessibilityAccess.shared.isResetting
                    ) {
                        AccessibilityAccess.shared.resetAndRequestAccess()
                    }
                }
            }
        }
    }
}
