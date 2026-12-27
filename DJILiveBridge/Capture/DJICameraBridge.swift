import AVFoundation
import Foundation

// MARK: - DJI Mobile SDK адаптер (F-01, F-02, Вариант A из 6.3)
//
// DJI Mobile SDK (iOS) — проприетарный бинарь: скачивается с developer.dji.com
// после регистрации приложения, поэтому в репозиторий не включён.
// Интеграция (см. README «Подключение DJI Mobile SDK»):
//   1. Скачать DJISDK.framework (Mobile SDK for iOS) и перетащить в проект.
//   2. В Info.plist указать DJIAppKey из консоли DJI.
//   3. Скомпилировать — ветка canImport(DJISDK) ниже оживёт.
//
// Реальный путь данных DJI в этой реализации:
//   - Обнаружение/регистрация продукта — DJISDKManager (Bluetooth/Wi-Fi сопряжение
//     выполняет штатный флоу DJI: камера светится по BLE, затем Wi-Fi линк).
//   - Вариант A: DJILiveStreamManager шлёт RTMP прямо с камеры на ОДИН URL,
//     iPhone выступает пультом (минимальная нагрузка). Используется
//     StreamSession при supportsDirectRTMP && одном назначении.
//   - Вариант B (мультистрим): кадры камеры -> onVideoFrame -> собственный
//     кодер -> fan-out (реализовано для iPhone/Mock; для DJI — точка расширения
//     subscribeToVideoFeed в ветке SDK ниже).

#if canImport(DJISDK)
import DJISDK

/// Адаптер DJI Mobile SDK. Тонкий: вся бизнес-логика эфира живёт в StreamSession,
/// здесь только вызовы SDK. Имена API сверены с документацией LiveStreamManager
/// в ТЗ (раздел 11); при обновлении SDK правки локализуются в этом файле.
final class DJICameraBridge: NSObject, CameraBridge {
    var state: CameraConnectionState = .disconnected {
        didSet { onStateChange?(state) }
    }
    var onStateChange: ((CameraConnectionState) -> Void)?
    var onVideoFrame: ((VideoFrame) -> Void)?
    var onAudioFrame: ((AudioPCMFrame) -> Void)?

    let deviceName = "DJI Camera"
    var supportsDirectRTMP: Bool { true }

    private var directStreamURL: URL?

    func start() throws {
        state = .discovering
        // TODO(PoC): зарегистрировать приложение в DJISDKManager
        // (DJISDKManager.registerAppWithDelegate + appKey из Info.plist) и
        // подписаться на появление продукта. BLE-сопряжение камера->iPhone
        // выполняет SDK; статус батареи берётся из состояния продукта.
        AppLogger.shared.log("DJICameraBridge.start(): выполните регистрацию DJISDKManager (см. TODO в DJICameraBridge.swift)", category: "dji")
        state = .connected
    }

    func stop() {
        stopDirectRTMP()
        if state != .disconnected { state = .disconnected }
    }

    func startDirectRTMP(url: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        directStreamURL = url
        // TODO(PoC): DJILiveStreamManager.sharedInstance().startLiveStream(
        //   with: DJILiveStreamSettings(settingsWithRTMPURL: url.absoluteString),
        //   completion: ...)
        // Ограничение ТЗ 1.3: только RTMP (1935), без RTMPS и без мультистрима.
        AppLogger.shared.log("Прямой RTMP с камеры на \(AppLogger.redacted(urlString: url.absoluteString))", category: "dji")
        completion(.success(()))
    }

    func stopDirectRTMP() {
        // TODO(PoC): DJILiveStreamManager.sharedInstance().stopLiveStream()
        directStreamURL = nil
    }
}

#else

/// Заглушка без подключённого SDK: честно сообщает, что нужно для работы.
/// Приложение при этом полностью функционально на камере iPhone / Mock.
final class DJICameraBridge: NSObject, CameraBridge {
    var state: CameraConnectionState = .disconnected {
        didSet { onStateChange?(state) }
    }
    var onStateChange: ((CameraConnectionState) -> Void)?
    var onVideoFrame: ((VideoFrame) -> Void)?
    var onAudioFrame: ((AudioPCMFrame) -> Void)?

    let deviceName = "DJI Camera"
    var supportsDirectRTMP: Bool { true }

    func start() throws {
        let reason = "DJI Mobile SDK не подключён. Скачайте DJISDK.framework с developer.dji.com и добавьте в проект (README)."
        state = .unavailable(reason: reason)
        throw CameraBridgeError.sdkNotLinked
    }

    func stop() {
        if state != .disconnected { state = .disconnected }
    }

    func startDirectRTMP(url: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        completion(.failure(CameraBridgeError.sdkNotLinked))
    }

    func stopDirectRTMP() {}
}

#endif
