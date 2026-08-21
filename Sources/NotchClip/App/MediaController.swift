import AppKit

// ============================================================
// MediaController — системное «Сейчас играет» (Now Playing) для вкладки «Плеер».
//
// МЕХАНИЗМ. С macOS 15.4 демон mediaremoted отдаёт метаданные Now Playing
// только процессам, чей bundle id начинается с com.apple. Поэтому мы не
// дёргаем MediaRemote.framework напрямую, а запускаем /usr/bin/perl —
// платформенный бинарь Apple (числится как com.apple.perl5, т.е. «entitled»,
// и без library validation). Perl-скрипт mediaremote-adapter.pl (вендорён в
// Vendor/mediaremote-adapter, BSD-3-Clause, pin v0.7.6) загружает через
// DynaLoader наш скомпилированный MediaRemoteAdapter.framework и:
//   * `stream` — долгоживущий процесс, печатает NDJSON в stdout
//     ({"type":"data","diff":Bool,"payload":{...}}), диффы включены по
//     умолчанию (ключ со значением null = ключ удалён; пустой payload без
//     единого ключа = ничего не играет);
//   * `send N` / `seek MICROS` — короткоживущие процессы для команд
//     (выполняются в привилегированном perl-процессе, работают на 15.4+/26).
//
// ДЕГРАДАЦИЯ (контракт: onUpdate(nil) => вкладка скрывается, без UI ошибок):
//   1. Нет скрипта/фреймворка в бандле (например, запуск из swift run) или
//      Process.run() бросил — эмитим nil и больше не пытаемся.
//   2. Стрим вышел с НЕнулевым кодом — по README адаптера это «механизм
//      сломан, не перезапускать»: фатальный флаг, nil, вкладка скрыта.
//   3. Стрим вышел чисто или по сигналу (сон/пробуждение и т.п.) — рестарт с
//      экспоненциальным бэкоффом (2с → … → максимум раз в 30с), ограниченное
//      число подряд идущих попыток; счётчик сбрасывается при живых данных.
//   4. «Ничего не играет» — НЕ ошибка: стрим жив, эмитим nil, вкладка
//      скрыта, пока не появится медиа.
// Приложение никогда не падает из-за медиа-механизма.
//
// ПОТОКИ. Класс @MainActor (по контракту). Разбор stdout (строки, JSON,
// склейка диффов, декод артворка из base64) — на отдельной serial-очереди
// parseQueue; на main возвращаемся только для current/onUpdate.
// Дебаунс всплесков обновлений делает сам адаптер (--debounce=100).
// Содержимое треков НЕ логируем — только ошибки механизма через NSLog.
// ============================================================

@MainActor
final class MediaController {
    static let shared = MediaController()

    /// nil = ничего не играет / механизм недоступен (вкладка скрывается).
    var onUpdate: ((MediaNowPlaying?) -> Void)?
    private(set) var current: MediaNowPlaying?

    private init() {}

    // MARK: - Состояние (main actor)

    private var streamProcess: Process?
    /// Поколение сессии стрима: инвалидирует асинхронные «хвосты»
    /// (колбэки чтения/завершения, отложенные рестарты) после stop()/рестарта.
    private var generation = 0
    /// Подряд идущие рестарты без единой полезной строки данных.
    private var restartAttempts = 0
    private var restartTask: Task<Void, Never>?
    /// Ненулевой код выхода адаптера или сломанный бандл: не перезапускать.
    private var fatalFailure = false
    /// Удерживаем короткоживущие perl-процессы команд до их завершения,
    /// иначе Process может быть деаллоцирован до конца выполнения.
    private var commandProcesses: [Process] = []

    /// Очередь разбора stdout стрима — вся работа с JSON/артворком вне main.
    private let parseQueue = DispatchQueue(label: "com.notchclip.media.parse", qos: .utility)

    private static let maxConsecutiveRestarts = 6
    private static let maxRestartDelay: TimeInterval = 30

    // MARK: - Пути в бандле (всегда абсолютные — требование README адаптера)

    private var scriptPath: String? {
        Bundle.main.path(forResource: "mediaremote-adapter", ofType: "pl")
    }
    private var frameworkPath: String? {
        Bundle.main.privateFrameworksPath.map { $0 + "/MediaRemoteAdapter.framework" }
    }

    // MARK: - Жизненный цикл

    func start() {
        guard streamProcess == nil else { return }
        guard !fatalFailure else { emit(nil); return }
        restartTask?.cancel()
        restartTask = nil

        // (1) Целостность бандла: скрипт и бинарь фреймворка должны лежать в .app.
        guard let script = scriptPath,
              let framework = frameworkPath,
              FileManager.default.fileExists(atPath: script),
              FileManager.default.fileExists(atPath: framework + "/MediaRemoteAdapter")
        else {
            NSLog("MediaController: mediaremote-adapter отсутствует в бандле — вкладка «Плеер» отключена")
            fatalFailure = true
            emit(nil)
            return
        }

        generation += 1
        let gen = generation
        let parser = MediaStreamParser() // живёт только на parseQueue
        let queue = parseQueue

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        // Диффы включены по умолчанию; --debounce=100 склеивает всплески обновлений.
        process.arguments = [script, framework, "stream", "--debounce=100"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice // stderr адаптера — нефатальные варнинги

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty { // EOF — процесс закончился, отписываемся
                handle.readabilityHandler = nil
                return
            }
            let controller = self // локальная let-копия weak-ссылки (чисто для Swift 6)
            queue.async {
                // Разбор строк/JSON/декод артворка — вне main.
                let snapshots = parser.consume(chunk)
                guard let latest = snapshots.last else { return } // строка ещё не дочитана
                Task { @MainActor in
                    guard let controller, controller.generation == gen else { return }
                    controller.restartAttempts = 0 // живые данные => механизм работает
                    controller.emit(latest)
                }
            }
        }

        process.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            let reason = proc.terminationReason
            let controller = self
            Task { @MainActor in
                guard let controller, controller.generation == gen else { return }
                controller.streamEnded(exitCode: code, reason: reason)
            }
        }

        do {
            try process.run()
            streamProcess = process
        } catch {
            // (1) Не смогли даже запустить perl — считаем механизм недоступным.
            NSLog("MediaController: не удалось запустить стрим адаптера: %@", String(describing: error))
            fatalFailure = true
            emit(nil)
        }
    }

    func stop() {
        generation += 1 // инвалидируем все асинхронные хвосты этой сессии
        restartTask?.cancel()
        restartTask = nil
        restartAttempts = 0
        if let process = streamProcess {
            process.terminationHandler = nil // штатная остановка — не «падение»
            if let pipe = process.standardOutput as? Pipe {
                pipe.fileHandleForReading.readabilityHandler = nil
            }
            process.terminate() // стрим корректно выходит по SIGTERM
        }
        streamProcess = nil
        emit(nil)
    }

    // MARK: - Завершение стрима и рестарты

    private func streamEnded(exitCode: Int32, reason: Process.TerminationReason) {
        streamProcess = nil
        if reason == .exit && exitCode != 0 {
            // (2) Правило README адаптера: ненулевой выход = не переизобретать,
            // механизм сломан (например, будущая macOS закрыла perl-трюк).
            NSLog("MediaController: стрим адаптера завершился с кодом %d — вкладка «Плеер» отключена", exitCode)
            fatalFailure = true
            emit(nil)
            return
        }
        // (3) Чистый выход/сигнал (сон-пробуждение и т.п.) — рестарт с бэкоффом.
        scheduleRestart()
    }

    private func scheduleRestart() {
        restartAttempts += 1
        guard restartAttempts <= Self.maxConsecutiveRestarts else {
            NSLog("MediaController: стрим умирает подряд (%d рестартов) — прекращаем попытки", restartAttempts - 1)
            fatalFailure = true
            emit(nil)
            return
        }
        emit(nil) // на время рестарта состояние неизвестно — прячем вкладку
        // 2с, 4с, 8с, 16с, далее не чаще раза в 30с.
        let delay = min(Self.maxRestartDelay, pow(2.0, Double(restartAttempts)))
        let gen = generation
        restartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.generation == gen else { return }
            self.restartTask = nil
            self.start()
        }
    }

    // MARK: - Команды (короткоживущие perl-процессы, привилегированный путь)

    /// Запускает `perl mediaremote-adapter.pl <fw> <args...>` в режиме
    /// «выстрелил и забыл» (~50 мс). Вывод не читаем.
    private func runAdapter(_ args: [String]) {
        guard !fatalFailure, let script = scriptPath, let framework = frameworkPath else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [script, framework] + args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] proc in
            let controller = self
            Task { @MainActor in
                controller?.commandProcesses.removeAll { $0 === proc }
            }
        }
        do {
            try process.run()
            commandProcesses.append(process)
        } catch {
            NSLog("MediaController: не удалось выполнить команду адаптера: %@", String(describing: error))
        }
    }

    func togglePlayPause() { runAdapter(["send", "2"]) }  // kMRATogglePlayPause
    func next()            { runAdapter(["send", "4"]) }  // kMRANextTrack
    func previous()        { runAdapter(["send", "5"]) }  // kMRAPreviousTrack

    /// Абсолютная позиция (слайдер). Единица адаптера — МИКРОСЕКУНДЫ,
    /// отрицательные значения он отвергает; клампим в [0, duration].
    func seek(to seconds: Double) {
        var target = max(0, seconds)
        if let duration = current?.duration { target = min(target, duration) }
        runAdapter(["seek", String(Int(target * 1_000_000))])
        // Оптимистичное локальное обновление: слайдер не «отпрыгивает» назад
        // до прихода следующего тика стрима.
        if var np = current {
            np.elapsed = target
            np.elapsedAt = Date()
            emit(np)
        }
    }

    /// Относительная перемотка (+15 / -15). Считаем цель от интерполированной
    /// позиции и шлём абсолютный seek — надёжнее нативных команд 12/13,
    /// которые часть плееров игнорирует.
    func seek(by seconds: Double) {
        guard let cur = current, let elapsed = cur.elapsed else {
            // Позиция неизвестна — пробуем нативные «±15 секунд».
            runAdapter(["send", seconds >= 0 ? "13" : "12"]) // kMRASkipFifteenSeconds / kMRAGoBackFifteenSeconds
            return
        }
        let base: Double
        if let at = cur.elapsedAt, cur.isPlaying {
            base = elapsed + Date().timeIntervalSince(at) // интерполяция на «сейчас»
        } else {
            base = elapsed
        }
        seek(to: base + seconds)
    }

    // MARK: - Эмиссия

    private func emit(_ value: MediaNowPlaying?) {
        current = value
        onUpdate?(value)
    }
}

// ============================================================
// MediaStreamParser — разбор NDJSON-потока адаптера.
//
// ВАЖНО: экземпляр используется ТОЛЬКО на MediaController.parseQueue
// (ручной конфайнмент), поэтому класс сознательно не @MainActor и сам по
// себе не потокобезопасен. Держит буфер недочитанной строки, склеенное
// полное состояние (поток диффовый) и кэш декодированного артворка.
// ============================================================
// @unchecked Sendable: потокобезопасность обеспечена ручным конфайнментом
// (все обращения — строго с одной serial-очереди parseQueue).
private final class MediaStreamParser: @unchecked Sendable {
    private var buffer = Data()
    /// Полное состояние, склеенное из диффов (diff:true => мерж, null = удалить ключ;
    /// diff:false => полная замена, приходит при смене трека/приложения).
    private var full: [String: Any] = [:]
    /// Кэш артворка: декодируем base64 только когда строка реально изменилась.
    private var artwork: NSImage?
    private var artworkB64: String?

    /// Формат timestamp адаптера: "yyyy-MM-dd'T'HH:mm:ss'Z'" (UTC, без долей секунды) —
    /// ISO8601DateFormatter с опциями по умолчанию его разбирает.
    private static let timestampFormatter = ISO8601DateFormatter()

    /// Скармливает очередной кусок stdout. Возвращает снапшот после каждой
    /// полной data-строки (элемент nil = «ничего не играет»); пустой массив —
    /// полной строки в этом куске не было.
    func consume(_ chunk: Data) -> [MediaNowPlaying?] {
        buffer.append(chunk)
        var out: [MediaNowPlaying?] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            if let snapshot = handleLine(line) {
                out.append(snapshot.value)
            }
        }
        return out
    }

    /// Обёртка, чтобы отличать «не data-строка, игнорируем» (nil) от
    /// «data-строка, вот снапшот (возможно, nil = ничего не играет)».
    private struct Snapshot { let value: MediaNowPlaying? }

    private func handleLine(_ line: Data) -> Snapshot? {
        guard !line.isEmpty,
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              (object["type"] as? String) == "data",
              let payload = object["payload"] as? [String: Any]
        else {
            return nil // служебные/битые строки молча пропускаем
        }
        let isDiff = (object["diff"] as? Bool) ?? false
        if isDiff {
            for (key, value) in payload {
                if value is NSNull {
                    full.removeValue(forKey: key)
                } else {
                    full[key] = value
                }
            }
        } else {
            full = payload
            // Полный сброс (новый трек/плеер): если артворка в нём (пока) нет,
            // чистим кэш, чтобы не показать обложку предыдущего трека.
            if payload["artworkData"] == nil {
                artwork = nil
                artworkB64 = nil
            }
        }
        return Snapshot(value: rebuild())
    }

    /// Собирает MediaNowPlaying из склеенного состояния.
    /// Пустой payload / отсутствие обязательного title = ничего не играет.
    private func rebuild() -> MediaNowPlaying? {
        guard let title = full["title"] as? String, !title.isEmpty else { return nil }

        // Артворк адаптер пересылает только при изменении; декод — здесь, вне main.
        if let b64 = full["artworkData"] as? String, b64 != artworkB64 {
            artworkB64 = b64
            let cleaned = b64.trimmingCharacters(in: .whitespacesAndNewlines)
            artwork = Data(base64Encoded: cleaned, options: [.ignoreUnknownCharacters])
                .flatMap { NSImage(data: $0) }
        }

        var np = MediaNowPlaying(
            title: title,
            artist: full["artist"] as? String,
            // Браузеры репортят процессы-хелперы — предпочитаем родительский bundle id.
            appBundleID: (full["parentApplicationBundleIdentifier"] as? String)
                ?? (full["bundleIdentifier"] as? String),
            artwork: artwork,
            duration: full["duration"] as? Double,      // секунды (режим без --micros)
            elapsed: full["elapsedTime"] as? Double,    // секунды на момент timestamp
            elapsedAt: (full["timestamp"] as? String)
                .flatMap { Self.timestampFormatter.date(from: $0) },
            isPlaying: (full["playing"] as? Bool) ?? false
        )
        // Если позиция есть, а момент её актуальности не распарсился — берём «сейчас»,
        // чтобы интерполяция в UI не делила на неизвестность.
        if np.elapsed != nil, np.elapsedAt == nil {
            np.elapsedAt = Date()
        }
        return np
    }
}
