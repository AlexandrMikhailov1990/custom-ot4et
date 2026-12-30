import SwiftUI

/// Настройки (F-11): экспорт логов, информация об ограничениях.
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var chatCenter: UnifiedChatCenter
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

            Section("Единый чат и озвучка") {
                Toggle("Озвучка сообщений голосом", isOn: Binding(
                    get: { chatCenter.settings.voiceEnabled },
                    set: { chatCenter.setVoiceEnabled($0) }
                ))
                Toggle("Объявлять имя автора", isOn: $chatCenter.settings.announceAuthor)
                Toggle("Озвучивать только во время эфира", isOn: $chatCenter.settings.onlyWhileLive)
                Toggle("Пропускать команды (!…)", isOn: $chatCenter.settings.skipCommands)
                Toggle("Оверлей чата на превью", isOn: $chatCenter.settings.showOverlay)
                Toggle("Демо-сообщения чата", isOn: $chatCenter.settings.demoEnabled)

                Picker("Голос", selection: $chatCenter.settings.voiceGenderRaw) {
                    Text("Авто").tag("auto")
                    Text("Женский").tag("feminine")
                    Text("Мужской").tag("masculine")
                }
                HStack {
                    Text("Скорость речи")
                    Spacer()
                    Text(String(format: "%.2f", chatCenter.settings.voiceRate))
                        .foregroundColor(.secondary)
                }
                Slider(value: $chatCenter.settings.voiceRate, in: 0.35...0.65, step: 0.01)

                Button {
                    chatCenter.testSpeech()
                } label: {
                    Label("Проверить озвучку", systemImage: "speaker.wave.2.fill")
                }
                Text("Озвучка слышна локально на iPhone (динамик/наушники) и не попадает в аудиопоток эфира. Сообщения, появившиеся до подключения, не озвучиваются.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Ограничения текущей версии") {
                limitation("iOS не позволяет камере и аппаратному кодеру работать в фоне — во время эфира приложение должно быть открытым.")
                limitation("Прямой RTMP с DJI-камеры (LiveStreamManager) поддерживает только rtmp:// и одно назначение. RTMPS и мультистрим обслуживает собственный кодер iPhone.")
                limitation("Для кадров DJI в мультистриме нужен подключённый DJI Mobile SDK (см. README): без него источником выступает камера iPhone или Mock.")
                limitation("OAuth платформ требует Client ID (и, для PoC-обмена кода, secret) в Info.plist; в продакшене обмен выполняется на бэкенде.")
                limitation("Настройки трансляции Twitch (название, категория, язык, теги) применяются через Helix API и требуют входа с правом channel:manage:broadcast.")
                limitation("Единый чат: Twitch — чтение по IRC (отправка по OAuth), YouTube — Live Chat API по OAuth, VK Видео Live — публичное чтение без токена (отправка недоступна).")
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
