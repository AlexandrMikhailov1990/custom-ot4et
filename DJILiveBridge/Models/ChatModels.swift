import Foundation

// MARK: - Единый чат всех площадок (F-14)
// Twitch (IRC WebSocket) + YouTube Live Chat (API polling) + VK Видео Live
// (публичный polling api.live.vkvideo.ru) + произвольный JSON-эндпоинт
// сливаются в одну ленту UnifiedChatCenter; новые сообщения при включённой
// озвучке произносятся ChatSpeechAnnouncer.

/// Площадка сообщения в едином чате. Отдельный enum (не Platform):
/// сюда добавляется .demo, а выбор платформы назначения не меняется.
enum ChatPlatform: String, CaseIterable, Identifiable, Hashable {
    case twitch
    case youtube
    case vk
    case custom
    case demo

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .twitch: return "Twitch"
        case .youtube: return "YouTube"
        case .vk: return "VK"
        case .custom: return "Чат"
        case .demo: return "Демо"
        }
    }

    /// Цвет бейджа площадки в ленте.
    var badgeColorHex: String {
        switch self {
        case .twitch: return "#9146FF"
        case .youtube: return "#FF0000"
        case .vk: return "#0077FF"
        case .custom: return "#6B7280"
        case .demo: return "#F59E0B"
        }
    }

    init(platform: Platform) {
        switch platform {
        case .twitch: self = .twitch
        case .youtube: self = .youtube
        case .vk: self = .vk
        case .custom: self = .custom
        }
    }
}

enum ChatMessageKind: Equatable {
    case normal
    case donation // SuperChat YouTube и т.п. — озвучивается в приоритетном порядке
    case system // рейды, новые спонсоры, события платформы
}

/// Одно сообщение единого чата.
struct ChatMessage: Identifiable, Equatable {
    /// Уникальный id в ленте: "<platform>:<providerMessageID>".
    let id: String
    let platform: ChatPlatform
    /// Назначение-источник (nil для демо).
    let destinationID: UUID?
    /// Сырой id провайдера (для дедупликации и удаления по CLEARMSG).
    let providerMessageID: String
    let author: String
    let text: String
    let receivedAt: Date
    let kind: ChatMessageKind
    /// Цвет ника, если площадка отдаёт (Twitch color tag, #RRGGBB).
    let authorColorHex: String?
    /// Сообщение из начального батча при подключении: в ленте показывается,
    /// но голосом не озвучивается (иначе TTS зачитает всю историю).
    var isBacklog: Bool

    init(platform: ChatPlatform, destinationID: UUID?, providerMessageID: String,
         author: String, text: String, receivedAt: Date,
         kind: ChatMessageKind = .normal, authorColorHex: String? = nil,
         isBacklog: Bool = false) {
        self.id = "\(platform.rawValue):\(providerMessageID)"
        self.platform = platform
        self.destinationID = destinationID
        self.providerMessageID = providerMessageID
        self.author = author
        self.text = text
        self.receivedAt = receivedAt
        self.kind = kind
        self.authorColorHex = authorColorHex
        self.isBacklog = isBacklog
    }
}

/// Черновик сообщения от парсера провайдера (до присвоения площадки/назначения).
struct ParsedChatMessage: Equatable {
    let providerMessageID: String
    let author: String
    let text: String
    let date: Date
    let kind: ChatMessageKind
    let authorColorHex: String?
}

/// Статус подключения одного провайдера чата.
enum ChatProviderState: Equatable {
    case idle
    case connecting
    case live
    case reconnecting(attempt: Int)
    /// Не настроено: нет канала/токена/URL — пользователь может исправить в назначении.
    case needsSetup(reason: String)
    case failed(reason: String)

    var isLive: Bool { self == .live }

    var dotColorName: String {
        switch self {
        case .live: return "green"
        case .connecting, .reconnecting: return "yellow"
        case .failed: return "red"
        case .needsSetup: return "orange"
        case .idle: return "gray"
        }
    }

    var humanText: String {
        switch self {
        case .idle: return "Выключен"
        case .connecting: return "Подключение…"
        case .live: return "Чат подключён"
        case .reconnecting(let attempt): return "Переподключение (\(attempt))…"
        case .needsSetup(let reason): return reason
        case .failed(let reason): return "Ошибка: \(reason)"
        }
    }
}

// MARK: - Настройки чата и озвучки (хранятся в UserDefaults, не секреты)

struct ChatSettings: Codable, Equatable {
    /// Главная опция: озвучивать входящие сообщения голосом (вкл/выкл).
    var voiceEnabled: Bool = true
    /// Произносить имя автора перед сообщением («Имя: текст»).
    var announceAuthor: Bool = true
    /// Скорость речи AVSpeechUtterance (0...1).
    var voiceRate: Double = 0.52
    /// Язык голоса: ru-RU по умолчанию, пустая строка = авто по первому сообщению.
    var voiceLanguageCode: String = "ru-RU"
    /// auto / feminine / masculine (AVSpeechSynthesisVoiceGender).
    var voiceGenderRaw: String = "auto"
    /// Пропускать бот-команды вида «!команда» в озвучке.
    var skipCommands: Bool = true
    /// Озвучивать только пока идёт эфир (до старта чат может обновляться молча).
    var onlyWhileLive: Bool = true
    /// Показывать последние сообщения поверх превью на экране эфира.
    var showOverlay: Bool = true
    /// Демо-генератор сообщений для проверки озвучки перед настоящим эфиром.
    var demoEnabled: Bool = false

    static let defaultsKey = "chat.settings.v1"

    static func load() -> ChatSettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(ChatSettings.self, from: data) else {
            return ChatSettings()
        }
        return decoded
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.defaultsKey)
    }
}

// MARK: - Подготовка текста для озвучки (чистая логика, покрыта тестами)

enum ChatSpeechText {
    /// Собирает произносимую строку; nil — сообщение озвучивать не нужно
    /// (пустое после очистки или бот-команда при skipCommands).
    static func make(author: String, text: String, announceAuthor: Bool,
                     skipCommands: Bool, maxLength: Int = 280) -> String? {
        var cleaned = clean(text: text, maxLength: maxLength)
        guard !cleaned.isEmpty else { return nil }
        if skipCommands, cleaned.hasPrefix("!") { return nil }
        if announceAuthor {
            let cleanAuthor = cleanAuthor(author)
            if !cleanAuthor.isEmpty {
                cleaned = "\(cleanAuthor): \(cleaned)"
            }
        }
        return cleaned
    }

    static func clean(text: String, maxLength: Int = 280) -> String {
        var result = text
        // Ссылки TTS читает по буквам — заменяем словом «ссылка».
        result = replacingURLs(in: result)
        // Управляющие символы и лишние пробелы.
        result = result.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            .map { Character($0) }.reduce(into: "") { $0.append($1) }
        result = result.split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if result.count > maxLength {
            result = String(result.prefix(maxLength)) + "…"
        }
        return result
    }

    static func cleanAuthor(_ author: String) -> String {
        author.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@#"))
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func replacingURLs(in text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "https?://\\S+|www\\.\\S+", options: []) else {
            return text
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "ссылка")
    }
}

// MARK: - Протокол провайдера единого чата

/// Один провайдер = чат одного назначения на одной площадке.
/// Реализации: TwitchChatProvider (IRC WebSocket), YouTubeChatProvider (API polling),
/// VKChatProvider (публичный polling), CustomChatProvider (JSON polling), DemoChatProvider.
@MainActor
protocol ChatProvider: AnyObject {
    var destinationID: UUID { get }
    var platform: ChatPlatform { get }
    /// Только чтение (VK/custom/демо): отправка из единого чата недоступна.
    var isReadOnly: Bool { get }
    var onMessage: ((ChatMessage) -> Void)? { get set }
    var onStateChange: ((ChatProviderState) -> Void)? { get set }
    /// Площадка попросила убрать сообщение (Twitch CLEARMSG).
    var onRemoveMessage: ((String) -> Void)? { get set }
    /// Площадка попросила убрать все сообщения автора (Twitch CLEARCHAT).
    var onRemoveAllFromAuthor: ((String) -> Void)? { get set }

    func start()
    func stop()
    func send(text: String) async throws
}

enum ChatProviderError: LocalizedError {
    case readOnly(platform: String)
    case notConnected(platform: String)
    case needsAuthorization(platform: String)

    var errorDescription: String? {
        switch self {
        case .readOnly(let platform): return "\(platform): чат только для чтения"
        case .notConnected(let platform): return "\(platform): чат не подключён"
        case .needsAuthorization(let platform): return "\(platform): нужна авторизация (OAuth в настройках назначения)"
        }
    }
}

// MARK: - Дата из timestamp'ов площадок (секунды или миллисекунды)

extension Date {
    static func fromEpoch(_ value: Double) -> Date {
        // VK отдаёт секунды, некоторые источники — миллисекунды (>1e11).
        let seconds = value > 100_000_000_000 ? value / 1000 : value
        return Date(timeIntervalSince1970: seconds)
    }
}
