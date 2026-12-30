import XCTest
@testable import DJILiveBridge

// MARK: - AMF0

final class AMF0Tests: XCTestCase {
    func testStringLengthIsBigEndian() {
        let data = AMF0Value.string("connect").encoded()
        XCTAssertEqual([UInt8](data.prefix(3)), [0x02, 0x00, 0x07])
    }

    func testObjectKeyLengthIsBigEndian() {
        let data = AMF0Value.object([("app", .string("app"))]).encoded()
        XCTAssertEqual([UInt8](data), [0x03, 0x00, 0x03, 0x61, 0x70, 0x70,
                                       0x02, 0x00, 0x03, 0x61, 0x70, 0x70,
                                       0x00, 0x00, 0x09])
    }

    func testNumberRoundTripsBigEndian() {
        let data = AMF0Value.number(4078).encoded()
        XCTAssertEqual(AMF0Decoder.decode(data)?.value.numberValue, 4078)
    }

    func testNumberEncoding() {
        let data = AMF0Value.number(1.5).encoded()
        XCTAssertEqual([UInt8](data), [0x00, 0x3F, 0xF8, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
    }

    func testStringRoundTrip() throws {
        let data = AMF0Value.string("live2").encoded()
        let decoded = try XCTUnwrap(AMF0Decoder.decode(data))
        XCTAssertEqual(decoded.value.stringValue, "live2")
        XCTAssertEqual(decoded.nextOffset, data.count)
    }

    func testObjectRoundTrip() throws {
        let value = AMF0Value.object([
            ("app", .string("app")),
            ("fpad", .boolean(false)),
            ("capabilities", .number(239)),
        ])
        let decoded = try XCTUnwrap(AMF0Decoder.decode(value.encoded()))
        XCTAssertEqual(decoded.value.value(forKey: "app")?.stringValue, "app")
        XCTAssertEqual(decoded.value.value(forKey: "capabilities")?.numberValue, 239)
        XCTAssertEqual(decoded.value.value(forKey: "fpad")?.stringValue, nil)
    }

    func testDecodeCommandSequence() {
        let data = AMF0Value.encodeCommand(name: "_result", transaction: 0, args: [.null, .number(1)])
        let values = AMF0Decoder.decodeAll(data)
        XCTAssertEqual(values.count, 4)
        XCTAssertEqual(values[0].stringValue, "_result")
        XCTAssertEqual(values[3].numberValue, 1)
    }

    func testECMAArrayRoundTrip() throws {
        let value = AMF0Value.ecmaArray([("code", .string("NetStream.Publish.Start"))])
        let decoded = try XCTUnwrap(AMF0Decoder.decode(value.encoded()))
        XCTAssertEqual(decoded.value.value(forKey: "code")?.stringValue, "NetStream.Publish.Start")
    }
}

// MARK: - Backoff (5.2)

final class BackoffTests: XCTestCase {
    func testExponentialSequenceWithCap() {
        var policy = BackoffPolicy()
        policy.randomUnit = { 0.5 } // джиттер = 0
        XCTAssertEqual(policy.delay(forAttempt: 1), 1, accuracy: 0.001)
        XCTAssertEqual(policy.delay(forAttempt: 2), 2, accuracy: 0.001)
        XCTAssertEqual(policy.delay(forAttempt: 3), 4, accuracy: 0.001)
        XCTAssertEqual(policy.delay(forAttempt: 4), 8, accuracy: 0.001)
        XCTAssertEqual(policy.delay(forAttempt: 5), 15, accuracy: 0.001)
        XCTAssertEqual(policy.delay(forAttempt: 9), 15, accuracy: 0.001)
    }

    func testMaxAttempts() {
        let policy = BackoffPolicy(maxAttempts: 5)
        XCTAssertTrue(policy.shouldRetry(attempt: 5))
        XCTAssertFalse(policy.shouldRetry(attempt: 6))
        XCTAssertTrue(BackoffPolicy(maxAttempts: 0).shouldRetry(attempt: 100))
    }
}

// MARK: - Пресеты качества (F-06)

final class QualityPresetTests: XCTestCase {
    func testBuiltInPresetsMatchSpec() {
        XCTAssertEqual(QualityPreset.economy.width, 1280)
        XCTAssertEqual(QualityPreset.economy.height, 720)
        XCTAssertEqual(QualityPreset.economy.videoBitrateBps, 2_500_000)
        XCTAssertEqual(QualityPreset.balanced.videoBitrateBps, 4_500_000)
        XCTAssertEqual(QualityPreset.maximum.videoBitrateBps, 6_000_000)
    }

    func testKeyframeIntervalIsTwoSeconds() {
        XCTAssertEqual(QualityPreset.balanced.keyframeIntervalFrames, 60) // 30 fps * 2 c
    }

    func testCustomValidation() {
        XCTAssertThrowsError(try QualityPreset.custom(width: 1279, height: 720, fps: 30, videoBitrateBps: 2_500_000))
        XCTAssertThrowsError(try QualityPreset.custom(width: 1280, height: 720, fps: 30, videoBitrateBps: 100_000))
        XCTAssertNoThrow(try QualityPreset.custom(width: 1920, height: 1080, fps: 60, videoBitrateBps: 8_000_000))
    }
}

// MARK: - URL назначений (F-05)

final class DestinationURLTests: XCTestCase {
    func testYouTubePublishURL() {
        let url = StreamDestination.buildPublishURL(
            base: "rtmps://a.rtmp.youtube.com/live2", streamKey: "abcd-efgh")
        XCTAssertEqual(url?.absoluteString, "rtmps://a.rtmp.youtube.com/live2/abcd-efgh")
    }

    func testTrailingSlashIsNormalized() {
        let url = StreamDestination.buildPublishURL(base: "rtmp://server/live/", streamKey: "k1")
        XCTAssertEqual(url?.absoluteString, "rtmp://server/live/k1")
    }

    func testKeyIsNotDuplicated() {
        let url = StreamDestination.buildPublishURL(base: "rtmp://server/live/k1", streamKey: "k1")
        XCTAssertEqual(url?.absoluteString, "rtmp://server/live/k1")
    }

    func testValidation() {
        let good = StreamDestination(name: "x", platform: .custom, baseURLString: "rtmp://server/live")
        XCTAssertNoThrow(try good.validate(streamKey: "key"))
        XCTAssertThrowsError(try good.validate(streamKey: nil))
        XCTAssertThrowsError(try good.validate(streamKey: ""))

        let badScheme = StreamDestination(name: "x", platform: .custom, baseURLString: "rtsp://server/live")
        XCTAssertThrowsError(try badScheme.validate(streamKey: "key"))
    }
}

// MARK: - Настройки трансляции Twitch

final class TwitchBroadcastSettingsTests: XCTestCase {
    func testPatchBodyIncludesOnlyFilledFieldsAndNormalizesTags() throws {
        let settings = TwitchBroadcastSettings(
            title: "  Мой стрим  ",
            gameID: "509658",
            gameName: "Just Chatting",
            language: "RU",
            tags: ["FPS", "fps", "Action"],
            applyOnStreamStart: true)
        let body = try settings.patchBody()
        XCTAssertEqual(body["title"] as? String, "Мой стрим")
        XCTAssertEqual(body["game_id"] as? String, "509658")
        XCTAssertEqual(body["broadcaster_language"] as? String, "ru")
        XCTAssertEqual(body["tags"] as? [String], ["FPS", "Action"])
        XCTAssertNil(body["game_name"])
    }

    func testPatchBodyEmptyWhenNothingConfigured() throws {
        XCTAssertTrue(try TwitchBroadcastSettings().patchBody().isEmpty)
        XCTAssertFalse(TwitchBroadcastSettings().hasApplicableValues)
        XCTAssertTrue(TwitchBroadcastSettings(title: "x").hasApplicableValues)
    }

    func testParseTagsText() throws {
        XCTAssertEqual(
            try TwitchBroadcastSettings.parseTagsText(" FPS, Russian1 ; FPS\nAction2 "),
            ["FPS", "Russian1", "Action2"])
        XCTAssertEqual(try TwitchBroadcastSettings.parseTagsText(""), [])
    }

    func testValidationRejectsBadTagsTitleAndLanguage() {
        XCTAssertThrowsError(try TwitchBroadcastSettings.parseTagsText("good vibes"))
        XCTAssertThrowsError(try TwitchBroadcastSettings.parseTagsText("bad-tag"))
        XCTAssertThrowsError(try TwitchBroadcastSettings.parseTagsText(String(repeating: "a", count: 26)))
        XCTAssertThrowsError(try TwitchBroadcastSettings.parseTagsText((1...11).map { "tag\($0)" }.joined(separator: ",")))
        XCTAssertThrowsError(try TwitchBroadcastSettings(title: String(repeating: "a", count: 141)).patchBody())
        XCTAssertThrowsError(try TwitchBroadcastSettings(language: "russian").patchBody())
        XCTAssertThrowsError(try TwitchBroadcastSettings(gameID: "12a3").patchBody())
    }

    func testDestinationDecodesWithoutTwitchSettings() throws {
        let json = """
        {"id":"11111111-1111-1111-1111-111111111111","name":"Мой Twitch","platform":"twitch","baseURLString":"rtmp://iad.contribute.live-video.net/app","isEnabled":true,"audioEnabled":true,"chatEnabled":true,"chatChannel":"","youTubeLiveChatID":"","customChatURLString":""}
        """
        let decoded = try JSONDecoder().decode(StreamDestination.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.twitchBroadcastSettings, TwitchBroadcastSettings())
    }

    func testDestinationRoundTripsTwitchSettings() throws {
        let settings = TwitchBroadcastSettings(
            title: "Заголовок", gameID: "509658", gameName: "Just Chatting",
            language: "ru", tags: ["FPS"], applyOnStreamStart: true)
        let destination = StreamDestination(
            name: "Мой Twitch", platform: .twitch,
            baseURLString: "rtmp://iad.contribute.live-video.net/app",
            twitchBroadcastSettings: settings)
        let decoded = try JSONDecoder().decode(
            StreamDestination.self, from: JSONEncoder().encode(destination))
        XCTAssertEqual(decoded.twitchBroadcastSettings, settings)
    }
}

// MARK: - Annex B → AVCC

final class H264AnnexBParserTests: XCTestCase {
    private func annexBStream() -> Data {
        var data = Data()
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x1F]) // SPS
        data.append(contentsOf: [0x00, 0x00, 0x01, 0x68, 0xEB])                    // PPS
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84])        // IDR
        return data
    }

    func testSplit() {
        let nals = H264AnnexBParser.split(annexBStream())
        XCTAssertEqual(nals.count, 3)
        XCTAssertEqual(nals.map(H264AnnexBParser.nalType), [7, 8, 5])
    }

    func testToAVCC() {
        let avcc = H264AnnexBParser.toAVCC(annexBStream())
        // Первое поле длины == 4 (SPS: 67 64 00 1F)
        XCTAssertEqual([UInt8](avcc.prefix(4)), [0, 0, 0, 4])
        // Итого: (4+4) + (4+2) + (4+3) = 21 байт
        XCTAssertEqual(avcc.count, 21)
    }
}

// MARK: - FLV-теги

final class FLVMuxerTests: XCTestCase {
    func testVideoConfigTag() {
        let sps = Data([0x67, 0x64, 0x00, 0x1F, 0xAC])
        let pps = Data([0x68, 0xEB])
        let tag = FLVMuxer.videoConfigTag(sps: sps, pps: pps)
        XCTAssertEqual(tag[tag.startIndex], 0x17)
        XCTAssertEqual(tag[tag.index(after: tag.startIndex)], 0x00)
        XCTAssertTrue(tag.range(of: sps) != nil)
        XCTAssertTrue(tag.range(of: pps) != nil)
    }

    func testAudioTags() {
        let config = FLVMuxer.audioConfigTag(asc: Data([0x11, 0x90]))
        XCTAssertEqual([UInt8](config.prefix(2)), [0xAF, 0x00])
        let raw = FLVMuxer.audioTag(aacData: Data([0x01, 0x02]))
        XCTAssertEqual([UInt8](raw.prefix(2)), [0xAF, 0x01])
    }
}

// MARK: - Адаптивный битрейт (F-06)

final class AdaptiveBitrateTests: XCTestCase {
    func testStepDownWhenNetworkSlow() {
        var controller = AdaptiveBitrateController(presetBitrateBps: 4_500_000)
        let next = controller.evaluate(measuredThroughputBps: 1_000_000, thermal: .nominal, elapsedSinceLastEvaluation: 1)
        XCTAssertEqual(next, 3_600_000)
    }

    func testFloorIsRespected() {
        var controller = AdaptiveBitrateController(presetBitrateBps: 1_000_000)
        var value = 0
        for _ in 0..<20 {
            value = controller.evaluate(measuredThroughputBps: 100_000, thermal: .nominal, elapsedSinceLastEvaluation: 1)
        }
        XCTAssertEqual(value, 800_000)
    }

    func testThermalCriticalHalvesBitrate() {
        var controller = AdaptiveBitrateController(presetBitrateBps: 4_500_000)
        let next = controller.evaluate(measuredThroughputBps: 10_000_000, thermal: .critical, elapsedSinceLastEvaluation: 1)
        XCTAssertEqual(next, 2_250_000)
    }

    func testSlowRecoveryAfterStablePeriod() {
        var controller = AdaptiveBitrateController(presetBitrateBps: 4_500_000)
        // Сначала проседаем.
        _ = controller.evaluate(measuredThroughputBps: 1_000_000, thermal: .nominal, elapsedSinceLastEvaluation: 1)
        let reduced = controller.currentBitrateBps
        // 10 секунд стабильной быстрой сети → +10%.
        var value = reduced
        for _ in 0..<10 {
            value = controller.evaluate(measuredThroughputBps: 20_000_000, thermal: .nominal, elapsedSinceLastEvaluation: 1)
        }
        XCTAssertGreaterThan(value, reduced)
        XCTAssertLessThanOrEqual(value, 4_500_000)
    }
}

final class AppLoggerRedactedTests: XCTestCase {
    func testRedactedURLHasSingleSlashes() {
        XCTAssertEqual(
            AppLogger.redacted(urlString: "rtmp://ingest.example.net/app/SECRETKEY"),
            "rtmp://ingest.example.net/app/••••")
        XCTAssertEqual(
            AppLogger.redacted(urlString: "rtmp://ingest.example.net/app"),
            "rtmp://ingest.example.net/••••")
    }
}
