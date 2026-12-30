import CoreBluetooth
import Foundation
import Security

// MARK: - Подключение DJI-камеры БЕЗ DJI Mobile SDK и регистрации разработчика
//
// Камера (Osmo Pocket 3, Osmo Action 3/4/5 Pro/6) управляется по BLE-протоколу
// DUML (реверс-инжиниринг DJI Mimo, см. DJIBLEProtocol.swift): телефон сопрягается
// с камерой, передаёт ей SSID/пароль Wi-Fi и RTMP-URL — после этого камера сама
// выходит в сеть и стримит напрямую на сервер. Телефон в медиа-тракте не участвует.
//
// Ограничения прямого пути камеры:
//  - одно RTMP-назначение за раз (мультистрим — только через камеру iPhone);
//  - только RTMP (не RTMPS); сеть должна иметь доступ в интернет;
//  - протокол неофициальный: прошивки DJI могут менять поведение.

enum DJIBLEError: LocalizedError {
    case bluetoothUnavailable
    case bluetoothUnauthorized
    case scanTimeout
    case deviceNotFound
    case pairingTimeout
    case commandTimeout(String)
    case wifiCredentialsMissing
    case notConnected
    case connectionFailed(String)

    var errorDescription: String? {
        switch self {
        case .bluetoothUnavailable: return "Bluetooth выключен. Включите Bluetooth в Настройках iOS."
        case .bluetoothUnauthorized: return "Нет разрешения на Bluetooth. Разрешите доступ в Настройках iOS."
        case .scanTimeout: return "Камера DJI не найдена. Включите камеру и держите её рядом, затем попробуйте ещё раз."
        case .deviceNotFound: return "Выбранная камера недоступна. Запустите поиск заново."
        case .pairingTimeout: return "Камера не подтвердила сопряжение. Подтвердите сопряжение на экране камеры и повторите."
        case .commandTimeout(let step): return "Камера не ответила на этапе «\(step)». Попробуйте ещё раз."
        case .wifiCredentialsMissing: return "Не заданы SSID и пароль Wi-Fi для камеры DJI."
        case .notConnected: return "Камера DJI не подключена по Bluetooth."
        case .connectionFailed(let message): return "Ошибка BLE-подключения: \(message)"
        }
    }
}

/// Фазы BLE-сессии с DJI-камерой (отображаются в UI как человеческий статус).
enum DJIBLEPhase: Equatable {
    case idle
    case scanning
    case connecting(device: String)
    case pairing
    case paired(model: String?)
    case resetting       // stop текущей трансляции перед стартом
    case preparing
    case wifiSetup
    case configuring
    case startingStream
    case streaming
    case failed(String)

    var statusText: String {
        switch self {
        case .idle: return "Камера DJI не подключена"
        case .scanning: return "Поиск камеры DJI по Bluetooth…"
        case .connecting(let name): return "Подключение к \(name)…"
        case .pairing: return "Сопряжение… подтвердите на экране камеры"
        case .paired(let model): return model.map { "Камера \($0) подключена и сопряжена" } ?? "Камера сопряжена"
        case .resetting: return "Остановка предыдущего стрима камеры…"
        case .preparing: return "Подготовка трансляции камеры…"
        case .wifiSetup: return "Камера подключается к Wi-Fi…"
        case .configuring: return "Настройка камеры…"
        case .startingStream: return "Запуск трансляции с камеры…"
        case .streaming: return "Камера транслирует напрямую на сервер"
        case .failed(let message): return "Ошибка камеры DJI: \(message)"
        }
    }
}

/// Синглтон BLE-транспорта и стейт-машины DUML. Живёт один на приложение:
/// пред-подключение из UI («Подключить камеру») и эфир используют одно соединение.
final class DJIBLESession: NSObject, ObservableObject {
    static let shared = DJIBLESession()

    @Published private(set) var discoveredDevices: [DJIDeviceInfo] = []
    @Published private(set) var phase: DJIBLEPhase = .idle
    @Published private(set) var batteryLevel: Int?

    /// SSID/пароль Wi-Fi, в которую выйдет камера. Пароль — только в Keychain.
    var wifiSSID: String {
        get { UserDefaults.standard.string(forKey: "dji.wifi.ssid") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "dji.wifi.ssid") }
    }
    var wifiPassword: String {
        get { KeychainService.shared.load(account: "djiWifiPassword") ?? "" }
        set {
            if newValue.isEmpty {
                KeychainService.shared.delete(account: "djiWifiPassword")
            } else {
                try? KeychainService.shared.save(newValue, account: "djiWifiPassword")
            }
        }
    }

    /// Идентификатор выбранной в UI камеры (запоминается между запусками).
    var preferredDeviceID: UUID? {
        get {
            guard let raw = UserDefaults.standard.string(forKey: "dji.preferredDevice") else { return nil }
            return UUID(uuidString: raw)
        }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: "dji.preferredDevice") }
    }

    var isPaired: Bool {
        // Внутренние флаги (пишутся на bleQueue) надёжнее, чем @Published phase с main.
        pairedOnce && peripheral != nil
    }

    /// Идёт ли сейчас сканирование (состояние на bleQueue, для делегатов CoreBluetooth).
    private var scanningInternal = false

    var onPhaseChange: ((DJIBLEPhase) -> Void)?

    // MARK: BLE состояние

    private let bleQueue = DispatchQueue(label: "dji.ble.session")
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var connectedModel: String?
    private var pairedOnce = false
    private var deviceNameByID: [UUID: String] = [:]
    private var modelByID: [UUID: String] = [:]

    private var charFFF3: CBCharacteristic?
    private var charFFF4: CBCharacteristic?
    private var charFFF5: CBCharacteristic?
    private var rxBuffer: [UInt8] = []
    /// Последний залогированный уровень батареи (Push Info приходит часто — не спамим журнал).
    private var lastLoggedBatteryLevel: Int = -1
    /// Виденные виды пакетов камеры (cmdSet/cmdID/flags) — рутинные Push-пакеты
    /// не логируем повторно, иначе флуд вытесняет начало сессии из журнала.
    private var seenPacketKeys: Set<String> = []

    private static func hexString(_ bytes: ArraySlice<UInt8>) -> String {
        bytes.map { String(format: "%02x", Int($0)) }.joined()
    }

    // MARK: Ожидаемая команда (retry/timeout)

    private var pendingPacket: DUMLPacket?
    private var pendingExpectedSeq: UInt16 = 0
    private var pendingCmdSet: UInt8 = 0
    private var pendingCmdID: UInt8 = 0
    private var pendingAttempts = 0
    /// Таймаут/лимит попыток ТЕКУЩЕГО шага (RTMP-старт ждёт дольше: камера может
    /// несколько секунд устанавливать соединение, и перепосыл команды может
    /// сбить уже идущее подключение).
    private var pendingStepTimeout: TimeInterval = 5
    private var pendingMaxAttempts: Int = 3
    private var pendingTimeoutItem: DispatchWorkItem?
    private var pendingStepName = ""
    private var onAck: (() -> Void)?
    private var onFailure: ((Error) -> Void)?

    // MARK: Отложенный старт стрима (если ещё не сопряжены)

    private struct PendingStreamStart {
        var url: URL
        var resolution: DJIStreamResolution
        var fps: DJIStreamFPS
        var bitrateKbps: Int
        var completion: (Result<Void, Error>) -> Void
    }
    private var pendingStreamStart: PendingStreamStart?
    private var streamStartCompletion: ((Result<Void, Error>) -> Void)?

    private var scanTimeoutItem: DispatchWorkItem?
    private var connectCompletion: ((Result<Void, Error>) -> Void)?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: bleQueue, options: [CBCentralManagerOptionShowPowerAlertKey: true])
    }

    // MARK: Публичные действия

    /// Начать поиск камер DJI по Bluetooth (результаты — в discoveredDevices).
    func scanDevices() {
        bleQueue.async { [weak self] in self?.startScanLocked() }
    }

    func stopScan() {
        bleQueue.async { [weak self] in
            self?.stopScanLocked()
            if self?.phase == .scanning { self?.setPhaseLocked(.idle) }
        }
    }

    /// Подключиться к камере (nil — первая найденная / запомненная) и выполнить сопряжение.
    func connectAndPair(deviceID: UUID?, completion: @escaping (Result<Void, Error>) -> Void) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            if self.pairedOnce, self.peripheral != nil {
                completion(.success(()))
                return
            }
            self.connectCompletion = completion
            if let deviceID {
                self.preferredDeviceID = deviceID
            }
            if let peripheral = self.peripheral, peripheral.state == .connected {
                self.beginPairingLocked()
                return
            }
            self.startScanLocked()
            // Если в кеше уже есть запомненная камера — CBCentralManager может
            // вернуть её через retrievePeripherals; пробуем сразу.
            if let targetID = deviceID ?? self.preferredDeviceID {
                let retrieved = self.central?.retrievePeripherals(withIdentifiers: [targetID]) ?? []
                if let first = retrieved.first {
                    self.stopScanLocked()
                    self.connectToPeripheralLocked(first)
                }
            }
        }
    }

    /// Запустить прямую трансляцию с камеры на RTMP-URL (камера сама кодирует и шлёт).
    func startDirectStream(url: URL,
                           resolution: DJIStreamResolution,
                           fps: DJIStreamFPS,
                           bitrateKbps: Int,
                           completion: @escaping (Result<Void, Error>) -> Void) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            guard !self.wifiSSID.isEmpty else {
                completion(.failure(DJIBLEError.wifiCredentialsMissing))
                return
            }
            self.streamStartCompletion = completion
            if self.isPaired {
                self.beginStreamSequenceLocked(url: url, resolution: resolution, fps: fps, bitrateKbps: bitrateKbps)
            } else {
                self.pendingStreamStart = PendingStreamStart(
                    url: url, resolution: resolution, fps: fps, bitrateKbps: bitrateKbps, completion: completion)
                self.connectAndPair(deviceID: nil) { [weak self] result in
                    switch result {
                    case .success: break // последовательность запустит paired-обработчик
                    case .failure(let error):
                        self?.pendingStreamStart = nil
                        self?.streamStartCompletion = nil
                        completion(.failure(error))
                    }
                }
            }
        }
    }

    /// Остановить трансляцию камеры (BLE-связь сохраняем для следующего эфира).
    func stopDirectStream() {
        bleQueue.async { [weak self] in
            guard let self, self.peripheral?.state == .connected else { return }
            self.writeLocked(DJICommands.stopStreaming().encoded())
            self.clearPendingLocked()
            self.setPhaseLocked(.paired(model: self.connectedModel))
            AppLogger.shared.log("Прямой стрим DJI-камеры остановлен", category: "dji")
        }
    }

    /// Полностью разорвать BLE-соединение.
    func disconnect() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.clearPendingLocked()
            if let peripheral = self.peripheral {
                self.central?.cancelPeripheralConnection(peripheral)
            }
            self.peripheral = nil
            self.pairedOnce = false
            self.setPhaseLocked(.idle)
        }
    }

    // MARK: Сканирование / подключение (вызывать на bleQueue)

    private func startScanLocked() {
        guard let central else { return }
        switch central.state {
        case .poweredOn:
            break
        case .unknown, .resetting:
            // Bluetooth ещё не готов: centralManagerDidUpdateState повторит старт при poweredOn.
            setPhaseLocked(.scanning)
            return
        case .unauthorized:
            failAndNotifyLocked(DJIBLEError.bluetoothUnauthorized)
            return
        case .poweredOff, .unsupported:
            failAndNotifyLocked(DJIBLEError.bluetoothUnavailable)
            return
        @unknown default:
            failAndNotifyLocked(DJIBLEError.bluetoothUnavailable)
            return
        }
        guard central.isScanning == false, !scanningInternal else { return }
        scanningInternal = true
        setPhaseLocked(.scanning)
        DispatchQueue.main.async { [weak self] in self?.discoveredDevices = [] }
        central.scanForPeripherals(withServices: nil, options: ["CBScanOptionAllowDuplicatesKey": true])
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.central?.stopScan()
            self.scanningInternal = false
            if self.phase == .scanning {
                if self.discoveredDevices.isEmpty {
                    self.failAndNotifyLocked(DJIBLEError.scanTimeout)
                } else {
                    self.setPhaseLocked(.idle)
                }
            }
        }
        scanTimeoutItem?.cancel()
        scanTimeoutItem = item
        bleQueue.asyncAfter(deadline: .now() + 12, execute: item)
    }

    private func stopScanLocked() {
        scanTimeoutItem?.cancel()
        scanTimeoutItem = nil
        scanningInternal = false
        central?.stopScan()
    }

    private func connectToPeripheralLocked(_ peripheral: CBPeripheral) {
        stopScanLocked()
        self.peripheral = peripheral
        peripheral.delegate = self
        let name = deviceNameByID[peripheral.identifier] ?? peripheral.name ?? "камера DJI"
        // Без этого needsStartConfirmationStep/needsConfigureStep всегда видят nil,
        // и Pocket 3 никогда не получает start-подтверждение RTMP (0xEAC9).
        self.connectedModel = modelByID[peripheral.identifier]
            ?? DJIModelIdentifier.modelName(deviceName: peripheral.name ?? "")
        // Pocket 3 принимает DUML по fff5, Action — по fff3 (как upstream); ретраи чередуют дальше.
        self.writeCharIndex = DJIModelIdentifier.needsStartConfirmationStep(modelName: self.connectedModel) ? 0 : 1
        setPhaseLocked(.connecting(device: name))
        central?.connect(peripheral, options: nil)
        AppLogger.shared.log("BLE connect к \(name)", category: "dji")
    }

    private func beginPairingLocked() {
        guard let peripheral, peripheral.state == .connected else {
            failLocked(DJIBLEError.notConnected)
            return
        }
        setPhaseLocked(.pairing)
        // Триггер pairing-режима записью в fff4 (проверено на Pocket 3).
        if let charFFF4 {
            peripheral.writeValue(Data([0x01, 0x00]), for: charFFF4, type: .withResponse)
        }
        sendStepLocked(packet: DJICommands.pairing(), step: "Сопряжение") { [weak self] in
            guard let self else { return }
            self.pairedOnce = true
            self.setPhaseLocked(.paired(model: self.connectedModel))
            AppLogger.shared.log("Камера DJI сопряжена (\(self.connectedModel ?? "?"))", category: "dji")
            let completion = self.connectCompletion
            self.connectCompletion = nil
            completion?(.success(()))
            if let pending = self.pendingStreamStart {
                self.pendingStreamStart = nil
                self.beginStreamSequenceLocked(url: pending.url, resolution: pending.resolution,
                                               fps: pending.fps, bitrateKbps: pending.bitrateKbps)
            }
        }
    }

    // MARK: Последовательность старта стрима (стейт-машина проверенной реализации)

    private func beginStreamSequenceLocked(url: URL, resolution: DJIStreamResolution, fps: DJIStreamFPS, bitrateKbps: Int) {
        guard peripheral?.state == .connected else {
            streamStartCompletion?(.failure(DJIBLEError.notConnected))
            streamStartCompletion = nil
            return
        }
        pendingStreamParams = (url, resolution, fps, bitrateKbps)
        setPhaseLocked(.resetting)
        sendStepLocked(packet: DJICommands.stopStreaming(), step: "Сброс стрима") { [weak self] in
            self?.stepPrepareLocked()
        }
    }

    private var pendingStreamParams: (url: URL, resolution: DJIStreamResolution, fps: DJIStreamFPS, bitrateKbps: Int)?

    private func stepPrepareLocked() {
        setPhaseLocked(.preparing)
        sendStepLocked(packet: DJICommands.preparing(), step: "Подготовка трансляции") { [weak self] in
            self?.stepWiFiLocked()
        }
    }

    private func stepWiFiLocked() {
        setPhaseLocked(.wifiSetup)
        sendStepLocked(packet: DJICommands.wifiConnect(ssid: wifiSSID, password: wifiPassword), step: "Подключение камеры к Wi-Fi") { [weak self] in
            guard let self else { return }
            // ACK Wi-Fi-шага означает «реквизиты приняты, подключаюсь», а не
            // «сеть готова»: ассоциация и DHCP (особенно у точки доступа iPhone)
            // занимают секунды. Если сразу дать RTMP-старт, камера открывает
            // сокет без маршрута, молча остаётся без трансляции и при этом
            // показывает LIVE. Даём сети устояться перед следующими шагами.
            AppLogger.shared.log("Ждём 5 c, пока камера получит сеть (Wi-Fi/DHCP)…", category: "dji")
            self.bleQueue.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self else { return }
                if DJIModelIdentifier.needsConfigureStep(modelName: self.connectedModel) {
                    self.stepConfigureLocked()
                } else {
                    self.stepStartRTMPLocked()
                }
            }
        }
    }

    private func stepConfigureLocked() {
        setPhaseLocked(.configuring)
        sendStepLocked(packet: DJICommands.configureStabilization(), step: "Настройка стабилизации") { [weak self] in
            self?.stepStartRTMPLocked()
        }
    }

    private func stepStartRTMPLocked() {
        guard let params = pendingStreamParams else { return }
        setPhaseLocked(.startingStream)
        let packet = DJICommands.rtmpStart(
            url: params.url.absoluteString,
            resolution: params.resolution,
            fps: params.fps,
            bitrateKbps: params.bitrateKbps)
        // URL содержит стрим-ключ — в лог только редуцированный вид.
        AppLogger.shared.log("RTMP-старт с камеры → \(AppLogger.redacted(urlString: params.url.absoluteString))", category: "dji")
        // Структура URL без ключа: схема/хост/порт/полная длина — подтверждение,
        // что ключ дописан и схема (rtmp vs rtmps) та, что выбрана в настройках.
        AppLogger.shared.log("RTMP URL для камеры: scheme=\(params.url.scheme ?? "?") host=\(params.url.host ?? "?") port=\(params.url.port ?? 0) длина=\(params.url.absoluteString.count)", category: "dji")
        // Камера на принятие RTMP-команды может отвечать не сразу: несколько
        // секунд она устанавливает соединение (DNS+TCP через точку доступа).
        // Перепосыл команды в этот момент может сбить уже идущее подключение,
        // поэтому здесь длинный таймаут и всего один повтор.
        sendStepLocked(packet: packet, step: "Запуск RTMP с камеры", timeout: 15, maxAttempts: 2) { [weak self] in
            guard let self else { return }
            // Ответ на 0x08/0x78 означает лишь «URL принят»: реальное открытие
            // RTMP-сокета и переход из «Подготовка к трансляции» в LIVE — после
            // отдельной start-команды 0x02/0x8E (seq 0xEAC9, последний байт payload 0x01).
            // Для Pocket 3 это было известно давно; Action 5 Pro без этого шага
            // зависает в «подготовке» — upstream лично тестировал только Action 4
            // и шаг не шлёт, поэтому раньше мы его для Action пропускали.
            // Теперь шлём для всех моделей.
            AppLogger.shared.log("Отправляю отдельное подтверждение запуска RTMP (0xEAC9)", category: "dji")
            self.sendStepLocked(packet: DJICommands.startStreaming(), step: "Подтверждение запуска RTMP") { [weak self] in
                self?.finishStreamStartLocked()
            }
        }
    }

    private func finishStreamStartLocked() {
        pendingStreamParams = nil
        setPhaseLocked(.streaming)
        AppLogger.shared.log("Камера DJI транслирует напрямую на сервер", category: "dji")
        let completion = streamStartCompletion
        streamStartCompletion = nil
        completion?(.success(()))
    }

    // MARK: Отправка с ретраями и таймаутом

    private func sendStepLocked(packet: DUMLPacket, step: String, timeout: TimeInterval = 5, maxAttempts: Int = 3, onAck: @escaping () -> Void) {
        pendingPacket = packet
        pendingExpectedSeq = packet.sequence
        pendingCmdSet = packet.cmdSet
        pendingCmdID = packet.cmdID
        pendingStepName = step
        pendingAttempts = 0
        pendingStepTimeout = timeout
        pendingMaxAttempts = maxAttempts
        self.onAck = onAck
        onFailure = { [weak self] error in
            guard let self else { return }
            self.pendingStreamStart = nil
            self.pendingStreamParams = nil
            self.failAndNotifyLocked(error)
        }
        writeLocked(packet.encoded())
        scheduleRetryLocked()
    }

    private func scheduleRetryLocked() {
        pendingTimeoutItem?.cancel()
        // Камера Action может переключать режимы медленно — таймаут шага 5 c, до 3 попыток
        // (у RTMP-старта — свои значения из sendStepLocked).
        let item = DispatchWorkItem { [weak self] in
            guard let self, let packet = self.pendingPacket else { return }
            self.pendingAttempts += 1
            if self.pendingAttempts >= self.pendingMaxAttempts {
                let step = self.pendingStepName
                let failure = self.onFailure
                self.clearPendingLocked()
                if step == "Сопряжение" {
                    failure?(DJIBLEError.pairingTimeout)
                } else {
                    failure?(DJIBLEError.commandTimeout(step))
                }
                return
            }
            AppLogger.shared.log("Нет ответа камеры на «\(self.pendingStepName)», повтор \(self.pendingAttempts + 1)/\(self.pendingMaxAttempts)", category: "dji")
            self.writeCharIndex += 1
            self.writeLocked(packet.encoded())
            self.scheduleRetryLocked()
        }
        pendingTimeoutItem = item
        bleQueue.asyncAfter(deadline: .now() + pendingStepTimeout, execute: item)
    }

    private func clearPendingLocked() {
        pendingTimeoutItem?.cancel()
        pendingTimeoutItem = nil
        pendingPacket = nil
        onAck = nil
        onFailure = nil
    }

    private func failLocked(_ error: Error) {
        clearPendingLocked()
        setPhaseLocked(.failed(error.localizedDescription))
        AppLogger.shared.log("DJI BLE ошибка: \(error.localizedDescription)", category: "dji")
    }

    /// Ошибка + оповещение ожидающего connect/stream completion (ровно одно из двух,
    /// иначе вызывающий получит completion дважды).
    private func failAndNotifyLocked(_ error: Error) {
        failLocked(error)
        if let completion = connectCompletion {
            connectCompletion = nil
            pendingStreamStart = nil
            completion(.failure(error))
        } else if let completion = streamStartCompletion {
            streamStartCompletion = nil
            pendingStreamStart = nil
            completion(.failure(error))
        }
    }

    private func setPhaseLocked(_ newPhase: DJIBLEPhase) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.phase = newPhase
            self.onPhaseChange?(newPhase)
        }
    }

    // MARK: Запись в характеристики

    /// Индекс целевой характеристики записи; при ретраях чередуем fff5/fff3 —
    /// прошивки Pocket и Action принимают DUML по-разному.
    private var writeCharIndex = 0

    /// DUML-команды пишем без ответа: сначала в fff5 (Pocket 3), запасной — fff3 (Action).
    private func writeLocked(_ data: Data) {
        guard let peripheral else { return }
        let candidates = [charFFF5, charFFF3].compactMap { $0 }
        guard !candidates.isEmpty else {
            AppLogger.shared.log("Нет характеристики записи DUML", category: "dji")
            return
        }
        let characteristic = candidates[writeCharIndex % candidates.count]
        AppLogger.shared.log("BLE → \(characteristic.uuid.uuidString.uppercased()) (\(data.count) B)", category: "dji")
        let maxLength = peripheral.maximumWriteValueLength(for: .withoutResponse)
        if data.count <= maxLength {
            peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
        } else {
            // MTU меньше пакета: режем на части (лучший доступный вариант).
            var offset = 0
            while offset < data.count {
                let end = min(offset + maxLength, data.count)
                peripheral.writeValue(data.subdata(in: offset..<end), for: characteristic, type: .withoutResponse)
                offset = end
            }
        }
    }

    // MARK: Входящие пакеты

    private func handleReceivedLocked(_ data: Data) {
        rxBuffer.append(contentsOf: [UInt8](data))
        while true {
            if rxBuffer.isEmpty { return }
            if rxBuffer[0] != DUML.magic {
                rxBuffer.removeFirst()
                continue
            }
            guard rxBuffer.count >= 3 else { return }
            let declaredLength = Int(rxBuffer[1]) | (Int(rxBuffer[2] & 0x03) << 8)
            if rxBuffer.count < declaredLength { return } // ждём остаток пакета
            guard let (packet, consumed) = DUMLPacket.parse(rxBuffer) else {
                rxBuffer.removeFirst() // битый CRC — сдвигаемся и пробуем снова
                continue
            }
            rxBuffer.removeFirst(consumed)
            handlePacketLocked(packet)
        }
    }

    private func handlePacketLocked(_ packet: DUMLPacket) {
        // Батарея: Push Info (cmdSet 0x0D, cmdId 0x02), уровень — payload[20].
        // Камера шлёт эти пакеты периодически, в т.ч. во время стрима: по ним
        // видно, что она жива и BLE-канал не завис. Логируем только смену уровня.
        if packet.cmdSet == 0x0D, packet.cmdID == 0x02, packet.payload.count > 20 {
            let level = Int(packet.payload[20])
            if level <= 100 {
                if level != lastLoggedBatteryLevel {
                    lastLoggedBatteryLevel = level
                    AppLogger.shared.log("Камера: батарея \(level)%", category: "dji")
                }
                DispatchQueue.main.async { [weak self] in self?.batteryLevel = level }
            }
            return
        }
        if pendingPacket != nil,
           packet.matches(sequence: pendingExpectedSeq, cmdSet: pendingCmdSet, cmdID: pendingCmdID) {
            pendingTimeoutItem?.cancel()
            pendingTimeoutItem = nil
            pendingPacket = nil
            // Payload ACK'а: первый байт DUML-ответа обычно код результата
            // (0x00 = OK) — для RTMP-старта это ключевая диагностика.
            AppLogger.shared.log("Камера подтвердила: «\(pendingStepName)» (flags=0x\(String(format: "%02x", Int(packet.flags))), payload=\(Self.hexString(packet.payload.prefix(24))))", category: "dji")
            let ack = onAck
            onAck = nil
            onFailure = nil
            ack?()
            return
        }
        // Всё остальное, что шлёт камера (статусы стрима, ошибки, поздние ACK) —
        // раньше молча терялось. Но камера шлёт шквал рутинных Push-пакетов
        // (0x00/0x99, 0x02/0x80 и т.п. — десятки в секунду), и без троттлинга
        // они вытесняли начало сессии из кольцевого журнала. Поэтому пишем
        // только первый пакет каждого вида (cmdSet/cmdID/flags) и всегда —
        // пакеты стримингового модуля (cmdSet 0x08).
        let key = "\(packet.cmdSet)-\(packet.cmdID)-\(packet.flags)"
        if packet.cmdSet == 0x08 || seenPacketKeys.insert(key).inserted {
            AppLogger.shared.log("Камера прислала: cmdSet=0x\(String(format: "%02x", Int(packet.cmdSet))) cmdID=0x\(String(format: "%02x", Int(packet.cmdID))) flags=0x\(String(format: "%02x", Int(packet.flags))) seq=0x\(String(format: "%04x", Int(packet.sequence))) payload=\(Self.hexString(packet.payload.prefix(48)))", category: "dji")
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension DJIBLESession: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        // bleQueue: безопасно трогать внутреннее состояние.
        switch central.state {
        case .poweredOn:
            AppLogger.shared.log("Bluetooth включён", category: "dji")
            if scanningInternal || phase == .scanning {
                startScanLocked()
            }
        case .unauthorized:
            failAndNotifyLocked(DJIBLEError.bluetoothUnauthorized)
        case .poweredOff, .unsupported:
            failAndNotifyLocked(DJIBLEError.bluetoothUnavailable)
        @unknown default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name ?? "DJI"
        var model: String?
        if let manufacturer = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data {
            model = DJIModelIdentifier.modelName(manufacturerData: manufacturer)
        }
        if model == nil {
            model = DJIModelIdentifier.modelName(deviceName: name)
        }
        guard let model else { return }
        deviceNameByID[peripheral.identifier] = name
        modelByID[peripheral.identifier] = model
        let info = DJIDeviceInfo(id: peripheral.identifier, name: name, model: model, rssi: RSSI.intValue)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let index = self.discoveredDevices.firstIndex(where: { $0.id == info.id }) {
                self.discoveredDevices[index] = info
            } else {
                self.discoveredDevices.append(info)
            }
        }

        // Если идёт connectAndPair без явного выбора — берём запомненную или первую.
        let wantsID = preferredDeviceID
        if connectCompletion != nil, scanningInternal,
           wantsID == nil || wantsID == peripheral.identifier {
            peripheral.delegate = self
            self.peripheral = peripheral
            self.connectedModel = model
            self.writeCharIndex = DJIModelIdentifier.needsStartConfirmationStep(modelName: model) ? 0 : 1
            stopScanLocked()
            setPhaseLocked(.connecting(device: name))
            central.connect(peripheral, options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.peripheral == peripheral else { return }
        AppLogger.shared.log("BLE соединено с \(peripheral.name ?? "?")", category: "dji")
        peripheral.delegate = self
        peripheral.discoverServices([CBUUID(string: "FFF0")])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let message = error?.localizedDescription ?? "неизвестная ошибка"
        failLocked(DJIBLEError.connectionFailed(message))
        let completion = connectCompletion
        connectCompletion = nil
        completion?(.failure(DJIBLEError.connectionFailed(message)))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral == peripheral else { return }
        self.peripheral = nil
        pairedOnce = false
        clearPendingLocked()
        if phase == .streaming || phase == .paired(model: connectedModel) {
            setPhaseLocked(.idle)
        }
        AppLogger.shared.log("BLE отключено от камеры DJI", category: "dji")
    }
}

// MARK: - CBPeripheralDelegate

extension DJIBLESession: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid.uuidString.uppercased() == "FFF0" }) else {
            failLocked(DJIBLEError.connectionFailed("сервис FFF0 не найден на камере"))
            return
        }
        peripheral.discoverCharacteristics(
            [CBUUID(string: "FFF3"), CBUUID(string: "FFF4"), CBUUID(string: "FFF5")],
            for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid.uuidString.uppercased() {
            case "FFF3": charFFF3 = characteristic
            case "FFF4": charFFF4 = characteristic
            case "FFF5": charFFF5 = characteristic
            default: break
            }
        }
        // Подписываемся на всё, что может присылать камера (fff4 — основной канал).
        for characteristic in [charFFF3, charFFF4, charFFF5].compactMap({ $0 }) {
            if characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
        AppLogger.shared.log("Характеристики FFF0 готовы, начинаем сопряжение", category: "dji")
        beginPairingLocked()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            AppLogger.shared.log("BLE notify ошибка: \(error.localizedDescription)", category: "dji")
            return
        }
        guard let value = characteristic.value, !value.isEmpty else { return }
        if characteristic.uuid.uuidString.uppercased() == "FFF4", value.count == 2,
           value.first == 0x01 {
            return // эхо триггера pairing — не DUML-пакет
        }
        handleReceivedLocked(value)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            AppLogger.shared.log("BLE подписка ошибка (\(characteristic.uuid)): \(error.localizedDescription)", category: "dji")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            AppLogger.shared.log("BLE запись ошибка (\(characteristic.uuid)): \(error.localizedDescription)", category: "dji")
        }
    }
}

// MARK: - Адаптер к CameraBridge (интеграция со StreamSession: прямой RTMP с камеры)

final class DJICameraBridge: NSObject, CameraBridge {
    var state: CameraConnectionState = .disconnected {
        didSet { onStateChange?(state) }
    }
    var onStateChange: ((CameraConnectionState) -> Void)?
    var onVideoFrame: ((VideoFrame) -> Void)?
    var onAudioFrame: ((AudioPCMFrame) -> Void)?

    let deviceName = "Камера DJI (прямой RTMP по BLE)"
    var supportsDirectRTMP: Bool { true }
    var batteryLevel: Int? { DJIBLESession.shared.batteryLevel }

    /// Параметры прямого стрима — задаёт StreamSession из пресета и конфигурации.
    var wifiSSID: String { DJIBLESession.shared.wifiSSID }
    var wifiPassword: String { DJIBLESession.shared.wifiPassword }
    var directResolution: DJIStreamResolution = .p1080
    var directFPS: DJIStreamFPS = .fps30
    var directBitrateKbps: Int = 6000

    private let session = DJIBLESession.shared

    override init() {
        super.init()
        session.onPhaseChange = { [weak self] phase in
            guard let self else { return }
            switch phase {
            case .idle: self.state = .disconnected
            case .scanning, .connecting, .pairing: self.state = .discovering
            case .paired, .resetting, .preparing, .wifiSetup, .configuring, .startingStream, .streaming:
                self.state = .connected
            case .failed(let message): self.state = .failed(message: message)
            }
        }
    }

    func start() throws {
        switch CBCentralManager.authorization {
        case .allowedAlways: break
        case .denied, .restricted:
            throw DJIBLEError.bluetoothUnauthorized
        case .notDetermined:
            break // запрос разрешения инициирует CBCentralManager в сессии
        @unknown default:
            break
        }
        if session.isPaired {
            state = .connected
            return
        }
        state = .discovering
        session.connectAndPair(deviceID: session.preferredDeviceID) { _ in }
    }

    func stop() {
        session.stopDirectStream()
        if state != .disconnected { state = .disconnected }
    }

    func startDirectRTMP(url: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        session.startDirectStream(
            url: url,
            resolution: directResolution,
            fps: directFPS,
            bitrateKbps: directBitrateKbps,
            completion: completion)
    }

    func stopDirectRTMP() {
        session.stopDirectStream()
    }
}
