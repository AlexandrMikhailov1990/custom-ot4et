import Foundation

/// Собирает FLV-теги из закодированных данных (полезная нагрузка RTMP-сообщений
/// типа 9 — видео, типа 8 — аудио).
enum FLVMuxer {
    // MARK: Video (AVC, codec id 7)

    /// AVCDecoderConfigurationRecord в теге конфигурации (packet type 0).
    static func videoConfigTag(sps: Data, pps: Data) -> Data {
        var tag = Data()
        tag.append(0x17) // keyframe | AVC
        tag.append(0x00) // AVCPacketType: sequence header
        tag.append(contentsOf: [0x00, 0x00, 0x00]) // CompositionTime = 0 (без B-frames)
        tag.append(0x01) // configurationVersion
        tag.append(sps.count > 1 ? sps[sps.startIndex + 1] : 0x64) // AVCProfileIndication
        tag.append(sps.count > 2 ? sps[sps.startIndex + 2] : 0x00) // profile_compatibility
        tag.append(sps.count > 3 ? sps[sps.startIndex + 3] : 0x1F) // AVCLevelIndication
        tag.append(0xFF) // 111111 (reserved) + 11 (lengthSizeMinusOne = 3 → 4 байта)
        tag.append(0xE1) // 111 (reserved) + 00001 (numSPS = 1)
        tag.append(contentsOf: UInt16(sps.count).bigEndianAMFBytes)
        tag.append(sps)
        tag.append(0x01) // numPPS = 1
        tag.append(contentsOf: UInt16(pps.count).bigEndianAMFBytes)
        tag.append(pps)
        return tag
    }

    /// Тег кадра: AVCPacketType=1 (NALU), payload — AVCC.
    static func videoTag(avccData: Data, isKeyFrame: Bool) -> Data {
        var tag = Data(capacity: avccData.count + 5)
        tag.append(isKeyFrame ? 0x17 : 0x27) // frameType(1=key,2=inter) | codec(7)
        tag.append(0x01)
        tag.append(contentsOf: [0x00, 0x00, 0x00]) // CTS = 0
        tag.append(avccData)
        return tag
    }

    // MARK: Audio (AAC, sound format 10)

    private static let audioHeader: UInt8 = 0xAF // AAC | 44kHz | 16-bit | stereo

    static func audioConfigTag(asc: Data) -> Data {
        var tag = Data()
        tag.append(audioHeader)
        tag.append(0x00) // AACPacketType: config
        tag.append(asc)
        return tag
    }

    static func audioTag(aacData: Data) -> Data {
        var tag = Data(capacity: aacData.count + 2)
        tag.append(audioHeader)
        tag.append(0x01) // AACPacketType: raw
        tag.append(aacData)
        return tag
    }
}
