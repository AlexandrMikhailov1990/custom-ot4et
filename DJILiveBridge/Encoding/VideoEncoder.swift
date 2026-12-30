import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Один закодированный кадр H.264 в формате AVCC (префиксы длины, без start code'ов).
struct EncodedVideoFrame {
    /// Набор length-prefixed NAL units (формат для FLV/AVC).
    let data: Data
    let isKeyFrame: Bool
    let ptsMs: Int
}

// MARK: - Парсер Annex B (чистая логика, покрыта юнит-тестами)

enum H264AnnexBParser {
    /// Разбивает Annex B поток на NAL units без стартовых кодов.
    static func split(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var nals: [Data] = []
        var nalStart: Int?

        func finishNal(until end: Int) {
            guard let start = nalStart, end > start else { return }
            nals.append(Data(bytes[start..<end]))
        }

        var index = 0
        while index + 2 < bytes.count {
            // Ищем 00 00 01 или 00 00 00 01.
            if bytes[index] == 0, bytes[index + 1] == 0 {
                if bytes[index + 2] == 1 {
                    finishNal(until: index)
                    nalStart = index + 3
                    index += 3
                    continue
                }
                if index + 3 < bytes.count, bytes[index + 3] == 1 {
                    finishNal(until: index)
                    nalStart = index + 4
                    index += 4
                    continue
                }
            }
            index += 1
        }
        finishNal(until: bytes.count)
        return nals
    }

    /// Конвертирует Annex B в AVCC: каждый NAL с 4-байтовым big-endian префиксом длины.
    static func toAVCC(_ data: Data) -> Data {
        var result = Data()
        for nal in split(data) {
            result.append(contentsOf: UInt32(nal.count).bigEndianAMFBytes)
            result.append(nal)
        }
        return result
    }

    static func nalType(_ nal: Data) -> UInt8 {
        nal.first.map { $0 & 0x1F } ?? 0
    }
}

// MARK: - Аппаратный кодер H.264 (VideoToolbox)

/// Кодирует кадры один раз; результат веерно расходится на все RTMP-клиенты (F-07).
/// Разрешение/частота/GOP задаются пресетом; битрейт меняется на лету (адаптация, F-06).
final class VideoEncoder {
    private let preset: QualityPreset
    private let queue = DispatchQueue(label: "encoder.video")
    private var session: VTCompressionSession?
    private var lastParameterSetsHash: Int = 0

    /// Вызывается на `queue`.
    var onEncoded: ((EncodedVideoFrame) -> Void)?
    /// SPS/PPS изменились — нужно отправить новый AVC-config всем клиентам. Вызывается на `queue`.
    var onNewParameterSets: ((_ sps: Data, _ pps: Data) -> Void)?

    private(set) var currentBitrateBps: Int
    private let ciContext = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])

    init(preset: QualityPreset) {
        self.preset = preset
        self.currentBitrateBps = preset.videoBitrateBps
    }

    func start() throws {
        try queue.sync {
            var newSession: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(preset.width),
                height: Int32(preset.height),
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: videoEncoderOutputCallback,
                refcon: Unmanaged.passUnretained(self).toOpaque(),
                compressionSessionOut: &newSession)
            guard status == noErr, let newSession else {
                throw VideoEncoderError.createFailed(status: status)
            }
            session = newSession
            setProperty(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
            setProperty(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
            setProperty(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
            setProperty(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: currentBitrateBps))
            setProperty(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: preset.keyframeIntervalFrames))
            setProperty(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: preset.keyframeIntervalSeconds))
            setProperty(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: preset.fps))
            VTCompressionSessionPrepareToEncodeFrames(newSession)
        }
    }

    func stop() {
        queue.sync {
            if let session {
                VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(session)
                self.session = nil
            }
        }
    }

    /// Смена битрейта на лету (адаптивный битрейт / перегрев).
    func setBitrate(_ bitrateBps: Int) {
        queue.async { [weak self] in
            guard let self, let session else { return }
            guard bitrateBps != currentBitrateBps else { return }
            currentBitrateBps = bitrateBps
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateBps))
        }
    }

    /// Подать кадр на кодирование. Вызывать можно с любой очереди.
    func encode(pixelBuffer: CVPixelBuffer, pts: CMTime?) {
        queue.async { [weak self] in
            guard let self, let session = self.session else { return }
            let buffer = resizeIfNeeded(pixelBuffer)
            let timestamp = pts ?? .invalid
            let status = VTCompressionSessionEncodeFrame(
                session, imageBuffer: buffer,
                presentationTimeStamp: timestamp,
                duration: .invalid,
                frameProperties: nil,
                sourceFrameRefcon: nil,
                infoFlagsOut: nil)
            if status != noErr {
                AppLogger.shared.log("VTCompressionSessionEncodeFrame: \(status)", category: "encoder")
            }
        }
    }

    // MARK: queue

    /// Ключевой кадр в AVCC: первый NAL — IDR (тип 5) или SPS (тип 7).
    /// (Attachment API CMSampleBufferGetAttachment в новом SDK недоступен из Swift.)
    private func containsKeyFrameNAL(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 5 else { return false }
            var offset = 0
            while offset + 4 < raw.count {
                let len = Int(base[offset]) << 24 | Int(base[offset + 1]) << 16
                    | Int(base[offset + 2]) << 8 | Int(base[offset + 3])
                guard len > 0, offset + 4 < raw.count else { return false }
                let nalType = base[offset + 4] & 0x1F
                if nalType == 5 || nalType == 7 { return true }
                offset += 4 + len
            }
            return false
        }
    }

    fileprivate func handleEncoded(_ sampleBuffer: CMSampleBuffer) {
        let status = CMSampleBufferGetDataBuffer(sampleBuffer).map { blockBuffer -> (Data, Bool) in
            var dataPointer: UnsafeMutablePointer<CChar>?
            var totalLength = 0
            let copyStatus = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                                         totalLengthOut: &totalLength, dataPointerOut: &dataPointer)
            guard copyStatus == kCMBlockBufferNoErr, let dataPointer, totalLength > 0 else {
                return (Data(), false)
            }
            let raw = Data(bytes: UnsafeRawPointer(dataPointer), count: totalLength)
            let isKey = containsKeyFrameNAL(raw)
            return (raw, isKey)
        }
        guard let (rawData, isKeyFrame) = status, !rawData.isEmpty else { return }

        // SPS/PPS могли измениться (первый кадр / смена параметров) — уведомить до кадра.
        if let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) {
            extractParameterSets(formatDescription: formatDescription)
        }

        let seconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        let ptsMs = seconds.isFinite && seconds > 0 ? Int(seconds * 1000) : 0
        // VideoToolbox отдаёт кадры УЖЕ в AVCC (4-байтовые префиксы длины) — именно
        // тот формат, что нужен FLV. Конвертер AnnexB→AVCC здесь всё портил: искал
        // start code'ы в AVCC-данных и для большинства кадров возвращал пустой результат.
        onEncoded?(EncodedVideoFrame(data: rawData,
                                     isKeyFrame: isKeyFrame,
                                     ptsMs: ptsMs))
    }

    private func extractParameterSets(formatDescription: CMFormatDescription) {
        var spsPointer: UnsafePointer<UInt8>!
        var spsSize = 0
        var ppsPointer: UnsafePointer<UInt8>!
        var ppsSize = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formatDescription, parameterSetIndex: 0, parameterSetPointerOut: &spsPointer, parameterSetSizeOut: &spsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
              CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formatDescription, parameterSetIndex: 1, parameterSetPointerOut: &ppsPointer, parameterSetSizeOut: &ppsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
              spsPointer != nil, ppsPointer != nil, spsSize > 0, ppsSize > 0 else { return }

        let sps = Data(bytes: spsPointer, count: spsSize)
        let pps = Data(bytes: ppsPointer, count: ppsSize)
        let hash = sps.hashValue ^ pps.hashValue ^ spsSize ^ ppsSize
        guard hash != lastParameterSetsHash else { return }
        lastParameterSetsHash = hash
        onNewParameterSets?(sps, pps)
    }

    private func setProperty(_ key: CFString, _ value: CFTypeRef) {
        guard let session else { return }
        VTSessionSetProperty(session, key: key, value: value)
    }

    /// VideoToolbox ожидает буферы ровно размера пресета; при несовпадении
    /// (камера 4K, Mock 640×360) масштабируем через CoreImage.
    private func resizeIfNeeded(_ pixelBuffer: CVPixelBuffer) -> CVPixelBuffer {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width != preset.width || height != preset.height else { return pixelBuffer }

        var output: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelBufferFormat(pixelBuffer),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, preset.width, preset.height,
                                  CVPixelBufferGetPixelFormatType(pixelBuffer),
                                  attributes as CFDictionary, &output) == kCVReturnSuccess,
              let output else { return pixelBuffer }

        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let scaleX = CGFloat(preset.width) / CGFloat(width)
        let scaleY = CGFloat(preset.height) / CGFloat(height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            .cropped(to: CGRect(x: 0, y: 0, width: preset.width, height: preset.height))
        ciContext.render(scaled, to: output)
        return output
    }

    private func pixelBufferFormat(_ buffer: CVPixelBuffer) -> OSType {
        CVPixelBufferGetPixelFormatType(buffer)
    }
}

enum VideoEncoderError: LocalizedError {
    case createFailed(status: OSStatus)
    var errorDescription: String? {
        if case .createFailed(let status) = self { return "Не удалось создать видеокодер (код \(status))." }
        return nil
    }
}

// VTCompressionOutputCallback — C-функция; refCon — Unmanaged<VideoEncoder>.
private let videoEncoderOutputCallback: VTCompressionOutputCallback = { refCon, _, status, _, sampleBuffer in
    guard status == noErr, let refCon, let sampleBuffer else { return }
    let encoder = Unmanaged<VideoEncoder>.fromOpaque(refCon).takeUnretainedValue()
    encoder.handleEncoded(sampleBuffer)
}
