import SwiftUI
import NotchClipCore

// ВАЖНО: @main не может жить в файле main.swift (ограничение Swift) — поэтому NotchClipApp.swift.
@main
struct NotchClipApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        // Панель у выреза создаётся в AppDelegate (NSPanel), стандартных окон у приложения нет.
        Settings { EmptyView() }
    }
}
