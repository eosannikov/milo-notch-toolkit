import SwiftUI
import AppKit

/// Вкладка «Плеер»: системный Now Playing в стиле Apple Music.
/// Слева обложка 120×120, справа — название, артист, прогресс-бар с драгом
/// и ряд контролов. Данные приходят из AppState.nowPlaying (MediaController).
struct MediaTabView: View {
    @Environment(AppState.self) private var appState

    /// Позиция драга по прогресс-бару (0…1); nil — драг не идёт.
    @State private var dragFraction: Double?
    /// Контрол под курсором — для hover-подсветки кружком.
    @State private var hoveredControl: ControlID?

    private enum ControlID: Hashable {
        case back15, previous, playPause, next, forward15
    }

    init() {}

    var body: some View {
        Group {
            if let nowPlaying = appState.nowPlaying {
                playerView(nowPlaying)
            } else {
                emptyState
            }
        }
        .padding(.top, 10)
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    // MARK: - Пустое состояние

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "music.note")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.secondary)
            Text("Сейчас ничего не играет")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Плеер

    private func playerView(_ nowPlaying: MediaNowPlaying) -> some View {
        HStack(alignment: .center, spacing: 20) {
            artworkView(nowPlaying)

            VStack(alignment: .leading, spacing: 5) {
                Text(nowPlaying.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let artist = nowPlaying.artist, !artist.isEmpty {
                    Text(artist)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                // Тик раз в секунду: интерполируем elapsed без обращения к системе
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    progressSection(nowPlaying, now: context.date)
                }
                .padding(.top, 6)

                controlsRow(nowPlaying)
                    .padding(.top, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Обложка

    private func artworkView(_ nowPlaying: MediaNowPlaying) -> some View {
        Group {
            if let artwork = nowPlaying.artwork {
                Image(nsImage: artwork)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                // Плейсхолдер, пока приложение не отдало обложку
                ZStack {
                    Color.primary.opacity(0.08)
                    Image(systemName: "music.note")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 120, height: 120)
        // .clipped() ОБЯЗАТЕЛЕН, и не ради красоты: contentMode .fill растягивает
        // обложку по большей стороне, и у широкого кадра 16:9 она вылезает за рамку
        // на ~46pt в каждую сторону. clipShape обрезает только рисунок, а хит-зона
        // остаётся во всю ширину картинки — контент лежит поверх rail вкладок, и
        // невидимый край обложки съедал клики по «Плееру» и «Настройкам».
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 8)
        // Обложка декоративная: на неё не нажимают, и в хит-тесте ей делать нечего.
        .allowsHitTesting(false)
    }

    // MARK: - Прогресс и таймкоды

    @ViewBuilder
    private func progressSection(_ nowPlaying: MediaNowPlaying, now: Date) -> some View {
        let elapsed = interpolatedElapsed(nowPlaying, at: now)
        let duration = nowPlaying.duration
        // Во время драга показываем позицию пальца, а не реальный elapsed
        let shownElapsed: Double? = {
            if let fraction = dragFraction, let duration, duration > 0 {
                return fraction * duration
            }
            return elapsed
        }()
        let fraction: Double = {
            if let fraction = dragFraction { return fraction }
            guard let elapsed, let duration, duration > 0 else { return 0 }
            return min(max(elapsed / duration, 0), 1)
        }()

        VStack(spacing: 3) {
            GeometryReader { geo in
                let width = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.15))
                        .frame(height: 4)
                    Capsule()
                        .fill(Color.primary.opacity(0.7))
                        .frame(width: width * fraction, height: 4)
                }
                .frame(maxHeight: .infinity, alignment: .center)
                // macOS 26: жесты над полностью прозрачным фоном NSHostingView
                // не срабатывают — почти невидимый фон делает полосу хит-зоной
                .background(Color.white.opacity(0.001))
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard let duration, duration > 0 else { return }
                            dragFraction = min(max(value.location.x / width, 0), 1)
                        }
                        .onEnded { value in
                            defer { dragFraction = nil }
                            guard let duration, duration > 0 else { return }
                            let end = min(max(value.location.x / width, 0), 1)
                            appState.mediaSeek(to: end * duration)
                        }
                )
            }
            .frame(height: 14) // хит-зона выше самой 4pt-полосы

            HStack {
                Text(shownElapsed.map(Self.timeString) ?? "--:--")
                Spacer(minLength: 8)
                Text(remainingString(elapsed: shownElapsed, duration: duration))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    /// Интерполяция позиции: elapsed был актуален в момент elapsedAt —
    /// при воспроизведении добавляем прошедшее с тех пор время, клампим к duration.
    private func interpolatedElapsed(_ nowPlaying: MediaNowPlaying, at now: Date) -> Double? {
        guard let elapsed = nowPlaying.elapsed else { return nil }
        var value = elapsed
        if nowPlaying.isPlaying, let elapsedAt = nowPlaying.elapsedAt {
            value += now.timeIntervalSince(elapsedAt)
        }
        if let duration = nowPlaying.duration, duration > 0 {
            value = min(value, duration)
        }
        return max(0, value)
    }

    private func remainingString(elapsed: Double?, duration: Double?) -> String {
        guard let duration, duration > 0 else { return "--:--" }
        let remaining = max(0, duration - (elapsed ?? 0))
        return "-" + Self.timeString(remaining)
    }

    /// "3:07" или "1:02:45" для треков длиннее часа.
    private static func timeString(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    // MARK: - Контролы

    private func controlsRow(_ nowPlaying: MediaNowPlaying) -> some View {
        HStack(spacing: 22) {
            controlButton(.back15, symbol: "gobackward.15",
                          iconSize: 15, diameter: 32,
                          help: "Назад на 15 секунд") {
                appState.mediaSeek(by: -15)
            }
            controlButton(.previous, symbol: "backward.fill",
                          iconSize: 17, diameter: 32,
                          help: "Предыдущий трек") {
                appState.mediaPrevious()
            }
            controlButton(.playPause,
                          symbol: nowPlaying.isPlaying ? "pause.fill" : "play.fill",
                          iconSize: 20, diameter: 44,
                          help: nowPlaying.isPlaying ? "Пауза" : "Воспроизвести") {
                appState.mediaTogglePlayPause()
            }
            controlButton(.next, symbol: "forward.fill",
                          iconSize: 17, diameter: 32,
                          help: "Следующий трек") {
                appState.mediaNext()
            }
            controlButton(.forward15, symbol: "goforward.15",
                          iconSize: 15, diameter: 32,
                          help: "Вперёд на 15 секунд") {
                appState.mediaSeek(by: 15)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func controlButton(_ id: ControlID,
                               symbol: String,
                               iconSize: CGFloat,
                               diameter: CGFloat,
                               help: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: diameter, height: diameter)
                .background(
                    // macOS 26: white.opacity(0.001) вместо .clear — иначе клики
                    // над прозрачным NSHostingView не проходят (см. TabRailView)
                    Circle().fill(hoveredControl == id
                                  ? Color.primary.opacity(0.08)
                                  : Color.white.opacity(0.001))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { inside in
            if inside {
                hoveredControl = id
            } else if hoveredControl == id {
                hoveredControl = nil
            }
        }
    }
}
