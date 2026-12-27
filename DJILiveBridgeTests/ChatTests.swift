import XCTest
@testable import DJILiveBridge

// MARK: - Twitch IRC parser

final class TwitchIRCParserTests: XCTestCase {
    func testPrivmsg() {
        let line = "@badge-info=;badges=moderator/1;color=#FF0000;display-name=SomeUser;id=msg-1;room-id=42 :someuser!someuser@someuser.tmi.twitch.tv PRIVMSG #channel :Привет, мир!"
        let event = TwitchIRCParser.parse(line: line)
        guard case .privmsg(let parsed) = event else {
            return XCTFail("Ожидался privmsg, получено \(event)")
        }
        XCTAssertEqual(parsed.providerMessageID, "msg-1")
        XCTAssertEqual(parsed.author, "SomeUser")
        XCTAssertEqual(parsed.text, "Привет, мир!")
        XCTAssertEqual(parsed.authorColorHex, "#FF0000")
    }

    func testPingReconnectJoinClear() {
        XCTAssertEqual(TwitchIRCParser.parse(line: "PING :tmi.twitch.tv"), .ping)
        XCTAssertEqual(TwitchIRCParser.parse(line: ":tmi.twitch.tv RECONNECT"), .reconnect)
        XCTAssertEqual(TwitchIRCParser.parse(line: ":justinfan123!justinfan123@justinfan123.tmi.twitch.tv JOIN #mychannel"),
                       .joined(channel: "mychannel"))
        XCTAssertEqual(TwitchIRCParser.parse(line: "@id=del-1 :tmi.twitch.tv CLEARMSG #chan :удалено"),
                       .clearMessage(id: "del-1"))
        XCTAssertEqual(TwitchIRCParser.parse(line: "@room-id=1;target-user-id=7 :tmi.twitch.tv CLEARCHAT #chan :badguy"),
                       .clearChat(login: "badguy"))
    }

    func testUnescape() {
        XCTAssertEqual(TwitchIRCParser.unescape("hello\\sworld\\:\\n"), "hello world:\n")
    }

    func testRaidNotice() {
        let line = "@display-name=Raider;id=n1;msg-id=raid;msg-param-viewerCount=25 :tmi.twitch.tv USERNOTICE #chan :"
        let event = TwitchIRCParser.parse(line: line)
        guard case .userNotice(let parsed) = event else {
            return XCTFail("Ожидался userNotice, получено \(event)")
        }
        XCTAssertEqual(parsed.author, "Raider")
        XCTAssertTrue(parsed.text.contains("25"))
        XCTAssertEqual(parsed.kind, .system)
    }
}

// MARK: - VK parser

final class VKChatParserTests: XCTestCase {
    func testCleanChannel() {
        XCTAssertEqual(VKChatParser.cleanChannel("live.vkvideo.ru/MyChan"), "mychan")
        XCTAssertEqual(VKChatParser.cleanChannel("https://vkvideo.ru/cool_streamer?tab=chat"), "cool_streamer")
        XCTAssertEqual(VKChatParser.cleanChannel("@someone"), "someone")
        XCTAssertEqual(VKChatParser.cleanChannel("ab"), "")
        XCTAssertEqual(VKChatParser.cleanChannel("плохой ник!"), "")
    }

    func testMessageTextParts() {
        let parts: [Any] = [
            ["type": "text", "content": "[\"Привет\", \"unstyled\", []]"],
            ["type": "smile", "name": "smile_cat"],
            ["type": "mention", "displayName": "друг"],
            ["type": "text", "content": "[\"!\", \"unstyled\", []]"],
        ]
        XCTAssertEqual(VKChatParser.text(fromParts: parts), "Привет :smile_cat: @друг!")
    }

    func testParseReversesToChronologyAndSkipsDeleted() {
        let response: [String: Any] = [
            "data": [
                [
                    "id": 3,
                    "author": ["nick": "new_user"],
                    "createdAt": 1_700_000_030.0,
                    "data": [["type": "text", "content": "[\"третье\", \"unstyled\", []]"]],
                ],
                [
                    "id": 2,
                    "isDeleted": true,
                    "author": ["nick": "gone"],
                    "data": [["type": "text", "content": "[\"удалено\", \"unstyled\", []]"]],
                ],
                [
                    "id": 1,
                    "author": ["nick": "old_user"],
                    "createdAt": 1_700_000_010.0,
                    "data": [["type": "text", "content": "[\"первое\", \"unstyled\", []]"]],
                ],
            ],
        ]
        let parsed = VKChatParser.parse(response: response)
        XCTAssertEqual(parsed.map(\.providerMessageID), ["1", "3"])
        XCTAssertEqual(parsed.first?.author, "old_user")
    }
}

// MARK: - YouTube parser

final class YouTubeChatParserTests: XCTestCase {
    func testParsesTextAndSuperChat() {
        let response: [String: Any] = [
            "nextPageToken": "TOKEN2",
            "pollingIntervalMillis": 4200,
            "items": [
                [
                    "id": "m1",
                    "authorDetails": ["displayName": "Ann"],
                    "snippet": [
                        "type": "textMessageEvent",
                        "displayMessage": "hello",
                        "publishedAt": "2026-12-27T10:00:00Z",
                    ],
                ],
                [
                    "id": "m2",
                    "authorDetails": ["displayName": "Rich"],
                    "snippet": [
                        "type": "superChatEvent",
                        "displayMessage": "спасибо",
                        "publishedAt": "2026-12-27T10:01:00Z",
                        "superChatDetails": ["amountMicros": 500_000_000, "currency": "RUB"],
                    ],
                ],
                [
                    "id": "m3",
                    "authorDetails": ["displayName": "Gone"],
                    "snippet": ["type": "tombstone"],
                ],
            ],
        ]
        let page = YouTubeChatParser.parse(response: response)
        XCTAssertEqual(page.nextPageToken, "TOKEN2")
        XCTAssertEqual(page.pollingIntervalMillis, 4200)
        XCTAssertEqual(page.messages.count, 2)
        XCTAssertEqual(page.messages[0].text, "hello")
        XCTAssertEqual(page.messages[1].kind, .donation)
        XCTAssertTrue(page.messages[1].text.contains("500"))
        XCTAssertTrue(page.messages[1].text.contains("RUB"))
    }
}

// MARK: - Custom JSON parser

final class CustomChatParserTests: XCTestCase {
    func testArrayShape() {
        let response: [[String: Any]] = [
            ["id": "1", "author": "A", "text": "one"],
            ["author": "B", "message": "two"],
            ["author": "B", "text": "   "],
        ]
        let parsed = CustomChatParser.parse(response: response)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[1].text, "two")
    }

    func testWrappedShape() {
        let response: [String: Any] = ["messages": [["id": 7, "user": "U", "content": "hi"]]]
        let parsed = CustomChatParser.parse(response: response)
        XCTAssertEqual(parsed.first?.author, "U")
        XCTAssertEqual(parsed.first?.text, "hi")
    }
}

// MARK: - Текст для озвучки

final class ChatSpeechTextTests: XCTestCase {
    func testAuthorPrefix() {
        let spoken = ChatSpeechText.make(author: "@ann", text: "привет", announceAuthor: true, skipCommands: true)
        XCTAssertEqual(spoken, "ann: привет")
    }

    func testURLReplaced() {
        let spoken = ChatSpeechText.make(author: "a", text: "смотри https://example.com/very/long/path сюда",
                                         announceAuthor: false, skipCommands: true)
        XCTAssertEqual(spoken, "смотри ссылка сюда")
    }

    func testCommandSkippedWhenEnabled() {
        XCTAssertNil(ChatSpeechText.make(author: "a", text: "!roll 5", announceAuthor: true, skipCommands: true))
        XCTAssertNotNil(ChatSpeechText.make(author: "a", text: "!roll 5", announceAuthor: true, skipCommands: false))
    }

    func testEmptySkipped() {
        XCTAssertNil(ChatSpeechText.make(author: "a", text: "   ", announceAuthor: true, skipCommands: true))
    }

    func testTruncation() {
        let long = String(repeating: "a", count: 500)
        let spoken = ChatSpeechText.make(author: "a", text: long, announceAuthor: false, skipCommands: true, maxLength: 280)
        XCTAssertNotNil(spoken)
        XCTAssertLessThanOrEqual(spoken?.count ?? 0, 281)
    }
}

// MARK: - Настройки чата: круговая запись

final class ChatSettingsTests: XCTestCase {
    func testDefaults() {
        let settings = ChatSettings()
        XCTAssertTrue(settings.voiceEnabled)
        XCTAssertTrue(settings.announceAuthor)
        XCTAssertTrue(settings.onlyWhileLive)
        XCTAssertFalse(settings.demoEnabled)
    }

    func testMessageIDDedupKey() {
        let message = ChatMessage(platform: .twitch, destinationID: nil, providerMessageID: "abc",
                                  author: "x", text: "y", receivedAt: Date())
        XCTAssertEqual(message.id, "twitch:abc")
    }
}
