import AppKit

// MARK: - Кэш миниатюр (NSCache потокобезопасен и сам вытесняет под memory pressure)
//
// Это КЭШ, а не хранилище: любая миниатюра восстановима из блоба через
// HistoryStore.thumbnail(for:maxPointSize:scale:). Ключ — UUID элемента.

public final class ThumbnailCache: @unchecked Sendable {

    public static let shared = ThumbnailCache()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 100                       // ~100 миниатюр
        c.totalCostLimit = 48 * 1024 * 1024      // ~48 МБ декодированных пикселей
        return c
    }()

    private init() {}

    /// Готовая миниатюра из кэша; nil — нужно перегенерировать из блоба.
    public func image(for id: UUID) -> NSImage? {
        cache.object(forKey: id.uuidString as NSString)
    }

    /// Кладёт декодированный CGImage; cost = w*h*4 (байты RGBA-битмапа).
    public func set(_ cg: CGImage, for id: UUID) {
        let image = NSImage(cgImage: cg, size: .zero)
        cache.setObject(image, forKey: id.uuidString as NSString, cost: cg.width * cg.height * 4)
    }
}
