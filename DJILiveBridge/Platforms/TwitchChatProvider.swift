import Foundation

// MARK: - Парсер строк Twitch IRC (чистая логика, покрыта юнит-тестами)
//
// Twitch-чат — IRC поверх WebSocket wss://irc-ws.chat.twitch.tv:443.
// Чтение возможно анонимно (NICK justinfanNNNNN + PASS SCHMOOPIIE):
// токен нужен только для отправки сообщений от своего имени.

enum TwitchIRCParser {
    enum Event: Equatable {
        case ping
        case reconnect
        case joined(channel: String)
        case privmsg(ParsedChatMessage)
        case userNotice(ParsedChatMessage)
        case clearMessage(id: String)
        case clearChat(login: String)
        case ignore
    }

    static func parse(line: String) -> Event {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .ignore }

        var rest = trimmed
        var tags: [String: String] = [:]

        if rest.hasPrefix("@") {
            guard let space = rest.firstIndex(of: " ") else { return .ignore }
            let tagString = String(rest.dropFirst().prefix(upTo: space))
            for pair in tagString.split(separator: ";") {
                let parts = pair.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    tags[String(parts[0])] = unescape(String(parts[1]))
                } else if parts.count == 1 {
                    tags[String(parts[0])] = ""
                }
            }
            rest = String(rest[rest.index(after: space)...])
        }

        var prefix: String?
        if rest.hasPrefix(":") {
            guard let space = rest.firstIndex(of: " ") else { return .ignore }
            prefix = String(rest.dropFirst().prefix(upTo: space))
            rest = String(rest[rest.index(after: space)...])
        }

        let senderLogin = prefix.flatMap { $0.split(separator: "!").first.map(String.init) }
        let commandEnd = rest.firstIndex(of: " ") ?? rest.endIndex
        let command = String(rest[..<commandEnd])
        let params = String(rest[commandEnd...]).trimmingCharacters(in: .whitespaces)

        // Хвост после " :" — собственно текст сообщения.
        let trailing: String? = {
            guard let range = params.range(of: " :") else { return nil }
            return String(params[range.upperBound...])
        }()

        switch command {
        case "PING":
            return .ping
        case "RECONNECT":
            return .reconnect
        case "JOIN":
            let channel = params.trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            return .joined(channel: channel)
        case "CLEARMSG":
            if let id = tags["id"] { return .clearMessage(id: id) }
            return .ignore
        case "CLEARCHAT":
            // У CLEARCHAT префикс — tmi.twitch.tv, а очищаемый логин приходит хвостом строки.
            let target = (trailing ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let login = target.isEmpty ? (senderLogin ?? "") : target
            return login.isEmpty ? .ignore : .clearChat(login: login)
        case "PRIVMSG":
            let text = trailing ?? ""
            guard !text.isEmpty else { return .ignore }
            let author = tags["display-name"] ?? senderLogin ?? "зритель"
            let id = tags["id"] ?? "\(command)-\(senderLogin ?? author)-\(text.hashValue)"
            return .privmsg(ParsedChatMessage(
                providerMessageID: id,
                author: author,
                text: text,
                date: messageDate(tags: tags),
                kind: .normal,
                authorColorHex: tags["color"]))
        case "USERNOTICE":
            return userNotice(tags: tags, senderLogin: senderLogin)
        default:
            return .ignore
        }
    }

    private static func userNotice(tags: [String: String], senderLogin: String?) -> Event {
        let msgID = tags["msg-id"] ?? ""
        let displayName = tags["display-name"] ?? senderLogin ?? "зритель"
        let baseID = tags["id"] ?? "notice-\(msgID)-\(displayName)"
        let date = messageDate(tags: tags)

        func event(_ text: String, kind: ChatMessageKind = .system) -> Event {
            .userNotice(ParsedChatMessage(
                providerMessageID: baseID, author: displayName, text: text,
                date: date, kind: kind, authorColorHex: tags["color"]))
        }

        switch msgID {
        case "raid":
            let viewers = tags["msg-param-viewerCount"] ?? "?"
            return event("рейд — \(viewers) зрителей")
        case "sub", "resub":
            let months = tags["msg-param-cumulativeMonths"]
            if let months, months != "1" {
                return event("подписка — \(months) мес.")
            }
            return event("новая подписка")
        case "subgift":
            let count = tags["msg-param-massGiftCount"] ?? "1"
            let recipient = tags["msg-param-recipient-displayName"] ?? tags["msg-param-recipient-userName"] ?? ""
            return event(recipient.isEmpty ? "подарочная подписка ×\(count)" : "подарочная подписка для \(recipient) ×\(count)")
        case "giftpaidupgrade":
            return event("продление подарочной подписки")
        default:
            return .ignore
        }
    }

    private static func messageDate(tags: [String: String]) -> Date {
        if let raw = tags["tmi-sent-ts"], let ms = Double(raw) {
            return Date(timeIntervalSince1970: ms / 1000)
        }
        return Date()
    }

    /// IRCv3-escape: \s пробел, \n перевод строки, \r, \\, \: двоеточие.
    static func unescape(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        var iterator = value.makeIterator()
        while let char = iterator.next() {
            if char == "\\", let next = iterator.next() {
                switch next {
                case "s": result.append(" ")
                case "n": result.append("\n")
                case "r": result.append("\r")
                case ":": result.append(":")
                case "\\": result.append("\\")
                default: result.append(next)
                }
            } else {
                result.append(char)
            }
        }
        return result
    }
}

// MARK: - Провайдер Twitch-чата (IRC WebSocket)

@MainActor
final class TwitchChatProvider: ChatProvider {
    let destinationID: UUID
    let platform: ChatPlatform = .twitch
    private(set) var isReadOnly = true

    var onMessage: ((ChatMessage) -> Void)?
    var onStateChange: ((ChatProviderState) -> Void)?
    var onRemoveMessage: ((String) -> Void)?
    var onRemoveAllFromAuthor: ((String) -> Void)?

    /// Канал (логин) в нижнем регистре, без «#».
    private let channel: String
    /// Если есть — отправка от своего имени (OAuth token + nick = канал).
    private let tokenProvider: () async -> String?

    private var socketTask: URLSessionWebSocketTask?
    private var loopTask: Task<Void, Never>?
    private var stopped = false
    private var backoff = BackoffPolicy(maxAttempts: 0, maxDelay: 15)

    init(destinationID: UUID, channel: String, tokenProvider: @escaping () async -> String?) {
        self.destinationID = destinationID
        self.channel = channel.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            .lowercased()
        self.tokenProvider = tokenProvider
    }

    func start() {
        guard !channel.isEmpty else {
            onStateChange?(.needsSetup(reason: "Укажите логин канала Twitch в назначении"))
            return
        }
        stopped = false
        loopTask?.cancel()
        loopTask = Task { [weak self] in await self?.runLoop() }
        AppLogger.shared.log("Twitch-чат: подключение к #\(channel)", category: "chat")
    }

    func stop() {
        stopped = true
        loopTask?.cancel()
        loopTask = nil
        socketTask?.cancel(with: .normalClosure, reason: nil)
        socketTask = nil
        onStateChange?(.idle)
    }

    func send(text: String) async throws {
        guard !isReadOnly else { throw ChatProviderError.needsAuthorization(platform: "Twitch") }
        guard let socketTask else { throw ChatProviderError.notConnected(platform: "Twitch") }
        let clean = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        try await socketTask.send(.string("PRIVMSG #\(channel) :\(clean)"))
    }

    // MARK: Цикл подключения

    private func runLoop() async {
        var attempt = 0
        while !stopped, !Task.isCancelled {
            attempt += 1
            onStateChange?(attempt == 1 ? .connecting : .reconnecting(attempt: attempt - 1))
            do {
                try await connectOnce()
                // Нормальное завершение connectOnce означает RECONNECT/закрытие сервера.
                if stopped || Task.isCancelled { break }
            } catch {
                if stopped || Task.isCancelled { break }
                AppLogger.shared.log("Twitch-чат оборвался: \(error.localizedDescription)", category: "chat")
            }
            socketTask?.cancel(with: .goingAway, reason: nil)
            socketTask = nil
            isReadOnly = true

            let delay = backoff.delay(forAttempt: attempt)
            onStateChange?(.reconnecting(attempt: attempt))
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    private func connectOnce() async throws {
        let token = await tokenProvider()
        isReadOnly = token == nil

        let url = URL(string: "wss://irc-ws.chat.twitch.tv:443")!
        let task = URLSession.shared.webSocketTask(with: url)
        socketTask = task
        task.resume()

        let nick = token != nil ? channel : "justinfan\(Int.random(in: 10000...99999))"
        let pass = token.map { "oauth:\($0)" } ?? "SCHMOOPIIE"
        try await task.send(.string("CAP REQ :twitch.tv/tags twitch.tv/commands"))
        try await task.send(.string("PASS \(pass)"))
        try await task.send(.string("NICK \(nick)"))
        try await task.send(.string("JOIN #\(channel)"))

        while !stopped, !Task.isCancelled {
            let message = try await task.receive()
            let text: String
            switch message {
            case .string(let string): text = string
            case .data(let data): text = String(data: data, encoding: .utf8) ?? ""
            @unknown default: continue
            }
            for line in text.components(separatedBy: "\r\n") where !line.isEmpty {
                try await handle(line: line, socket: task)
                if stopped || Task.isCancelled { return }
            }
        }
    }

    private func handle(line: String, socket: URLSessionWebSocketTask) async throws {
        switch TwitchIRCParser.parse(line: line) {
        case .ping:
            try await socket.send(.string("PONG :tmi.twitch.tv"))
        case .reconnect:
            socket.cancel(with: .normalClosure, reason: nil)
        case .joined:
            onStateChange?(.live)
            AppLogger.shared.log("Twitch-чат подключён (#\(channel))", category: "chat")
        case .privmsg(let parsed), .userNotice(let parsed):
            onMessage?(ChatMessage(
                platform: .twitch, destinationID: destinationID,
                providerMessageID: parsed.providerMessageID, author: parsed.author,
                text: parsed.text, receivedAt: parsed.date, kind: parsed.kind,
                authorColorHex: parsed.authorColorHex))
        case .clearMessage(let id):
            onRemoveMessage?(id)
        case .clearChat(let login):
            onRemoveAllFromAuthor?(login)
        case .ignore:
            break
        }
    }
}
