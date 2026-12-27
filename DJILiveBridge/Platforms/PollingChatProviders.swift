import Foundation

// MARK: - VK Видео Live: публичный чат канала (polling, без токена)
//
// Читается анонимно: GET https://api.live.vkvideo.ru/v1/blog/<slug>/public_video_stream/chat?limit=50
// Отправка сообщений публично не поддерживается (нужен токен из браузера) — провайдер read-only.

enum VKChatParser {
    /// Нормализует ник/ссылку канала в slug: live.vkvideo.ru/ник, vkvideo.ru/ник, @ник, просто ник.
    static func cleanChannel(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: value), let host = url.host {
            let hosts = ["live.vkvideo.ru", "vkvideo.ru", "vkplay.live", "m.vkvideo.ru", "www.vkvideo.ru"]
            if hosts.contains(host.lowercased()) {
                value = url.pathComponents.first(where: { $0 != "/" }) ?? ""
            }
        }
        value = value.split(separator: "?").first.map(String.init) ?? value
        value = value.split(separator: "#").first.map(String.init) ?? value
        value = value.split(separator: "/").first.map(String.init) ?? value
        if value.hasPrefix("@") { value.removeFirst() }
        let lowered = value.lowercased()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_.-")
        guard lowered.count >= 3, lowered.count <= 60,
              lowered.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return "" }
        return lowered
    }

    /// Текст одного кусочка content: VK прячет текст в JSON-строку ["привет","unstyled",[]].
    static func decodeContent(_ content: Any?) -> String {
        guard let string = content as? String else { return "" }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["),
           let data = trimmed.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [Any],
           let first = parsed.first as? String {
            return first
        }
        return string
    }

    /// Собирает текст сообщения из частей VK (text/smile/mention/link).
    static func text(fromParts parts: [Any]) -> String {
        var out = ""
        func addDelimited(_ s: String) {
            if !s.isEmpty { out += " " + s + " " }
        }
        for part in parts {
            guard let dict = part as? [String: Any] else { continue }
            switch dict["type"] as? String {
            case "smile":
                if let name = dict["name"] as? String {
                    addDelimited(":" + name.replacingOccurrences(of: " ", with: "") + ":")
                }
            case "mention":
                let name = (dict["displayName"] as? String) ?? (dict["nick"] as? String) ?? (dict["name"] as? String)
                if let name { addDelimited("@" + name) }
            case "link":
                let url = decodeContent(dict["content"])
                addDelimited(url.isEmpty ? (dict["url"] as? String ?? "") : url)
            default:
                out += decodeContent(dict["content"])
            }
        }
        var result = out.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        for punct in [",", ".", "!", "?", ";", ":", ")", "]"] {
            result = result.replacingOccurrences(of: " " + punct, with: punct)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Парсит ответ /chat: data идёт от новых к старым — разворачиваем в хронологию.
    static func parse(response: Any) -> [ParsedChatMessage] {
        guard let dict = response as? [String: Any],
              let list = dict["data"] as? [[String: Any]] else { return [] }
        var messages: [ParsedChatMessage] = []
        for item in list {
            if (item["isDeleted"] as? Bool) == true || (item["isPrivate"] as? Bool) == true { continue }
            let id: String
            if let raw = item["id"] as? String { id = raw }
            else if let raw = item["id"] as? Int { id = String(raw) }
            else if let raw = item["id"] as? Double { id = String(Int(raw)) }
            else { continue }
            let authorDict = item["author"] as? [String: Any] ?? [:]
            let author = (authorDict["nick"] as? String)
                ?? (authorDict["displayName"] as? String)
                ?? (authorDict["name"] as? String) ?? "зритель"
            let text = text(fromParts: item["data"] as? [Any] ?? [])
            guard !text.isEmpty else { continue }
            let created: Double = (item["createdAt"] as? Double)
                ?? (item["createdAt"] as? Int).map(Double.init)
                ?? (item["createdAt"] as? String).flatMap(Double.init)
                ?? 0
            messages.append(ParsedChatMessage(
                providerMessageID: id, author: author, text: text,
                date: created > 0 ? Date.fromEpoch(created) : Date(),
                kind: .normal, authorColorHex: nil))
        }
        return Array(messages.reversed())
    }
}

@MainActor
final class VKChatProvider: ChatProvider {
    let destinationID: UUID
    let platform: ChatPlatform = .vk
    let isReadOnly = true

    var onMessage: ((ChatMessage) -> Void)?
    var onStateChange: ((ChatProviderState) -> Void)?
    var onRemoveMessage: ((String) -> Void)?
    var onRemoveAllFromAuthor: ((String) -> Void)?

    private let slug: String
    private var seenIDs = Set<String>()
    private var firstFetchDone = false
    private var loopTask: Task<Void, Never>?
    private var stopped = false

    init(destinationID: UUID, channelRaw: String) {
        self.destinationID = destinationID
        self.slug = VKChatParser.cleanChannel(channelRaw)
    }

    func start() {
        guard !slug.isEmpty else {
            onStateChange?(.needsSetup(reason: "Укажите ник канала VK Видео Live в назначении"))
            return
        }
        stopped = false
        loopTask?.cancel()
        loopTask = Task { [weak self] in await self?.runLoop() }
    }

    func stop() {
        stopped = true
        loopTask?.cancel()
        loopTask = nil
        onStateChange?(.idle)
    }

    func send(text: String) async throws {
        throw ChatProviderError.readOnly(platform: "VK")
    }

    private func runLoop() async {
        onStateChange?(.connecting)
        var attempt = 0
        while !stopped, !Task.isCancelled {
            do {
                let parsed = try await fetchOnce()
                attempt = 0
                onStateChange?(.live)
                let backlog = !firstFetchDone
                firstFetchDone = true
                for message in parsed where !seenIDs.contains(message.providerMessageID) {
                    seenIDs.insert(message.providerMessageID)
                    onMessage?(ChatMessage(
                        platform: .vk, destinationID: destinationID,
                        providerMessageID: message.providerMessageID, author: message.author,
                        text: message.text, receivedAt: message.date, kind: message.kind,
                        authorColorHex: message.authorColorHex, isBacklog: backlog))
                }
                if seenIDs.count > 5000 { seenIDs = Set(parsed.map(\.providerMessageID)) }
                try await Task.sleep(nanoseconds: 2_500_000_000)
            } catch let error as PlatformService.PlatformError {
                if stopped || Task.isCancelled { break }
                if case .http(let status, _) = error, status == 404 || status == 400 {
                    onStateChange?(.needsSetup(reason: "Канал VK «\(slug)» не найден — проверьте ник в назначении"))
                    AppLogger.shared.log("VK-чат: канал не найден (\(slug))", category: "chat")
                    return
                }
                attempt += 1
                onStateChange?(.reconnecting(attempt: attempt))
                AppLogger.shared.log("VK-чат: ошибка polling — \(error.localizedDescription)", category: "chat")
                try? await Task.sleep(nanoseconds: UInt64(min(15, 3 + attempt * 2)) * 1_000_000_000)
            } catch {
                if stopped || Task.isCancelled { break }
                attempt += 1
                onStateChange?(.reconnecting(attempt: attempt))
                try? await Task.sleep(nanoseconds: UInt64(min(15, 3 + attempt * 2)) * 1_000_000_000)
            }
        }
    }

    private func fetchOnce() async throws -> [ParsedChatMessage] {
        let url = URL(string: "https://api.live.vkvideo.ru/v1/blog/\(slug)/public_video_stream/chat?limit=50")!
        let headers = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            "Origin": "https://live.vkvideo.ru",
            "Referer": "https://live.vkvideo.ru/",
        ]
        let value = try await PlatformService.fetchJSONValue(url: url, headers: headers, platform: "VK Видео Live")
        return VKChatParser.parse(response: value)
    }
}

// MARK: - YouTube Live Chat: официальный API (polling по nextPageToken)

enum YouTubeChatParser {
    struct Page {
        var messages: [ParsedChatMessage] = []
        var nextPageToken: String?
        var pollingIntervalMillis = 5000
        var ended = false
    }

    static func parse(response: [String: Any]) -> Page {
        var page = Page()
        page.nextPageToken = response["nextPageToken"] as? String
        page.pollingIntervalMillis = (response["pollingIntervalMillis"] as? Int) ?? 5000
        page.ended = response["offlineAt"] != nil
        guard let items = response["items"] as? [[String: Any]] else { return page }

        for item in items {
            guard let snippet = item["snippet"] as? [String: Any],
                  let type = snippet["type"] as? String else { continue }
            let authorDetails = item["authorDetails"] as? [String: Any] ?? [:]
            let author = (authorDetails["displayName"] as? String) ?? "зритель"
            var text = (snippet["displayMessage"] as? String) ?? ""
            var kind: ChatMessageKind = .normal

            switch type {
            case "textMessageEvent":
                break
            case "superChatEvent", "superStickerEvent":
                kind = .donation
                if let details = snippet["superChatDetails"] as? [String: Any],
                   let micros = (details["amountMicros"] as? Int) ?? Int(details["amountMicros"] as? String ?? ""),
                   let currency = details["currency"] as? String {
                    let amount = Double(micros) / 1_000_000
                    text = "\(amount.formatted(.number.precision(.fractionLength(0...2)))) \(currency): \(text)"
                }
            case "newSponsorEvent", "memberMilestoneChatEvent", "giftMembershipReceivedEvent", "membershipGiftingEvent":
                kind = .system
                if text.isEmpty { text = "новый спонсор канала" }
            default:
                continue // tombstone, userBannedEvent, pollEvent и прочее молча пропускаем
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let id = (item["id"] as? String) ?? "\(author)-\(trimmed.hashValue)"
            page.messages.append(ParsedChatMessage(
                providerMessageID: id, author: author, text: trimmed,
                date: parseDate(snippet["publishedAt"] as? String),
                kind: kind, authorColorHex: nil))
        }
        return page
    }

    static func parseDate(_ raw: String?) -> Date {
        guard let raw else { return Date() }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw) ?? Date()
    }
}

@MainActor
final class YouTubeChatProvider: ChatProvider {
    let destinationID: UUID
    let platform: ChatPlatform = .youtube
    var isReadOnly: Bool { currentToken == nil }

    var onMessage: ((ChatMessage) -> Void)?
    var onStateChange: ((ChatProviderState) -> Void)?
    var onRemoveMessage: ((String) -> Void)?
    var onRemoveAllFromAuthor: ((String) -> Void)?

    private var manualLiveChatID: String
    /// Возвращает access token; аргумент — запросить принудительное обновление (401).
    private let tokenProvider: (Bool) async -> String?

    private var currentToken: String?
    private var currentLiveChatID: String?
    private var loopTask: Task<Void, Never>?
    private var stopped = false

    init(destinationID: UUID, liveChatID: String, tokenProvider: @escaping (Bool) async -> String?) {
        self.destinationID = destinationID
        self.manualLiveChatID = liveChatID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.tokenProvider = tokenProvider
    }

    func start() {
        stopped = false
        loopTask?.cancel()
        loopTask = Task { [weak self] in await self?.runLoop() }
    }

    func stop() {
        stopped = true
        loopTask?.cancel()
        loopTask = nil
        onStateChange?(.idle)
    }

    func send(text: String) async throws {
        guard let token = currentToken else { throw ChatProviderError.needsAuthorization(platform: "YouTube") }
        guard let liveChatID = currentLiveChatID ?? (manualLiveChatID.isEmpty ? nil : manualLiveChatID) else {
            throw ChatProviderError.notConnected(platform: "YouTube")
        }
        let clean = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        guard !clean.isEmpty else { return }
        let url = URL(string: "https://www.googleapis.com/youtube/v3/liveChat/messages?part=snippet")!
        let body: [String: Any] = [
            "snippet": [
                "liveChatId": liveChatID,
                "type": "textMessageEvent",
                "textMessageDetails": ["messageText": clean],
            ],
        ]
        _ = try await PlatformService.postJSONValue(
            url: url,
            headers: ["Authorization": "Bearer \(token)"],
            bodyObject: body,
            platform: "YouTube")
    }

    // MARK: Цикл

    private func runLoop() async {
        onStateChange?(.connecting)
        guard var token = await tokenProvider(false) else {
            onStateChange?(.needsSetup(reason: "Войдите через YouTube (OAuth) в настройках назначения"))
            return
        }
        currentToken = token

        while !stopped, !Task.isCancelled {
            // 1) Определяем liveChatId активного эфира, если не задан вручную.
            if currentLiveChatID == nil {
                if !manualLiveChatID.isEmpty {
                    currentLiveChatID = manualLiveChatID
                } else {
                    do {
                        if let chatID = try await PlatformService.fetchYouTubeLiveChatID(accessToken: token) {
                            currentLiveChatID = chatID
                        } else {
                            onStateChange?(.needsSetup(reason: "Нет активного эфира YouTube — ждём начала трансляции"))
                            try? await Task.sleep(nanoseconds: 20_000_000_000)
                            continue
                        }
                    } catch PlatformService.PlatformError.http(let status, _) where status == 401 {
                        guard let refreshed = await tokenProvider(true) else {
                            onStateChange?(.needsSetup(reason: "Токен YouTube истёк — авторизуйтесь заново"))
                            return
                        }
                        token = refreshed
                        currentToken = refreshed
                        continue
                    } catch {
                        onStateChange?(.reconnecting(attempt: 1))
                        AppLogger.shared.log("YouTube-чат: не удалось получить liveChatId — \(error.localizedDescription)", category: "chat")
                        try? await Task.sleep(nanoseconds: 15_000_000_000)
                        continue
                    }
                }
            }
            guard let liveChatID = currentLiveChatID else { continue }

            // 2) Polling сообщений.
            var pageToken: String?
            var firstPage = true
            var keepPolling = true
            while keepPolling, !stopped, !Task.isCancelled {
                do {
                    var components = URLComponents(string: "https://www.googleapis.com/youtube/v3/liveChat/messages")!
                    var query = [
                        URLQueryItem(name: "part", value: "snippet,authorDetails"),
                        URLQueryItem(name: "liveChatId", value: liveChatID),
                        URLQueryItem(name: "maxResults", value: "500"),
                    ]
                    if let pageToken { query.append(URLQueryItem(name: "pageToken", value: pageToken)) }
                    components.queryItems = query
                    let value = try await PlatformService.fetchJSONValue(
                        url: components.url!,
                        headers: ["Authorization": "Bearer \(token)"],
                        platform: "YouTube")
                    guard let dict = value as? [String: Any] else {
                        onStateChange?(.failed(reason: "Неожиданный ответ YouTube"))
                        return
                    }
                    let page = YouTubeChatParser.parse(response: dict)
                    onStateChange?(.live)
                    for message in page.messages {
                        onMessage?(ChatMessage(
                            platform: .youtube, destinationID: destinationID,
                            providerMessageID: message.providerMessageID, author: message.author,
                            text: message.text, receivedAt: message.date, kind: message.kind,
                            authorColorHex: nil, isBacklog: firstPage))
                    }
                    firstPage = false
                    pageToken = page.nextPageToken
                    if page.ended {
                        onStateChange?(.needsSetup(reason: "Трансляция YouTube завершена"))
                        keepPolling = false
                        currentLiveChatID = nil
                    } else {
                        let interval = max(1500, min(30_000, page.pollingIntervalMillis))
                        try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000)
                    }
                } catch PlatformService.PlatformError.http(let status, _) where status == 401 {
                    if let refreshed = await tokenProvider(true) {
                        token = refreshed
                        currentToken = refreshed
                        AppLogger.shared.log("YouTube-чат: токен обновлён после 401", category: "chat")
                    } else {
                        onStateChange?(.needsSetup(reason: "Токен YouTube истёк — авторизуйтесь заново"))
                        return
                    }
                } catch {
                    onStateChange?(.reconnecting(attempt: 1))
                    AppLogger.shared.log("YouTube-чат: ошибка polling — \(error.localizedDescription)", category: "chat")
                    keepPolling = false
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                }
            }
        }
    }
}

// MARK: - Произвольный JSON-чат (Restream-подобные агрегаторы и свои серверы)

enum CustomChatParser {
    static func parse(response: Any) -> [ParsedChatMessage] {
        let array: [[String: Any]]
        if let dict = response as? [String: Any] {
            if let messages = dict["messages"] as? [[String: Any]] { array = messages }
            else if let data = dict["data"] as? [[String: Any]] { array = data }
            else if let items = dict["items"] as? [[String: Any]] { array = items }
            else { return [] }
        } else if let messages = response as? [[String: Any]] {
            array = messages
        } else {
            return []
        }

        return array.compactMap { item in
            let text = (item["text"] as? String) ?? (item["message"] as? String)
                ?? (item["content"] as? String) ?? (item["body"] as? String) ?? ""
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let author = (item["author"] as? String) ?? (item["authorName"] as? String)
                ?? (item["user"] as? String) ?? (item["nick"] as? String) ?? "зритель"
            let id = (item["id"] as? String) ?? (item["messageId"] as? String)
                ?? "\(author)-\(trimmed.hashValue)"
            return ParsedChatMessage(
                providerMessageID: id, author: author, text: trimmed,
                date: parseDate(item), kind: .normal, authorColorHex: nil)
        }
    }

    private static func parseDate(_ item: [String: Any]) -> Date {
        if let number = item["ts"] as? Double { return Date.fromEpoch(number) }
        if let number = item["timestamp"] as? Double { return Date.fromEpoch(number) }
        if let number = item["createdAt"] as? Double { return Date.fromEpoch(number) }
        if let string = item["createdAt"] as? String { return YouTubeChatParser.parseDate(string) }
        return Date()
    }
}

@MainActor
final class CustomChatProvider: ChatProvider {
    let destinationID: UUID
    let platform: ChatPlatform = .custom
    let isReadOnly = true

    var onMessage: ((ChatMessage) -> Void)?
    var onStateChange: ((ChatProviderState) -> Void)?
    var onRemoveMessage: ((String) -> Void)?
    var onRemoveAllFromAuthor: ((String) -> Void)?

    private let urlString: String
    private var seenIDs = Set<String>()
    private var firstFetchDone = false
    private var loopTask: Task<Void, Never>?
    private var stopped = false

    init(destinationID: UUID, urlString: String) {
        self.destinationID = destinationID
        self.urlString = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func start() {
        guard let url = URL(string: urlString), url.scheme == "https" || url.scheme == "http" else {
            onStateChange?(.needsSetup(reason: "Укажите URL JSON-чата (http/https) в назначении"))
            return
        }
        stopped = false
        loopTask?.cancel()
        loopTask = Task { [weak self] in await self?.runLoop(url: url) }
    }

    func stop() {
        stopped = true
        loopTask?.cancel()
        loopTask = nil
        onStateChange?(.idle)
    }

    func send(text: String) async throws {
        throw ChatProviderError.readOnly(platform: "Чат")
    }

    private func runLoop(url: URL) async {
        onStateChange?(.connecting)
        var attempt = 0
        while !stopped, !Task.isCancelled {
            do {
                let value = try await PlatformService.fetchJSONValue(url: url, platform: "Чат")
                let parsed = CustomChatParser.parse(response: value)
                attempt = 0
                onStateChange?(.live)
                let backlog = !firstFetchDone
                firstFetchDone = true
                for message in parsed where !seenIDs.contains(message.providerMessageID) {
                    seenIDs.insert(message.providerMessageID)
                    onMessage?(ChatMessage(
                        platform: .custom, destinationID: destinationID,
                        providerMessageID: message.providerMessageID, author: message.author,
                        text: message.text, receivedAt: message.date, kind: message.kind,
                        authorColorHex: nil, isBacklog: backlog))
                }
                if seenIDs.count > 5000 { seenIDs = Set(parsed.map(\.providerMessageID)) }
                try await Task.sleep(nanoseconds: 3_000_000_000)
            } catch {
                if stopped || Task.isCancelled { break }
                attempt += 1
                onStateChange?(.reconnecting(attempt: attempt))
                AppLogger.shared.log("Custom-чат: ошибка polling — \(error.localizedDescription)", category: "chat")
                try? await Task.sleep(nanoseconds: UInt64(min(15, 3 + attempt * 2)) * 1_000_000_000)
            }
        }
    }
}

// MARK: - Демо-провайдер (проверка ленты и озвучки без настоящих площадок)

@MainActor
final class DemoChatProvider: ChatProvider {
    let destinationID: UUID
    let platform: ChatPlatform = .demo
    let isReadOnly = true

    var onMessage: ((ChatMessage) -> Void)?
    var onStateChange: ((ChatProviderState) -> Void)?
    var onRemoveMessage: ((String) -> Void)?
    var onRemoveAllFromAuthor: ((String) -> Void)?

    private var loopTask: Task<Void, Never>?
    private var stopped = false
    private var counter = 0

    private static let authors = ["Алексей_стример", "maria_draws", "kot_barsik", "ДмитрийК", "streamfox", "Ольга В.", "no_sky", "PixelCat", "Гость_2077"]
    private static let texts = [
        "Привет из чата! Отличный эфир",
        "Качество картинки просто супер",
        "Слушаю фоном, привет из Казани",
        "А что там за камера? Расскажи",
        "Лайк за стрим, продолжай в том же духе",
        "Звук отличный, тебя хорошо слышно",
        "Привет! Первый раз на эфире, всем привет",
        "Смотрю с телефона, всё чётко",
        "Откуда стрим сегодня? Красивые места",
        "!команда — это тест команды, озвучка должна пропустить",
    ]

    init(destinationID: UUID) {
        self.destinationID = destinationID
    }

    func start() {
        stopped = false
        loopTask?.cancel()
        loopTask = Task { [weak self] in await self?.runLoop() }
    }

    func stop() {
        stopped = true
        loopTask?.cancel()
        loopTask = nil
        onStateChange?(.idle)
    }

    func send(text: String) async throws {
        throw ChatProviderError.readOnly(platform: "Демо")
    }

    /// Одно синтетическое сообщение (для кнопки «Тестовое сообщение»).
    func emitOne() {
        counter += 1
        let isDonation = counter % 8 == 0
        let author = Self.authors.randomElement() ?? "зритель"
        let text = isDonation
            ? "Донат 100 ₽: спасибо за стрим, продолжай!"
            : (Self.texts.randomElement() ?? "Привет!")
        onMessage?(ChatMessage(
            platform: .demo, destinationID: destinationID,
            providerMessageID: "demo-\(counter)-\(Int(Date().timeIntervalSince1970))",
            author: author, text: text, receivedAt: Date(),
            kind: isDonation ? .donation : .normal, authorColorHex: nil))
    }

    private func runLoop() async {
        onStateChange?(.live)
        while !stopped, !Task.isCancelled {
            emitOne()
            let delay = Double.random(in: 3...7)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }
}
