// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NotchClip",
    platforms: [.macOS(.v14)],
    targets: [
        // Ядро: модели, стор, мониторинг буфера. Библиотека — чтобы SelfCheck мог её импортировать.
        .target(
            name: "NotchClipCore",
            path: "Sources/NotchClipCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Приложение: окно у выреза, UI, drag-out.
        .executableTarget(
            name: "NotchClip",
            dependencies: ["NotchClipCore"],
            path: "Sources/NotchClip",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Детерминированный гейт: логика стора/дедупа/prune, выход != 0 при провале.
        .executableTarget(
            name: "NotchClipSelfCheck",
            dependencies: ["NotchClipCore"],
            path: "Sources/NotchClipSelfCheck",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
