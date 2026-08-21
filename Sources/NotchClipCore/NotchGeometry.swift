import AppKit

// MARK: - Константы панели (референс: boring.notch sizing/matters.swift, масштабировано под клипборд)

public enum NotchGeometry {
    /// Размер раскрытой панели.
    public static let openSize = CGSize(width: 720, height: 360)
    /// Запас окна под тень SwiftUI (окно больше панели, иначе тень режется).
    public static let shadowPadding: CGFloat = 24
    /// Фиксированный размер резидентного окна. Frame окна НИКОГДА не анимируется.
    public static var windowSize: CGSize {
        CGSize(width: openSize.width, height: openSize.height + shadowPadding)
    }

    // Радиусы формы (закрыто/открыто) — точные значения boring.notch.
    public static let closedTopRadius: CGFloat = 6
    public static let closedBottomRadius: CGFloat = 14
    public static let openedTopRadius: CGFloat = 19
    // 36, а не 24 (boring.notch): quad-кривая формы читается «мельче» номинала,
    // с 36 нижние углы визуально повторяют скругление экрана MacBook.
    public static let openedBottomRadius: CGFloat = 36

    /// Размер чёрной «крышки» в закрытом состоянии для данного экрана
    /// (чуть шире физического выреза, +4pt — иначе волосяная щель обоев по краям).
    @MainActor
    public static func closedNotchSize(on screen: NSScreen?) -> CGSize {
        guard let screen else { return CGSize(width: 200, height: 32) }
        let notch = screen.notchSize
        if notch != .zero {
            return CGSize(width: notch.width + 4, height: notch.height)
        }
        // Fallback без выреза: полоса top-center высотой menu bar.
        let menuBarH = screen.frame.maxY - screen.visibleFrame.maxY
        return CGSize(width: 200, height: max(menuBarH, 28))
    }
}

// MARK: - Геометрия выреза (формула идентична в NotchDrop / boring.notch / DynamicNotchKit)

extension NSScreen {
    /// Размер физического выреза; .zero, если у экрана нет камеры-выреза.
    public var notchSize: CGSize {
        guard safeAreaInsets.top > 0,                       // macOS 12+; == высота выреза
              let left = auxiliaryTopLeftArea?.width,       // nil на экранах без выреза
              let right = auxiliaryTopRightArea?.width,
              left > 0, right > 0 else { return .zero }
        return CGSize(width: frame.width - left - right,    // ~185pt (14"), ~220pt (16")
                      height: safeAreaInsets.top)           // 32pt (14"), 38pt (16")
    }

    public var isBuiltin: Bool {
        guard let n = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return false }
        return CGDisplayIsBuiltin(n.uint32Value) == 1
    }

    /// Hover-цель в ГЛОБАЛЬНЫХ координатах (bottom-left origin — то же пространство,
    /// что NSEvent.mouseLocation; Y НЕ переворачивать).
    @MainActor
    public var notchHoverRect: CGRect {
        let size = NotchGeometry.closedNotchSize(on: self)
        return CGRect(x: frame.origin.x + (frame.width - size.width) / 2,
                      y: frame.origin.y + frame.height - size.height,
                      width: size.width, height: size.height)
    }

    /// Экран для панели: встроенный дисплей, иначе main.
    public static var builtInOrMain: NSScreen? {
        NSScreen.screens.first(where: { $0.isBuiltin }) ?? NSScreen.main
    }
}
