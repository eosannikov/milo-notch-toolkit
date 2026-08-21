import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Пейлоад перетаскивания (общий контракт; строки панели собирают массив из ClipItem)

enum DragPayload {
    /// Плоский текст обязателен, RTF — опционален (rich text из истории).
    case text(String, rtf: Data?)
    /// PNG уже лежит на диске (blob стора).
    case image(pngURL: URL, suggestedFileName: String)
    /// Оригинальный файл пользователя (drag-ссылка; Finder копирует сам).
    case file(originalURL: URL)
}

// MARK: - Фоновая очередь записи промисов
// Default у NSFilePromiseProviderDelegate — main queue: запись файла при дропе
// в Finder блокировала бы UI (beach-ball). Одна общая очередь на все источники.

private let dragPromiseQueue: OperationQueue = {
    let q = OperationQueue()
    q.name = "NotchClip.DragPromiseQueue"
    q.qualityOfService = .userInitiated
    return q
}()

// MARK: - Промис-провайдер, дополнительно отдающий конкретный file-url и png-данные
// (техника Buckley, применяется в Rod2003/shelf). Промис даёт человеческое имя файла
// и запись прямо в место дропа; конкретный file-url покрывает получателей со слабой
// поддержкой промисов; png-данные — редакторы изображений. Получатель читает ровно
// ОДИН флейвор, поэтому дублей не возникает.
// Важно: провайдер работает ТОЛЬКО внутри NSDraggingItem (не через writeObjects).

final class ClipPromiseProvider: NSFilePromiseProvider {
    struct Info {
        var existingFileURL: URL?
        var pngData: Data?
    }

    var info = Info()

    /// Страховка времени жизни делегата: запись промиса происходит ПОСЛЕ дропа,
    /// на фоновой очереди — к этому моменту строка панели (view-делегат) может быть
    /// пересоздана SwiftUI. Сильная ссылка держит делегата до освобождения pasteboard.
    var delegateLifeline: AnyObject?

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = super.writableTypes(for: pasteboard)      // флейворы промиса
        if info.existingFileURL != nil { types.append(.fileURL) }
        if info.pngData != nil { types.append(.png) }
        return types
    }

    override func writingOptions(forType type: NSPasteboard.PasteboardType,
                                 pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        // Наши дополнительные флейворы пишем сразу (не promised): ленивый
        // public.file-url ломается в песочнице и у слабых получателей.
        if type == .fileURL || type == .png { return [] }
        return super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        switch type {
        case .fileURL: return info.existingFileURL?.absoluteString
        case .png:     return info.pngData
        default:       return super.pasteboardPropertyList(forType: type)
        }
    }
}

// MARK: - SwiftUI-мост: AppKit-контейнер ловит mouseDown (клик vs drag), контент рисует SwiftUI

struct DragSourceView<Content: View>: NSViewRepresentable {
    let payloads: [DragPayload]
    let preview: () -> NSImage
    let onClick: () -> Void
    let onDragActive: (Bool) -> Void
    let content: () -> Content

    init(payloads: [DragPayload],
         preview: @escaping () -> NSImage,
         onClick: @escaping () -> Void,
         onDragActive: @escaping (Bool) -> Void,
         @ViewBuilder content: @escaping () -> Content) {
        self.payloads = payloads
        self.preview = preview
        self.onClick = onClick
        self.onDragActive = onDragActive
        self.content = content
    }

    final class Coordinator {
        var hostingView: PassthroughHostingView<Content>?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> DragSourceNSView {
        let container = DragSourceNSView()
        let hosting = PassthroughHostingView(rootView: content())
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        container.hosted = hosting
        context.coordinator.hostingView = hosting
        container.configure(payloads: payloads, preview: preview,
                            onClick: onClick, onDragActive: onDragActive)
        return container
    }

    func updateNSView(_ nsView: DragSourceNSView, context: Context) {
        // Обновляем rootView на месте — hosting view не пересоздаётся.
        context.coordinator.hostingView?.rootView = content()
        nsView.configure(payloads: payloads, preview: preview,
                         onClick: onClick, onDragActive: onDragActive)
    }
}

// MARK: - Hosting с «прозрачным» hitTest
// Клики проваливаются к контейнеру (наша drag-петля обязана получить mouseDown).
// Scroll: событие hit-test'ится в контейнер, NSView по умолчанию передаёт scrollWheel
// вверх по цепочке responder'ов — до NSScrollView внешнего SwiftUI ScrollView.
// Hover внутри SwiftUI-контента живёт через tracking areas — hitTest их не касается.

final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Контейнер-источник drag'а

final class DragSourceNSView: NSView, NSDraggingSource, NSFilePromiseProviderDelegate {
    private var payloads: [DragPayload] = []
    private var preview: () -> NSImage = { NSImage() }
    private var onClick: () -> Void = {}
    private var onDragActive: (Bool) -> Void = { _ in }

    /// Hosting-сабвью (retained как subview; здесь — слабая ссылка для sizing).
    weak var hosted: NSView?

    func configure(payloads: [DragPayload],
                   preview: @escaping () -> NSImage,
                   onClick: @escaping () -> Void,
                   onDragActive: @escaping (Bool) -> Void) {
        self.payloads = payloads
        self.preview = preview
        self.onClick = onClick
        self.onDragActive = onDragActive
    }

    /// БЕЗ intrinsic size: идеальная ширина SwiftUI-текста — это НЕперенесённая строка,
    /// проброс её наружу делал контейнер шире панели, SwiftUI центрировал его,
    /// и контент строк «уезжал» с обрезкой по краям. Размер задаёт родитель
    /// (.frame(height: 46, maxWidth: .infinity) на строке).
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    /// Панель — nonactivating NSPanel: первый клик при неактивном приложении
    /// обязан сразу начинать взаимодействие, иначе пользователь кликает дважды.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Петля «клик vs drag» с гистерезисом 3pt (паттерн lockbook FileDragSource).
    override func mouseDown(with event: NSEvent) {
        let start = event.locationInWindow
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                onClick()                       // обычный клик — наружу (копирование)
                return
            }
            let dx = next.locationInWindow.x - start.x
            let dy = next.locationInWindow.y - start.y
            if dx * dx + dy * dy > 9 {          // порог 3pt
                beginDrag(with: next)
                return
            }
        }
    }

    // MARK: Старт drag-сессии

    private func beginDrag(with event: NSEvent) {
        var image = preview()                   // превью рендерим лениво, только при реальном drag'е
        if image.size.width < 1 || image.size.height < 1 {
            // Item без картинки невидим — минимальный fallback.
            image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
                ?? NSImage(size: NSSize(width: 24, height: 24))
        }
        let origin = convert(event.locationInWindow, from: nil)
        // setDraggingFrame — в координатах ИСХОДНОГО view; центрируем под курсором.
        let frame = NSRect(x: origin.x - image.size.width / 2,
                           y: origin.y - image.size.height / 2,
                           width: image.size.width,
                           height: image.size.height)

        let items: [NSDraggingItem] = payloads.compactMap { payload in
            guard let writer = pasteboardWriter(for: payload) else { return nil }
            let item = NSDraggingItem(pasteboardWriter: writer)
            item.setDraggingFrame(frame, contents: image)
            return item
        }
        guard !items.isEmpty else { return }

        let session = beginDraggingSession(with: items, event: event, source: self)
        session.draggingFormation = items.count > 1 ? .stack : .default
        onDragActive(true)                      // панель не сворачивать, пока сессия жива
    }

    private func pasteboardWriter(for payload: DragPayload) -> NSPasteboardWriting? {
        switch payload {
        case .text(let plain, let rtf):
            let item = NSPasteboardItem()
            item.setString(plain, forType: .string)          // public.utf8-plain-text
            if let rtf { item.setData(rtf, forType: .rtf) }
            return item

        case .image(let pngURL, let name):
            let provider = ClipPromiseProvider(fileType: UTType.png.identifier, delegate: self)
            provider.userInfo = ["src": pngURL, "name": name]
            provider.info = .init(existingFileURL: pngURL,
                                  pngData: try? Data(contentsOf: pngURL))
            provider.delegateLifeline = self
            return provider

        case .file(let originalURL):
            // Drag-ссылка: Finder копирует сам, имя и метаданные сохраняются.
            // Если оригинал удалён — пейлоад отбрасываем (кэша содержимого нет).
            guard FileManager.default.fileExists(atPath: originalURL.path) else { return nil }
            return originalURL as NSURL
        }
    }

    // MARK: NSDraggingSource

    nonisolated func draggingSession(_ session: NSDraggingSession,
                                     sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // Только copy (+generic): .move приглашал бы получателя «удалить источник».
        context == .outsideApplication ? [.copy, .generic] : []
    }

    nonisolated func draggingSession(_ session: NSDraggingSession,
                                     endedAt screenPoint: NSPoint,
                                     operation: NSDragOperation) {
        // AppKit зовёт на main thread — синхронно входим в изоляцию MainActor.
        MainActor.assumeIsolated {
            self.onDragActive(false)
        }
    }

    // MARK: NSFilePromiseProviderDelegate

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                                         fileNameForType fileType: String) -> String {
        let name = ((filePromiseProvider.userInfo as? [String: Any])?["name"] as? String)
            ?? "Clipboard Item"
        // Гарантируем расширение, соответствующее UTI промиса.
        if (name as NSString).pathExtension.isEmpty,
           let ext = UTType(fileType)?.preferredFilenameExtension {
            return name + "." + ext
        }
        return name
    }

    nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        dragPromiseQueue                        // НЕ main
    }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                                         writePromiseTo url: URL,
                                         completionHandler: @escaping (Error?) -> Void) {
        // completionHandler вызывается РОВНО один раз, включая ошибки, —
        // иначе в Finder зависает «призрачная» копия и сессия не завершается.
        do {
            guard let src = (filePromiseProvider.userInfo as? [String: Any])?["src"] as? URL else {
                throw CocoaError(.fileNoSuchFile)
            }
            try FileManager.default.copyItem(at: src, to: url)   // назначение выбрал получатель
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}
