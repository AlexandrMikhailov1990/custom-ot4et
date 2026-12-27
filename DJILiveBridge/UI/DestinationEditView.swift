import AuthenticationServices
import SwiftUI
import UIKit

/// Экран настройки назначения (F-04, F-05): ручной ввод RTMP/ключа или
/// автоматическое получение ключа через OAuth (Twitch/YouTube).
struct DestinationEditView: View {
    @EnvironmentObject private var store: DestinationStore
    @Environment(\.dismiss) private var dismiss

    @State private var working: StreamDestination
    @State private var keyText: String
    @State private var showKey = false
    @State private var message: String?
    @State private var isChecking = false
    @State private var isAuthorizing = false

    @State private var authBox = AuthSessionBox()
    @State private var authPresenter = AuthPresentationContextProvider()

    init(destination: StreamDestination) {
        _working = State(initialValue: destination)
        _keyText = State(initialValue: KeychainService.shared.load(account: destination.id.uuidString) ?? "")
    }

    private var isExisting: Bool {
        store.destinations.contains { $0.id == working.id }
    }

    var body: some View {
        Form {
            Section("Назначение") {
                TextField("Название", text: $working.name)
                Picker("Платформа", selection: $working.platform) {
                    ForEach(Platform.allCases) { platform in
                        Text(platform.displayName).tag(platform)
                    }
                }
                .onChange(of: working.platform) { newPlatform in
                    applyPlatformDefault(newPlatform)
                }
                Toggle("Активно в эфире", isOn: $working.isEnabled)
                Toggle("Отправлять аудио", isOn: $working.audioEnabled)
            }

            Section("RTMP") {
                TextField("Базовый URL", text: $working.baseURLString)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                HStack {
                    Group {
                        if showKey {
                            TextField("Stream key", text: $keyText)
                        } else {
                            SecureField("Stream key", text: $keyText)
                        }
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    Button {
                        showKey.toggle()
                    } label: {
                        Image(systemName: showKey ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.plain)
                }
                if !keyText.isEmpty {
                    Text("Ключ: \(KeychainService.masked(keyText)) — хранится в Keychain")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Button {
                    checkConnection()
                } label: {
                    if isChecking {
                        ProgressView()
                    } else {
                        Label("Проверить соединение", systemImage: "network")
                    }
                }
                .disabled(isChecking)
            }

            Section("Единый чат этой площадки") {
                Toggle("Показывать в едином чате", isOn: $working.chatEnabled)
                if working.chatEnabled {
                    TextField(working.platform.chatChannelFieldTitle, text: chatFieldBinding)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text(working.platform.chatChannelPlaceholder)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    switch working.platform {
                    case .twitch:
                        Text("Чат читается по IRC. Если указать логин и войти через OAuth выше, из приложения можно будет и писать в чат.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    case .youtube:
                        Text("Live Chat ID определяется автоматически после OAuth и при активном эфире. Отправка сообщений — после авторизации.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    case .vk:
                        Text("Читается анонимно с api.live.vkvideo.ru (без токена). Отправка из приложения недоступна — только чтение.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    case .custom:
                        Text("URL сервера, отдающего GET JSON вида [{\"id\":..,\"author\":..,\"text\":..}].")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }

            if working.platform.supportsOAuth {
                Section("Автоматический ввод ключа") {
                    Button {
                        authorize()
                    } label: {
                        if isAuthorizing {
                            HStack { ProgressView(); Text("Авторизация…") }
                        } else {
                            Label("Войти через \(working.platform.displayName)", systemImage: "person.crop.circle.badge.checkmark")
                        }
                    }
                    .disabled(isAuthorizing)
                    Text("Откроется браузер платформы. Нужны Client ID/secret в Info.plist (см. README).")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else if working.platform == .vk {
                Section {
                    Text("RTMP URL и stream key выдаются в Студии VK Видео Live — вставьте их вручную выше.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }

            if let message {
                Section {
                    Text(message)
                        .font(.footnote)
                        .foregroundColor(messageContainsError(message) ? .red : .secondary)
                }
            }

            if isExisting {
                Section {
                    Button("Удалить назначение", role: .destructive) {
                        store.delete(working)
                        dismiss()
                    }
                }
            }
        }
        .navigationTitle("Назначение")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Сохранить") { save() }
                    .disabled(isAuthorizing)
            }
        }
    }

    // MARK: Логика

    /// Поле идентификатора чата редактирует нужную модели поля по платформе.
    private var chatFieldBinding: Binding<String> {
        switch working.platform {
        case .youtube:
            return $working.youTubeLiveChatID
        case .custom:
            return $working.customChatURLString
        case .twitch, .vk:
            return $working.chatChannel
        }
    }

    private func applyPlatformDefault(_ platform: Platform) {
        let current = working.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let isEmpty = current.isEmpty
        let isAnotherPlatformsDefault = Platform.allCases.contains {
            !$0.defaultBaseURL.isEmpty && $0.defaultBaseURL == current
        }
        if isEmpty || isAnotherPlatformsDefault {
            working.baseURLString = platform.defaultBaseURL
        }
        if working.name.isEmpty || ["Новое назначение", "Мой Twitch", "Мой YouTube"].contains(working.name) {
            working.name = "Мой \(platform.displayName)"
        }
    }

    private func save() {
        let existingKey = store.streamKey(for: working) ?? ""
        let effectiveKey = keyText.isEmpty ? existingKey : keyText
        do {
            try working.validate(streamKey: effectiveKey.isEmpty ? nil : effectiveKey)
            // Пустой keyText = ключ не меняем; непустой = сохраняем в Keychain.
            try store.upsert(working, streamKey: keyText.isEmpty ? nil : keyText)
            AppLogger.shared.log("Назначение «\(working.name)» (\(working.platform.displayName)) сохранено", category: "destinations")
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }

    private func checkConnection() {
        guard let url = URL(string: working.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            message = "Некорректный URL."
            return
        }
        isChecking = true
        Task { @MainActor in
            let reachable = await PlatformService.testReachability(url: url)
            isChecking = false
            message = reachable
                ? "Сервер доступен по TCP (\(AppLogger.redacted(urlString: url.absoluteString))). RTMP-handshake проверится при старте эфира."
                : "Сервер недоступен: тайм-аут 5 с или ошибка сети. Проверьте URL и сеть."
        }
    }

    private func authorize() {
        let platform = working.platform
        Task { @MainActor in
            isAuthorizing = true
            message = nil
            let state = UUID().uuidString
            do {
                let url: URL
                switch platform {
                case .twitch:
                    url = try PlatformService.twitchAuthorizeURL(state: state)
                case .youtube:
                    url = try PlatformService.youtubeAuthorizeURL(state: state)
                case .vk, .custom:
                    url = try PlatformService.twitchAuthorizeURL(state: state)
                }
                let callback = try await presentAuth(url: url, state: state)
                guard let code = PlatformService.oauthCode(from: callback) else {
                    throw PlatformService.PlatformError.missingCode
                }
                switch platform {
                case .twitch:
                    let tokens = try await PlatformService.exchangeTwitchCode(code)
                    // Токен → в Keychain: нужен единому чату (чтение/отправка) и обновлению после истечения.
                    PlatformService.saveOAuthTokens(tokens, platform: .twitch, destinationID: working.id)
                    if let user = try? await PlatformService.fetchTwitchUser(accessToken: tokens.accessToken) {
                        working.chatChannel = user.login
                    }
                    keyText = try await PlatformService.fetchTwitchStreamKey(accessToken: tokens.accessToken)
                    message = "Stream key Twitch получен. Нажмите «Сохранить»."
                case .youtube:
                    let tokens = try await PlatformService.exchangeGoogleCode(code)
                    PlatformService.saveOAuthTokens(tokens, platform: .youtube, destinationID: working.id)
                    let ingest = try await PlatformService.fetchYouTubeIngest(accessToken: tokens.accessToken)
                    working.baseURLString = ingest.baseURL
                    keyText = ingest.streamKey
                    if let chatID = try? await PlatformService.fetchYouTubeLiveChatID(accessToken: tokens.accessToken) {
                        working.youTubeLiveChatID = chatID
                    }
                    message = "Параметры YouTube получены. Нажмите «Сохранить»."
                case .vk, .custom:
                    break
                }
            } catch {
                message = error.localizedDescription
            }
            isAuthorizing = false
        }
    }

    private func presentAuth(url: URL, state: String) async throws -> URL {
        let box = authBox
        let presenter = authPresenter
        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "djilivebridge") { callbackURL, error in
                guard !resumed else { return }
                resumed = true
                box.session = nil
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let callbackURL else {
                    continuation.resume(throwing: PlatformService.PlatformError.missingCode)
                    return
                }
                let returnedState = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?
                    .queryItems?.first { $0.name == "state" }?.value
                if let returnedState, returnedState != state {
                    continuation.resume(throwing: PlatformService.PlatformError.missingCode)
                    return
                }
                continuation.resume(returning: callbackURL)
            }
            session.presentationContextProvider = presenter
            session.prefersEphemeralWebBrowserSession = false
            box.session = session
            session.start()
        }
    }

    private func messageContainsError(_ text: String) -> Bool {
        text.hasPrefix("Некорректный") || text.hasPrefix("Сервер недоступен") || text.contains("Не задан") || text.contains("HTTP")
    }
}

/// Удержание ASWebAuthenticationSession на время авторизации.
private final class AuthSessionBox {
    var session: ASWebAuthenticationSession?
}

/// Презентер для ASWebAuthenticationSession в SwiftUI-приложении.
private final class AuthPresentationContextProvider: NSObject, ASWebAuthenticationSessionPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            if let keyWindow = scene.windows.first(where: { $0.isKeyWindow }) {
                return keyWindow
            }
            if let firstWindow = scene.windows.first {
                return firstWindow
            }
        }
        return UIWindow(frame: .zero) // недостижимо в работающем приложении
    }
}
