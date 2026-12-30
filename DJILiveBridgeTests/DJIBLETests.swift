import XCTest
@testable import DJILiveBridge

/// Тесты DUML-кодека DJI BLE. Контрольные векторы сверены с проверенной
/// Go-реализацией osmo-live (те же таблицы CRC, те же команды): байт-в-байт.
final class DJIBLETests: XCTestCase {

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func bytes(_ hexString: String) -> [UInt8] {
        stride(from: 0, to: hexString.count, by: 2).map { i in
            let start = hexString.index(hexString.startIndex, offsetBy: i)
            let end = hexString.index(start, offsetBy: 2)
            return UInt8(hexString[start..<end], radix: 16)!
        }
    }

    func testPairingPacketMatchesGoVector() {
        let expected = "553304c202079280400745203238346165356238643736623333373561303461363431376164373162656133046c6f7665386f"
        XCTAssertEqual(hex(DJICommands.pairing().encoded()), expected)
    }

    func testPreparingPacketMatchesGoVector() {
        let expected = "550e04660208128c4002e11a11df"
        XCTAssertEqual(hex(DJICommands.preparing().encoded()), expected)
    }

    func testRTMPStartPacketMatchesGoVector() {
        let packet = DJICommands.rtmpStart(
            url: "rtmp://live.twitch.tv/app/live_123456_abcdef",
            resolution: .p1080, fps: .fps30, bitrateKbps: 6000)
        let expected = "5547044f02082c8c400878002e000a70170200030000002c0072746d703a2f2f6c6976652e7477697463682e74762f6170702f6c6976655f3132333435365f6162636465660951"
        XCTAssertEqual(hex(packet.encoded()), expected)
    }

    func testPocketStartStreamingPacketMatchesVector() {
        // Pocket 3 открывает RTMP-сокет только после этой команды (0x02/0x8E, seq 0xEAC9,
        // последний байт payload 0x01 = start; у stop та же команда с 0x02).
        let expected = "551304030208c9ea40028e01011a000101987e"
        XCTAssertEqual(hex(DJICommands.startStreaming().encoded()), expected)
    }

    func testEncodeParseRoundTrip() {
        let packet = DJICommands.wifiConnect(ssid: "HomeWiFi", password: "secret123")
        let wire = [UInt8](packet.encoded())
        let parsed = DUMLPacket.parse(wire)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.consumed, wire.count)
        XCTAssertEqual(parsed?.packet.target, 0x0702)
        XCTAssertEqual(parsed?.packet.cmdSet, 0x07)
        XCTAssertEqual(parsed?.packet.cmdID, 0x47)
        XCTAssertEqual(parsed?.packet.payload, packet.payload)
    }

    func testParseRejectsCorruptedCRC() {
        var wire = [UInt8](DJICommands.preparing().encoded())
        wire[wire.count - 1] ^= 0xFF
        XCTAssertNil(DUMLPacket.parse(wire))
    }

    func testParseRejectsTruncatedPacket() {
        let wire = [UInt8](DJICommands.pairing().encoded())
        XCTAssertNil(DUMLPacket.parse(Array(wire.prefix(10))))
    }

    func testResponseMatchingBySequenceBytes() {
        // Ответ камеры на pairing: seq 0x8092 → wire-байты 92 80.
        let response = DUMLPacket(target: 0x0207, sequence: 0x8092, flags: 0xC0,
                                  cmdSet: 0x07, cmdID: 0x45, payload: [0x00, 0x02])
        XCTAssertTrue(response.matches(sequence: 0x8092, cmdSet: 0x07, cmdID: 0x45))
        XCTAssertFalse(response.matches(sequence: 0x8C19, cmdSet: 0x07, cmdID: 0x46))
    }

    func testModelIdentificationFromManufacturerData() {
        // AA 08 (company 0x08AA LE) + model byte at index 2.
        XCTAssertEqual(DJIModelIdentifier.modelName(manufacturerData: Data([0xAA, 0x08, 0x20, 0x00])), "Osmo Pocket 3")
        XCTAssertEqual(DJIModelIdentifier.modelName(manufacturerData: Data([0xAA, 0x08, 0x14, 0x00])), "Osmo Action 4")
        XCTAssertEqual(DJIModelIdentifier.modelName(manufacturerData: Data([0xAA, 0x08, 0x15, 0x00])), "Osmo Action 5 Pro")
        XCTAssertNil(DJIModelIdentifier.modelName(manufacturerData: Data([0xAA, 0x08, 0x99, 0x00])))
        XCTAssertNil(DJIModelIdentifier.modelName(manufacturerData: Data([0x01, 0x02, 0x20])))
    }

    func testModelIdentificationFromName() {
        XCTAssertEqual(DJIModelIdentifier.modelName(deviceName: "Osmo Pocket 3"), "Osmo Pocket 3")
        XCTAssertEqual(DJIModelIdentifier.modelName(deviceName: "DJI Osmo Action 4"), "Osmo Action 4")
        XCTAssertNil(DJIModelIdentifier.modelName(deviceName: "Bluetooth Speaker"))
    }

    func testConfigureStepOnlyForAction456() {
        XCTAssertTrue(DJIModelIdentifier.needsConfigureStep(modelName: "Osmo Action 4"))
        XCTAssertTrue(DJIModelIdentifier.needsConfigureStep(modelName: "Osmo Action 5 Pro"))
        XCTAssertTrue(DJIModelIdentifier.needsConfigureStep(modelName: "Osmo Action 6"))
        XCTAssertFalse(DJIModelIdentifier.needsConfigureStep(modelName: "Osmo Action 3"))
        XCTAssertFalse(DJIModelIdentifier.needsConfigureStep(modelName: "Osmo Pocket 3"))
        XCTAssertTrue(DJIModelIdentifier.needsConfigureStep(modelName: "osmo action4"))
        XCTAssertFalse(DJIModelIdentifier.needsConfigureStep(modelName: nil))
    }

    func testStartConfirmationOnlyForPocket3() {
        XCTAssertTrue(DJIModelIdentifier.needsStartConfirmationStep(modelName: "Osmo Pocket 3"))
        XCTAssertTrue(DJIModelIdentifier.needsStartConfirmationStep(modelName: "Osmo Pocket3"))
        XCTAssertTrue(DJIModelIdentifier.needsStartConfirmationStep(modelName: "osmo pocket 3"))
        XCTAssertTrue(DJIModelIdentifier.needsStartConfirmationStep(modelName: "POCKET3"))
        XCTAssertFalse(DJIModelIdentifier.needsStartConfirmationStep(modelName: "Osmo Action 4"))
        XCTAssertFalse(DJIModelIdentifier.needsStartConfirmationStep(modelName: "Osmo Action 3"))
        XCTAssertFalse(DJIModelIdentifier.needsStartConfirmationStep(modelName: nil))
    }

    func testPresetMapping() {
        XCTAssertEqual(DJIStreamResolution(preset: .economy), .p720)
        XCTAssertEqual(DJIStreamResolution(preset: .balanced), .p1080)
        XCTAssertEqual(DJIStreamResolution(preset: .maximum), .p1080)
        XCTAssertEqual(DJIStreamFPS(preset: .balanced), .fps30)
    }
}
