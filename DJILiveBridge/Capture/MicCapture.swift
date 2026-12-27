import AVFoundation
import Foundation

/// Захват аудио с микрофона iPhone (или гарнитуры USB-C/Lightning — F-15).
/// Выдаёт PCM Float32, 48 кГц, стерео (моно дублируется в оба канала) —
/// формат входа AudioEncoder. Конвертация из нативного формата движка
/// выполняется AVAudioConverter при необходимости.
final class MicCaptureService {
    var onAudioFrame: ((AudioPCMFrame) -> Void)?

    private let engine = AVAudioEngine()
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: 48_000, channels: 2, interleaved: false)!
    private var converter: AVAudioConverter?
    private var isRunning = false

    func start() throws {
        // Разрешение на микрофон.
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            let sem = DispatchSemaphore(value: 0)
            var granted = false
            AVCaptureDevice.requestAccess(for: .audio) { value in
                granted = value
                sem.signal()
            }
            sem.wait()
            guard granted else { throw CameraBridgeError.permissionDenied }
        default:
            throw CameraBridgeError.permissionDenied
        }

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        let frameCapacity = AVAudioFrameCount(48000 * 0.1)
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.handle(buffer: buffer, frameCapacity: frameCapacity)
        }
        try engine.start()
        isRunning = true
        AppLogger.shared.log("Микрофон запущен (\(inputFormat.sampleRate) Гц, \(inputFormat.channelCount) кан.)", category: "audio")
    }

    func stop() {
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false
    }

    private func handle(buffer: AVAudioPCMBuffer, frameCapacity: AVAudioFrameCount) {
        let output: AVAudioPCMBuffer
        if buffer.format == targetFormat, let floats = buffer.floatChannelData {
            // Форматы совпали — просто интерливим.
            let frames = Int(buffer.frameLength)
            var samples = [Float](repeating: 0, count: frames * 2)
            for frame in 0..<frames {
                samples[frame * 2] = floats[0][frame]
                samples[frame * 2 + 1] = frames > 0 && buffer.format.channelCount > 1 ? floats[1][frame] : floats[0][frame]
            }
            onAudioFrame?(AudioPCMFrame(samples: samples, channels: 2, sampleRate: 48_000))
            return
        }
        guard let converter,
              let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frameCapacity) else { return }
        var error: NSError?
        var fed = false
        converter.convert(to: converted, error: &error) { _, outStatus in
            if fed {
                outStatus.pointee = .endOfStream
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard error == nil, converted.frameLength > 0, let floats = converted.floatChannelData else { return }
        let frames = Int(converted.frameLength)
        var samples = [Float](repeating: 0, count: frames * 2)
        for frame in 0..<frames {
            samples[frame * 2] = floats[0][frame]
            samples[frame * 2 + 1] = converted.format.channelCount > 1 ? floats[1][frame] : floats[0][frame]
        }
        onAudioFrame?(AudioPCMFrame(samples: samples, channels: 2, sampleRate: 48_000))
    }
}
