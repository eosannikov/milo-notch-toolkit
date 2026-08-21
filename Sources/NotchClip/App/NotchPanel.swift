import AppKit

// Панель у выреза (конфигурация сведена из NotchDrop + boring.notch):
// borderless, прозрачная, поверх menu bar, не активирует приложение при кликах.
// Frame окна ФИКСИРОВАННЫЙ и никогда не анимируется — вся анимация в SwiftUI-контенте.
final class NotchPanel: NSPanel {
    init(contentRect: CGRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear          // полностью прозрачные пиксели пропускают клики в menu bar
        hasShadow = false                 // тень рисует SwiftUI внутри (запас NotchGeometry.shadowPadding)
        isMovable = false
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 8)  // поверх menu bar (NotchDrop)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        appearance = NSAppearance(named: .darkAqua)   // чёрная «крышка» всегда тёмная
    }

    // Borderless-окна по умолчанию отказываются от key — без override ломается
    // скролл и клавиатура в раскрытом списке.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
