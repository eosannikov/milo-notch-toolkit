import SwiftUI
import NotchClipCore

// Важно: `Settings` конфликтует со SwiftUI.Settings (Scene) — всегда квалифицируем
// как NotchClipCore.Settings.

/// Вкладка «Настройки»: секции История / Панель / Система в стиле тёмной панели.
struct SettingsView: View {
    @Environment(AppState.self) private var appState

    @AppStorage(NotchClipCore.Settings.maxCountKey)
    private var maxCount: Int = NotchClipCore.Settings.defaultMaxCount
    @AppStorage(NotchClipCore.Settings.maxAgeDaysKey)
    private var maxAgeDays: Int = NotchClipCore.Settings.defaultMaxAgeDays
    @AppStorage(NotchClipCore.Settings.hoverDelayKey)
    private var hoverDelay: Double = NotchClipCore.Settings.defaultHoverDelay

    @AppStorage(NotchClipCore.Settings.themeModeKey)
    private var themeModeRaw: String = ThemeMode.system.rawValue

    // Вкладка «Окна»
    @AppStorage(NotchClipCore.Settings.windowsEnabledKey)
    private var windowsEnabled: Bool = true
    @AppStorage(NotchClipCore.Settings.windowsPaddingEnabledKey)
    private var windowsPaddingEnabled: Bool = false
    @AppStorage(NotchClipCore.Settings.windowsPaddingOuterKey)
    private var windowsPaddingOuter: Double = Double(NotchClipCore.Settings.defaultWindowsPaddingOuter)
    @AppStorage(NotchClipCore.Settings.windowsPaddingGapKey)
    private var windowsPaddingGap: Double = Double(NotchClipCore.Settings.defaultWindowsPaddingGap)
    @AppStorage(NotchClipCore.Settings.windowsSizeIncrementKey)
    private var windowsSizeIncrement: Double = Double(NotchClipCore.Settings.defaultWindowsSizeIncrement)
    @AppStorage(NotchClipCore.Settings.windowsRespectStageManagerKey)
    private var windowsRespectStageManager: Bool = true
    @AppStorage(NotchClipCore.Settings.windowsIgnoreNotchKey)
    private var windowsIgnoreNotch: Bool = false
    @AppStorage(NotchClipCore.Settings.windowsHotkeysEnabledKey)
    private var windowsHotkeysEnabled: Bool = true
    @AppStorage(NotchClipCore.Settings.radialMenuEnabledKey)
    private var radialMenuEnabled: Bool = true
    @AppStorage(NotchClipCore.Settings.radialMenuTriggerDelayKey)
    private var radialMenuTriggerDelay: Double = NotchClipCore.Settings.defaultRadialMenuTriggerDelay

    /// Выбранная клавиша-триггер. Хранится массивом keyCode'ов, который @AppStorage
    /// не умеет, поэтому держим локально и подтягиваем из хранилища при появлении.
    @State private var triggerOptions: Set<TriggerKeyOption> = TriggerKeyMonitor.triggerOptions

    @State private var launchAtLogin = false
    @State private var showClearConfirm = false
    @State private var footerHovered = false

    private static let ageOptions: [Int] = [0, 1, 3, 7, 14, 30, 90]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                section("Панель") { panelSection }
                section("История буфера обмена") { historySection }
                section("Окна") { windowsSection }
                section("Система") { systemSection }
                footer
            }
            .padding(.top, 10)
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
            .background(ScrollerStyler())
        }
        .onAppear {
            // SMAppService — источник истины для автозапуска
            launchAtLogin = appState.launchAtLoginEnabled
        }
    }

    // MARK: - Панель

    @ViewBuilder private var panelSection: some View {
        VStack(spacing: 6) {
            HStack {
                Text("Задержка открытия")
                    .foregroundStyle(.primary)
                Spacer()
                Text(String(format: "%.1f с", hoverDelay))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: $hoverDelay, in: 0.1...2.0, step: 0.1)
                .onChange(of: hoverDelay) { _, _ in
                    appState.applySettings()
                }
        }

        HStack {
            Text("Тема")
                .foregroundStyle(.primary)
            Spacer()
            Picker("", selection: $themeModeRaw) {
                ForEach(ThemeMode.allCases) { mode in
                    Text(mode.title).tag(mode.rawValue)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(maxWidth: 240)
        }
        .onChange(of: themeModeRaw) { _, _ in
            // Системная тема следует macOS, включая автосмену по времени суток.
            appState.applyTheme()
        }
    }

    // MARK: - История

    @ViewBuilder private var historySection: some View {
        HStack {
            Text("Максимум элементов")
                .foregroundStyle(.primary)
            Spacer()
            TextField("", value: $maxCount, format: .number)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 52)
            Stepper("", value: $maxCount, in: 1...500)
                .labelsHidden()
        }
        .onChange(of: maxCount) { _, newValue in
            let clamped = min(max(newValue, 1), 500)
            if clamped != newValue {
                maxCount = clamped // повторный onChange вызовет applySettings
                return
            }
            appState.applySettings()
        }

        HStack {
            Text("Хранить не дольше")
                .foregroundStyle(.primary)
            Spacer()
            Picker("", selection: $maxAgeDays) {
                ForEach(Self.ageOptions, id: \.self) { days in
                    Text(Self.ageLabel(days)).tag(days)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 180)
        }
        .onChange(of: maxAgeDays) { _, _ in
            appState.applySettings()
        }
    }

    // MARK: - Окна

    @ViewBuilder private var windowsSection: some View {
        Toggle("Раскладка окон", isOn: $windowsEnabled)
            .toggleStyle(MacSwitchToggleStyle())
            .foregroundStyle(.primary)
            .onChange(of: windowsEnabled) { _, _ in
                // Выключение снимает хоткеи и мониторы событий целиком: если функция
                // не нужна, она не должна стоить ни такта процессора.
                appState.applyWindowSettings()
            }

        if windowsEnabled {
            Text("Требуется разрешение «Универсальный доступ» — без него macOS не даёт "
                 + "двигать окна чужих программ. Содержимое окон приложение не читает. "
                 + "Радиальному меню нужен системный перехват клавиатуры, чтобы видеть, "
                 + "зажата ли клавиша-триггер; обычные нажатия проходят насквозь и "
                 + "нигде не сохраняются.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("Горячие клавиши", isOn: $windowsHotkeysEnabled)
                .toggleStyle(MacSwitchToggleStyle())
                .foregroundStyle(.primary)
                .onChange(of: windowsHotkeysEnabled) { _, _ in
                    appState.applyWindowSettings()
                }

            Toggle("Радиальное меню по удержанию клавиши", isOn: $radialMenuEnabled)
                .toggleStyle(MacSwitchToggleStyle())
                .foregroundStyle(.primary)
                .onChange(of: radialMenuEnabled) { _, _ in
                    appState.applyWindowSettings()
                }

            if radialMenuEnabled {
                triggerKeyPicker

                VStack(spacing: 6) {
                    HStack {
                        Text("Задержка открытия кольца")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(radialMenuTriggerDelay < 0.05
                             ? "сразу"
                             : String(format: "%.1f с", radialMenuTriggerDelay))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $radialMenuTriggerDelay, in: 0...1, step: 0.1)
                }
            }

            Toggle("Отступы между окнами", isOn: $windowsPaddingEnabled)
                .toggleStyle(MacSwitchToggleStyle())
                .foregroundStyle(.primary)

            if windowsPaddingEnabled {
                VStack(spacing: 6) {
                    HStack {
                        Text("От краёв экрана")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("\(Int(windowsPaddingOuter)) pt")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $windowsPaddingOuter, in: 0...48, step: 2)

                    HStack {
                        Text("Между окнами")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("\(Int(windowsPaddingGap)) pt")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $windowsPaddingGap, in: 0...48, step: 2)
                }
            }

            VStack(spacing: 6) {
                HStack {
                    Text("Шаг изменения размера")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("\(Int(windowsSizeIncrement)) pt")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $windowsSizeIncrement, in: 5...50, step: 5)
            }

            Toggle("Не заезжать под полосу Stage Manager", isOn: $windowsRespectStageManager)
                .toggleStyle(MacSwitchToggleStyle())
                .foregroundStyle(.primary)

            Toggle("Разрешать окна под вырезом камеры", isOn: $windowsIgnoreNotch)
                .toggleStyle(MacSwitchToggleStyle())
                .foregroundStyle(.primary)

            Text("Пригодится, если полоса меню скрывается автоматически: обычно она и так "
                 + "не даёт окну заехать под камеру.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Система

    @ViewBuilder private var systemSection: some View {
        Toggle("Запускать при входе", isOn: $launchAtLogin)
            .toggleStyle(MacSwitchToggleStyle())
            .foregroundStyle(.primary)
            .onChange(of: launchAtLogin) { _, newValue in
                guard newValue != appState.launchAtLoginEnabled else { return }
                appState.setLaunchAtLogin(newValue)
                // Система могла отказать — синхронизируем обратно
                launchAtLogin = appState.launchAtLoginEnabled
            }

        Button {
            appState.startTour()
        } label: {
            Label("Показать тургайд", systemImage: "questionmark.circle")
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color(nsColor: .controlAccentColor))

        HStack(spacing: 10) {
            Button("Очистить историю", role: .destructive) {
                showClearConfirm = true
            }
            Spacer()
            Button("Завершить M.I.L.O. Toolkit") {
                appState.quit()
            }
        }
        .confirmationDialog("Очистить всю историю?",
                            isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("Очистить", role: .destructive) { appState.clearAll() }
            Button("Отмена", role: .cancel) {}
        }
    }

    // MARK: - Футер

    /// Ссылка на главный сайт с UTM-метками — атрибуция лидов из приложения.
    /// Кампания называет обе функции, ради которых приложение ставят: буфер обмена
    /// и менеджер окон. Иначе в отчётах Метрики трафик из приложения выглядел бы
    /// как чисто «буферный», хотя половина людей приходит за раскладкой окон.
    private static let siteURL = URL(string:
        "https://okk-ai.ru/?utm_source=milo_toolkit&utm_medium=app&utm_campaign=macos_clipboard_windows&utm_content=settings_footer")!

    private var footer: some View {
        Button {
            NSWorkspace.shared.open(Self.siteURL)
        } label: {
            Text("M.I.L.O. Toolkit by @eosannikov — 1.0")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .underline(footerHovered)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            footerHovered = hovering
            if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.top, 2)
    }

    // MARK: - Вспомогательные

    /// Секция-карточка: заголовок .caption + контент на white.opacity(0.05), скругление 10.
    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
        }
    }

    private static func ageLabel(_ days: Int) -> String {
        guard days > 0 else { return "Без ограничения" }
        let mod10 = days % 10, mod100 = days % 100
        let word: String
        if mod10 == 1 && mod100 != 11 { word = "день" }
        else if (2...4).contains(mod10) && !(12...14).contains(mod100) { word = "дня" }
        else { word = "дней" }
        return "\(days) \(word)"
    }

    // MARK: - Выбор клавиши-триггера

    private var triggerKeyPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Клавиша-триггер")
                    .foregroundStyle(.primary)
                Spacer()
                Text(triggerPreview)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 4) {
                ForEach(TriggerKeyOption.allCases) { option in
                    triggerChip(option)
                }
            }

            if let note = triggerNote {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(triggerClashesWithHotkeys ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { triggerOptions = TriggerKeyMonitor.triggerOptions }
    }

    private func triggerChip(_ option: TriggerKeyOption) -> some View {
        let selected = triggerOptions.contains(option)
        return Button {
            toggleTrigger(option)
        } label: {
            VStack(spacing: 1) {
                Text(option.symbol)
                    .font(.system(size: 14, weight: .medium))
                Text(option.title)
                    .font(.system(size: 8))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.07))
            )
            .foregroundStyle(selected ? Color.white : Color.primary)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(option.caution ?? option.title)
    }

    /// Переключение клавиши. Последнюю снять нельзя: пустой триггер — это молча
    /// выключенное кольцо при включённом тумблере, худший из возможных исходов.
    private func toggleTrigger(_ option: TriggerKeyOption) {
        var next = triggerOptions
        if next.contains(option) {
            guard next.count > 1 else { return }
            next.remove(option)
        } else {
            guard next.count < TriggerKeyMonitor.maxTriggerKeys else { return }
            next.insert(option)
        }
        triggerOptions = next
        TriggerKeyMonitor.setTriggerOptions(next)
        appState.applyWindowSettings()
    }

    private var triggerPreview: String {
        triggerOptions
            .sorted { $0.displayOrder < $1.displayOrder }
            .map(\.symbol)
            .joined()
    }

    /// Выбран ровно ⌃⌥ — то есть префикс всех наших же горячих клавиш.
    /// Тогда каждое ⌃⌥+стрелка сначала открывало бы кольцо.
    private var triggerClashesWithHotkeys: Bool {
        windowsHotkeysEnabled && triggerOptions == [.control, .option]
    }

    private var triggerNote: String? {
        if triggerClashesWithHotkeys {
            return "Это же сочетание — начало всех горячих клавиш раскладки. "
                 + "Кольцо будет открываться каждый раз, когда вы тянетесь к ⌃⌥+стрелке. "
                 + "Возьмите одну клавишу или выключите горячие клавиши."
        }
        let cautions = triggerOptions
            .sorted { $0.displayOrder < $1.displayOrder }
            .compactMap(\.caution)
        guard !cautions.isEmpty else { return nil }
        return cautions.joined(separator: "; ") + "."
    }

}
