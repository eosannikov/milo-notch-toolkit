import Foundation

// MARK: - Вид элемента истории

public enum ClipKind: String, Codable, Sendable {
    case text
    case image
    case fileURLs
}

// MARK: - Элемент истории (value type: Sendable, Codable — нулевая боль миграций)

public struct ClipItem: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var kind: ClipKind
    public var createdAt: Date
    public var lastCopiedAt: Date
    public var copyCount: Int
    public var isPinned: Bool            // модель поддерживает уже сейчас, UI позже
    public var sourceAppBundleID: String?
    public var sourceAppName: String?
    /// Короткая строка для отображения (<= 200 символов).
    public var preview: String
    public var byteSize: Int
    // Пейлоад — используется ровно одно поле в зависимости от kind:
    public var inlineText: String?       // текст <= 64 КБ — прямо в индексе
    public var textBlob: String?         // "blobs/<uuid>.txt" для большого текста
    public var rtfBlob: String?          // "blobs/<uuid>.rtf" для rich text (опционально)
    public var imageBlob: String?        // "blobs/<uuid>.png"
    public var filePaths: [String]?      // kind == .fileURLs; оригинальные пути, содержимое не копируем
    /// SHA-256 hex отпечаток контента для дедупликации.
    public var dedupHash: String

    public init(
        id: UUID = UUID(),
        kind: ClipKind,
        createdAt: Date = Date(),
        lastCopiedAt: Date = Date(),
        copyCount: Int = 1,
        isPinned: Bool = false,
        sourceAppBundleID: String? = nil,
        sourceAppName: String? = nil,
        preview: String = "",
        byteSize: Int = 0,
        inlineText: String? = nil,
        textBlob: String? = nil,
        rtfBlob: String? = nil,
        imageBlob: String? = nil,
        filePaths: [String]? = nil,
        dedupHash: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.createdAt = createdAt
        self.lastCopiedAt = lastCopiedAt
        self.copyCount = copyCount
        self.isPinned = isPinned
        self.sourceAppBundleID = sourceAppBundleID
        self.sourceAppName = sourceAppName
        self.preview = preview
        self.byteSize = byteSize
        self.inlineText = inlineText
        self.textBlob = textBlob
        self.rtfBlob = rtfBlob
        self.imageBlob = imageBlob
        self.filePaths = filePaths
        self.dedupHash = dedupHash
    }
}

// MARK: - Файл индекса

public struct HistoryFile: Codable, Sendable {
    public var schemaVersion: Int
    public var items: [ClipItem]

    public init(schemaVersion: Int = 1, items: [ClipItem] = []) {
        self.schemaVersion = schemaVersion
        self.items = items
    }
}

// MARK: - Захваченный контент (мост «монитор -> стор» и «стор -> pasteboard»)

public enum CapturedContent: Sendable, Equatable {
    case text(String)
    case richText(rtf: Data, plain: String?)
    /// Сырые байты картинки как захвачены (png предпочтительно, tiff — fallback).
    case image(Data)
    case fileURLs([URL])
}

public struct CapturedItem: Sendable {
    public let content: CapturedContent
    public let sourceAppBundleID: String?
    public let sourceAppName: String?
    public let copiedAt: Date
    public let dedupHash: String

    public init(
        content: CapturedContent,
        sourceAppBundleID: String?,
        sourceAppName: String?,
        copiedAt: Date = Date(),
        dedupHash: String
    ) {
        self.content = content
        self.sourceAppBundleID = sourceAppBundleID
        self.sourceAppName = sourceAppName
        self.copiedAt = copiedAt
        self.dedupHash = dedupHash
    }
}

// MARK: - Настройки (UserDefaults; SMAppService — источник истины для автозапуска)

public enum Settings {
    public static let maxCountKey = "maxCount"
    public static let maxAgeDaysKey = "maxAgeDays"
    public static let hoverDelayKey = "hoverDelaySec"
    public static let launchAtLoginKey = "launchAtLogin"
    public static let themeModeKey = "themeMode"
    public static let didShowTourKey = "didShowTour"

    public static let defaultMaxCount = 25
    public static let defaultMaxAgeDays = 0      // 0 = отключено
    public static let defaultHoverDelay = 0.5

    /// 1...500, по умолчанию 25.
    public static var maxCount: Int {
        let v = UserDefaults.standard.object(forKey: maxCountKey) as? Int ?? defaultMaxCount
        return min(max(v, 1), 500)
    }

    /// 0 = отключено; иначе дни.
    public static var maxAgeDays: Int {
        max(UserDefaults.standard.integer(forKey: maxAgeDaysKey), 0)
    }

    /// Тема панели; по умолчанию — тёмная.
    public static var themeMode: ThemeMode {
        ThemeMode(rawValue: UserDefaults.standard.string(forKey: themeModeKey) ?? "") ?? .dark
    }

    /// 0.1...3.0 секунд, по умолчанию 0.5.
    public static var hoverDelay: Double {
        let v = UserDefaults.standard.object(forKey: hoverDelayKey) as? Double ?? defaultHoverDelay
        return min(max(v, 0.1), 3.0)
    }
}

// MARK: - Тема оформления панели

public enum ThemeMode: String, CaseIterable, Identifiable, Sendable {
    /// Как в системе: следует настройке macOS, включая автосмену по времени суток.
    case system
    case dark
    case light

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: return "Системная"
        case .dark: return "Тёмная"
        case .light: return "Светлая"
        }
    }
}

// MARK: - Вкладки панели (левый rail; будущий функционал добавляется новыми case)

public enum PanelTab: String, CaseIterable, Identifiable, Sendable {
    case clipboard
    /// Раскладка окон по экрану. Скрыта, если пользователь выключил её в настройках.
    case windows
    /// Показывается только когда в системе что-то играет (rail фильтрует).
    case media
    case settings

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .clipboard: return "Буфер"
        case .windows: return "Окна"
        case .media: return "Плеер"
        case .settings: return "Настройки"
        }
    }

    public var symbol: String {
        switch self {
        case .clipboard: return "doc.on.clipboard"
        case .windows: return "rectangle.split.2x2"
        case .media: return "music.note"
        case .settings: return "gearshape"
        }
    }
}
