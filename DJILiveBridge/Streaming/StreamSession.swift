import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import UIKit

/// Оркестратор эфира: capture → encode (один раз) → fan-out на RTMP-клиентов (F-07).
/// Мониторинг битрейта/egress, адаптация битрейта, thermal-state, статусы назначений.
@MainActor
final class StreamSession: ObservableObject {
    enum CameraSource: String, CaseIterable {
        case dji = "Камера DJI"
        case iphone = "Камера iPhone"
        case usb = "USB-камера (iPad)"
        case mock = "Mock (симулятор)"
    }

    enum AudioSource: String, CaseIterable {
        case none = "Без звука"
        case microphone = "Микрофон iPhone"
        case camera = "Микрофон камеры"
        case mix = "Камера + iPhone"
    }

    struct Config {
        var cameraSource: CameraSource
        var audioSource: AudioSource
        var preset: QualityPreset
        /// Готовые publish-URL (с ключами из Keychain) по id назначений.
        var destinations: [(destination: StreamDestination, publishURL: URL)]
        /// Wi-Fi для прямого стрима с DJI-камеры (камера сама выходит в эту сеть).
        /// Пароль передаётся в мост только на время старта и не логируется.
        var djiWiFi: (ssid: String, password: String)? = nil
    }

    // MARK: Публикуемое состояние для UI

    @Published private(set) var isLive = false
    @Published private(set) var isStarting = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var destinationStates: [UUID: DestinationRuntimeState] = [:]
    @Published private(set) var cameraStateText: String = "Камера не подключена"
    @Published private(set) var cameraBatteryPercent: Int?
    /// Суммарный исходящий трафик (все назначения), бит/с.
    @Published private(set) var measuredEgressBps: Int = 0
    /// Целевой битрейт видеокодера, бит/с (меняется адаптацией).
    @Published private(set) var currentVideoBitrateBps: Int = 0
    @Published private(set) var warningText: String?
    @Published var errorMessage: String?
    /// Назначения текущего эфира (единый чат стартует именно по ним).
    @Published private(set) var activeDestinations: [StreamDestination] = []

    /// Превью для источников без AVCaptureVideoPreviewLayer (DJI/Mock), ~10 fps.
    @Published private(set) var previewImage: CGImage?
    /// Слой превью для камеры iPhone.
    @Published private(set) var previewLayer: AVCaptureVideoPreviewLayer?

    var isMuted = false {
        didSet {
            if isMuted { AppLogger.shared.log("Аудио приглушено пользователем", category: "session") }
        }
    }

    // MARK: Внутреннее состояние

    private var bridge: CameraBridge?
    private var micCapture: MicCaptureService?
    nonisolated(unsafe) private var videoEncoder: VideoEncoder?
    private var audioEncoder: AudioEncoder?
    private var clients: [UUID: RTMPClient] = [:]
    private var destinationsByID: [UUID: StreamDestination] = [:]
    nonisolated(unsafe) private var activeConfig: Config?
    private var directMode = false
    /// Подавление превью‑кадров на время остановки (500‑мс дебаунс не нужен — флаг сбрасывается в stop()).
    private var suppressPreviewFrames = false

    private let sessionQueue = DispatchQueue(label: "stream.session", qos: .userInitiated)
    nonisolated(unsafe) private var lastVideoConfigTag: Data?
    nonisolated(unsafe) private var lastAudioConfigTag: Data?
    /// Локальный RTMP-релей прямого режима DJI (sessionQueue/MainActor).
    nonisolated(unsafe) private var relayServer: RTMPRelayServer?
    /// База таймстампов релейного потока камеры (sessionQueue).
    nonisolated(unsafe) private var relayBaseTimestampMs: UInt32?
    private var audioSource: AudioSource = .none

    // Аудио-микшер: буферы по источникам, на вход кодера — 48 кГц стерео.
    private var micPending: [Float] = []
    private var cameraPending: [Float] = []

    private var startUptime: DispatchTime?
    private var elapsedTimer: Timer?
    private var statsTimer: Timer?
    private var lastStatsUptime: DispatchTime = .now()
    private var adaptive: AdaptiveBitrateController?

    private let previewContext = CIContext()
    nonisolated(unsafe) private var lastPreviewUptime: DispatchTime = .now()
    /// Флаг «есть AVCaptureVideoPreviewLayer» для чтения с capture‑очереди без нарушения изоляции актора.
    nonisolated(unsafe) private var previewLayerExists = false

    // MARK: Старт/стоп

    func start(config: Config) {
        guard !isLive, !isStarting else { return }
        isStarting = true
        errorMessage = nil
        activeConfig = config
        audioSource = config.audioSource
        activeDestinations = config.destinations.map(\.destination)
        destinationsByID = Dictionary(uniqueKeysWithValues: config.destinations.map { ($0.destination.id, $0.destination) })

        do {
            let bridge = try makeBridge(for: config)
            self.bridge = bridge
            bridge.onStateChange = { [weak self] state in
                Task { @MainActor in self?.cameraStateText = Self.describe(cameraState: state, source: config.cameraSource) }
            }
            bridge.onVideoFrame = { [weak self] frame in self?.handleVideoFrame(frame) }
            bridge.onAudioFrame = { [weak self] frame in self?.handleCameraAudioFrame(frame) }
            previewLayer = bridge.previewLayer
            previewLayerExists = bridge.previewLayer != nil

            // Гибридный путь (6.3): одна DJI-камера + одно назначение —
            // прямой RTMP с самой камеры по BLE-команде, без локального кодера.
            let singleDestination = config.destinations.count == 1
            directMode = config.cameraSource == .dji && singleDestination && bridge.supportsDirectRTMP

            if directMode {
                startDirectMode(bridge: bridge, config: config)
            } else {
                try startEncodedMode(bridge: bridge, config: config)
            }
        } catch {
            stop()
            failStart(error)
        }
    }

    func stop() {
        elapsedTimer?.invalidate()
        statsTimer?.invalidate()
        elapsedTimer = nil
        statsTimer = nil

        if directMode {
            bridge?.stopDirectRTMP()
        }
        relayServer?.stop()
        relayServer = nil
        relayBaseTimestampMs = nil
        bridge?.stop()
        micCapture?.stop()
        sessionQueue.async { [weak self] in
            self?.videoEncoder?.stop()
            self?.audioEncoder = nil
        }
        for client in clients.values { client.disconnect() }
        clients.removeAll()
        videoEncoder = nil
        micCapture = nil
        bridge = nil
        previewLayer = nil
        previewLayerExists = false
        previewImage = nil
        lastVideoConfigTag = nil
        lastAudioConfigTag = nil
        micPending = []
        cameraPending = []
        suppressPreviewFrames = false

        isLive = false
        isStarting = false
        activeDestinations = []
        elapsed = 0
        measuredEgressBps = 0
        currentVideoBitrateBps = 0
        warningText = nil
        for key in destinationStates.keys { destinationStates[key] = .stopped }
        cameraStateText = "Камера не подключена"
        AppLogger.shared.log("Эфир остановлен пользователем", category: "session")
    }

    /// В закодированном режиме у каждого назначения есть свой RTMP-клиент;
    /// в прямом DJI-режиме пауза по назначениям недоступна.
    var supportsDestinationPause: Bool { !clients.isEmpty }

    /// Пауза/возобновление одного назначения (F-08).
    func setDestinationPaused(_ paused: Bool, destinationID: UUID) {
        guard let client = clients[destinationID] else { return }
        if paused {
            client.pause()
        } else {
            client.resume()
        }
    }

    // MARK: Создание источника

    private func makeBridge(for config: Config) throws -> CameraBridge {
        let bridge: CameraBridge
        switch config.cameraSource {
        case .dji:
            // Прямой путь камеры: камера сама кодирует и шлёт RTMP на ОДИН адрес.
            // Для мультистрима DJI-источник недоступен — нужна камера iPhone/USB.
            guard config.destinations.count == 1 else {
                throw CameraBridgeError.djiDirectNeedsSingleDestination
            }
            guard let wifi = config.djiWiFi, !wifi.ssid.isEmpty else {
                throw CameraBridgeError.djiWiFiCredentialsMissing
            }
            let dji = DJICameraBridge()
            dji.directResolution = DJIStreamResolution(preset: config.preset)
            dji.directFPS = DJIStreamFPS(preset: config.preset)
            dji.directBitrateKbps = max(500, config.preset.videoBitrateBps / 1000)
            DJIBLESession.shared.wifiSSID = wifi.ssid
            DJIBLESession.shared.wifiPassword = wifi.password
            bridge = dji
        case .iphone:
            let iphone = IPhoneCameraBridge()
            iphone.preferredSessionPreset = config.preset.height >= 1080 ? .hd1920x1080 : .hd1280x720
            bridge = iphone
        case .usb:
            let usb = USBWebcamCameraBridge()
            usb.preferredSessionPreset = config.preset.height >= 1080 ? .hd1920x1080 : .hd1280x720
            bridge = usb
        case .mock:
            bridge = MockCameraBridge()
        }
        // Для прямого пути камеру не «стартим» как источник кадров:
        // камера сама захватывает, кодирует и шлёт RTMP после BLE-старта.
        if !(config.cameraSource == .dji && config.destinations.count == 1) {
            try bridge.start()
        }
        cameraStateText = "Камера: \(bridge.deviceName)"
        if let battery = bridge.batteryLevel { cameraBatteryPercent = battery }
        return bridge
    }

    private func startDirectMode(bridge: CameraBridge, config: Config) {
        // Камера публикует поток НЕ напрямую на Twitch, а на локальный релей
        // в этом приложении (по Wi-Fi телефона): камере не нужны интернет и DNS,
        // а приложение перепубликует FLV-теги своим RTMP-клиентом на назначение.
        // Ключ в URL камеры игнорируется — настоящий ключ берётся из назначения.
        guard !config.destinations.isEmpty else {
            failStart(CameraBridgeError.directRTMPUnsupported)
            return
        }

        let relay = RTMPRelayServer()
        relayServer = relay
        relay.onTag = { [weak self] typeId, timestampMs, payload in
            guard let self else { return }
            self.sessionQueue.async {
                self.handleRelayTag(typeId: typeId, timestampMs: timestampMs, payload: payload)
            }
        }
        relay.onPublish = { [weak self] in
            AppLogger.shared.log("Камера публикует поток на локальный релей", category: "session")
            Task { @MainActor in
                guard let self else { return }
                self.isStarting = false
                self.isLive = true
                self.beginLiveTimersIfNeeded()
            }
        }
        relay.onError = { message in
            AppLogger.shared.log("Релей RTMP: \(message)", category: "session")
        }
        relay.start()

        for (destination, url) in config.destinations {
            let client = RTMPClient(destinationID: destination.id, label: destination.name, publishURL: url)
            clients[destination.id] = client
            destinationStates[destination.id] = .connecting
            client.onStateChange = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    self.destinationStates[destination.id] = state
                    if case .failed(let message) = state {
                        self.warningText = "\(destination.name): \(message)"
                    }
                    self.refreshLiveFlag()
                }
            }
            client.onPublishReady = { [weak self] readyClient in
                guard let self else { return }
                self.sessionQueue.async {
                    // Клиент мог подключиться позже камеры: досылаем кэшированные
                    // конфиг-теги, полученные от камеры через релей.
                    if let tag = self.lastVideoConfigTag {
                        readyClient.sendTag(typeId: 9, payload: tag, timestampMs: 0)
                    }
                    if let tag = self.lastAudioConfigTag {
                        readyClient.sendTag(typeId: 8, payload: tag, timestampMs: 0)
                    }
                }
            }
            client.connect()
        }
        currentVideoBitrateBps = config.preset.videoBitrateBps

        bridge.startDirectRTMP(url: RTMPRelayServer.publishURL) { [weak self] result in
            switch result {
            case .success:
                AppLogger.shared.log("Камера приняла адрес локального релейного RTMP", category: "session")
                // Страховка: если камера так и не опубликуется на релей
                // (не ассоциировалась с точкой телефона и т.п.) — подсказываем.
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                    Task { @MainActor in
                        guard let self, !self.isLive else { return }
                        self.warningText = "Камера не подключилась к приложению. Проверьте точку доступа телефона и Wi-Fi камеры."
                    }
                }
            case .failure(let error):
                Task { @MainActor in
                    guard let self else { return }
                    self.relayServer?.stop()
                    self.relayServer = nil
                    for client in self.clients.values { client.disconnect() }
                    self.clients.removeAll()
                    self.failStart(error)
                }
            }
        }
    }

    /// Тег от DJI-камеры с локального релея: нормализуем таймстамп и форвардим
    /// в publishing-клиенты назначений. Вызывать только на sessionQueue.
    private func handleRelayTag(typeId: UInt8, timestampMs: UInt32, payload: Data) {
        if relayBaseTimestampMs == nil {
            relayBaseTimestampMs = timestampMs
        }
        let base = relayBaseTimestampMs ?? 0
        let normalized = Int64(timestampMs) - Int64(base)
        let timestamp = normalized > 0 ? Int(normalized) : 0

        // Конфиг-теги (packetType 0) кэшируем для клиентов, подключившихся позже.
        if payload.count > 1, payload[1] == 0 {
            if typeId == 9 {
                lastVideoConfigTag = payload
            } else if typeId == 8 {
                lastAudioConfigTag = payload
            }
        }
        for client in clients.values where client.isPublishing {
            client.sendTag(typeId: typeId, payload: payload, timestampMs: timestamp)
        }
    }

    private func startEncodedMode(bridge: CameraBridge, config: Config) throws {
        let preset = config.preset
        adaptive = AdaptiveBitrateController(presetBitrateBps: preset.videoBitrateBps)
        currentVideoBitrateBps = preset.videoBitrateBps

        let encoder = VideoEncoder(preset: preset)
        videoEncoder = encoder

        // Конфиг-теги и кадры идут строго по sessionQueue — порядок гарантирован.
        encoder.onNewParameterSets = { [weak self] sps, pps in
            guard let self else { return }
            sessionQueue.async {
                let tag = FLVMuxer.videoConfigTag(sps: sps, pps: pps)
                self.lastVideoConfigTag = tag
                for client in self.clients.values where client.isPublishing {
                    client.sendTag(typeId: 9, payload: tag, timestampMs: 0)
                }
            }
        }
        encoder.onEncoded = { [weak self] frame in
            guard let self else { return }
            sessionQueue.async {
                let tag = FLVMuxer.videoTag(avccData: frame.data, isKeyFrame: frame.isKeyFrame)
                let timestamp = self.correctedTimestamp(frame.ptsMs, startUptime: self.startUptime)
                for client in self.clients.values where client.isPublishing {
                    client.sendTag(typeId: 9, payload: tag, timestampMs: timestamp)
                }
            }
        }
        try encoder.start()

        // Аудио
        if config.audioSource != .none {
            let audioEncoder = AudioEncoder(bitrateBps: preset.audioBitrateBps)
            self.audioEncoder = audioEncoder
            audioEncoder.onEncoded = { [weak self] data, ptsMs in
                guard let self else { return }
                sessionQueue.async {
                    let tag = FLVMuxer.audioTag(aacData: data)
                    for (id, client) in self.clients where client.isPublishing {
                        guard self.destinationsByID[id]?.audioEnabled ?? true else { continue }
                        client.sendTag(typeId: 8, payload: tag, timestampMs: ptsMs)
                    }
                }
            }
            lastAudioConfigTag = FLVMuxer.audioConfigTag(asc: audioEncoder.audioSpecificConfig)

            if config.audioSource == .microphone || config.audioSource == .mix {
                let mic = MicCaptureService()
                micCapture = mic
                mic.onAudioFrame = { [weak self] frame in self?.handleMicAudioFrame(frame) }
                try mic.start()
            }
        }

        // RTMP-клиенты: по одному на назначение (F-07).
        for (destination, url) in config.destinations {
            let client = RTMPClient(destinationID: destination.id, label: destination.name, publishURL: url)
            clients[destination.id] = client
            destinationStates[destination.id] = .connecting
            client.onStateChange = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    self.destinationStates[destination.id] = state
                    if case .failed(let message) = state {
                        self.warningText = "\(destination.name): \(message)"
                    }
                    self.refreshLiveFlag()
                }
            }
            client.onPublishReady = { [weak self] readyClient in
                guard let self else { return }
                sessionQueue.async {
                    if let tag = self.lastVideoConfigTag {
                        readyClient.sendTag(typeId: 9, payload: tag, timestampMs: 0)
                    }
                    if destination.audioEnabled, let config = self.activeConfig, config.audioSource != .none,
                       let tag = self.lastAudioConfigTag {
                        readyClient.sendTag(typeId: 8, payload: tag, timestampMs: 0)
                    }
                    Task { @MainActor in self.beginLiveTimersIfNeeded() }
                }
            }
        }
        for client in clients.values { client.connect() }

        // Таймеры статистики работают с момента старта (даже до первого publishing:
        // egress тогда 0, адаптация не вредит).
        beginLiveTimers()
        isStarting = false
        isLive = true
        AppLogger.shared.log("Эфир запущен: \(config.destinations.count) назнач., пресет \(preset.title) \(preset.width)×\(preset.height)@\(preset.fps)", category: "session")
    }

    // MARK: Кадры

    private nonisolated func handleVideoFrame(_ frame: VideoFrame) {
        // Вызывается с очереди захвата; VideoEncoder сам ставит кадр в свою очередь.
        videoEncoder?.encode(pixelBuffer: frame.pixelBuffer, pts: frame.pts)
        updatePreviewThrottled(frame.pixelBuffer)
    }

    private nonisolated func updatePreviewThrottled(_ pixelBuffer: CVPixelBuffer) {
        // Троттлинг ~10 fps и только для источников без preview-слоя.
        let now = DispatchTime.now()
        guard now.uptimeNanoseconds - lastPreviewUptime.uptimeNanoseconds > 100_000_000 else { return }
        lastPreviewUptime = now
        guard !previewLayerExists else { return }
        let cgImage = previewContext.createCGImage(CIImage(cvPixelBuffer: pixelBuffer), from: CIImage(cvPixelBuffer: pixelBuffer).extent)
        Task { @MainActor in self.previewImage = cgImage }
    }

    private nonisolated func handleMicAudioFrame(_ frame: AudioPCMFrame) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            micPending.append(contentsOf: frame.samples)
            flushAudioLocked()
        }
    }

    private nonisolated func handleCameraAudioFrame(_ frame: AudioPCMFrame) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            cameraPending.append(contentsOf: frame.samples)
            flushAudioLocked()
        }
    }

    /// Микширование (F-10): выбранный источник или сумма (камера + iPhone).
    /// Вызывать только на sessionQueue.
    private func flushAudioLocked() {
        guard let audioEncoder else { return }
        let chunkFrames = 1024
        let chunkSamples = chunkFrames * 2

        switch audioSource {
        case .microphone:
            guard micPending.count >= chunkSamples else { return }
            let chunk = Array(micPending.prefix(chunkSamples))
            micPending.removeFirst(chunkSamples)
            audioEncoder.feedInterleaved(isMuted ? [Float](repeating: 0, count: chunkSamples) : chunk)
        case .camera:
            guard cameraPending.count >= chunkSamples else { return }
            let chunk = Array(cameraPending.prefix(chunkSamples))
            cameraPending.removeFirst(chunkSamples)
            audioEncoder.feedInterleaved(isMuted ? [Float](repeating: 0, count: chunkSamples) : chunk)
        case .mix:
            guard micPending.count >= chunkSamples, cameraPending.count >= chunkSamples else { return }
            var mixed = [Float](repeating: 0, count: chunkSamples)
            for index in 0..<chunkSamples {
                mixed[index] = max(-1, min(1, micPending[index] * 0.8 + cameraPending[index] * 0.8))
            }
            micPending.removeFirst(chunkSamples)
            cameraPending.removeFirst(chunkSamples)
            audioEncoder.feedInterleaved(isMuted ? [Float](repeating: 0, count: chunkSamples) : mixed)
        case .none:
            break
        }
    }

    // MARK: Таймеры, статистика, адаптация

    private func beginLiveTimersIfNeeded() {
        if elapsedTimer == nil { beginLiveTimers() }
    }

    private func beginLiveTimers() {
        guard elapsedTimer == nil else { return }
        startUptime = .now()
        lastStatsUptime = .now()

        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let start = self.startUptime else { return }
                self.elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        elapsedTimer = timer

        let statsTimer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateStats() }
        }
        RunLoop.main.add(statsTimer, forMode: .common)
        self.statsTimer = statsTimer
    }

    private func updateStats() {
        guard isLive else { return }
        var totalBytes = 0
        var publishingCount = 0
        for client in clients.values {
            totalBytes += client.drainBytesSent()
            if client.isPublishing { publishingCount += 1 }
        }
        if directMode {
            // Релейный режим: байты честно посчитаны из RTMP-клиентов выше,
            // адаптации битрейта нет (кодером камеры мы не управляем).
            measuredEgressBps = totalBytes * 8
            return
        }
        measuredEgressBps = totalBytes * 8

        // Адаптация битрейта: измеренный egress в пересчёте на один поток.
        if var controller = adaptive, publishingCount > 0 {
            let perStreamBps = measuredEgressBps / publishingCount
            let newBitrate = controller.evaluate(
                measuredThroughputBps: perStreamBps,
                thermal: Self.currentThermalLevel(),
                elapsedSinceLastEvaluation: 1.0)
            adaptive = controller
            if newBitrate != currentVideoBitrateBps {
                currentVideoBitrateBps = newBitrate
                videoEncoder?.setBitrate(newBitrate)
                AppLogger.shared.log("Адаптация битрейта → \(newBitrate / 1000) кбит/с (egress/поток ~\(perStreamBps / 1000) кбит/с)", category: "session")
            }
        }

        refreshWarnings()
    }

    private func refreshWarnings() {
        var warnings: [String] = []

        switch ProcessInfo.processInfo.thermalState {
        case .serious:
            warnings.append("Устройство нагревается — битрейт снижен. Следите за температурой.")
        case .critical:
            warnings.append("Перегрев! Битрейт сильно снижен. Дайте устройству остыть.")
        default:
            break
        }

        if let battery = bridge?.batteryLevel, battery < 20 {
            warnings.append("Низкий заряд камеры DJI (\(battery)%).")
        }
        if UIDevice.current.batteryLevel >= 0, UIDevice.current.batteryLevel < 0.2 {
            warnings.append("Низкий заряд iPhone (\(Int(UIDevice.current.batteryLevel * 100))%).")
        }
        if clients.values.contains(where: { if case .reconnecting = $0.state { true } else { false } }) {
            warnings.append("Одно из назначений переподключается — остальные потоки продолжают работу.")
        }

        warningText = warnings.first
    }

    private func refreshLiveFlag() {
        // Эфир считается активным, пока жив хотя бы один поток; isLive выставляется
        // при старте и снимается только stop(), поэтому здесь только статус-синхронизация.
        if destinationStates.values.contains(where: { $0.isPublishing }) {
            if warningText?.contains("переподключается") == true { warningText = nil }
        }
    }

    private func correctedTimestamp(_ candidateMs: Int, startUptime: DispatchTime?) -> Int {
        // Видео PTS приходит либо от камеры (реальное время), либо от Mock (0.., 1/30...).
        // Нормализуем к «мс от старта эфира»: если PTS выглядит как абсолютное время
        // захвата (больше длительности эфира), вычитаем baseline первого кадра.
        guard let startUptime else { return max(0, candidateMs) }
        let elapsedMs = Int(closedRangeMillisecondsSinceStart(to: startUptime))
        if candidateMs > elapsedMs + 5_000, candidateMs > 0 {
            // Абсолютный PTS — используем монотонное время сессии.
            return elapsedMs
        }
        return max(0, candidateMs)
    }

    private func closedRangeMillisecondsSinceStart(to start: DispatchTime) -> UInt64 {
        let delta = DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds
        return delta / 1_000_000
    }

    private func failStart(_ error: Error) {
        isStarting = false
        isLive = false
        errorMessage = error.localizedDescription
        cameraStateText = "Ошибка: \(error.localizedDescription)"
        AppLogger.shared.log("Не удалось запустить эфир: \(error.localizedDescription)", category: "session")
    }

    // MARK: Helpers

    private static func currentThermalLevel() -> ThermalLevel {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .fair
        }
    }

    private static func describe(cameraState: CameraConnectionState, source: CameraSource) -> String {
        switch cameraState {
        case .disconnected: return "Камера отключена"
        case .discovering: return "Поиск камеры DJI…"
        case .connected: return "Камера подключена"
        case .unavailable(let reason): return "Камера недоступна: \(reason)"
        case .failed(let message): return "Ошибка камеры: \(message)"
        }
    }
}
