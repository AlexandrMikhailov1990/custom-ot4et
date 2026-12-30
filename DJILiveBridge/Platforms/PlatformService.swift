import Foundation
import Network

/// Интеграции платформ (F-04, F-05): построение OAuth URL, получение stream key
/// через API Twitch/YouTube, проверка доступности RTMP-сервера.
///
/// Важная оговорка по OAuth: обмен `code` на токен требует client secret.
/// Секрет НЕ должен жить в приложении — для продакшена обмен делается на вашем
/// бэкенде. Здесь обмен реализован «напрямую» только для PoC/MVP и только если
/// секрет задан в Info.plist (TWITCH_CLIENT_SECRET / GOOGLE_CLIENT_SECRET);
/// без секрета функция бросает `missingClientSecret` с понятной подсказкой.
enum PlatformService {
    enum PlatformError: LocalizedError {
        case missingClientID(platform: String)
        case missingClientSecret(platform: String)
        case http(status: Int, platform: String)
        case malformedResponse(platform: String)
        case missingCode
        case notAuthorized(platform: String)
        case missingBroadcastPermission
        case nothingToUpdate
        case apiMessage(platform: String, message: String)

        var errorDescription: String? {
            switch self {
            case .missingClientID(let platform):
                return "Не задан Client ID для \(platform). Укажите его в Info.plist (см. README)."
            case .missingClientSecret(let platform):
                return "Не задан Client Secret для \(platform). Для продакшена обмен кода на токен нужно делать на бэкенде; для PoC временно укажите секрет в Info.plist."
            case .http(let status, let platform):
                return "\(platform) вернул HTTP \(status)."
            case .malformedResponse(let platform):
                return "Неожиданный ответ \(platform)."
            case .missingCode:
                return "В callback URL нет параметра code."
            case .notAuthorized(let platform):
                return "Нет действующего входа через \(platform). Нажмите «Войти через \(platform)» в редакторе назначения."
            case .missingBroadcastPermission:
                return "Токен Twitch не даёт менять настройки канала (нужен scope channel:manage:broadcast). Ещё раз нажмите «Войти через Twitch» в редакторе назначения."
            case .nothingToUpdate:
                return "Нечего применять: заполните название, категорию, язык или теги Twitch."
            case .apiMessage(let platform, let message):
                return "\(platform): \(message)"
            }
        }
    }

    // MARK: Конфигурация из Info.plist

    static func infoValue(_ key: String) -> String? {
        let value = Bundle.main.object(forInfoDictionaryKey: key) as? String
        guard let value, !value.isEmpty, value != "$(TWITCH_CLIENT_SECRET)" else { return nil }
        return value
    }

    static var twitchClientID: String? { infoValue("TWITCH_CLIENT_ID") }
    static var twitchClientSecret: String? { infoValue("TWITCH_CLIENT_SECRET") }
    static var googleClientID: String? { infoValue("GOOGLE_CLIENT_ID") }
    static var googleClientSecret: String? { infoValue("GOOGLE_CLIENT_SECRET") }

    /// HTTPS redirect URI, который нужно зарегистрировать в Twitch Developer Console.
    /// Twitch не принимает кастомные URL-схемы в консоли, поэтому авторизация
    /// возвращается на статичную страницу-мост (pwa/oauth-callback.html на GitHub Pages:
    /// https://alexandrmikhailov1990.github.io/custom-ot4et/oauth-callback.html), а та
    /// перенаправляет код обратно в приложение по схеме djilivebridge:// — её
    /// перехватывает ASWebAuthenticationSession. JsDelivr для этого не подходит:
    /// он отдаёт .html как text/plain, и скрипт страницы не выполняется.
    static let redirectURI = "https://alexandrmikhailov1990.github.io/custom-ot4et/oauth-callback.html"

    // MARK: URL авторизации

    static func twitchAuthorizeURL(state: String) throws -> URL {
        guard let clientID = twitchClientID else { throw PlatformError.missingClientID(platform: "Twitch") }
        var components = URLComponents(string: "https://id.twitch.tv/oauth2/authorize")!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            // chat:read/chat:edit нужны единому чату; channel:manage:broadcast —
            // чтобы менять название/категорию/язык/теги трансляции (PATCH /helix/channels).
            URLQueryItem(name: "scope", value: "channel:read:stream_key channel:manage:broadcast user:read:email user:read:chat chat:read chat:edit"),
            URLQueryItem(name: "state", value: state),
        ]
        return components.url!
    }

    static func youtubeAuthorizeURL(state: String) throws -> URL {
        guard let clientID = googleClientID else { throw PlatformError.missingClientID(platform: "YouTube") }
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            // youtube.force-ssl additionally allows liveChat messages insert (нужен для отправки из единого чата)
            URLQueryItem(name: "scope", value: "https://www.googleapis.com/auth/youtube.live https://www.googleapis.com/auth/youtube.readonly https://www.googleapis.com/auth/youtube.force-ssl"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "state", value: state),
        ]
        return components.url!
    }

    // MARK: Обмен code → токен (PoC-режим, см. док-комментарий в начале файла)

    struct OAuthTokens {
        let accessToken: String
        let refreshToken: String?
        let expiresIn: Int?
        /// Момент истечения access token (если площадка отдала expires_in).
        var expiresAt: Date? {
            expiresIn.map { Date().addingTimeInterval(TimeInterval($0)) }
        }
    }

    static func exchangeTwitchCode(_ code: String) async throws -> OAuthTokens {
        guard let clientID = twitchClientID else { throw PlatformError.missingClientID(platform: "Twitch") }
        guard let secret = twitchClientSecret else { throw PlatformError.missingClientSecret(platform: "Twitch") }
        let form: [String: String] = [
            "client_id": clientID,
            "client_secret": secret,
            "code": code,
            "grant_type": "authorization_code",
            "redirect_uri": redirectURI,
        ]
        let json = try await postForm(url: "https://id.twitch.tv/oauth2/token", form: form, platform: "Twitch")
        return try parseTokens(json, platform: "Twitch")
    }

    static func exchangeGoogleCode(_ code: String) async throws -> OAuthTokens {
        guard let clientID = googleClientID else { throw PlatformError.missingClientID(platform: "YouTube") }
        guard let secret = googleClientSecret else { throw PlatformError.missingClientSecret(platform: "YouTube") }
        let form: [String: String] = [
            "client_id": clientID,
            "client_secret": secret,
            "code": code,
            "grant_type": "authorization_code",
            "redirect_uri": redirectURI,
        ]
        let json = try await postForm(url: "https://oauth2.googleapis.com/token", form: form, platform: "YouTube")
        return try parseTokens(json, platform: "YouTube")
    }

    static func refreshTwitchAccessToken(refreshToken: String) async throws -> OAuthTokens {
        guard let clientID = twitchClientID else { throw PlatformError.missingClientID(platform: "Twitch") }
        guard let secret = twitchClientSecret else { throw PlatformError.missingClientSecret(platform: "Twitch") }
        let form: [String: String] = [
            "client_id": clientID,
            "client_secret": secret,
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
        ]
        let json = try await postForm(url: "https://id.twitch.tv/oauth2/token", form: form, platform: "Twitch")
        return try parseTokens(json, platform: "Twitch")
    }

    static func refreshGoogleAccessToken(refreshToken: String) async throws -> OAuthTokens {
        guard let clientID = googleClientID else { throw PlatformError.missingClientID(platform: "YouTube") }
        guard let secret = googleClientSecret else { throw PlatformError.missingClientSecret(platform: "YouTube") }
        let form: [String: String] = [
            "client_id": clientID,
            "client_secret": secret,
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
        ]
        let json = try await postForm(url: "https://oauth2.googleapis.com/token", form: form, platform: "YouTube")
        return try parseTokens(json, platform: "YouTube")
    }

    // MARK: Хранение OAuth-токенов в Keychain (нужны провайдерам единого чата)

    /// Аккаунты: oauth.<platform>.<destinationUUID>.access / .refresh / .expires
    static func saveOAuthTokens(_ tokens: OAuthTokens, platform: Platform, destinationID: UUID) {
        let prefix = "oauth.\(platform.rawValue).\(destinationID.uuidString)"
        let store = KeychainService.shared
        try? store.save(tokens.accessToken, account: prefix + ".access")
        if let refresh = tokens.refreshToken {
            try? store.save(refresh, account: prefix + ".refresh")
        }
        if let expiresAt = tokens.expiresAt {
            try? store.save(String(Int(expiresAt.timeIntervalSince1970)), account: prefix + ".expires")
        }
    }

    static func loadOAuthAccessToken(platform: Platform, destinationID: UUID) -> String? {
        KeychainService.shared.load(account: "oauth.\(platform.rawValue).\(destinationID.uuidString).access")
    }

    private static func loadOAuthRefreshToken(platform: Platform, destinationID: UUID) -> String? {
        KeychainService.shared.load(account: "oauth.\(platform.rawValue).\(destinationID.uuidString).refresh")
    }

    private static func loadOAuthExpiry(platform: Platform, destinationID: UUID) -> Date? {
        guard let raw = KeychainService.shared.load(account: "oauth.\(platform.rawValue).\(destinationID.uuidString).expires"),
              let seconds = Double(raw) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    /// Действующий access token: берёт сохранённый, если не истёк; иначе обновляет по refresh token.
    static func validAccessToken(platform: Platform, destinationID: UUID, forceRefresh: Bool = false) async -> String? {
        if !forceRefresh, let token = loadOAuthAccessToken(platform: platform, destinationID: destinationID) {
            if let expiry = loadOAuthExpiry(platform: platform, destinationID: destinationID) {
                if expiry.timeIntervalSince(Date()) > 60 { return token }
            } else {
                return token
            }
        }
        guard let refresh = loadOAuthRefreshToken(platform: platform, destinationID: destinationID) else {
            return loadOAuthAccessToken(platform: platform, destinationID: destinationID)
        }
        do {
            let tokens: OAuthTokens
            switch platform {
            case .twitch: tokens = try await refreshTwitchAccessToken(refreshToken: refresh)
            case .youtube: tokens = try await refreshGoogleAccessToken(refreshToken: refresh)
            case .vk, .custom: return nil
            }
            saveOAuthTokens(tokens, platform: platform, destinationID: destinationID)
            return tokens.accessToken
        } catch {
            AppLogger.shared.log("Не удалось обновить OAuth-токен \(platform.displayName): \(error.localizedDescription)", category: "oauth")
            return nil
        }
    }

    private static func parseTokens(_ json: [String: Any], platform: String) throws -> OAuthTokens {
        guard let access = json["access_token"] as? String else {
            throw PlatformError.malformedResponse(platform: platform)
        }
        return OAuthTokens(accessToken: access,
                           refreshToken: json["refresh_token"] as? String,
                           expiresIn: json["expires_in"] as? Int)
    }

    // MARK: Получение stream key

    /// Twitch: GET /helix/users → broadcaster_id → GET /helix/streams/key
    static func fetchTwitchStreamKey(accessToken: String) async throws -> String {
        guard let clientID = twitchClientID else { throw PlatformError.missingClientID(platform: "Twitch") }
        let userJSON = try await getJSON(
            url: "https://api.twitch.tv/helix/users",
            headers: ["Authorization": "Bearer \(accessToken)", "Client-Id": clientID],
            platform: "Twitch")
        guard let dataArray = userJSON["data"] as? [[String: Any]],
              let broadcasterID = dataArray.first?["id"] as? String else {
            throw PlatformError.malformedResponse(platform: "Twitch")
        }
        let keyJSON = try await getJSON(
            url: "https://api.twitch.tv/helix/streams/key?broadcaster_id=\(broadcasterID)",
            headers: ["Authorization": "Bearer \(accessToken)", "Client-Id": clientID],
            platform: "Twitch")
        guard let keyData = keyJSON["data"] as? [[String: Any]],
              let streamKey = keyData.first?["stream_key"] as? String else {
            throw PlatformError.malformedResponse(platform: "Twitch")
        }
        return streamKey
    }

    /// Twitch: профиль текущего пользователя (id, login) — login нужен единому чату как имя канала.
    static func fetchTwitchUser(accessToken: String) async throws -> (id: String, login: String) {
        guard let clientID = twitchClientID else { throw PlatformError.missingClientID(platform: "Twitch") }
        let json = try await getJSON(
            url: "https://api.twitch.tv/helix/users",
            headers: ["Authorization": "Bearer \(accessToken)", "Client-Id": clientID],
            platform: "Twitch")
        guard let dataArray = json["data"] as? [[String: Any]],
              let id = dataArray.first?["id"] as? String,
              let login = dataArray.first?["login"] as? String else {
            throw PlatformError.malformedResponse(platform: "Twitch")
        }
        return (id, login)
    }

    // MARK: Настройки трансляции Twitch (Helix /channels)

    struct TwitchChannelInfo {
        let broadcasterID: String
        let login: String
        let settings: TwitchBroadcastSettings
    }

    struct TwitchCategory: Identifiable {
        let id: String
        let name: String
        let boxArtURL: String?
    }

    private static func fetchTwitchBroadcasterID(accessToken: String) async throws -> String {
        guard let clientID = twitchClientID else { throw PlatformError.missingClientID(platform: "Twitch") }
        let json = try await getJSON(
            url: "https://api.twitch.tv/helix/users",
            headers: ["Authorization": "Bearer \(accessToken)", "Client-Id": clientID],
            platform: "Twitch")
        guard let dataArray = json["data"] as? [[String: Any]],
              let broadcasterID = dataArray.first?["id"] as? String else {
            throw PlatformError.malformedResponse(platform: "Twitch")
        }
        return broadcasterID
    }

    /// Текущие настройки канала: GET /helix/channels?broadcaster_id=…
    static func fetchTwitchChannelInfo(accessToken: String) async throws -> TwitchChannelInfo {
        guard let clientID = twitchClientID else { throw PlatformError.missingClientID(platform: "Twitch") }
        let broadcasterID = try await fetchTwitchBroadcasterID(accessToken: accessToken)
        guard let url = twitchHelixURL(path: "/channels", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID),
        ]) else { throw PlatformError.malformedResponse(platform: "Twitch") }
        let json = try await getJSON(
            url: url.absoluteString,
            headers: ["Authorization": "Bearer \(accessToken)", "Client-Id": clientID],
            platform: "Twitch")
        guard let dataArray = json["data"] as? [[String: Any]], let item = dataArray.first else {
            throw PlatformError.malformedResponse(platform: "Twitch")
        }
        let settings = TwitchBroadcastSettings(
            title: item["title"] as? String ?? "",
            gameID: item["game_id"] as? String ?? "",
            gameName: item["game_name"] as? String ?? "",
            language: item["broadcaster_language"] as? String ?? "",
            tags: item["tags"] as? [String] ?? [],
            applyOnStreamStart: false)
        return TwitchChannelInfo(
            broadcasterID: item["broadcaster_id"] as? String ?? broadcasterID,
            login: item["broadcaster_login"] as? String ?? "",
            settings: settings)
    }

    /// Поиск категорий Twitch: GET /helix/search/categories?query=…
    static func searchTwitchCategories(accessToken: String, query: String) async throws -> [TwitchCategory] {
        guard let clientID = twitchClientID else { throw PlatformError.missingClientID(platform: "Twitch") }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard let url = twitchHelixURL(path: "/search/categories", queryItems: [
            URLQueryItem(name: "query", value: trimmed),
            URLQueryItem(name: "first", value: "20"),
        ]) else { throw PlatformError.malformedResponse(platform: "Twitch") }
        let json = try await getJSON(
            url: url.absoluteString,
            headers: ["Authorization": "Bearer \(accessToken)", "Client-Id": clientID],
            platform: "Twitch")
        let dataArray = json["data"] as? [[String: Any]] ?? []
        return dataArray.compactMap { item in
            guard let id = item["id"] as? String, !id.isEmpty,
                  let name = item["name"] as? String, !name.isEmpty else { return nil }
            return TwitchCategory(id: id, name: name, boxArtURL: item["box_art_url"] as? String)
        }
    }

    /// Применить настройки к каналу: PATCH /helix/channels?broadcaster_id=… (204 No Content).
    /// Требует scope channel:manage:broadcast; 401 мапится в подсказку перелогина.
    static func updateTwitchChannelInfo(accessToken: String, settings: TwitchBroadcastSettings) async throws {
        guard let clientID = twitchClientID else { throw PlatformError.missingClientID(platform: "Twitch") }
        let body = try settings.patchBody()
        guard !body.isEmpty else { throw PlatformError.nothingToUpdate }
        let broadcasterID = try await fetchTwitchBroadcasterID(accessToken: accessToken)
        guard let url = twitchHelixURL(path: "/channels", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID),
        ]) else { throw PlatformError.malformedResponse(platform: "Twitch") }
        do {
            try await patchNoContent(
                url: url,
                headers: ["Authorization": "Bearer \(accessToken)", "Client-Id": clientID],
                bodyObject: body,
                platform: "Twitch")
        } catch {
            if let platformError = error as? PlatformError,
               case .http(let status, _) = platformError, status == 401 {
                throw PlatformError.missingBroadcastPermission
            }
            throw error
        }
    }

    // Обёртки для UI: токен берётся по destinationID (сохранён при OAuth-входе).

    static func twitchChannelInfo(destinationID: UUID) async throws -> TwitchChannelInfo {
        guard let token = await validAccessToken(platform: .twitch, destinationID: destinationID) else {
            throw PlatformError.notAuthorized(platform: "Twitch")
        }
        return try await fetchTwitchChannelInfo(accessToken: token)
    }

    static func searchTwitchCategories(destinationID: UUID, query: String) async throws -> [TwitchCategory] {
        guard let token = await validAccessToken(platform: .twitch, destinationID: destinationID) else {
            throw PlatformError.notAuthorized(platform: "Twitch")
        }
        return try await searchTwitchCategories(accessToken: token, query: query)
    }

    static func applyTwitchBroadcastSettings(destinationID: UUID, settings: TwitchBroadcastSettings) async throws {
        guard let token = await validAccessToken(platform: .twitch, destinationID: destinationID) else {
            throw PlatformError.notAuthorized(platform: "Twitch")
        }
        try await updateTwitchChannelInfo(accessToken: token, settings: settings)
    }

    private static func twitchHelixURL(path: String, queryItems: [URLQueryItem]) -> URL? {
        var components = URLComponents(string: "https://api.twitch.tv/helix" + path)
        components?.queryItems = queryItems.isEmpty ? nil : queryItems
        return components?.url
    }

    /// YouTube: liveChatId активного (или ближайшего) эфира канала:
    /// GET liveBroadcasts?part=snippet,status&mine=true → snippet.liveChatId
    static func fetchYouTubeLiveChatID(accessToken: String) async throws -> String? {
        let json = try await getJSON(
            url: "https://www.googleapis.com/youtube/v3/liveBroadcasts?part=snippet,status&mine=true",
            headers: ["Authorization": "Bearer \(accessToken)"],
            platform: "YouTube")
        guard let items = json["items"] as? [[String: Any]], !items.isEmpty else { return nil }
        let chosen = items.first { (($0["status"] as? [String: Any])?["lifeCycleStatus"] as? String) == "live" } ?? items.first
        return (chosen?["snippet"] as? [String: Any])?["liveChatId"] as? String
    }

    /// YouTube: GET liveStreams?part=snippet,contentDetails&mine=true
    /// Возвращает (ingestionAddress, streamName) — аналог пары (baseURL, streamKey).
    static func fetchYouTubeIngest(accessToken: String) async throws -> (baseURL: String, streamKey: String) {
        let json = try await getJSON(
            url: "https://www.googleapis.com/youtube/v3/liveStreams?part=snippet,contentDetails&mine=true",
            headers: ["Authorization": "Bearer \(accessToken)"],
            platform: "YouTube")
        guard let items = json["items"] as? [[String: Any]],
              let first = items.first,
              let details = first["contentDetails"] as? [String: Any],
              let base = details["ingestionAddress"] as? String,
              let key = details["streamName"] as? String else {
            throw PlatformError.malformedResponse(platform: "YouTube")
        }
        return (base, key)
    }

    // MARK: Проверка доступности RTMP endpoint (F-05, сценарий 3)

    /// Чистый TCP-connect к хосту:порту из URL (без RTMP-handshake).
    static func testReachability(url: URL) async -> Bool {
        let defaultPort = url.scheme?.lowercased() == "rtmps" ? 443 : 1935
        guard let host = url.host else { return false }
        let portValue = url.port ?? defaultPort
        guard (1...65535).contains(portValue),
              let nwPort = NWEndpoint.Port(rawValue: UInt16(portValue)) else { return false }
        let useTLS = url.scheme?.lowercased() == "rtmps"
        let tcpOptions = NWProtocolTCP.Options()
        let parameters: NWParameters = useTLS
            ? NWParameters(tls: NWProtocolTLS.Options(), tcp: tcpOptions)
            : NWParameters(tls: nil, tcp: tcpOptions)
        let connection = NWConnection(to: NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort), using: parameters)
        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "reachability.check")
            var resumed = false
            let resumeOnce: (Bool) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: value)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.cancel()
                    resumeOnce(true)
                case .failed:
                    connection.cancel()
                    resumeOnce(false)
                default:
                    break
                }
            }
            queue.asyncAfter(deadline: .now() + 5) {
                connection.cancel()
                resumeOnce(false)
            }
            connection.start(queue: queue)
        }
    }

    /// Извлечь code из OAuth callback URL.
    static func oauthCode(from url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "code" }?.value
    }

    // MARK: HTTP-хелперы

    private static func postForm(url: String, form: [String: String], platform: String) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = form.map { key, value in "\(key.toFormEncoded())=\(value.toFormEncoded())" }
            .joined(separator: "&")
        request.httpBody = Data(body.utf8)
        return try await perform(request, platform: platform)
    }

    static func getJSON(url: String, headers: [String: String], platform: String) async throws -> [String: Any] {
        guard let url = URL(string: url) else { throw PlatformError.malformedResponse(platform: platform) }
        var request = URLRequest(url: url)
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return try await perform(request, platform: platform)
    }

    // MARK: Универсальные JSON-запросы для провайдеров чата (единый чат)

    /// GET с любым JSON-ответом (объект или массив); не-2xx → PlatformError.http.
    static func fetchJSONValue(url: URL, headers: [String: String] = [:], platform: String) async throws -> Any {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PlatformError.malformedResponse(platform: platform)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PlatformError.http(status: http.statusCode, platform: platform)
        }
        return try JSONSerialization.jsonObject(with: data, options: [])
    }

    /// POST JSON (отправка сообщений YouTube).
    @discardableResult
    static func postJSONValue(url: URL, headers: [String: String] = [:], bodyObject: Any, platform: String) async throws -> Any {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = try JSONSerialization.data(withJSONObject: bodyObject, options: [])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PlatformError.malformedResponse(platform: platform)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PlatformError.http(status: http.statusCode, platform: platform)
        }
        if data.isEmpty { return [String: Any]() }
        return try JSONSerialization.jsonObject(with: data, options: [])
    }

    /// PATCH JSON без тела в ответе (Twitch Modify Channel Information → 204).
    private static func patchNoContent(url: URL, headers: [String: String], bodyObject: [String: Any], platform: String) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = try JSONSerialization.data(withJSONObject: bodyObject, options: [])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PlatformError.malformedResponse(platform: platform)
        }
        guard (200..<300).contains(http.statusCode) else {
            if let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
               let apiMessage = json["message"] as? String, !apiMessage.isEmpty {
                throw PlatformError.apiMessage(platform: platform, message: apiMessage)
            }
            throw PlatformError.http(status: http.statusCode, platform: platform)
        }
    }

    private static func perform(_ request: URLRequest, platform: String) async throws -> [String: Any] {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PlatformError.malformedResponse(platform: platform)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PlatformError.http(status: http.statusCode, platform: platform)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PlatformError.malformedResponse(platform: platform)
        }
        return json
    }
}

private extension String {
    func toFormEncoded() -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }
}
