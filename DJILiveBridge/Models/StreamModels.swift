import Foundation

// MARK: - Платформы (F-04, F-05)

enum Platform: String, CaseIterable, Identifiable, Codable, Hashable {
    case twitch
    case youtube
    case vk
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .twitch: return "Twitch"
        case .youtube: return "YouTube Live"
        case .vk: return "VK Видео Live"
        case .custom: return "Другой RTMP-сервер"
        }
    }

    /// Базовый RTMP URL по умолчанию (без stream key).
    var defaultBaseURL: String {
        switch self {
        case .twitch:
            // Ingest Twitch. Регион можно поменять вручную.
            return "rtmp://ingest.global-contribute.live-video.net/app"
        case .youtube:
            // RTMPS поддерживается собственным TLS-транспортом (Network.framework).
            return "rtmps://a.rtmp.youtube.com/live2"
        case .vk:
            // URL выдаёт «Студия» VK вместе с ключом трансляции.
            return ""
        case .custom:
            return ""
        }
    }

    var baseURLPlaceholder: String {
        switch self {
        case .twitch: return "rtmp://ingest.global-contribute.live-video.net/app"
        case .youtube: return "rtmps://a.rtmp.youtube.com/live2"
        case .vk: return "rtmp://… (из Студии VK Видео)"
        case .custom: return "rtmp://my.server/live"
        }
    }

    /// Поддерживается ли получение stream key через OAuth API платформы (F-04).
    var supportsOAuth: Bool {
        switch self {
        case .twitch, .youtube: return true
        case .vk, .custom: return false // VK не публикует публичный API выдачи RTMP-ключа
        }
    }

    /// Подпись поля идентификатора чата в редакторе назначения.
    var chatChannelFieldTitle: String {
        switch self {
        case .twitch: return "Канал Twitch (логин)"
        case .youtube: return "Live Chat ID (необязательно)"
        case .vk: return "Канал VK Видео Live (ник или ссылка)"
        case .custom: return "URL JSON-чата (polling, необязательно)"
        }
    }

    var chatChannelPlaceholder: String {
        switch self {
        case .twitch: return "streamer_login"
        case .youtube: return "определится автоматически"
        case .vk: return "live.vkvideo.ru/ник_канала"
        case .custom: return "https://server/chat/messages"
        }
    }
}

// MARK: - Пресеты качества (F-06)

struct QualityPreset: Equatable, Codable {
    let id: String
    let title: String
    let width: Int
    let height: Int
    let fps: Int
    let videoBitrateBps: Int
    let audioBitrateBps: Int
    /// Интервал ключевых кадров по требованиям Twitch/VK.
    let keyframeIntervalSeconds: Int

    var keyframeIntervalFrames: Int { fps * keyframeIntervalSeconds }

    static let economy = QualityPreset(
        id: "economy", title: "Экономия", width: 1280, height: 720,
        fps: 30, videoBitrateBps: 2_500_000, audioBitrateBps: 96_000,
        keyframeIntervalSeconds: 2)

    static let balanced = QualityPreset(
        id: "balanced", title: "Баланс", width: 1920, height: 1080,
        fps: 30, videoBitrateBps: 4_500_000, audioBitrateBps: 128_000,
        keyframeIntervalSeconds: 2)

    static let maximum = QualityPreset(
        id: "maximum", title: "Максимум", width: 1920, height: 1080,
        fps: 30, videoBitrateBps: 6_000_000, audioBitrateBps: 160_000,
        keyframeIntervalSeconds: 2)

    static let all: [QualityPreset] = [economy, balanced, maximum]

    /// Ручной пресет (F-06 «Ручной»).
    static func custom(width: Int, height: Int, fps: Int, videoBitrateBps: Int) throws -> QualityPreset {
        let preset = QualityPreset(
            id: "custom", title: "Ручной", width: width, height: height,
            fps: fps, videoBitrateBps: videoBitrateBps, audioBitrateBps: 128_000,
            keyframeIntervalSeconds: 2)
        try preset.validate()
        return preset
    }

    func validate() throws {
        guard width >= 320, width <= 3840, width % 2 == 0 else {
            throw StreamSettingsError.invalidResolution
        }
        guard height >= 240, height <= 2160, height % 2 == 0 else {
            throw StreamSettingsError.invalidResolution
        }
        guard (15...60).contains(fps) else {
            throw StreamSettingsError.invalidFrameRate
        }
        guard (500_000...12_000_000).contains(videoBitrateBps) else {
            throw StreamSettingsError.invalidBitrate
        }
    }
}

enum StreamSettingsError: LocalizedError {
    case invalidResolution
    case invalidFrameRate
    case invalidBitrate

    var errorDescription: String? {
        switch self {
        case .invalidResolution: return "Разрешение должно быть чётным и в диапазоне 320×240 … 3840×2160."
        case .invalidFrameRate: return "Частота кадров должна быть от 15 до 60 fps."
        case .invalidBitrate: return "Битрейт видео должен быть от 0,5 до 12 Мбит/с."
        }
    }
}

// MARK: - Назначение трансляции (destination)

enum DestinationError: LocalizedError {
    case invalidURL
    case unsupportedScheme(String)
    case missingStreamKey
    case tooManyDestinations(limit: Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Некорректный RTMP URL."
        case .unsupportedScheme(let scheme): return "Схема «\(scheme)» не поддерживается. Нужен rtmp:// или rtmps://."
        case .missingStreamKey: return "Укажите stream key."
        case .tooManyDestinations(let limit): return "Одновременно поддерживается не более \(limit) назначений."
        }
    }
}

/// Настройки трансляции Twitch (применяются к каналу через Helix API:
/// PATCH /helix/channels). Пустые поля трактуются как «не менять на Twitch»,
/// поэтому тело запроса собирается только из заполненных значений.
struct TwitchBroadcastSettings: Codable, Equatable, Hashable {
    struct LanguageOption: Identifiable {
        let code: String
        let name: String
        var id: String { code }
    }

    static let maxTitleLength = 140
    static let maxTags = 10
    static let maxTagLength = 25

    static let languageOptions: [LanguageOption] = [
        LanguageOption(code: "", name: "Не менять"),
        LanguageOption(code: "ru", name: "Русский"),
        LanguageOption(code: "uk", name: "Українська"),
        LanguageOption(code: "en", name: "English"),
        LanguageOption(code: "pl", name: "Polski"),
        LanguageOption(code: "de", name: "Deutsch"),
        LanguageOption(code: "es", name: "Español"),
        LanguageOption(code: "pt", name: "Português"),
        LanguageOption(code: "fr", name: "Français"),
        LanguageOption(code: "it", name: "Italiano"),
        LanguageOption(code: "nl", name: "Nederlands"),
        LanguageOption(code: "cs", name: "Čeština"),
        LanguageOption(code: "sv", name: "Svenska"),
        LanguageOption(code: "tr", name: "Türkçe"),
        LanguageOption(code: "ja", name: "日本語"),
        LanguageOption(code: "ko", name: "한국어"),
        LanguageOption(code: "zh", name: "中文"),
        LanguageOption(code: "other", name: "Другой язык"),
    ]

    var title: String = ""
    var gameID: String = ""
    var gameName: String = ""
    /// ISO 639-1 код языка трансляции, "" = не менять, "other" = язык вне списка Twitch.
    var language: String = ""
    var tags: [String] = []
    /// Применять эти настройки на Twitch автоматически перед стартом эфира.
    var applyOnStreamStart: Bool = false

    var hasApplicableValues: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !gameID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !language.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !tags.isEmpty
    }

    func validated() throws -> TwitchBroadcastSettings {
        var copy = self
        copy.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard copy.title.count <= Self.maxTitleLength else {
            throw TwitchBroadcastSettingsError.titleTooLong(limit: Self.maxTitleLength)
        }
        copy.gameID = gameID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard copy.gameID.isEmpty || copy.gameID.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            throw TwitchBroadcastSettingsError.invalidGameID(copy.gameID)
        }
        copy.gameName = gameName.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.language = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard copy.language.isEmpty || copy.language == "other"
            || (copy.language.count == 2 && copy.language.allSatisfy({ $0.isLetter })) else {
            throw TwitchBroadcastSettingsError.unsupportedLanguage(copy.language)
        }
        copy.tags = try Self.normalizedTags(tags)
        return copy
    }

    /// Тело PATCH /helix/channels: только заполненные поля.
    func patchBody() throws -> [String: Any] {
        let value = try validated()
        var body: [String: Any] = [:]
        if !value.title.isEmpty { body["title"] = value.title }
        if !value.gameID.isEmpty { body["game_id"] = value.gameID }
        if !value.language.isEmpty { body["broadcaster_language"] = value.language }
        if !value.tags.isEmpty { body["tags"] = value.tags }
        return body
    }

    static func normalizedTags(_ rawTags: [String]) throws -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for rawTag in rawTags {
            let tag = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
            if tag.isEmpty { continue }
            guard tag.count <= maxTagLength,
                  tag.allSatisfy({ $0.isLetter || $0.isNumber }) else {
                throw TwitchBroadcastSettingsError.invalidTag(tag)
            }
            if seen.insert(tag.lowercased()).inserted {
                result.append(tag)
            }
        }
        guard result.count <= maxTags else {
            throw TwitchBroadcastSettingsError.tooManyTags(limit: maxTags)
        }
        return result
    }

    static func parseTagsText(_ text: String) throws -> [String] {
        let parts = text
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0.isNewline })
            .map(String.init)
        return try normalizedTags(parts)
    }
}

enum TwitchBroadcastSettingsError: LocalizedError {
    case titleTooLong(limit: Int)
    case tooManyTags(limit: Int)
    case invalidTag(String)
    case unsupportedLanguage(String)
    case invalidGameID(String)

    var errorDescription: String? {
        switch self {
        case .titleTooLong(let limit):
            return "Название трансляции длиннее \(limit) символов."
        case .tooManyTags(let limit):
            return "У Twitch максимум \(limit) тегов."
        case .invalidTag(let tag):
            return "Тег «\(tag)»: до 25 символов, только буквы и цифры, без пробелов и специальных символов."
        case .unsupportedLanguage(let language):
            return "Неподдерживаемый код языка Twitch: «\(language)»."
        case .invalidGameID(let gameID):
            return "Некорректный ID категории Twitch: «\(gameID)»."
        }
    }
}

/// Метаданные назначения. Stream key здесь НЕ хранится — только в Keychain
/// (ключ: `id.uuidString`), см. KeychainService (F-04, 5.3).
struct StreamDestination: Identifiable, Equatable, Codable, Hashable {
    let id: UUID
    var name: String
    var platform: Platform
    /// Базовый URL без ключа, например rtmp://a.rtmp.youtube.com/live2
    var baseURLString: String
    var isEnabled: Bool
    /// Отправлять ли аудио на это назначение (F-09).
    var audioEnabled: Bool

    // MARK: Единый чат (F-14, расширено по запросу: все площадки в одну ленту)

    /// Включён ли чат этого назначения в едином чате.
    var chatEnabled: Bool
    /// Идентификатор чата: Twitch — логин канала; VK — ник/ссылка канала VK Видео Live.
    var chatChannel: String
    /// YouTube: liveChatId (обычно находится автоматически после OAuth, поле — ручной оверрайд).
    var youTubeLiveChatID: String
    /// Произвольный сервер (custom/Restream): URL JSON-эндпоинта чата для polling.
    var customChatURLString: String

    /// Настройки трансляции Twitch (название, категория, язык, теги) —
    /// используются только для назначений платформы .twitch.
    var twitchBroadcastSettings: TwitchBroadcastSettings

    init(id: UUID = UUID(), name: String, platform: Platform, baseURLString: String,
         isEnabled: Bool = true, audioEnabled: Bool = true,
         chatEnabled: Bool = true, chatChannel: String = "",
         youTubeLiveChatID: String = "", customChatURLString: String = "",
        twitchBroadcastSettings: TwitchBroadcastSettings = TwitchBroadcastSettings()) {
        self.id = id
        self.name = name
        self.platform = platform
        self.baseURLString = baseURLString
        self.isEnabled = isEnabled
        self.audioEnabled = audioEnabled
        self.chatEnabled = chatEnabled
        self.chatChannel = chatChannel
        self.youTubeLiveChatID = youTubeLiveChatID
        self.customChatURLString = customChatURLString
        self.twitchBroadcastSettings = twitchBroadcastSettings
    }

    /// Обратная совместимость: назначения, сохранённые до поля чата, декодируются с дефолтами.
    private enum CodingKeys: String, CodingKey {
        case id, name, platform, baseURLString, isEnabled, audioEnabled
        case chatEnabled, chatChannel, youTubeLiveChatID, customChatURLString
        case twitchBroadcastSettings
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        platform = try container.decode(Platform.self, forKey: .platform)
        baseURLString = try container.decode(String.self, forKey: .baseURLString)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        audioEnabled = try container.decodeIfPresent(Bool.self, forKey: .audioEnabled) ?? true
        chatEnabled = try container.decodeIfPresent(Bool.self, forKey: .chatEnabled) ?? true
        chatChannel = try container.decodeIfPresent(String.self, forKey: .chatChannel) ?? ""
        youTubeLiveChatID = try container.decodeIfPresent(String.self, forKey: .youTubeLiveChatID) ?? ""
        customChatURLString = try container.decodeIfPresent(String.self, forKey: .customChatURLString) ?? ""
        twitchBroadcastSettings = try container.decodeIfPresent(
            TwitchBroadcastSettings.self, forKey: .twitchBroadcastSettings) ?? TwitchBroadcastSettings()
    }

    /// Лимит одновременных эфиров (F-04).
    static let maxActiveDestinations = 3

    /// Полный publish-URL: base + "/" + streamKey.
    func publishURL(streamKey: String?) -> URL? {
        guard let streamKey else { return nil }
        return Self.buildPublishURL(base: baseURLString, streamKey: streamKey)
    }

    /// Склейка базового URL и ключа. Идемпотентна: если base уже заканчивается
    /// ключом, дубликат не добавляется.
    static func buildPublishURL(base: String, streamKey: String) -> URL? {
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = streamKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty, !key.isEmpty else { return nil }

        var string = trimmedBase
        while string.hasSuffix("/") { string.removeLast() }
        if string.hasSuffix("/" + key) {
            return URL(string: string)
        }
        return URL(string: string + "/" + key)
    }

    func validate(streamKey: String?) throws {
        let base = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: base), let scheme = url.scheme?.lowercased(), url.host != nil else {
            throw DestinationError.invalidURL
        }
        guard scheme == "rtmp" || scheme == "rtmps" else {
            throw DestinationError.unsupportedScheme(scheme)
        }
        guard let streamKey, !streamKey.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw DestinationError.missingStreamKey
        }
    }
}

// MARK: - Состояние одного назначения во время эфира (F-08, F-12)

enum DestinationRuntimeState: Equatable {
    case idle
    case connecting
    case publishing
    case reconnecting(attempt: Int)
    case paused
    case failed(message: String)
    case stopped

    var isPublishing: Bool { self == .publishing }

    var indicatorColorName: String {
        switch self {
        case .publishing: return "green"
        case .connecting, .reconnecting: return "yellow"
        case .failed: return "red"
        case .idle, .paused, .stopped: return "gray"
        }
    }

    var humanText: String {
        switch self {
        case .idle: return "Не подключено"
        case .connecting: return "Подключение…"
        case .publishing: return "В эфире"
        case .reconnecting(let attempt): return "Переподключение (попытка \(attempt))…"
        case .paused: return "Пауза"
        case .failed(let message): return "Ошибка: \(message)"
        case .stopped: return "Остановлено"
        }
    }
}
