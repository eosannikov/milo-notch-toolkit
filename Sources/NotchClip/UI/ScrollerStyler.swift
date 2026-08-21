import AppKit
import SwiftUI

// MARK: - Тонкий системный overlay-скроллбар.
// SwiftUI ScrollView внутри нашей borderless-панели может показывать «legacy»-скроллер
// (толстый, с треком). Находим объемлющий NSScrollView и принудительно включаем
// стандартный тонкий overlay-стиль — ровно такой же, как в остальных приложениях macOS.
// Использование: .background(ScrollerStyler()) на контенте внутри ScrollView.
struct ScrollerStyler: NSViewRepresentable {
    func makeNSView(context: Context) -> StylerView { StylerView() }
    func updateNSView(_ nsView: StylerView, context: Context) {
        nsView.applyStyle()
    }

    final class StylerView: NSView {
        private var styleObserver: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyStyle()
            // Система может сбросить стиль при смене настроек прокрутки — переприменяем.
            if styleObserver == nil {
                styleObserver = NotificationCenter.default.addObserver(
                    forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor in self?.applyStyle() }
                }
            }
        }

        deinit {
            if let styleObserver {
                NotificationCenter.default.removeObserver(styleObserver)
            }
        }

        func applyStyle() {
            var view: NSView? = self
            while view != nil, !(view is NSScrollView) { view = view?.superview }
            guard let scroll = view as? NSScrollView else { return }
            scroll.scrollerStyle = .overlay          // тонкий, поверх контента, автоскрытие
            scroll.autohidesScrollers = true
            scroll.verticalScroller?.controlSize = .regular
        }
    }
}
