import AppKit
import SwiftUI
import Observation
import NotchClipCore

// Главное наблюдаемое состояние приложения. Владеет window manager'ом и
// hover-контроллером, связывает монитор буфера со стором и стор с UI.
// Потребители читают через @Environment(AppState.self).
@MainActor
@Observable
final class AppState {
    var items: [ClipItem] = []
    var expanded: Bool = false {
        didSet {
            // Статус доступа к буферу (macOS 26) может измениться в System Settings
            // в любой момент — перечитываем при каждом открытии панели.
            // accessBehavior — только метаданные, consent-алерт не триггерит.
            if expanded && !oldValue {
                pasteboardAccessLimited = monitor.accessLimited
            }
        }
    }
    var activeTab: PanelTab = .clipboard
    var holdOpenForDrag: Bool = false      // drag-сессия жива: панель не сворачивать
    var pasteboardAccessLimited: Bool = false
    var closedNotchSize: CGSize = .init(width: 200, height: 32)  // выставляет window manager по экрану
    /// Текущий шаг тургайда (nil = выключен). Пока активен — панель не сворачивается.
    var tourStep: Int? = nil
    /// Что сейчас играет в системе (nil = ничего — вкладка «Плеер» скрыта).
    var nowPlaying: MediaNowPlaying?
    /// Вкладка «Окна» показывается в rail. Выключение в настройках снимает мониторы
    /// и хоткеи целиком — если функция не нужна, она не стоит ничего.
    var windowsTabVisible: Bool = Settings.windowsEnabled
    /// Раскладки, комбинацию которых занял кто-то другой (для честного текста в UI).
    var windowHotkeyConflicts: [WindowDirection: WindowHotkeyConflict] = [:]
    /// Кольцо перестало работать: система окончательно сняла перехват событий.
    /// Молчать об этом нельзя — вкладка продолжала бы показывать подсказки к
    /// удержанию триггера, которого больше нет.
    var radialMenuDisabled: Bool = false

    @ObservationIgnored private let store: HistoryStore = .shared
    @ObservationIgnored private let monitor: ClipboardMonitor = .shared
    @ObservationIgnored private var windowManager: NotchWindowManager?
    @ObservationIgnored private var hoverController: HoverController?
    @ObservationIgnored private var windowHotkeys: WindowHotkeys?
    @ObservationIgnored private var triggerMonitor: TriggerKeyMonitor?
    @ObservationIgnored private var radialMenu: RadialMenuController?

    // MARK: - Запуск

    func start() {
        // 1) Резидентное окно у выреза (выставляет closedNotchSize по экрану).
        let wm = NotchWindowManager(appState: self)
        windowManager = wm
        wm.start()

        // 2) Hover: rects читаются лениво — актуальны и после пересборки окна.
        let hover = HoverController(appState: self)
        hover.notchRectProvider = { [weak wm] in wm?.hoverRect ?? .zero }
        hover.openedRectProvider = { [weak wm] in wm?.openedRect ?? .zero }
        hoverController = hover
        hover.start()

        // 3) История: загрузка индекса + подписка на все изменения.
        Task { [store] in
            await store.bootstrap(onChange: { [weak self] newItems in
                Task { @MainActor in self?.items = newItems }
            })
        }

        // 4) Монитор буфера: каждый захват — в стор (стор публикует через onChange).
        monitor.onCapture = { [weak self] captured in
            guard let self else { return }
            Task { await self.store.insert(captured) }
        }
        monitor.start()
        pasteboardAccessLimited = monitor.accessLimited
        applyTheme()

        // Медиа: вкладка «Плеер» появляется, только когда что-то играет.
        MediaController.shared.onUpdate = { [weak self] nowPlaying in
            guard let self else { return }
            self.nowPlaying = nowPlaying
            if nowPlaying == nil, self.activeTab == .media {
                self.activeTab = .clipboard   // вкладка исчезла из-под ног — уходим в Буфер
            }
        }
        MediaController.shared.start()

        // Вкладка «Окна»: трекер целевого приложения, статус разрешения, хоткеи.
        startWindowManagement()

        // 5) Первый запуск: авто-открыть панель и показать тургайд.
        if !UserDefaults.standard.bool(forKey: Settings.didShowTourKey) {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.2))
                guard let self, self.tourStep == nil else { return }
                self.startTour()
            }
        }
    }

    // MARK: - Окна

    private func startWindowManagement() {
        guard Settings.windowsEnabled else { return }

        // Трекер обязан работать всегда, а не только когда разрешение уже выдано:
        // он копит «последнее пользовательское приложение», и без засева первая же
        // раскладка после выдачи разрешения не нашла бы цели.
        FrontAppTracker.shared.start()
        AccessibilityAccess.shared.start()

        // Если прошлый сеанс завершился аварийно, не успев вернуть снятый
        // AXEnhancedUserInterface, — возвращаем его сейчас.
        EnhancedUIJournal.restorePending()

        let hotkeys = WindowHotkeys()
        hotkeys.onTrigger = { direction in
            WindowEngine.shared.applyAsync(direction)
        }
        hotkeys.onConflictsChanged = { [weak self] conflicts in
            Task { @MainActor in self?.windowHotkeyConflicts = conflicts }
        }
        hotkeys.start()
        windowHotkeys = hotkeys
        windowHotkeyConflicts = hotkeys.conflicts

        startRadialMenu()
        observeAccessibilityGrant()
    }

    /// Разрешение могут выдать уже после старта приложения — тогда кольцо надо поднять
    /// без перезапуска (критерий AC2). Отзыв разрешения так же снимает монитор:
    /// тап без Accessibility остаётся «включённым», но колбэк не зовёт никогда,
    /// и без снятия мы держали бы мёртвый порт и поток.
    ///
    /// withObservationTracking одноразовый — перевзводим себя из onChange. Читать
    /// значение прямо в onChange нельзя: он срабатывает ДО записи нового значения,
    /// поэтому уходим на следующий виток главного актора.
    @ObservationIgnored private var isObservingGrant = false

    private func observeAccessibilityGrant() {
        guard !isObservingGrant else { return }
        isObservingGrant = true
        armGrantObservation()
    }

    /// withObservationTracking одноразовый — перевзводим себя из onChange.
    private func armGrantObservation() {
        withObservationTracking {
            _ = AccessibilityAccess.shared.isGranted
        } onChange: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if AccessibilityAccess.shared.isGranted {
                    // Хоткеи регистрируются только при выданном разрешении — до него
                    // они бы молча съедали комбинации у других приложений.
                    self.windowHotkeys?.reload()
                    self.startRadialMenu()
                } else {
                    self.windowHotkeys?.stop()
                    self.stopRadialMenu()
                }
                self.armGrantObservation()
            }
        }
    }

    /// Кольцо вокруг курсора по удержанию клавиши-триггера.
    ///
    /// Требует перехвата клавиш через event tap, а тот работает только при выданном
    /// Accessibility. Поэтому монитор поднимается не при старте приложения, а когда
    /// разрешение появилось, — иначе тап создался бы мёртвым и молча не звал колбэк.
    private func startRadialMenu() {
        guard NotchClipCore.Settings.radialMenuEnabled,
              AccessibilityAccess.shared.isGranted,
              triggerMonitor == nil else { return }

        let radial = RadialMenuController()
        let monitor = TriggerKeyMonitor()

        monitor.onOpen = { [weak radial] in radial?.open() }
        radial.onSelectionChange = { [weak monitor] direction in
            monitor?.updateSelection(direction)
        }
        monitor.onCommit = { [weak radial] direction in
            // Экран запоминаем ДО закрытия: close() обнуляет originScreen.
            let screen = radial?.originScreen
            radial?.close()
            guard let direction else { return }
            WindowEngine.shared.applyAsync(direction, preferredScreen: screen)
        }
        monitor.onCancel = { [weak radial] in radial?.close() }
        monitor.onDisabled = { [weak self] in
            Task { @MainActor in self?.radialMenuDisabled = true }
        }
        monitor.start()
        radialMenuDisabled = false

        radialMenu = radial
        triggerMonitor = monitor
    }

    private func stopRadialMenu() {
        triggerMonitor?.stop()
        triggerMonitor = nil
        radialMenu?.close()
        radialMenu = nil
    }

    /// Применить раскладку к окну последнего активного приложения.
    /// Панель — nonactivatingPanel и фокус не забирает, поэтому целевое приложение
    /// остаётся фронтовым, пока пользователь тыкает в плитки.
    func applyWindowLayout(_ direction: WindowDirection) {
        WindowEngine.shared.applyAsync(direction)
    }

    /// Перечитать настройки вкладки «Окна»: видимость в rail и перерегистрация хоткеев.
    func applyWindowSettings() {
        windowsTabVisible = Settings.windowsEnabled
        if !windowsTabVisible, activeTab == .windows {
            activeTab = .clipboard          // вкладка исчезла из-под ног
        }
        if Settings.windowsEnabled {
            if windowHotkeys == nil { startWindowManagement() } else { windowHotkeys?.reload() }
            if Settings.radialMenuEnabled {
                if triggerMonitor == nil { startRadialMenu() } else { triggerMonitor?.reload() }
            } else {
                stopRadialMenu()
            }
        } else {
            windowHotkeys?.stop()
            windowHotkeys = nil
            stopRadialMenu()
            AccessibilityAccess.shared.stop()
            FrontAppTracker.shared.stop()
        }
    }

    // MARK: - Тема

    func applyTheme() {
        windowManager?.panel?.appearance = Settings.themeMode.nsAppearance
    }

    // MARK: - Медиа (прокси к MediaController для views)

    func mediaTogglePlayPause() { MediaController.shared.togglePlayPause() }
    func mediaNext() { MediaController.shared.next() }
    func mediaPrevious() { MediaController.shared.previous() }
    func mediaSeek(by seconds: Double) { MediaController.shared.seek(by: seconds) }
    func mediaSeek(to seconds: Double) { MediaController.shared.seek(to: seconds) }

    // MARK: - Тургайд

    func startTour() {
        activeTab = .clipboard
        expanded = true
        tourStep = 0
    }

    func endTour() {
        tourStep = nil
        UserDefaults.standard.set(true, forKey: Settings.didShowTourKey)
    }

    // MARK: - Действия с элементами

    func copyToPasteboard(_ item: ClipItem) {
        Task { [weak self] in
            guard let self else { return }
            guard let content = await self.store.content(for: item.id) else { return }
            // В буфер с самомаркером — монитор проглотит собственный changeCount.
            self.monitor.place(content)
            // Bump: повторная вставка с тем же fingerprint поднимает элемент наверх.
            let captured = CapturedItem(
                content: content,
                sourceAppBundleID: item.sourceAppBundleID,
                sourceAppName: item.sourceAppName,
                copiedAt: Date(),
                // Хэш ТОЛЬКО сохранённый: пере-хэш нормализованного PNG-блоба не совпал бы
                // с capture-хэшем сырых байт — каждый клик по картинке плодил бы дубликат.
                dedupHash: item.dedupHash
            )
            await self.store.insert(captured)
        }
    }

    func delete(_ item: ClipItem) {
        Task { [store] in await store.delete(item.id) }
    }

    func clearAll() {
        Task { [store] in await store.clearAll() }
    }

    func applySettings() {
        // Re-prune по новым лимитам; hover delay читается контроллером заново
        // при каждом наведении — отдельного обновления не требует.
        Task { [store] in await store.applyLimitsNow() }
    }

    // MARK: - Миниатюры и блобы

    func thumbnail(for item: ClipItem, side: CGFloat) async -> NSImage? {
        if let cached = ThumbnailCache.shared.image(for: item.id) { return cached }
        let scale = windowManager?.screenScale ?? (NSScreen.builtInOrMain?.backingScaleFactor ?? 2)
        guard let cg = await store.thumbnail(for: item, maxPointSize: side, scale: scale) else { return nil }
        ThumbnailCache.shared.set(cg, for: item.id)
        if let cached = ThumbnailCache.shared.image(for: item.id) { return cached }
        return NSImage(cgImage: cg,
                       size: NSSize(width: CGFloat(cg.width) / scale,
                                    height: CGFloat(cg.height) / scale))
    }

    func blobURL(for rel: String) -> URL {
        store.rootURL.appendingPathComponent(rel)
    }

    /// Пейлоад элемента (блобы читаются на акторе стора, вне main).
    func content(for item: ClipItem) async -> CapturedContent? {
        await store.content(for: item.id)
    }

    // MARK: - Автозапуск и выход

    var launchAtLoginEnabled: Bool {
        LaunchAtLogin.isEnabled
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Settings.launchAtLoginKey)
        LaunchAtLogin.setEnabled(enabled)
    }

    // MARK: - Выход

    func quit() {
        monitor.stop()
        windowHotkeys?.stop()
        stopRadialMenu()
        AccessibilityAccess.shared.stop()
        FrontAppTracker.shared.stop()
        Task { [store] in
            await store.flushNow()
            // Task унаследовал main actor — terminate выполняется на главном.
            NSApp.terminate(nil)
        }
    }
}

// MARK: - ThemeMode -> NSAppearance (nil = наследовать системную, включая автосмену по времени)

extension ThemeMode {
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .dark: return NSAppearance(named: .darkAqua)
        case .light: return NSAppearance(named: .aqua)
        }
    }
}
