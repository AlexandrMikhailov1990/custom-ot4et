import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// MARK: - Кадры от источника видео/аудио

struct VideoFrame {
    let pixelBuffer: CVPixelBuffer
    /// Presentation timestamp кадра (от захвата), если доступен.
    let pts: CMTime?
}

struct AudioPCMFrame {
    /// Интерливированные Float-семплы, [-1, 1].
    let samples: [Float]
    let channels: Int
    let sampleRate: Double
}

enum CameraConnectionState: Equatable {
    case disconnected
    case discovering
    case connected
    case unavailable(reason: String)
    case failed(message: String)
}

enum CameraBridgeError: LocalizedError {
    case permissionDenied
    case noDevice
    case sdkNotLinked
    case directRTMPUnsupported
    case directRTMPFailed(String)
    /// Прямой стрим с DJI-камеры работает на одно назначение (камера шлёт один RTMP сама).
    case djiDirectNeedsSingleDestination
    /// Для прямого стрима с DJI нужны SSID/пароль Wi-Fi, в которую выйдет камера.
    case djiWiFiCredentialsMissing

    var errorDescription: String? {
        switch self {
        case .permissionDenied: return "Нет доступа к камере. Разрешите доступ в Настройках iOS."
        case .noDevice: return "Камера не найдена."
        case .sdkNotLinked: return "DJI Mobile SDK не подключён к проекту (см. README, раздел интеграции DJI)."
        case .directRTMPUnsupported: return "Прямая RTMP-трансляция с камеры недоступна для этого источника."
        case .directRTMPFailed(let message): return "Прямой стрим с камеры: \(message)"
        case .djiDirectNeedsSingleDestination: return "Прямая трансляция с камеры DJI возможна только на одно назначение. Для мультистрима выберите камеру iPhone."
        case .djiWiFiCredentialsMissing: return "Для камеры DJI укажите SSID и пароль Wi-Fi (камера сама выйдет в эту сеть и начнёт стрим)."
        }
    }
}

/// Абстракция источника видео (6.2 CameraBridge).
/// Реализации: DJICameraBridge (DJI MSDK), IPhoneCameraBridge (AVFoundation),
/// MockCameraBridge (симулятор/тест локального RTMP-сервера).
protocol CameraBridge: AnyObject {
    var state: CameraConnectionState { get }
    var onStateChange: ((CameraConnectionState) -> Void)? { get set }
    var deviceName: String { get }
    /// Уровень заряда, % (nil — неизвестно).
    var batteryLevel: Int? { get }

    var onVideoFrame: ((VideoFrame) -> Void)? { get set }
    var onAudioFrame: ((AudioPCMFrame) -> Void)? { get set }

    /// Слой превью для AVFoundation-источников (iPhone). Для DJI/Mock — nil,
    /// UI показывает кадры через `StreamSession.previewImage`.
    var previewLayer: AVCaptureVideoPreviewLayer? { get }

    func start() throws
    func stop()

    /// Вариант A (6.3): камера сама шлёт RTMP (DJI по BLE-команде, без Mobile SDK) —
    /// iPhone не кодирует видео. Только одно назначение и только RTMP.
    var supportsDirectRTMP: Bool { get }
    func startDirectRTMP(url: URL, completion: @escaping (Result<Void, Error>) -> Void)
    func stopDirectRTMP()
}

extension CameraBridge {
    var previewLayer: AVCaptureVideoPreviewLayer? { nil }
    var batteryLevel: Int? { nil }
    var supportsDirectRTMP: Bool { false }

    func startDirectRTMP(url: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        completion(.failure(CameraBridgeError.directRTMPUnsupported))
    }

    func stopDirectRTMP() {}
}

// MARK: - Mock-камера для симулятора и локального RTMP-теста

/// Генерирует синтетические кадры 640×360 с движущимся градиентом.
/// Позволяет проверить весь путь capture→encode→RTMP без реального устройства.
final class MockCameraBridge: NSObject, CameraBridge {
    var state: CameraConnectionState = .disconnected {
        didSet { onStateChange?(state) }
    }
    var onStateChange: ((CameraConnectionState) -> Void)?
    var onVideoFrame: ((VideoFrame) -> Void)?
    var onAudioFrame: ((AudioPCMFrame) -> Void)?
    let deviceName = "Mock-камера (симулятор)"
    var batteryLevel: Int? { 87 }

    private let queue = DispatchQueue(label: "mock.camera")
    private var timer: DispatchSourceTimer?
    private var frameIndex = 0

    func start() throws {
        state = .connected
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33))
        timer.setEventHandler { [weak self] in self?.emitFrame() }
        self.timer = timer
        timer.resume()
        AppLogger.shared.log("Mock-камера запущена", category: "capture")
    }

    func stop() {
        timer?.cancel()
        timer = nil
        if state != .disconnected { state = .disconnected }
    }

    private func emitFrame() {
        guard let buffer = makePixelBuffer() else { return }
        onVideoFrame?(VideoFrame(pixelBuffer: buffer, pts: CMTime(seconds: Double(frameIndex) / 30.0, preferredTimescale: 90000)))
        frameIndex += 1
    }

    private func makePixelBuffer() -> CVPixelBuffer? {
        let width = 640
        let height = 360
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                         kCVPixelFormatType_32BGRA, attributes as CFDictionary,
                                         &pixelBuffer)
        guard status == kCVReturnSuccess, let pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let phase = frameIndex % width
        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt32.self)
            for x in 0..<width {
                let r = UInt8((x + phase) % 256)
                let g = UInt8((y * 255) / height)
                let b = UInt8(255 - (x * 255) / width)
                // BGRA little-endian -> UInt32 0xAARRGGBB при чтении как UInt32 LE хранится как ABGR...
                // Пишем напрямую по байтам через pointer-to-UInt8 представление строки:
                row[x] = UInt32(b) | UInt32(g) << 8 | UInt32(r) << 16 | UInt32(0xFF) << 24
            }
        }
        return pixelBuffer
    }
}
