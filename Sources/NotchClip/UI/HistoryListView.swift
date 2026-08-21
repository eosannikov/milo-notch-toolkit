import SwiftUI
import NotchClipCore

/// Вкладка «Буфер»: заголовок со счётчиком и очисткой, баннер доступа,
/// список истории (новые сверху) или пустое состояние.
struct HistoryListView: View {
    @Environment(AppState.self) private var appState
    @State private var showClearConfirm = false

    var body: some View {
        VStack(spacing: 8) {
            header
            if appState.pasteboardAccessLimited {
                accessBanner
            }
            if appState.items.isEmpty {
                emptyState
            } else {
                list
            }
        }
        .padding(.top, 10)
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
    }

    // MARK: - Заголовок

    private var header: some View {
        HStack(spacing: 8) {
            Text("Буфер обмена")
                .font(.headline)
                .foregroundStyle(.primary)
            Text("\(appState.items.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.primary.opacity(0.1)))
            Spacer()
            Button("Очистить", role: .destructive) {
                showClearConfirm = true
            }
            .buttonStyle(.plain)
            .font(.callout)
            .foregroundStyle(appState.items.isEmpty ? Color.secondary : Color.red)
            .disabled(appState.items.isEmpty)
        }
        .padding(.horizontal, 4)
        .confirmationDialog("Очистить всю историю?",
                            isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("Очистить", role: .destructive) { appState.clearAll() }
            Button("Отмена", role: .cancel) {}
        }
    }

    // MARK: - Баннер ограниченного доступа к буферу (macOS 26 privacy)

    private var accessBanner: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.yellow)
            Text("Разрешите доступ к буферу: Настройки → Конфиденциальность и безопасность → Буфер обмена → «Разрешать всегда»")
                .font(.caption)
                .foregroundStyle(.yellow)
                .multilineTextAlignment(.leading)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.yellow.opacity(0.12))
        )
    }

    // MARK: - Список (appState.items уже отсортирован: новые сверху)

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(appState.items) { item in
                    ItemRowView(item: item)
                }
            }
            // Тонкий системный overlay-скроллер вместо толстого legacy
            .background(ScrollerStyler())
        }
    }

    // MARK: - Пустое состояние

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.secondary)
            Text("История пуста")
                .font(.headline)
                .foregroundStyle(.primary)
            Text("Скопируйте что-нибудь (⌘C) — оно появится здесь")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
