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

    /// Кастомная схема приложения для OAuth-колбэка (зарегистрирована в Info.plist).
    static let redirectURI = "djilivebridge://oauth-callback"

    // MARK: URL авторизации

    static func twitchAuthorizeURL(state: String) throws -> URL {
        guard let clientID = twitchClientID else { throw PlatformError.missingClientID(platform: "Twitch") }
        var components = URLComponents(string: "https://id.twitch.tv/oauth2/authorize")!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: "channel:read:stream_key user:read:email"),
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
            URLQueryItem(name: "scope", value: "https://www.googleapis.com/auth/youtube.live https://www.googleapis.com/auth/youtube.readonly"),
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
        return parseTokens(json, platform: "Twitch")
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
        return parseTokens(json, platform: "YouTube")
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
        guard let host = url.host, let portValue = url.port ?? defaultPort,
              (1...65535).contains(portValue),
              let nwPort = NWEndpoint.Port(rawValue: UInt16(portValue)) else { return false }
        let useTLS = url.scheme?.lowercased() == "rtmps"
        let parameters: NWParameters = useTLS
            ? NWParameters(tls: NWProtocolTLS.Options(), tcp: NWProtocolTCP.Options())
            : NWParameters()
        let connection = NWConnection(to: NWEndpoint.hostPort(host: .name(host), port: nwPort), using: parameters)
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

    private static func getJSON(url: String, headers: [String: String], platform: String) async throws -> [String: Any] {
        guard let url = URL(string: url) else { throw PlatformError.malformedResponse(platform: platform) }
        var request = URLRequest(url: url)
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return try await perform(request, platform: platform)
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
        addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? self
    }
}

// postForm выше использует кортежи словаря; маленький адаптер для читаемости.
private extension Dictionary where Key == String, Value == String {
    var offset: Int { 0 } // не используется; см. реализацию в postForm
}
