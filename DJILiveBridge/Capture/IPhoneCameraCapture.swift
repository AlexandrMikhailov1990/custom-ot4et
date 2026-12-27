import AVFoundation
import CoreVideo
import Foundation

/// Захват видео со встроенной камеры iPhone (AVFoundation).
/// Это полностью рабочий источник для Варианта B (6.3) и резервный fallback
/// при недоступности DJI-камеры. Аудио в этом классе не захватывается —
/// за него отвечает MicCapture (как и для DJI-источника).
final class IPhoneCameraBridge: NSObject, CameraBridge {
    var state: CameraConnectionState = .disconnected {
        didSet { onStateChange?(state) }
    }
    var onStateChange: ((CameraConnectionState) -> Void)?
    var onVideoFrame: ((VideoFrame) -> Void)?
    var onAudioFrame: ((AudioPCMFrame) -> Void)?

    let deviceName = "Камера iPhone"
    private(set) var previewLayer: AVCaptureVideoPreviewLayer?

    /// Пресет разрешения сессии; StreamSession выставляет по пресету качества.
    var preferredSessionPreset: AVCaptureSession.Preset = .hd1280x720

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "capture.session")
    private let videoOutput = AVCaptureVideoDataOutput()
    private var isRunning = false

    func start() throws {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            // Синхронный запрос приемлем при старте эфира: показываем системный диалог.
            let sem = DispatchSemaphore(value: 0)
            var granted = false
            AVCaptureDevice.requestAccess(for: .video) { value in
                granted = value
                sem.signal()
            }
            sem.wait()
            guard granted else {
                state = .unavailable(reason: "Доступ к камере запрещён")
                throw CameraBridgeError.permissionDenied
            }
        default:
            state = .unavailable(reason: "Доступ к камере запрещён")
            throw CameraBridgeError.permissionDenied
        }

        try sessionQueue.sync {
            try configureSessionLocked()
            // Слой создаём синхронно: StreamSession читает его сразу после start().
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            previewLayer = layer
            session.startRunning()
            isRunning = true
        }
        state = .connected
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self, isRunning else { return }
            session.stopRunning()
            isRunning = false
        }
        if state != .disconnected { state = .disconnected }
    }

    // sessionQueue
    private func configureSessionLocked() throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        let device: AVCaptureDevice?
        if let back = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) {
            device = back
        } else {
            device = AVCaptureDevice.default(for: .video)
        }
        guard let device else { throw CameraBridgeError.noDevice }

        guard session.canAddInput(try AVCaptureDeviceInput(device: device)) else {
            throw CameraBridgeError.noDevice
        }
        let input = try AVCaptureDeviceInput(device: device)
        session.addInput(input)

        if session.canSetSessionPreset(preferredSessionPreset) {
            session.sessionPreset = preferredSessionPreset
        }

        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        videoOutput.alwaysDiscardsLateFrames = true
        guard session.canAddOutput(videoOutput) else { throw CameraBridgeError.noDevice }
        session.addOutput(videoOutput)
        videoOutput.setSampleBufferDelegate(self, queue: sessionQueue)
    }
}

extension IPhoneCameraBridge: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        onVideoFrame?(VideoFrame(pixelBuffer: pixelBuffer, pts: pts.isValid ? pts : nil))
    }
}
