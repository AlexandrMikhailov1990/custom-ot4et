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
            return "rtmp://iad.contribute.live-video.net/app"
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
        case .twitch: return "rtmp://iad.contribute.live-video.net/app"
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

/// Метаданные назначения. Stream key здесь НЕ хранится — только в Keychain
/// (ключ: `id.uuidString`), см. KeychainService (F-04, 5.3).
struct StreamDestination: Identifiable, Equatable, Codable {
    let id: UUID
    var name: String
    var platform: Platform
    /// Базовый URL без ключа, например rtmp://a.rtmp.youtube.com/live2
    var baseURLString: String
    var isEnabled: Bool
    /// Отправлять ли аудио на это назначение (F-09).
    var audioEnabled: Bool

    init(id: UUID = UUID(), name: String, platform: Platform, baseURLString: String,
         isEnabled: Bool = true, audioEnabled: Bool = true) {
        self.id = id
        self.name = name
        self.platform = platform
        self.baseURLString = baseURLString
        self.isEnabled = isEnabled
        self.audioEnabled = audioEnabled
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
