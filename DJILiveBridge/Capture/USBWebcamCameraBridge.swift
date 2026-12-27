import AVFoundation
import CoreVideo
import Foundation
import UIKit

/// USB UVC-камера (например, Osmo Pocket 3 в режиме веб-камеры) как источник кадров
/// для Варианта B: кадры идут в onVideoFrame → кодер → мультистрим.
///
/// Платформенное ограничение: внешние USB-камеры AVFoundation поддерживает только
/// на iPad (iOS 17+). На iPhone DiscoverySession с .external устройства не возвращает
/// (подтверждено Apple DTS) — там работает BLE-путь DJICameraBridge.
final class USBWebcamCameraBridge: NSObject, CameraBridge {
    var state: CameraConnectionState = .disconnected {
        didSet { onStateChange?(state) }
    }
    var onStateChange: ((CameraConnectionState) -> Void)?
    var onVideoFrame: ((VideoFrame) -> Void)?
    var onAudioFrame: ((AudioPCMFrame) -> Void)?

    private(set) var deviceName = "USB-камера"
    private(set) var previewLayer: AVCaptureVideoPreviewLayer?

    var preferredSessionPreset: AVCaptureSession.Preset = .hd1280x720

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "usb.capture.session")
    private let videoOutput = AVCaptureVideoDataOutput()
    private var isRunning = false

    func start() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            let reason = "USB-камеры поддерживаются только на iPad с iOS 17+. На iPhone используйте прямое подключение DJI по Bluetooth."
            state = .unavailable(reason: reason)
            throw CameraBridgeError.noDevice
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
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
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            previewLayer = layer
            session.startRunning()
            isRunning = true
        }
        state = .connected
        AppLogger.shared.log("USB-камера запущена: \(deviceName)", category: "capture")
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
        // Тип .external появился в iOS 17; на deployment target 16 собираем через rawValue —
        // на старых системах поиск просто вернёт пустой список.
        let externalType = AVCaptureDevice.DeviceType(rawValue: "AVCaptureDeviceTypeExternal")
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [externalType], mediaType: .video, position: .unspecified)
        guard let device = discovery.devices.first else {
            throw CameraBridgeError.noDevice
        }
        deviceName = device.localizedName

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        guard session.canAddInput(try AVCaptureDeviceInput(device: device)) else {
            throw CameraBridgeError.noDevice
        }
        session.addInput(try AVCaptureDeviceInput(device: device))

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

extension USBWebcamCameraBridge: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        onVideoFrame?(VideoFrame(pixelBuffer: pixelBuffer, pts: pts.isValid ? pts : nil))
    }
}
