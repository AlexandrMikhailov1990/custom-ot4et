import AudioToolbox
import Foundation

/// Кодирует PCM (48 кГц, стерео, Float32, интерливированный) в AAC-LC
/// через AudioConverter. Один кадр AAC = 1024 сэмпла на канал.
final class AudioEncoder {
    /// Вызывается при каждом готовом пакете AAC (на вызывающей очереди).
    var onEncoded: ((_ aacData: Data, _ ptsMs: Int) -> Void)?
    /// AudioSpecificConfig для FLV-тега конфигурации.
    let audioSpecificConfig: Data

    private let sampleRate = 48_000
    private let channels = 2
    private let framesPerPacket = 1024

    private var converter: AudioConverterRef?
    private var pendingSamples: [Float] = []
    private var totalFramesFed = 0

    init(bitrateBps: Int = 128_000) {
        // AAC LC, 48 кГц (индекс 3), стерео (2): 0x1190.
        audioSpecificConfig = Data([0x11, 0x90])

        let inputFormat = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var outputFormat = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0,
            mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)

        var converterRef: AudioConverterRef?
        var mutableInput = inputFormat
        let status = AudioConverterNew(&mutableInput, &outputFormat, &converterRef)
        if status != noErr {
            AppLogger.shared.log("AudioConverterNew: \(status)", category: "audio")
            return
        }
        converter = converterRef
        var rate = UInt32(bitrateBps)
        AudioConverterSetProperty(converterRef!, kAudioConverterEncodeBitRate,
                                  UInt32(MemoryLayout<UInt32>.size), &rate)
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
    }

    /// Подать интерливированные Float-семплы (48 кГц стерео).
    func feedInterleaved(_ samples: [Float]) {
        guard converter != nil else { return }
        pendingSamples.append(contentsOf: samples)
        totalFramesFed += samples.count / channels
        let samplesPerPacket = framesPerPacket * channels
        while pendingSamples.count >= samplesPerPacket {
            let chunk = Array(pendingSamples.prefix(samplesPerPacket))
            pendingSamples.removeFirst(samplesPerPacket)
            encodeChunk(chunk)
        }
    }

    // MARK: private

    private func encodeChunk(_ samples: [Float]) {
        guard let converter else { return }
        // Входной блок: отдаём ровно один пакет (2048 флоатов) из переданного чанка.
        let inputCallback: AudioConverterComplexInputProc = { _, ioNumberDataPackets, ioData, _, userData in
            guard let userData else { return noErr }
            let box = Unmanaged<AudioInputBox>.fromOpaque(userData).takeUnretainedValue()
            let framesToRead = min(Int(ioNumberDataPackets.pointee), box.remainingFrames)
            guard framesToRead > 0 else {
                ioNumberDataPackets.pointee = 0
                return noErr
            }
            ioNumberDataPackets.pointee = UInt32(framesToRead)
            let floatOffset = box.offsetFrames * 2
            let count = framesToRead * 2
            box.samples.withUnsafeBufferPointer { source in
                guard let destination = ioData.pointee.mBuffers.mData,
                      let base = source.baseAddress else { return }
                memcpy(destination, base.advanced(by: floatOffset), count * MemoryLayout<Float>.size)
            }
            ioData.pointee.mBuffers.mDataByteSize = UInt32(count * MemoryLayout<Float>.size)
            box.offsetFrames += framesToRead
            box.remainingFrames -= framesToRead
            return noErr
        }

        let box = AudioInputBox(samples: samples, remainingFrames: framesPerPacket)
        let refCon = Unmanaged.passUnretained(box).toOpaque()

        var outputBufferStorage = [UInt8](repeating: 0, count: 8192)
        var packetDescription = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: 0)
        var packetsToEncode: UInt32 = 1
        let ptsMs = Int(Double(totalFramesFed - framesPerPacket) / Double(sampleRate) * 1000)

        let status = outputBufferStorage.withUnsafeMutableBufferPointer { storage -> OSStatus in
            var bufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: UInt32(channels),
                                      mDataByteSize: UInt32(storage.count),
                                      mData: storage.baseAddress))
            return AudioConverterFillComplexBuffer(
                converter, inputCallback, refCon,
                &packetsToEncode, &bufferList, &packetDescription)
        }
        guard status == noErr, packetDescription.mDataByteCount > 0 else { return }
        let data = Data(bytes: outputBufferStorage, count: Int(packetDescription.mDataByteCount))
        onEncoded?(data, max(0, ptsMs))
    }
}

/// Контекст входного колбэка AudioConverter (передаётся через refCon).
private final class AudioInputBox {
    let samples: [Float]
    var remainingFrames: Int
    var offsetFrames = 0
    init(samples: [Float], remainingFrames: Int) {
        self.samples = samples
        self.remainingFrames = remainingFrames
    }
}
