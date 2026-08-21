import AppKit
import ImageIO

// MARK: - Стор истории (actor: весь I/O вне главного потока; публикует value-снапшоты)
//
// Схема хранения: <root>/history.json (Codable-конверт со schemaVersion) + <root>/blobs/
// - текст <= 64 КБ — inline в индексе; больше — blobs/<uuid>.txt
// - rich text — blobs/<uuid>.rtf + plain-текст по обычным правилам
// - картинки — нормализация любых байтов в PNG, blobs/<uuid>.png
// - файлы — только пути, содержимое не копируем
// Запись индекса: atomic + дебаунс 250 мс; flushNow() — синхронный сброс при завершении.

public actor HistoryStore {

    /// Продакшн-инстанс: ~/Library/Application Support/NotchClip
    public static let shared = HistoryStore(
        rootURL: FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NotchClip", isDirectory: true)
    )

    /// Корень хранилища (индекс + blobs/). Nonisolated: нужен из синхронного кода.
    public nonisolated let rootURL: URL

    // Лимит inline-текста в индексе: больше — в блоб, иначе каждый дебаунс-сейв
    // переписывает мегабайты (см. research/storage.md).
    private static let inlineTextLimit = 64 * 1024

    private nonisolated var indexURL: URL { rootURL.appendingPathComponent("history.json") }
    private nonisolated var blobsDir: URL { rootURL.appendingPathComponent("blobs", isDirectory: true) }

    // Канонический массив; наружу уходят только копии (value-типы).
    private var items: [ClipItem] = []
    private var onChange: (@Sendable ([ClipItem]) -> Void)?
    private var saveTask: Task<Void, Never>?

    public init(rootURL: URL) {
        self.rootURL = rootURL
    }

    // MARK: - Жизненный цикл

    /// Создаёт каталоги, грузит индекс, прунит по лимитам, собирает блобы-сироты, публикует.
    public func bootstrap(onChange: @escaping @Sendable ([ClipItem]) -> Void) {
        self.onChange = onChange
        try? FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL) {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601   // зафиксировано явно: стабильность формата файла
            items = (try? dec.decode(HistoryFile.self, from: data))?.items ?? []
        }
        let pruned = prune()
        collectOrphanBlobs()
        publish()
        if pruned { scheduleSave() }
    }

    // MARK: - Мутации

    /// Вставка захваченного контента. Дедуп по dedupHash: существующий элемент
    /// поднимается наверх (copyCount+1, lastCopiedAt обновляется), блобы не трогаем.
    public func insert(_ captured: CapturedItem) {
        // Дедуп ДО записи блобов — повторная копия не должна плодить файлы.
        if let i = items.firstIndex(where: { $0.dedupHash == captured.dedupHash }) {
            var existing = items.remove(at: i)
            existing.lastCopiedAt = captured.copiedAt
            existing.copyCount += 1
            existing.sourceAppBundleID = captured.sourceAppBundleID ?? existing.sourceAppBundleID
            existing.sourceAppName = captured.sourceAppName ?? existing.sourceAppName
            items.insert(existing, at: 0)
        } else {
            guard let item = makeItem(from: captured) else { return }
            items.insert(item, at: 0)
        }
        _ = prune()                     // insert-time prune — паттерн Maccy
        publish()
        scheduleSave()
    }

    /// Удаляет элемент и его блобы.
    public func delete(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        deleteBlobs(of: items[i])
        items.remove(at: i)
        publish()
        scheduleSave()
    }

    /// Полная очистка истории и каталога blobs/.
    public func clearAll() {
        for item in items { deleteBlobs(of: item) }
        items.removeAll()
        collectOrphanBlobs()            // добиваем всё лишнее в blobs/
        publish()
        scheduleSave()
    }

    /// Применяет текущие лимиты Settings (maxCount/maxAgeDays) и публикует снапшот.
    public func applyLimitsNow() {
        let changed = prune()
        publish()
        if changed { scheduleSave() }
    }

    // MARK: - Восстановление пейлоада

    /// Полный контент элемента (читает блобы с диска). Nil — элемент не найден
    /// или блоб утрачен.
    public func content(for id: UUID) -> CapturedContent? {
        guard let item = items.first(where: { $0.id == id }) else { return nil }
        switch item.kind {
        case .text:
            let plain: String? = item.inlineText ?? item.textBlob.flatMap { rel in
                (try? Data(contentsOf: rootURL.appendingPathComponent(rel)))
                    .flatMap { String(data: $0, encoding: .utf8) }
            }
            if let rtfRel = item.rtfBlob,
               let rtf = try? Data(contentsOf: rootURL.appendingPathComponent(rtfRel)) {
                return .richText(rtf: rtf, plain: plain)
            }
            return plain.map { .text($0) }
        case .image:
            guard let rel = item.imageBlob,
                  let data = try? Data(contentsOf: rootURL.appendingPathComponent(rel))
            else { return nil }
            return .image(data)
        case .fileURLs:
            guard let paths = item.filePaths, !paths.isEmpty else { return nil }
            return .fileURLs(paths.map { URL(fileURLWithPath: $0) })
        }
    }

    // MARK: - Миниатюры

    /// Даунскейл-миниатюра без декода полного битмапа (ImageIO).
    /// maxPointSize * scale -> ПИКСЕЛИ (kCGImageSourceThumbnailMaxPixelSize — в пикселях).
    public func thumbnail(for item: ClipItem, maxPointSize: CGFloat, scale: CGFloat) -> CGImage? {
        guard let rel = item.imageBlob else { return nil }
        let url = rootURL.appendingPathComponent(rel)
        let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts) else { return nil }
        let opts: [CFString: Any] = [
            // Без FromImageAlways для PNG вернётся nil (нет встроенной миниатюры).
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,     // учитываем ориентацию
            kCGImageSourceShouldCacheImmediately: true,           // декод ЗДЕСЬ, не при отрисовке
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPointSize * scale)
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    // MARK: - Персистентность

    /// Синхронная запись индекса (вызывать из applicationWillTerminate).
    public func flushNow() {
        saveTask?.cancel()
        saveTask = nil
        writeIndex()
    }

    // Дебаунс 250 мс: частые копирования схлопываются в одну атомарную перезапись.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            writeIndex()
        }
    }

    private func writeIndex() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601   // зафиксировано явно: стабильность формата файла
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]   // индекс < 1 МБ, читаемость важнее
        guard let data = try? enc.encode(HistoryFile(schemaVersion: 1, items: items)) else { return }
        try? data.write(to: indexURL, options: .atomic)        // crash-safe: всё или ничего
    }

    // MARK: - Сборка элемента

    private func makeItem(from captured: CapturedItem) -> ClipItem? {
        let id = UUID()
        var item = ClipItem(
            id: id,
            kind: .text,
            createdAt: captured.copiedAt,
            lastCopiedAt: captured.copiedAt,
            sourceAppBundleID: captured.sourceAppBundleID,
            sourceAppName: captured.sourceAppName,
            dedupHash: captured.dedupHash
        )
        switch captured.content {
        case .text(let text):
            fillText(&item, text: text, id: id)

        case .richText(let rtf, let plain):
            item.kind = .text
            let plainText = plain ?? ""
            if !plainText.isEmpty { fillText(&item, text: plainText, id: id) }
            // rtfBlob записываем только при успехе — иначе битая ссылка на несуществующий блоб.
            let rel = "blobs/\(id.uuidString).rtf"
            do {
                try rtf.write(to: rootURL.appendingPathComponent(rel), options: .atomic)
                item.rtfBlob = rel
                item.byteSize = rtf.count + plainText.utf8.count
            } catch {
                // Деградация до plain-текста; если и его нет — элемент бесполезен.
                if plainText.isEmpty { return nil }
            }
            if item.preview.isEmpty { item.preview = "Форматированный текст" }

        case .image(let data):
            // Нормализуем любые входные байты (tiff/png/...) в PNG один раз, здесь, вне main.
            guard let rep = NSBitmapImageRep(data: data),
                  let png = rep.representation(using: .png, properties: [:])
            else { return nil }
            let rel = "blobs/\(id.uuidString).png"
            do {
                try png.write(to: rootURL.appendingPathComponent(rel), options: .atomic)
            } catch { return nil }
            item.kind = .image
            item.imageBlob = rel
            item.byteSize = png.count
            item.preview = "Изображение \(rep.pixelsWide)×\(rep.pixelsHigh)"

        case .fileURLs(let urls):
            guard !urls.isEmpty else { return nil }
            item.kind = .fileURLs
            item.filePaths = urls.map(\.path)
            item.preview = String(urls.map(\.lastPathComponent).joined(separator: ", ").prefix(200))
            item.byteSize = 0               // содержимое файлов не копируем
        }
        return item
    }

    // Текст: inline <= 64 КБ, иначе спилл в blobs/<uuid>.txt.
    private func fillText(_ item: inout ClipItem, text: String, id: UUID) {
        item.kind = .text
        item.byteSize = text.utf8.count
        item.preview = Self.makePreview(text)
        if text.utf8.count <= Self.inlineTextLimit {
            item.inlineText = text
        } else {
            let rel = "blobs/\(id.uuidString).txt"
            do {
                try Data(text.utf8).write(to: rootURL.appendingPathComponent(rel), options: .atomic)
                item.textBlob = rel
            } catch {
                // Диск полон/права сломаны: толстая запись в индексе лучше мёртвой строки.
                item.inlineText = text
            }
        }
    }

    // Короткое однострочное превью (<= 200 символов), переносы схлопнуты.
    private static func makePreview(_ text: String) -> String {
        let head = text.prefix(1000)
        let collapsed = head
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(collapsed.prefix(200))
    }

    // MARK: - Прунинг и уборка

    /// Max-count применяется только к НЕзакреплённым (правило Maccy), max-age — тоже.
    /// Удаляет и блобы вытесненных. Возвращает true, если что-то изменилось.
    @discardableResult
    private func prune() -> Bool {
        let maxCount = Settings.maxCount
        let maxAgeDays = Settings.maxAgeDays
        let cutoff: Date = maxAgeDays > 0
            ? Date().addingTimeInterval(-Double(maxAgeDays) * 86_400)
            : .distantPast

        let unpinned = items.filter { !$0.isPinned }
            .sorted { $0.lastCopiedAt > $1.lastCopiedAt }
        var evictIDs = Set(unpinned.dropFirst(maxCount).map(\.id))
        for it in unpinned where it.lastCopiedAt < cutoff { evictIDs.insert(it.id) }
        guard !evictIDs.isEmpty else { return false }

        for it in items where evictIDs.contains(it.id) { deleteBlobs(of: it) }
        items.removeAll { evictIDs.contains($0.id) }
        return true
    }

    private func deleteBlobs(of item: ClipItem) {
        for rel in [item.textBlob, item.rtfBlob, item.imageBlob].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: rootURL.appendingPathComponent(rel))
        }
    }

    /// GC блобов-сирот: файлы в blobs/, на которые не ссылается ни один элемент индекса.
    private func collectOrphanBlobs() {
        let referenced = Set(
            items.flatMap { [$0.textBlob, $0.rtfBlob, $0.imageBlob].compactMap { $0 } }
                 .map { ($0 as NSString).lastPathComponent }
        )
        let all = (try? FileManager.default.contentsOfDirectory(atPath: blobsDir.path)) ?? []
        for name in all where !referenced.contains(name) {
            try? FileManager.default.removeItem(at: blobsDir.appendingPathComponent(name))
        }
    }

    // MARK: - Публикация

    // Наружу уходит копия массива value-типов — гонок по определению нет.
    private func publish() {
        onChange?(items)
    }
}
