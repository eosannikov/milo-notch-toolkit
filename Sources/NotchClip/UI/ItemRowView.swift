import SwiftUI
import AppKit
import NotchClipCore

/// Строка истории (~46pt): бейдж 32×32, превью 2 строки, источник + время.
/// Клик — копировать в буфер (галочка 0.8s), drag-out — через DragSourceView,
/// при ховере — кнопка удаления. Файлы без оригинала: серые, drag отключён.
struct ItemRowView: View {
    let item: ClipItem

    @Environment(AppState.self) private var appState
    @State private var thumbnail: NSImage?
    @State private var fileIcon: NSImage?
    @State private var appIcon: NSImage?
    @State private var payloads: [DragPayload] = []
    @State private var existingFiles: [String]
    @State private var allFilesMissing: Bool
    @State private var hovering = false
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    init(item: ClipItem) {
        self.item = item
        // Оптимистичный первый рендер: fileExists для сетевых путей может блокировать
        // main thread на секунды (мёртвый SMB-маунт) — реальная проверка в loadContent().
        _existingFiles = State(initialValue: item.filePaths ?? [])
        _allFilesMissing = State(initialValue: false)
    }

    var body: some View {
        DragSourceView(
            payloads: payloads,
            preview: { MainActor.assumeIsolated { makeDragPreview() } },
            onClick: { MainActor.assumeIsolated { handleClick() } },
            onDragActive: { active in
                // Не сворачивать панель, пока живёт drag-сессия
                MainActor.assumeIsolated { appState.holdOpenForDrag = active }
            }
        ) {
            rowContent
        }
        .frame(height: 46)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                // macOS 26: полностью прозрачный фон ломает жесты в NSHostingView
                .fill(hovering ? Color.primary.opacity(0.07) : Color.white.opacity(0.001))
        )
        .overlay(alignment: .trailing) { trailingControls }
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: copied)
        .task(id: item.id) { await loadContent() }
    }

    // MARK: - Контент строки (внутри DragSourceView)

    private var rowContent: some View {
        HStack(spacing: 10) {
            badge
            VStack(alignment: .leading, spacing: 2) {
                Text(previewText)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                HStack(spacing: 4) {
                    // AC1: иконка приложения-источника
                    if let appIcon {
                        Image(nsImage: appIcon)
                            .resizable()
                            .frame(width: 12, height: 12)
                            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    }
                    Text(captionText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 26) // место под кнопку удаления/галочку
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .opacity(allFilesMissing ? 0.5 : 1)
    }

    // MARK: - Бейдж 32×32

    @ViewBuilder private var badge: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.08))
            switch item.kind {
            case .image:
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 32, height: 32)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            case .text:
                Image(systemName: badgeSymbolName)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            case .fileURLs:
                if let fileIcon {
                    Image(nsImage: fileIcon)
                        .resizable()
                        .frame(width: 26, height: 26)
                } else {
                    Image(systemName: "doc")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 32, height: 32)
    }

    private var badgeSymbolName: String {
        switch item.kind {
        case .text: return item.rtfBlob != nil ? "doc.richtext" : "text.alignleft"
        case .image: return "photo"
        case .fileURLs: return "doc"
        }
    }

    // MARK: - Кнопка удаления / галочка «скопировано» (поверх DragSourceView)

    @ViewBuilder private var trailingControls: some View {
        if copied {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.green)
                .padding(.trailing, 10)
                .transition(.scale.combined(with: .opacity))
        } else if hovering {
            Button {
                appState.delete(item)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Удалить")
            .padding(.trailing, 10)
            .transition(.opacity)
        }
    }

    // MARK: - Тексты

    private var previewText: String {
        let trimmed = item.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        switch item.kind {
        case .text: return "Текст"
        case .image: return "Изображение"
        case .fileURLs: return "Файлы"
        }
    }

    private var captionText: String {
        var parts: [String] = []
        if let app = item.sourceAppName, !app.isEmpty { parts.append(app) }
        parts.append(relativeTimeText)
        if item.kind == .fileURLs {
            if allFilesMissing {
                parts.append("файл не найден")
            } else {
                parts.append(Self.fileCountText(item.filePaths?.count ?? 0))
            }
        }
        return parts.joined(separator: " · ")
    }

    private var relativeTimeText: String {
        let interval = Date().timeIntervalSince(item.lastCopiedAt)
        if interval < 60 { return "только что" }
        return Self.relativeFormatter.localizedString(for: item.lastCopiedAt, relativeTo: Date())
    }

    // MARK: - Действия

    private func handleClick() {
        guard !allFilesMissing else { return }
        appState.copyToPasteboard(item)
        copyResetTask?.cancel()
        copied = true
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(0.8))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }

    // MARK: - Загрузка (миниатюра, иконка файла, payload'ы для drag)

    private func loadContent() async {
        appIcon = Self.sourceAppIcon(for: item.sourceAppBundleID)
        if item.kind == .fileURLs {
            // Вне main actor: пути могут указывать на мёртвые сетевые маунты
            // с многосекундным таймаутом stat'а.
            let paths = item.filePaths ?? []
            let existing = await Task.detached(priority: .utility) {
                paths.filter { FileManager.default.fileExists(atPath: $0) }
            }.value
            existingFiles = existing
            allFilesMissing = existing.isEmpty
            if let first = existing.first {
                let icon = NSWorkspace.shared.icon(forFile: first)
                icon.size = NSSize(width: 32, height: 32)
                fileIcon = icon
            }
        }
        payloads = await buildPayloads()
        if item.kind == .image {
            thumbnail = await appState.thumbnail(for: item, side: 32)
        }
    }

    /// Payload'ы для DragSourceView. Пустой массив = drag отключён (обычный клик работает).
    /// Блобы текста/RTF читаются на акторе стора — main thread не трогаем.
    private func buildPayloads() async -> [DragPayload] {
        switch item.kind {
        case .text:
            if item.textBlob != nil || item.rtfBlob != nil {
                switch await appState.content(for: item) {
                case .richText(let rtf, let plain):
                    // Rich без plain-представления: drag отключаем (клик копирует через place()).
                    guard let text = plain, !text.isEmpty else { return [] }
                    return [.text(text, rtf: rtf)]
                case .text(let text):
                    return text.isEmpty ? [] : [.text(text, rtf: nil)]
                default:
                    return []
                }
            }
            guard let text = item.inlineText, !text.isEmpty else { return [] }
            return [.text(text, rtf: nil)]

        case .image:
            guard let rel = item.imageBlob else { return [] }
            let url = appState.blobURL(for: rel)
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }
            let name = "Изображение \(Self.fileNameFormatter.string(from: item.createdAt)).png"
            return [.image(pngURL: url, suggestedFileName: name)]

        case .fileURLs:
            // По одному payload на каждый существующий файл
            return existingFiles.map { .file(originalURL: URL(fileURLWithPath: $0)) }
        }
    }

    // MARK: - Превью для drag (снапшот через ImageRenderer)

    private func makeDragPreview() -> NSImage {
        let label = DragPreviewLabel(
            title: previewText,
            symbol: badgeSymbolName,
            image: thumbnail ?? fileIcon
        )
        let renderer = ImageRenderer(content: label)
        renderer.scale = 2
        if let image = renderer.nsImage { return image }
        // Fallback: иконка файла или системный символ
        if let first = existingFiles.first {
            return NSWorkspace.shared.icon(forFile: first)
        }
        return NSImage(systemSymbolName: badgeSymbolName, accessibilityDescription: nil)
            ?? NSImage(size: NSSize(width: 24, height: 24))
    }

    // MARK: - Иконки приложений-источников (кэш на bundleID)

    private static let appIconCache = NSCache<NSString, NSImage>()

    @MainActor
    private static func sourceAppIcon(for bundleID: String?) -> NSImage? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        if let cached = appIconCache.object(forKey: bundleID as NSString) { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 12, height: 12)
        appIconCache.setObject(icon, forKey: bundleID as NSString)
        return icon
    }

    // MARK: - Форматтеры и плюрализация

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.unitsStyle = .short
        f.dateTimeStyle = .named
        return f
    }()

    private static let fileNameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "yyyy-MM-dd 'в' HH.mm.ss" // без ':' — недопустим в именах файлов
        return f
    }()

    private static func fileCountText(_ n: Int) -> String {
        let mod10 = n % 10, mod100 = n % 100
        let word: String
        if mod10 == 1 && mod100 != 11 { word = "файл" }
        else if (2...4).contains(mod10) && !(12...14).contains(mod100) { word = "файла" }
        else { word = "файлов" }
        return "\(n) \(word)"
    }
}

// MARK: - Компактная плашка-превью для drag-сессии
// Без @Environment — рендерится ImageRenderer'ом вне иерархии панели.

private struct DragPreviewLabel: View {
    let title: String
    let symbol: String
    let image: NSImage?

    var body: some View {
        HStack(spacing: 8) {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 28, height: 28)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
            }
            Text(title)
                .font(.callout)
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: 260, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.black.opacity(0.85))
        )
    }
}
