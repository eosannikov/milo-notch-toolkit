import AppKit

/// Снимок «что сейчас играет» в системе (любое приложение: Music, браузер и т.д.).
struct MediaNowPlaying {
    var title: String
    var artist: String?
    var appBundleID: String?
    var artwork: NSImage?
    var duration: Double?          // сек; nil если неизвестно
    var elapsed: Double?           // сек на момент elapsedAt
    var elapsedAt: Date?           // когда elapsed был актуален (для интерполяции при isPlaying)
    var isPlaying: Bool
}
