import SwiftUI

/// Настройки (F-11): экспорт логов, информация об ограничениях.
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = true

    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "\(version) (\(build))"
    }

    var body: some View {
        Form {
            Section("Диагностика") {
                ShareLink(item: AppLogger.shared.exportFileURL()) {
                    Label("Экспортировать журналы", systemImage: "square.and.arrow.up")
                }
                Text("Журналы не содержат stream key и OAuth-токенов (URL маскируются).")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Ограничения текущей версии") {
                limitation("iOS не позволяет камере и аппаратному кодеру работать в фоне — во время эфира приложение должно быть открытым.")
                limitation("Прямой RTMP с DJI-камеры (LiveStreamManager) поддерживает только rtmp:// и одно назначение. RTMPS и мультистрим обслуживает собственный кодер iPhone.")
                limitation("Для кадров DJI в мультистриме нужен подключённый DJI Mobile SDK (см. README): без него источником выступает камера iPhone или Mock.")
                limitation("OAuth платформ требует Client ID (и, для PoC-обмена кода, secret) в Info.plist; в продакшене обмен выполняется на бэкенде.")
            }

            Section("Приложение") {
                LabeledContent("Версия", value: appVersion)
                Button("Пройти онбординг заново") {
                    hasCompletedOnboarding = false
                    dismiss()
                }
            }

            Section("Безопасность") {
                Text("Stream key и токены хранятся в Keychain (доступ после первой разблокировки, только это устройство) и не логируются.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle("Настройки")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Готово") { dismiss() }
            }
        }
    }

    private func limitation(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundColor(.secondary)
    }
}
