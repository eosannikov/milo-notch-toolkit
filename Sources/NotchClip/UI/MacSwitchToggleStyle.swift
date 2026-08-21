import SwiftUI
import AppKit

/// Копия системного переключателя macOS: классические метрики 38×22,
/// системные цвета (включён — controlAccentColor, ровно как в Настройках macOS).
///
/// Почему не нативный .switch: наша панель — nonactivating NSPanel и почти никогда
/// не key window, поэтому NSSwitch рисуется «неактивным» (серым даже во включённом
/// состоянии); вдобавок на Tahoe нативный NSSwitch вырос до 54×24. Кастомный стиль
/// всегда рисуется активным и держит привычный размер.
struct MacSwitchToggleStyle: ToggleStyle {
    // Классические метрики системного switch (Big Sur — Sequoia).
    private static let trackSize = CGSize(width: 38, height: 22)
    private static let knobDiameter: CGFloat = 18
    // Ход ручки от центра: (ширина − ручка − 2×2pt отступа) / 2
    private static let knobTravel: CGFloat =
        (trackSize.width - knobDiameter - 4) / 2

    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer(minLength: 8)
            track(isOn: configuration.isOn)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        configuration.isOn.toggle()
                    }
                }
        }
    }

    private func track(isOn: Bool) -> some View {
        ZStack {
            Capsule(style: .circular)
                .fill(isOn
                      ? Color(nsColor: .controlAccentColor)   // системный акцент macOS
                      : Color.primary.opacity(0.18))          // выключен: адаптивный серый трек
            Capsule(style: .circular)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            Circle()
                .fill(.white)
                .frame(width: Self.knobDiameter, height: Self.knobDiameter)
                .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                .offset(x: isOn ? Self.knobTravel : -Self.knobTravel)
        }
        .frame(width: Self.trackSize.width, height: Self.trackSize.height)
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: isOn)
    }
}
